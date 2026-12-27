defmodule Decoder.HardwareDecoderTest do
  # Reads and writes the application's `:hardware_decoder` setting.
  use ExUnit.Case, async: false
  use Membrane.Pipeline

  import ExUnit.CaptureLog
  import Membrane.Testing.Assertions

  alias Membrane.H265
  alias Membrane.H265.FFmpeg.Decoder.Native
  alias Membrane.Testing.Pipeline

  @moduletag :tmp_dir

  setup do
    on_exit(fn -> Application.delete_env(:membrane_h265_ffmpeg_plugin, :hardware_decoder) end)
  end

  test "a decoder FFmpeg does not know cannot open" do
    assert {:error, :nocodec} = Native.create("no_such_decoder")
  end

  test "a decoder freed early decodes nothing more" do
    {:ok, ref} = Native.create("")
    assert :ok = Native.destroy(ref)
    assert {:error, :closed} = Native.flush(false, ref)
  end

  test "a card's decoder that cannot open leaves the output as the processor makes it", ctx do
    # No NVIDIA card on a test machine: hevc_cuvid is in the build and fails
    # to open. On a machine with one, NV12 goes on as the same I420.
    log =
      capture_log(fn ->
        assert_reference(decode("60-480p", ctx.tmp_dir, with_decoder("hevc_cuvid")))
      end)

    # The bundled FFmpeg carries the decoder: it opens, or the card is missing.
    assert log =~ ~r/Decoding with hevc_cuvid|hevc_cuvid cannot open \(:codec_open\)/
  end

  test "a named decoder that fails on a frame hands the stream to the processor", ctx do
    # The JPEG decoder opens, and refuses an H.264 keyframe.
    log =
      capture_log(fn ->
        assert_reference(decode("60-480p", ctx.tmp_dir, with_decoder("mjpeg")))
      end)

    assert log =~ "Decoding with mjpeg"
    assert log =~ "mjpeg failed"
  end

  describe "a card decoder that fails after it started" do
    # The stand-in decodes as the processor does until it fails, so the
    # output must equal the reference: no picture lost, none sent twice.
    test "part way: the processor takes over from the last keyframe", ctx do
      FailingCard.fail_at({:decode, 30})
      log = capture_log(fn -> assert_reference(decode("60-480p", ctx.tmp_dir, card())) end)
      assert log =~ "failing_card failed (:card_failed)"
      # One card decoder per start: the first stream format keeps it.
      assert length(Regex.scan(~r/Decoding with failing_card/, log)) == 1
    end

    test "with the keyframe further back than it keeps, it waits for the next", ctx do
      # The clip's one keyframe is its first picture, so nothing follows.
      FailingCard.fail_at({:decode, 30})
      decoder = %{card() | max_replay: 10}

      capture_log(fn ->
        {_name, out_path} = decode("60-480p", ctx.tmp_dir, decoder)
        reference = File.read!(fixture("reference-60-480p.raw"))
        picture = div(byte_size(reference), 60)
        out = File.read!(out_path)

        # The pictures sent before the failure, less the few the decoder
        # still held for reordering, and none after it.
        assert rem(byte_size(out), picture) == 0
        assert byte_size(out) in (picture * (29 - 4))..(picture * 29)
        assert out == binary_part(reference, 0, byte_size(out))
      end)
    end

    test "at the end: the processor decodes the pictures it still held", ctx do
      FailingCard.fail_at(:flush)
      log = capture_log(fn -> assert_reference(decode("60-480p", ctx.tmp_dir, card())) end)
      assert log =~ "failing_card failed (:card_failed)"
    end

    test "after a keyframe that carries no parameter sets", ctx do
      # Two copies of the clip, the second's keyframe without its VPS, SPS
      # and PPS, as a parser that does not repeat them sends a later keyframe.
      clip = File.read!(fixture("input-60-480p.h265"))
      input = Path.join(ctx.tmp_dir, "twice.h265")
      File.write!(input, clip <> without_parameter_sets(clip))
      FailingCard.fail_at({:decode, 90})

      log =
        capture_log(fn ->
          {_name, out_path} = decode(input, ctx.tmp_dir, card())
          reference = File.read!(fixture("reference-60-480p.raw"))
          assert File.read!(out_path) == reference <> reference
        end)

      assert log =~ "failing_card failed (:card_failed)"
    end
  end

  test "a card decoder that keeps the first parameter sets it saw starts again where they change",
       ctx do
    # Two encodes joined, the second with its own PPS under the same id, as a
    # camera's encoder restart or a joined clip sends. The stand-in decodes
    # every picture with the first parameter sets it saw, which turns the
    # second encode's pictures to noise unless the element opens a new one.
    input = fixture("input-60-240p-new-pps.h265")
    {_name, expected} = decode(input, ctx.tmp_dir, H265.FFmpeg.Decoder)
    expected = File.read!(expected)

    log =
      capture_log(fn ->
        {_name, out_path} = decode(input, ctx.tmp_dir, stale_card())
        assert File.read!(out_path) == expected
      end)

    assert length(Regex.scan(~r/Decoding with stale_card/, log)) == 2
  end

  test "a card with room for one decoder frees the old one before it starts again", ctx do
    # A card shared with other work has little memory free; at a change of
    # parameter sets the old decoder has to go before the new one opens, or
    # the new one does not fit and the processor takes the stream.
    input = fixture("input-60-240p-new-pps.h265")
    {_name, expected} = decode(input, ctx.tmp_dir, H265.FFmpeg.Decoder)
    expected = File.read!(expected)
    OneCard.reset()

    log =
      capture_log(fn ->
        {_name, out_path} = decode(input, ctx.tmp_dir, one_card())
        assert File.read!(out_path) == expected
      end)

    assert length(Regex.scan(~r/Decoding with one_card/, log)) == 2
    refute log =~ "decoding on the processor"
  end

  test "a card decoder stays open where a stream repeats the same parameter sets", ctx do
    # One encode joined to itself: the second keyframe repeats the first
    # one's parameter sets byte for byte, so the card decoder carries on.
    once = File.read!(fixture("input-60-480p.h265"))
    input = Path.join(ctx.tmp_dir, "twice.h265")
    File.write!(input, once <> once)
    {_name, expected} = decode(input, ctx.tmp_dir, H265.FFmpeg.Decoder)
    expected = File.read!(expected)

    log =
      capture_log(fn ->
        {_name, out_path} = decode(input, ctx.tmp_dir, stale_card())
        assert File.read!(out_path) == expected
      end)

    assert length(Regex.scan(~r/Decoding with stale_card/, log)) == 1
  end

  test "the application setting names the decoder to try first", ctx do
    Application.put_env(:membrane_h265_ffmpeg_plugin, :hardware_decoder, "mjpeg")

    log =
      capture_log(fn ->
        assert_reference(decode("60-480p", ctx.tmp_dir, H265.FFmpeg.Decoder))
      end)

    assert log =~ "Decoding with mjpeg"
    # One decoder per start: the first stream format keeps it.
    assert length(Regex.scan(~r/Decoding with mjpeg/, log)) == 1
  end

  test "with no decoder named it decodes on the processor alone", ctx do
    log =
      capture_log(fn ->
        assert_reference(decode("60-480p", ctx.tmp_dir, H265.FFmpeg.Decoder))
      end)

    refute log =~ "Decoding with"
  end

  # Built at run time, so this file still compiles against an element
  # without the options.
  defp with_decoder(name), do: struct(H265.FFmpeg.Decoder, hardware_decoder: name)

  defp card,
    do: struct(H265.FFmpeg.Decoder, hardware_decoder: "failing_card", native: FailingCard)

  defp stale_card,
    do: struct(H265.FFmpeg.Decoder, hardware_decoder: "stale_card", native: StaleCard)

  defp one_card,
    do: struct(H265.FFmpeg.Decoder, hardware_decoder: "one_card", native: OneCard)

  defp fixture(file), do: Path.expand("../fixtures/#{file}", __DIR__)

  # A fixture's name, or a path to an input file.
  defp decode(name, tmp_dir, decoder) do
    in_path = if File.exists?(name), do: name, else: fixture("input-#{name}.h265")
    out_path = Path.join(tmp_dir, "output-#{Path.basename(name)}.raw")

    pid =
      Pipeline.start_link_supervised!(
        spec:
          child(:file_src, %Membrane.File.Source{chunk_size: 40_960, location: in_path})
          |> child(:parser, %H265.Parser{
            generate_best_effort_timestamps: %{framerate: {30, 1}}
          })
          |> child(:decoder, decoder)
          |> child(:sink, %Membrane.File.Sink{location: out_path})
      )

    assert_end_of_stream(pid, :sink, :input, 5_000)
    Pipeline.terminate(pid)
    {name, out_path}
  end

  defp assert_reference({name, out_path}) do
    assert File.read!(out_path) == File.read!(fixture("reference-#{name}.raw"))
  end

  defp without_parameter_sets(stream) do
    [head | nals] = :binary.split(stream, <<0, 0, 1>>, [:global])

    kept =
      for <<_::1, type::6, _::bitstring>> = nal <- nals,
          type not in [32, 33, 34],
          do: <<0, 0, 1>> <> nal

    IO.iodata_to_binary([head | kept])
  end
