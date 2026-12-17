defmodule StreamDoctor.Metric.BrowserLatency do
  @evidence 10

  @moduledoc """
  Measures how long a frame takes to get from the streamer to being shown in the browser, over all samples.
  Returns a report with TODO fields:
  *
  """

  @behaviour StreamDoctor.Metric

  alias StreamDoctor.Metric.Distribution
  alias StreamDoctor.Probe.Video.Bar

  # < Bar.max_frame()
  @sent_window 10_000

  @impl true
  def name do
    :browser_latency
  end

  @impl true
  def new(_opts) do
    %{
      latencies: Distribution.new(),
      samples: [],
      sent: %{}
    }
  end

  @impl true
  def record({:video_frame_sent, number, at}, state) do
    forgotten = Integer.mod(number - @sent_window, Bar.max_frame())
    %{state | sent: state.sent |> Map.put(number, at) |> Map.delete(forgotten)}
  end

  @impl true
  def record({:browser_frame_shown, number, at}, state) do
    {recv_at, sent} = Map.pop(state.sent, number)

    # `nil` can happen in 4 cases:
    # 1. A previous `:browser_frame_shown` event used up the timestamp, and is more accurate
    # 2. Decoding produced wrong marker
    # 3. Viewer joined mid-stream
    # 4. Latency was big enough to dupe the `@sent_window`
    case recv_at do
      nil ->
        state

      recv_at ->
        sample = at - recv_at

        %{
          state
          | sent: sent,
            samples: [sample | state.samples] |> Enum.take(@evidence),
            latencies: Distribution.add(state.latencies, sample)
        }
    end
  end

  @impl true
  def record(_event_of_another_metric, state), do: state

  @impl true
  def report(state) do
    %{
      status: if(state.samples == [], do: :waiting, else: :measured),
      latency_ms: Distribution.summary(state.latencies),
      recent_samples_ms: Enum.reverse(state.samples)
    }
  end
end
