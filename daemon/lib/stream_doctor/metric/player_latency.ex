defmodule StreamDoctor.Metric.PlayerLatency do
  @evidence 10

  @moduledoc """
  Measures how long a frame takes to get from the streamer to being shown in the player, over all samples.
  Returns a report with two fields:
    * `latency_ms` - the `min`, `median`, `max`, `avg`, `std_dev` and the #{@evidence} `recent` (oldest first) of all samples, one per frame the player reported: from when the streamer sent it to when the player expected to show it.
    * `status` - `:waiting` until the first sample is taken, `:measured` from then on, `:not_measured` when using external streamer
  """

  @behaviour StreamDoctor.Metric

  alias StreamDoctor.Metric.Distribution
  alias StreamDoctor.Probe.Video.Bar

  @sent_window 10_000

  @impl true
  def name do
    :player_latency
  end

  @impl true
  def new(opts) do
    %{
      status: if(Keyword.get(opts, :external_streamer, false), do: :not_measured, else: :waiting),
      latencies: Distribution.new(),
      samples: [],
      sent: %{}
    }
  end

  @impl true
  def record(_event, %{status: :not_measured} = state) do
    state
  end

  @impl true
  def record({:video_frame_sent, number, at}, state) do
    forgotten = Integer.mod(number - @sent_window, Bar.max_frame())
    %{state | sent: state.sent |> Map.put(number, at) |> Map.delete(forgotten)}
  end

  @impl true
  def record({:player_marker_played, :video, number, _media_time_ms, at}, state) when at != nil do
    case Map.pop(state.sent, number) do
      {nil, _sent} ->
        state

      {sent_at, sent} ->
        sample = at - sent_at

        %{
          state
          | status: :measured,
            sent: sent,
            samples: Enum.take([sample | state.samples], @evidence),
            latencies: Distribution.add(state.latencies, sample)
        }
    end
  end

  @impl true
  def record(_event_of_another_metric, state) do
    state
  end

  @impl true
  def report(state) do
    %{
      status: state.status,
      latency_ms: Distribution.summary_with_recent(state.latencies, Enum.reverse(state.samples))
    }
  end
end
