defmodule StreamDoctor.Metric.Content do
  @silent_rms 32_768 / 1000
  @min_silence_ms 200
  @evidence 10

  @moduledoc """
  Measures how long the picture was black and the audio silent.
  `StreamDoctor.Probe.Video.BlackDetector` decides which pictures are black.
  Audio is silent below -60 dBFS for at least #{@min_silence_ms} ms.

  `status` is `:waiting` until the first frame or audio is decoded, `:measured` from then on.
  Each fault reports:
    * `total_ms` - the total length of the faults
    * `max_ms` - the longest one
    * `events` - the #{@evidence} newest, each with its `start_ms` pts and `duration_ms`
  """

  @behaviour StreamDoctor.Metric
  @no_black %{total_ms: 0, max_ms: 0, events: [], started_at: nil, seen_at: nil, min_ms: 0}
  @no_silence %{@no_black | min_ms: @min_silence_ms}

  @impl true
  def name do
    :content
  end

  @impl true
  def new(_opts) do
    %{black: @no_black, silence: @no_silence}
  end

  @impl true
  def record({:video_picture_received, _black?, _pts = nil}, state) do
    state
  end

  @impl true
  def record({:audio_samples_received, _pcm, _pts = nil}, state) do
    state
  end

  @impl true
  def record({:video_picture_received, black?, pts}, state) do
    %{state | black: track(state.black, black?, pts)}
  end

  @impl true
  def record({:audio_samples_received, pcm, pts}, state) do
    %{state | silence: track(state.silence, silent?(pcm), pts)}
  end

  @impl true
  def record(_event_of_another_metric, state) do
    state
  end

  @impl true
  def report(state) do
    seen? = state.black.seen_at != nil or state.silence.seen_at != nil

    %{
      status: if(seen?, do: :measured, else: :waiting),
      video: %{black: report_fault(state.black)},
      audio: %{silence: report_fault(state.silence)}
    }
  end

  defp silent?(pcm) do
    power = for <<sample::signed-little-16 <- pcm>>, reduce: 0, do: (sum -> sum + sample * sample)
    power < @silent_rms ** 2 * div(byte_size(pcm), 2)
  end

  defp track(fault, faulty?, pts) do
    at = Membrane.Time.as_milliseconds(pts, :round)
    fault = %{fault | seen_at: at}

    if faulty?, do: %{fault | started_at: fault.started_at || at}, else: close(fault)
  end

  defp report_fault(fault) do
    fault |> close() |> Map.take([:total_ms, :max_ms, :events])
  end

  defp close(%{started_at: nil} = fault) do
    fault
  end

  defp close(%{started_at: started_at} = fault) do
    duration_ms = fault.seen_at - started_at
    fault = %{fault | started_at: nil}

    if duration_ms > 0 and duration_ms >= fault.min_ms do
      event = %{start_ms: started_at, duration_ms: duration_ms}

      %{
        fault
        | total_ms: fault.total_ms + duration_ms,
          max_ms: max(fault.max_ms, duration_ms),
          events: Enum.take(fault.events ++ [event], -@evidence)
      }
    else
      fault
    end
  end
end