end

defmodule FailingCard do
  @moduledoc false
  # Stands in for the native decoder: a named decoder decodes as the
  # processor's does, then fails on the call `fail_at/1` names.
  alias Membrane.H265.FFmpeg.Decoder.Native

  def fail_at(call), do: :persistent_term.put(__MODULE__, {call, :counters.new(1, [])})

  def create(""), do: Native.create("")

  def create(_name) do
    {:ok, ref} = Native.create("")
    {:ok, {:card, ref}}
  end

  def decode(payload, pts, dts, shm?, {:card, ref}) do
    {call, count} = :persistent_term.get(__MODULE__)
    :counters.add(count, 1, 1)

    if call == {:decode, :counters.get(count, 1)},
      do: {:error, :card_failed},
      else: Native.decode(payload, pts, dts, shm?, ref)
  end

  def decode(payload, pts, dts, shm?, ref), do: Native.decode(payload, pts, dts, shm?, ref)

  def flush(shm?, {:card, ref}) do
    case :persistent_term.get(__MODULE__) do
      {:flush, _count} -> {:error, :card_failed}
      _other -> Native.flush(shm?, ref)
    end
  end

  def flush(shm?, ref), do: Native.flush(shm?, ref)

  def get_metadata({:card, ref}), do: Native.get_metadata(ref)
  def get_metadata(ref), do: Native.get_metadata(ref)

  def destroy({:card, ref}), do: Native.destroy(ref)
  def destroy(ref), do: Native.destroy(ref)
