defmodule Membrane.H265.FFmpeg.Decoder do
  @moduledoc """
  Membrane element that decodes video in H265 format. It is backed by decoder from FFmpeg.

  The element expects the data for each frame (Access Unit) to be received in a separate buffer,
  so the parser (`Membrane.H265.Parser`) may be required in a pipeline before
  decoder (e.g. when input is read from `Membrane.File.Source`).

  A named hardware decoder (`hardware_decoder`) is tried first. When it fails
  on a frame or at the end of the stream, the element opens FFmpeg's own
  decoder and feeds it again from the last keyframe, with the stream's
  parameter sets in front, and passes on only the pictures the failed decoder
  had not passed on. A parser that does not repeat parameter sets at each
  keyframe, the default, still gives the new decoder what it needs to start.

  Three cases lose pictures on such a fallback: a keyframe more than
  `max_replay` pictures back (the decoder then starts at the next keyframe),
  pictures the hardware decoder held back from before the last keyframe, and
  in H.265 the leading pictures after a CRA keyframe, which FFmpeg drops when
  it starts there.
  """
  use Membrane.Filter

  require Membrane.Logger

  alias __MODULE__.Native
  alias Membrane.Buffer
  alias Membrane.H265
  alias Membrane.H265.FFmpeg.Common
  alias Membrane.RawVideo

  def_options use_shm?: [
                spec: boolean(),
                description:
                  "If true, native decoder will use shared memory (via `t:Shmex.t/0`) for storing frames",
                default: false
              ],
              hardware_decoder: [
                spec: String.t() | nil,
                default: nil,
                description: """
                The FFmpeg decoder to try first, by name, such as `"hevc_cuvid"` for
                an NVIDIA card. When it cannot open, the element decodes on the
                processor. When it fails on a frame or at the end, the processor's
                decoder takes over from the last keyframe. The output is the same
                I420 either way. Unset, it reads
                `config :membrane_h265_ffmpeg_plugin, :hardware_decoder`; nil there too, it
                decodes on the processor only.
                """
              ],
              max_replay: [
                spec: pos_integer(),
                default: 600,
                description: """
                The most buffers kept since the last keyframe, to feed the
                processor's decoder again after a hardware decoder fails. Past
                this many, the fallback starts at the next keyframe instead.
                """
              ],
              native: [
                spec: module(),
                default: Native,
                description: "The native decoder module. A test stands in for it."
              ]

  def_input_pad :input,
    flow_control: :auto,
    # Annex B, as Eagle's parser sends it: a fallback puts Annex B
    # parameter sets in front of the replay's first buffer.
    accepted_format: %H265{alignment: :au, stream_structure: :annexb}

  def_output_pad :output,
    flow_control: :auto,
    accepted_format: %RawVideo{pixel_format: format, aligned: true} when format in [:I420, :I422]

  @impl true
  def handle_init(_ctx, opts) do
    hardware =
      opts.hardware_decoder ||
        Application.get_env(:membrane_h265_ffmpeg_plugin, :hardware_decoder)

    state = %{
      native: opts.native,
      decoder_ref: nil,
      format_changed?: false,
      use_shm?: opts.use_shm?,
      hardware_decoder: hardware,
      hardware?: false,
      waiting_keyframe?: false,
      parameter_sets: %{},
      replay: [],
      replay_size: 0,
      max_replay: opts.max_replay,
      last_pts: nil,
      drop_until: nil,
      decoded?: false
    }

    {[], state}
  end

  @impl true
  def handle_setup(_ctx, state) do
    {[], open(state)}
  end

  # The hardware decoder when one is named and opens, else the processor's.
  # A decoder that has decoded nothing yet is kept: the first stream format
  # follows `handle_setup/2`, and a second card decoder would take card
  # memory of its own.
  defp open(%{decoder_ref: ref, decoded?: false} = state) when ref != nil, do: state

  defp open(%{hardware_decoder: name} = state) when is_binary(name) and name != "" do
    case state.native.create(name) do
      {:ok, decoder_ref} ->
        Membrane.Logger.info("Decoding with #{name}")
        %{state | decoder_ref: decoder_ref, hardware?: true, decoded?: false}

      {:error, reason} ->
        Membrane.Logger.warning(
          "#{name} cannot open (#{inspect(reason)}), decoding on the processor"
        )

        software(state)
    end
  end

  defp open(state), do: software(state)

  defp software(state) do
    case state.native.create("") do
      {:ok, decoder_ref} -> %{state | decoder_ref: decoder_ref, hardware?: false, decoded?: false}
      {:error, reason} -> raise "Failed to create native decoder: #{inspect(reason)}"
    end
  end

  @impl true
  def handle_buffer(:input, buffer, ctx, %{waiting_keyframe?: true} = state) do
    if keyframe?(buffer) do
      buffer = %{buffer | payload: parameter_sets(state) <> buffer.payload}
      handle_buffer(:input, buffer, ctx, %{state | waiting_keyframe?: false})
    else
      {[], state}
    end
  end

  def handle_buffer(:input, buffer, ctx, state) do
    if new_parameter_sets?(state, buffer) do
      {flushed, state} = start_card_again(state, ctx)
      {actions, state} = decode_buffer(with_known_sets(state, buffer), ctx, state)
      {flushed ++ actions, state}
    else
      decode_buffer(buffer, ctx, state)
    end
  end

  defp decode_buffer(buffer, ctx, state) do
    state = remember(state, buffer)

    case decode(%{state | decoded?: true}, buffer) do
      {:ok, frames} ->
        output(frames, ctx, %{state | decoded?: true})

      {:error, reason} when state.hardware? ->
        state = fall_back(state, reason)

        case replay(state) do
          {:ok, frames} -> output(frames, ctx, %{state | decoded?: true})
          :none -> {[], %{state | waiting_keyframe?: true}}
        end

      {:error, reason} ->
        raise "Native decoder failed to decode the payload: #{inspect(reason)}"
    end
  end

  @impl true
  def handle_info(:collect, _ctx, state) do
    :erlang.garbage_collect()
    {[], state}
  end

  @impl true
  def handle_stream_format(:input, _stream_format, _ctx, state) do
    # only redeclaring decoder - new stream_format will be generated in handle_process, after decoding key_frame
    state = %{state | replay: [], replay_size: 0, parameter_sets: %{}, waiting_keyframe?: false}
    {[], %{open(state) | format_changed?: true}}
  end

  @impl true
  def handle_end_of_stream(:input, ctx, state) do
    case flush(state) do
      {:ok, frames} ->
        finish(frames, ctx, state)

      {:error, reason} when state.hardware? ->
        state = fall_back(state, reason)

        replayed =
          case replay(state) do
            {:ok, frames} -> frames
            :none -> []
          end

        case flush(state) do
          {:ok, flushed} -> finish(replayed ++ flushed, ctx, state)
          {:error, reason} -> raise "Native decoder failed to flush: #{inspect(reason)}"
        end

      {:error, reason} ->
        raise "Native decoder failed to flush: #{inspect(reason)}"
    end
  end

  defp finish(frames, ctx, state) do
    {actions, state} = output(frames, ctx, state)
    {actions ++ [end_of_stream: :output], state}
  end

  defp fall_back(state, reason) do
    Membrane.Logger.warning(
      "#{state.hardware_decoder} failed (#{inspect(reason)}), decoding on the processor"
    )

    %{software(state) | format_changed?: true, hardware_decoder: nil, drop_until: state.last_pts}
  end

  # Feeds the processor's decoder the buffers since the last keyframe, the
  # parameter sets first, and keeps only the pictures not passed on yet: a
  # 4K picture is 12 MB, and a replay may decode hundreds.
  defp replay(%{replay: [_ | _] = replay} = state) do
    [first | rest] = Enum.reverse(replay)
    first = %{first | payload: parameter_sets(state) <> first.payload}

    frames =
      Enum.flat_map([first | rest], fn buffer ->
        case decode(state, buffer) do
          {:ok, frames} ->
            Enum.reject(frames, &sent?(state, &1))

          {:error, reason} ->
            raise "Native decoder failed to decode the payload: #{inspect(reason)}"
        end
      end)

    # The dropped pictures are binaries outside this process's heap, which
    # nothing else would make it collect soon.
    :erlang.garbage_collect()
    {:ok, frames}
  end

  defp replay(_state), do: :none

  defp decode(state, buffer) do
    dts = Common.to_h265_time_base_truncated(buffer.dts)
    pts = Common.to_h265_time_base_truncated(buffer.pts)

    case state.native.decode(buffer.payload, pts, dts, state.use_shm?, state.decoder_ref) do
      {:ok, pts_list, frames} -> {:ok, Enum.zip(pts_list, frames)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp flush(state) do
    case state.native.flush(state.use_shm?, state.decoder_ref) do
      {:ok, pts_list, frames} -> {:ok, Enum.zip(pts_list, frames)}
      {:error, reason} -> {:error, reason}
    end
  end

  # After a fallback the replay decodes again the pictures the failed
  # decoder passed on, up to `drop_until`; those are dropped.
  defp output(frames, ctx, state) do
    buffers =
      frames
      |> Enum.map(fn {pts, frame} ->
        %Buffer{pts: Common.to_membrane_time_base_truncated(pts), payload: frame}
      end)
      |> Enum.reject(&(is_integer(state.drop_until) and &1.pts <= state.drop_until))

    case buffers do
      [] ->
        {[], state}

      buffers ->
        {stream_format, state} =
          update_stream_format_if_needed(state, ctx.pads.input.stream_format)

        {stream_format ++ [buffer: {:output, buffers}],
         %{state | last_pts: latest(state.last_pts, buffers), drop_until: nil}}
    end
  end

  # A picture at or before the last one passed on, in the decoder's time
  # base. Two pictures with one pts lose the second; that costs one picture.
  defp sent?(%{drop_until: until}, {pts, _frame}) when is_integer(until),
    do: Common.to_membrane_time_base_truncated(pts) <= until

  defp sent?(_state, _frame), do: false

  # The largest pts passed on, so a decoder that hands pictures out of order
  # cannot make the fallback send one twice.
  defp latest(last, buffers) do
    Enum.reduce(buffers, last, fn
      %Buffer{pts: nil}, acc -> acc
      %Buffer{pts: pts}, nil -> pts
      %Buffer{pts: pts}, acc -> max(pts, acc)
    end)
  end

  # While a hardware decoder runs, keeps the stream's latest parameter sets
  # and the buffers since the last keyframe.
  defp remember(%{hardware?: false} = state, _buffer), do: state

  defp remember(state, buffer) do
    cond do
      keyframe?(buffer) ->
        sets = Map.merge(state.parameter_sets, find_parameter_sets(buffer.payload))
        %{state | parameter_sets: sets, replay: [buffer], replay_size: 1}

      state.replay == [] or state.replay_size >= state.max_replay ->
        %{state | replay: [], replay_size: 0}

      true ->
        %{state | replay: [buffer | state.replay], replay_size: state.replay_size + 1}
    end
  end

  # A keyframe whose VPS, SPS or PPS differs from the one the card decoder
  # was given: an encoder restarted, or clips were joined. A card decoder can
  # keep decoding with the old one and send noise, so it starts again there.
  defp new_parameter_sets?(%{hardware?: true, decoded?: true} = state, buffer) do
    keyframe?(buffer) and
      Enum.any?(find_parameter_sets(buffer.payload), fn {type, nal} ->
        Map.get(state.parameter_sets, type, nal) != nal
      end)
  end

  defp new_parameter_sets?(_state, _buffer), do: false

  # Passes on the pictures the card decoder still holds, then opens a new
  # one. The old decoder's card memory goes at the collection `:collect`
  # asks for: until this callback returns, Membrane still holds the old state.
  defp start_card_again(state, ctx) do
    case flush(state) do
      {:ok, frames} ->
        {actions, state} = output(frames, ctx, state)

        Membrane.Logger.info(
          "#{state.hardware_decoder} starts again: the stream's parameter sets changed"
        )

        state = open(%{state | decoder_ref: nil, replay: [], replay_size: 0})
        send(self(), :collect)
        {actions, %{state | format_changed?: true}}

      {:error, reason} ->
        state = fall_back(state, reason)

        case replay(state) do
          {:ok, frames} -> output(frames, ctx, state)
          :none -> {[], state}
        end
    end
  end

  # The VPS (32), SPS (33) and PPS (34) NAL units of an Annex B access unit,
  # by type and id.
  defp find_parameter_sets(payload) do
    for <<_::1, type::6, _::bitstring>> = nal <- nal_units(payload),
        type in [32, 33, 34],
        into: %{} do
      {{type, set_id(type, nal)}, nal}
    end
  end

  # A VPS's id is its first 4 bits and a PPS's comes first. An SPS's id
  # follows its profile, tier and level, so one SPS is kept, as before.
  defp set_id(32, <<_header::16, id::4, _rest::bitstring>>), do: id
  defp set_id(34, <<_header::16, rest::bitstring>>), do: ue(rest)
  defp set_id(_type, _nal), do: nil

  # The latest set of each id, in type order.
  defp parameter_sets(state) do
    state.parameter_sets
    |> Enum.sort()
    |> Enum.map_join(fn {_key, nal} -> <<0, 0, 0, 1>> <> nal end)
  end

  # An unsigned Exp-Golomb number, or nil when the bits run out.
  defp ue(bits, zeros \\ 0)
  defp ue(<<0::1, rest::bitstring>>, zeros) when zeros < 32, do: ue(rest, zeros + 1)

  defp ue(<<1::1, rest::bitstring>>, zeros) do
    case rest do
      <<value::size(zeros), _::bitstring>> -> value + Bitwise.bsl(1, zeros) - 1
      _short -> nil
    end
  end

  defp ue(_bits, _zeros), do: nil

  # A new card decoder has seen nothing: a keyframe that carries only the
  # set that changed gets the others it needs in front.
  defp with_known_sets(state, buffer) do
    carried = find_parameter_sets(buffer.payload)

    missing =
      state.parameter_sets
      |> Map.drop(Map.keys(carried))
      |> Enum.sort()
      |> Enum.map_join(fn {_key, nal} -> <<0, 0, 0, 1>> <> nal end)

    %{buffer | payload: missing <> buffer.payload}
  end

  defp nal_units(payload) do
    starts = for {pos, 3} <- :binary.matches(payload, <<0, 0, 1>>), do: pos + 3
    ends = Enum.map(Enum.drop(starts, 1), &(&1 - 3)) ++ [byte_size(payload)]

    for {from, to} <- Enum.zip(starts, ends),
        nal = trim_zeros(binary_part(payload, from, to - from)),
        nal != "",
        do: nal
  end

  # A four-byte start code leaves a zero at the end of the NAL unit before it.
  defp trim_zeros(nal) do
    size = byte_size(nal)

    if size > 0 and :binary.last(nal) == 0,
      do: trim_zeros(binary_part(nal, 0, size - 1)),
      else: nal
  end

  # A buffer with no keyframe flag (no parser before the decoder) counts as
  # one: the processor's decoder then starts on it as it did before.
  defp keyframe?(%Buffer{metadata: %{h265: %{key_frame?: key_frame?}}}), do: key_frame?
  defp keyframe?(_buffer), do: true

  defp update_stream_format_if_needed(%{format_changed?: true} = state, in_stream_format) do
    {[stream_format: {:output, generate_stream_format(state, in_stream_format)}],
     %{state | format_changed?: false}}
  end

  defp update_stream_format_if_needed(%{format_changed?: false} = state, _in_stream_format) do
    {[], state}
  end

  defp generate_stream_format(state, input_stream_format) do
    {:ok, width, height, pix_fmt} = state.native.get_metadata(state.decoder_ref)

    framerate =
      case input_stream_format do
        nil -> {0, 1}
        %H265{framerate: in_framerate} -> in_framerate
      end

    %RawVideo{
      aligned: true,
      pixel_format: pix_fmt,
      framerate: framerate,
      height: height,
      width: width
    }
  end
end
