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
  @empty_fault %{total_ms: 0, max_ms: 0, events: [], since: nil, until: nil, min_ms: 0}

  @impl true
  def name do
    :content
  end

  @impl true
  def new(_opts) do
    silence = %{@empty_fault | min_ms: @min_silence_ms}
    %{status: :waiting, black: @empty_fault, silence: silence}
  end

  @impl true
  def record({_event, _payload, _pts = nil}, state) do
    state
  end

  @impl true
  def record({:video_picture_received, black?, pts}, state) do
    %{state | status: :measured, black: track(state.black, black?, pts)}
  end

  @impl true
  def record({:audio_samples_received, pcm, pts}, state) do
    power = for <<sample::signed-little-16 <- pcm>>, reduce: 0, do: (sum -> sum + sample * sample)
    silent? = power < @silent_rms * @silent_rms * div(byte_size(pcm), 2)
    %{state | status: :measured, silence: track(state.silence, silent?, pts)}
  end

  @impl true
  def record(_event_of_another_metric, state) do
    state
  end

  @impl true
  def report(state) do
    %{
      status: state.status,
      video: %{black: report_fault(state.black)},
      audio: %{silence: report_fault(state.silence)}
    }
  end

  defp track(fault, faulty?, pts) do
    at = Membrane.Time.as_milliseconds(pts, :round)
    fault = %{fault | until: at}

    if faulty?, do: %{fault | since: fault.since || at}, else: settle(fault)
  end

  defp report_fault(fault) do
    fault |> settle() |> Map.take([:total_ms, :max_ms, :events])
  end

  defp settle(%{since: from, until: to, min_ms: min_ms} = fault)
       when is_integer(from) and to > from and to - from >= min_ms do
    events = Enum.take(fault.events ++ [%{start_ms: from, duration_ms: to - from}], -@evidence)

    %{
      fault
      | total_ms: fault.total_ms + to - from,
        max_ms: max(fault.max_ms, to - from),
        events: events,
        since: nil
    }
  end

  defp settle(fault) do
    %{fault | since: nil}
  end
end
