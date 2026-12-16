defmodule StreamDoctor.Metric.TimeToFirstFrame do
  @moduledoc """
  Measures how long the first frame takes to reach the viewer after the streamer starts, the
  connection to the ingest included.

  Returns a map with `status` and `value_ms`, the measurement in milliseconds.
  The `status` can be one of:
  * `:waiting` - the first frame has not arrived yet
  * `:measured` - the first frame has arrived, and the time is measured
  * `:missed_first_frame` - the first frame has arrived, but it was older than the first frame sent by the streamer
  * `:no_streamer` - no streamer has started
  * `:not_measured` - the stream is published by an external streamer, so the first frame sent is unknown
  """

  @behaviour StreamDoctor.Metric

  @impl true
  def name do
    :time_to_first_frame
  end

  @impl true
  def new(_opts) do
    %{status: :waiting, first_frame_sent_at: nil, first_frame_arrived_at: nil}
  end

  @impl true
  def record({:streamer_started, {:watching, at}}, %{first_frame_arrived_at: nil} = state) do
    %{state | status: :waiting, first_frame_sent_at: at}
  end

  @impl true
  def record({:streamer_started, :external}, state) do
    %{state | status: :not_measured}
  end

  @impl true
  def record(
        {:streamer_started, :missed},
        %{
          status: :waiting,
          first_frame_sent_at: nil,
          first_frame_arrived_at: nil
        } = state
      ) do
    %{state | status: :missed_first_frame}
  end

  @impl true
  def record({:streamer_started, :missed}, _state) do
    raise ":missed cannot follow another event: it is stamped when the viewer is created"
  end

  # A frame already there when the streamer starts means it came from an earlier run.
  @impl true
  def record({:streamer_started, {:watching, _at}}, %{status: :no_streamer} = state) do
    %{state | status: :missed_first_frame}
  end

  @impl true
  def record(
        {:first_frame_arrived, first_frame_arrived_at},
        %{first_frame_arrived_at: nil} = state
      ) do
    status =
      case state do
        %{status: :missed_first_frame} -> :missed_first_frame
        %{status: :not_measured} -> :not_measured
        %{first_frame_sent_at: nil} -> :no_streamer
        %{first_frame_sent_at: sent} when first_frame_arrived_at >= sent -> :measured
        _frame_older_than_the_stream -> :missed_first_frame
      end

    %{state | status: status, first_frame_arrived_at: first_frame_arrived_at}
  end

  @impl true
  def record({:first_frame_arrived, _at}, _state) do
    raise "the first frame cannot arrive twice: a viewer has one watcher"
  end

  @impl true
  def record(_event_of_another_metric, state) do
    state
  end

  @impl true
  def report(%{status: :measured} = state) do
    result(:measured, state.first_frame_arrived_at - state.first_frame_sent_at)
  end

  @impl true
  def report(state) do
    result(state.status, nil)
  end

  defp result(status, ms) do
    %{status: status, value_ms: ms}
  end
end
