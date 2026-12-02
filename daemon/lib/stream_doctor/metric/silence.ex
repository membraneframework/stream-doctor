defmodule StreamDoctor.Metric.Silence do
  @silent_rms 32_768 / 1000
  @min_silence_ms 200
  @evidence 10

  @moduledoc """
  Measures how long the audio was silent: below -60 dBFS for at least #{@min_silence_ms} ms. Shorter gaps are what a codec starts a stream with.

  Returns a report with two fields:
    * `ms` - the total length of the silences in milliseconds, nil until the first audio is decoded
    * `runs` - the #{@evidence} newest silences, each as the pts it starts and ends at in milliseconds
  """

  @behaviour StreamDoctor.Metric

  @impl true
  def name do
    :silence
  end

  @impl true
  def new(_opts) do
    %{ms: nil, runs: [], silent_since: nil, heard_until: nil}
  end

  @impl true
  def record({:audio_samples_received, pcm, pts}, state) do
    at = Membrane.Time.as_milliseconds(pts, :round)
    state = %{state | ms: state.ms || 0, heard_until: at}
    power = for <<sample::signed-little-16 <- pcm>>, reduce: 0, do: (sum -> sum + sample * sample)

    if power < @silent_rms * @silent_rms * div(byte_size(pcm), 2),
      do: %{state | silent_since: state.silent_since || at},
      else: settle(state)
  end

  @impl true
  def record(_event_of_another_metric, state) do
    state
  end

  @impl true
  def report(state) do
    state |> settle() |> Map.take([:ms, :runs])
  end

  defp settle(%{silent_since: from, heard_until: to} = state)
       when is_integer(from) and to - from >= @min_silence_ms do
    runs = Enum.take(state.runs ++ [[from, to]], -@evidence)
    %{state | ms: state.ms + to - from, runs: runs, silent_since: nil}
  end

  defp settle(state) do
    %{state | silent_since: nil}
  end
end
