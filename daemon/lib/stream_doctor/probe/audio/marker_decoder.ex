defmodule StreamDoctor.Probe.Audio.MarkerDecoder do
  @moduledoc """
  Reads audio symbols, reports them to a collector (or logs). Self-syncs to symbol boundaries
  since AAC shifts them. A symbol's pts is where its ramp says it starts, or nil when the ramp
  could not be read.
  """

  use Membrane.Sink

  require Membrane.Logger

  alias Membrane.RawAudio
  alias StreamDoctor.Collector
  alias StreamDoctor.Probe.Audio.Tone

  @max_error_streak 8

  @typep state :: %{
           collector: pid() | nil,
           format: RawAudio.t() | nil,
           tone: Tone.t() | nil,
           buffer: binary(),
           synced?: boolean(),
           error_streak: non_neg_integer(),
           anchor_pts: Membrane.Time.t() | nil,
           appended_samples_count: non_neg_integer()
         }

  def_input_pad :input, accepted_format: %RawAudio{sample_format: :s16le, channels: 1}

  def_options collector: [
                spec: pid() | nil,
                default: nil,
                description:
                  "Gets `{:audio_symbol_received, symbol_number, pts}`. When nil, events are logged instead."
              ]

  @impl true
  def handle_init(_ctx, opts) do
    state = %{
      collector: opts.collector,
      format: nil,
      tone: nil,
      buffer: <<>>,
      synced?: false,
      error_streak: 0,
      anchor_pts: nil,
      appended_samples_count: 0
    }

    {[], state}
  end

  @impl true
  def handle_stream_format(:input, stream_format, _ctx, state) do
    state = %{
      state
      | format: stream_format,
        tone: Tone.new(stream_format.sample_rate),
        buffer: <<>>,
        synced?: false,
        anchor_pts: nil,
        appended_samples_count: 0
    }

    {[], state}
  end

  @impl true
  def handle_buffer(:input, buffer, _ctx, state) do
    anchor_pts =
      cond do
        state.anchor_pts != nil -> state.anchor_pts
        state.appended_samples_count == 0 -> buffer.pts
        true -> nil
      end

    state = %{
      state
      | buffer: state.buffer <> buffer.payload,
        anchor_pts: anchor_pts,
        appended_samples_count:
          state.appended_samples_count +
            RawAudio.bytes_to_frames(byte_size(buffer.payload), state.format)
    }

    {[], process(state)}
  end

  @spec process(state()) :: state()
  defp process(state) do
    symbol_bytes = Tone.symbol_bytes(state.tone)

    cond do
      not state.synced? and
          byte_size(state.buffer) >= Tone.alignment_buffer_symbols() * symbol_bytes ->
        state |> synchronize(symbol_bytes) |> process()

      state.synced? and byte_size(state.buffer) >= symbol_bytes ->
        state |> decode_symbol(symbol_bytes) |> process()

      true ->
        state
    end
  end

  @spec synchronize(state(), pos_integer()) :: state()
  defp synchronize(state, symbol_bytes) do
    case Tone.find_alignment(state.tone, state.buffer) do
      {:ok, offset} ->
        Membrane.Logger.debug("Audio marker alignment found at byte offset #{offset}")
        rest_size = byte_size(state.buffer) - offset
        %{state | buffer: binary_part(state.buffer, offset, rest_size), synced?: true}

      {:error, reason} ->
        Membrane.Logger.debug("Audio marker alignment not found: #{inspect(reason)}")
        rest_size = byte_size(state.buffer) - symbol_bytes
        %{state | buffer: binary_part(state.buffer, symbol_bytes, rest_size)}
    end
  end

  @spec decode_symbol(state(), pos_integer()) :: state()
  defp decode_symbol(state, symbol_bytes) do
    window = binary_part(state.buffer, 0, symbol_bytes)
    result = Tone.decode(state.tone, window)

    case {result, state.collector} do
      {{:ok, symbol_number}, nil} ->
        Membrane.Logger.info("Decoded audio symbol: #{symbol_number}")

      {{:error, reason}, nil} ->
        Membrane.Logger.warning("Failed to decode audio symbol: #{inspect(reason)}")

      {{:ok, symbol_number}, collector} ->
        pts = symbol_pts(state, Tone.offset_samples(state.tone, window, symbol_number))
        Collector.record(collector, {:audio_symbol_received, symbol_number, pts})

      {{:error, reason}, _collector} ->
        Membrane.Logger.debug("Failed to decode audio symbol: #{inspect(reason)}")
    end

    rest_size = byte_size(state.buffer) - symbol_bytes
    state = %{state | buffer: binary_part(state.buffer, symbol_bytes, rest_size)}

    case result do
      {:ok, _n} ->
        %{state | error_streak: 0}

      {:error, _reason} when state.error_streak + 1 >= @max_error_streak ->
        Membrane.Logger.debug("Audio marker lost, resynchronizing")
        %{state | error_streak: 0, synced?: false}

      {:error, _reason} ->
        %{state | error_streak: state.error_streak + 1}
    end
  end

  @spec symbol_pts(state(), integer() | :unknown) :: Membrane.Time.t() | nil
  defp symbol_pts(%{anchor_pts: anchor_pts}, offset)
       when anchor_pts == nil or offset == :unknown do
    nil
  end

  defp symbol_pts(state, offset) do
    symbol_start =
      state.appended_samples_count -
        RawAudio.bytes_to_frames(byte_size(state.buffer), state.format) + offset

    state.anchor_pts + round(symbol_start * Membrane.Time.second() / state.format.sample_rate)
  end
end
