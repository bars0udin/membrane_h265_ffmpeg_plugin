defmodule Membrane.H265.FFmpeg.Decoder.Native do
  @moduledoc false
  use Unifex.Loader

  # create/1 opens the decoder it names, or FFmpeg's default one for "".
  # create/0 and create!/0 keep upstream's calls working.
  @spec create() :: {:ok, reference()} | {:error, atom()}
  def create, do: create("")

  @spec create! :: reference()
  def create!() do
    case create() do
      {:ok, decoder_ref} -> decoder_ref
      {:error, reason} -> raise "Failed to create native decoder: #{inspect(reason)}"
    end
  end
end
