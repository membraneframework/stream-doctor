defmodule StreamDoctor.Metric.Content do
  @silence_dbfs -60
  @silent_rms 32_768 * 10 ** (@silence_dbfs / 20)
  @min_silence_ms 200
  @evidence 10

  @moduledoc """
  Measures how long the picture was black and the audio silent.
  A picture is black when its marker bar is gone and 98% of it has a luma of 32 or less.
  Audio is silent below #{@silence_dbfs} dBFS for at least #{@min_silence_ms} ms.

  `status` is `:waiting` until the first frame or audio is decoded, `:measured` from then on.
  Each fault reports:
    * `duration_ms` - `nil` until its track is decoded, then the `min`, `max`, `median`, `avg`, `std_dev` and `total` of all faults
    * `events` - `nil` until its track is decoded, then the #{@evidence} newest, each with its `start_ms` pts and `duration_ms`
  """

  @behaviour StreamDoctor.Metric

  alias StreamDoctor.Metric.Distribution

  @no_fault %{
    total_ms: 0,
    durations: Distribution.new(),
    events: [],
    started_at: nil,
    seen_at: nil,
    ignored_below_ms: 0
  }

  @impl true
  def name do
    :content
  end

  @impl true
  def new(_opts) do
    %{black: @no_fault, silence: %{@no_fault | ignored_below_ms: @min_silence_ms}}
  end

  @impl true
  def record({:video_picture_received, black?, pts}, state) when not is_nil(pts) do
    %{state | black: track(state.black, black?, pts)}
  end

  @impl true
  def record({:audio_samples_received, silent?, pts}, state) when not is_nil(pts) do
    %{state | silence: track(state.silence, silent?, pts)}
  end

  @impl true
  def record(_event_without_pts_or_of_another_metric, state) do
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

  @doc "Whether s16le samples are below #{@silence_dbfs} dBFS."
  @spec silent?(binary()) :: boolean()
  def silent?(pcm) do
    power = for <<sample::signed-little-16 <- pcm>>, reduce: 0, do: (sum -> sum + sample * sample)
    power < @silent_rms ** 2 * div(byte_size(pcm), 2)
  end

  defp track(fault, faulty?, pts) do
    at_ms = Membrane.Time.as_milliseconds(pts, :round)
    fault = %{fault | seen_at: at_ms}

    if faulty?, do: %{fault | started_at: fault.started_at || at_ms}, else: close(fault)
  end

  defp report_fault(%{seen_at: nil}) do
    %{duration_ms: nil, events: nil}
  end

  defp report_fault(fault) do
    fault = close(fault)

    %{
      duration_ms:
        fault.durations |> Distribution.summary_with_nils() |> Map.put(:total, fault.total_ms),
      events: Enum.reverse(fault.events)
    }
  end

  defp close(%{started_at: nil} = fault) do
    fault
  end

  defp close(%{started_at: started_at} = fault) do
    duration_ms = fault.seen_at - started_at
    fault = %{fault | started_at: nil}

    if duration_ms > 0 and duration_ms >= fault.ignored_below_ms do
      event = %{start_ms: started_at, duration_ms: duration_ms}

      %{
        fault
        | total_ms: fault.total_ms + duration_ms,
          durations: Distribution.add(fault.durations, duration_ms),
          events: Enum.take([event | fault.events], @evidence)
      }
    else
      fault
    end
  end
end
