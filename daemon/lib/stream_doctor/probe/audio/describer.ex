defmodule StreamDoctor.Probe.Audio.Describer do
  @moduledoc """
  Describes audio to `notify` as `{:audio_symbol_described, index, descriptor}`. Symbol 0 starts at
  pts 0: earlier samples are dropped, a later start is padded with silence.
  """

  use Membrane.Sink

  alias Membrane.RawAudio
  alias StreamDoctor.Probe.Audio.Fingerprint

  def_input_pad :input,
    accepted_format: %RawAudio{sample_format: :s16le, channels: 1, sample_rate: 48_000}

  def_options notify: [spec: pid(), description: "Gets the described symbols"]

  @impl true
  def handle_init(_ctx, opts) do
    {[], %{notify: opts.notify, describer: Fingerprint.describer(), anchored?: false, skip: 0}}
  end

  @impl true
  def handle_buffer(:input, buffer, ctx, state) do
    state = anchor(state, buffer.pts, ctx.pads.input.stream_format)
    skipped = min(state.skip, byte_size(buffer.payload))
    pcm = binary_part(buffer.payload, skipped, byte_size(buffer.payload) - skipped)
    {[], %{state | skip: state.skip - skipped} |> push(pcm)}
  end

  @impl true
  def handle_end_of_stream(:input, _ctx, state) do
    notify(Fingerprint.flush(state.describer), state)
    {[], state}
  end

  defp anchor(%{anchored?: true} = state, _pts, _format), do: state
  defp anchor(state, nil, _format), do: %{state | anchored?: true}

  defp anchor(state, pts, format) do
    samples = round(pts * format.sample_rate / Membrane.Time.second())

    if samples > 0 do
      push(%{state | anchored?: true}, <<0::size(samples * 16)>>)
    else
      %{state | anchored?: true, skip: -samples * 2}
    end
  end

  defp push(state, pcm) do
    notify(Fingerprint.describe(state.describer, pcm), state)
    state
  end

  defp notify(symbols, state) do
    for {index, descriptor} <- symbols do
      send(state.notify, {:audio_symbol_described, index, descriptor})
    end
  end
end
