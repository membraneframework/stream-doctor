defmodule StreamDoctor.Probe.Audio.Tone do
  @moduledoc false

  alias StreamDoctor.Native

  @opaque t :: reference()

  @spec new(pos_integer()) :: t()
  defdelegate new(sample_rate), to: Native, as: :tone_new

  @spec max_symbol() :: pos_integer()
  defdelegate max_symbol(), to: Native, as: :tone_max_symbol

  @spec symbol_ms() :: pos_integer()
  defdelegate symbol_ms(), to: Native, as: :tone_symbol_ms

  @spec symbol_bytes(t()) :: pos_integer()
  defdelegate symbol_bytes(tone), to: Native, as: :tone_symbol_bytes

  @spec alignment_buffer_symbols() :: pos_integer()
  def alignment_buffer_symbols do
    Native.tone_scan_symbols() + 1
  end

  @spec encode(t(), binary(), non_neg_integer()) :: binary()
  defdelegate encode(tone, payload, symbol_number), to: Native, as: :tone_encode

  @spec symbol_samples(t(), non_neg_integer()) :: binary()
  def symbol_samples(tone, symbol_number) do
    silence = :binary.copy(<<0>>, symbol_bytes(tone))
    encode(tone, silence, symbol_number)
  end

  @spec find_alignment(t(), binary()) ::
          {:ok, non_neg_integer()} | {:error, :markers_not_found}
  defdelegate find_alignment(tone, buffer), to: Native, as: :tone_find_alignment

  @spec decode(t(), binary()) ::
          {:ok, non_neg_integer()} | {:error, :markers_not_found | :ambiguous_symbol}
  defdelegate decode(tone, window), to: Native, as: :tone_decode

  @doc """
  Tells how many samples after the start of `window` the symbol really starts, or `:unknown` when
  the window does not say.
  """
  @spec offset_samples(t(), binary(), non_neg_integer()) :: integer() | :unknown
  def offset_samples(tone, window, symbol_number) do
    Native.tone_offset_samples(tone, window, symbol_number) || :unknown
  end
end