end

defmodule StaleCard do
  @moduledoc false
  # Stands in for a card decoder that keeps the first VPS, SPS and PPS it was
  # given: later ones never reach the processor's decoder underneath.
  alias Membrane.H265.FFmpeg.Decoder.Native

  def create(""), do: Native.create("")

  def create(_name) do
    {:ok, ref} = Native.create("")
    {:ok, {:stale, ref, :atomics.new(1, [])}}
  end

  def decode(payload, pts, dts, shm?, {:stale, ref, seen}) do
    sets? = parameter_sets?(payload)

    payload =
      if sets? and :atomics.get(seen, 1) == 1, do: without_parameter_sets(payload), else: payload

    if sets?, do: :atomics.put(seen, 1, 1)
    Native.decode(payload, pts, dts, shm?, ref)
  end

  def decode(payload, pts, dts, shm?, ref), do: Native.decode(payload, pts, dts, shm?, ref)

  def flush(shm?, {:stale, ref, _seen}), do: Native.flush(shm?, ref)
  def flush(shm?, ref), do: Native.flush(shm?, ref)

  def get_metadata({:stale, ref, _seen}), do: Native.get_metadata(ref)
  def get_metadata(ref), do: Native.get_metadata(ref)

  def destroy({:stale, ref, _seen}), do: Native.destroy(ref)
  def destroy(ref), do: Native.destroy(ref)

  defp parameter_sets?(payload),
    do:
      Enum.any?(
        nal_units(payload),
        &match?(<<_::1, type::6, _::bitstring>> when type in [32, 33, 34], &1)
      )

  defp without_parameter_sets(payload) do
    for <<_::1, type::6, _::bitstring>> = nal <- nal_units(payload),
        type not in [32, 33, 34],
        into: "",
        do: <<0, 0, 0, 1>> <> nal
  end

  defp nal_units(payload) do
    payload |> :binary.split(<<0, 0, 1>>, [:global]) |> Enum.drop(1) |> Enum.reject(&(&1 == ""))
  end
end

defmodule OneCard do
  @moduledoc false
  # Stands in for a card with memory for one decoder: a second one does not
  # open while the first is still there.
  alias Membrane.H265.FFmpeg.Decoder.Native

  def reset, do: :persistent_term.put(__MODULE__, :atomics.new(1, []))

  def create(""), do: Native.create("")

  def create(_name) do
    open = :persistent_term.get(__MODULE__)

    if :atomics.compare_exchange(open, 1, 0, 1) == :ok do
      {:ok, ref} = Native.create("")
      {:ok, {:one, ref}}
    else
      {:error, :codec_open}
    end
  end

  def decode(payload, pts, dts, shm?, {:one, ref}),
    do: Native.decode(payload, pts, dts, shm?, ref)

  def decode(payload, pts, dts, shm?, ref), do: Native.decode(payload, pts, dts, shm?, ref)

  def flush(shm?, {:one, ref}), do: Native.flush(shm?, ref)
  def flush(shm?, ref), do: Native.flush(shm?, ref)

  def get_metadata({:one, ref}), do: Native.get_metadata(ref)
  def get_metadata(ref), do: Native.get_metadata(ref)

  def destroy({:one, ref}) do
    :atomics.put(:persistent_term.get(__MODULE__), 1, 0)
    Native.destroy(ref)
  end

  def destroy(ref), do: Native.destroy(ref)
end
