defmodule StreamDoctor.Metric.PlaylistRequests do
  @evidence 10

  @moduledoc """
  Counts how the media playlist reloads were answered and how long the answers took. The requests
  made before the playlist first listed a segment are not counted.

  Returns a report with seven fields:
    * `status` - `:waiting` until the first reload, `:measured` from then on
    * `requests` - the number of reloads
    * `failed` - the reloads answered with anything but a 200, timeouts and connection errors included
    * `timeouts` - the reloads that got no answer in time
    * `http_statuses` - the number of answers per HTTP status
    * `response_ms` - the `min`, `max`, `median`, `avg` and `std_dev` time of all answers, whatever their status, or `nil` before the first
    * `recent_samples_ms` - the times of the #{@evidence} newest answers, oldest first
  """

  @behaviour StreamDoctor.Metric

  alias StreamDoctor.Metric.Distribution

  @impl true
  def name do
    :playlist_requests
  end

  @impl true
  def new(_opts) do
    %{
      requests: 0,
      failed: 0,
      timeouts: 0,
      http_statuses: %{},
      response_ms: Distribution.new(),
      samples: []
    }
  end

  @impl true
  def record({:playlist_requested, :timeout, _took_ms}, state) do
    %{
      state
      | requests: state.requests + 1,
        failed: state.failed + 1,
        timeouts: state.timeouts + 1
    }
  end

  @impl true
  def record({:playlist_requested, :unreachable, _took_ms}, state) do
    %{state | requests: state.requests + 1, failed: state.failed + 1}
  end

  @impl true
  def record({:playlist_requested, status, took_ms}, state) do
    failed = if status == 200, do: state.failed, else: state.failed + 1

    %{
      state
      | requests: state.requests + 1,
        failed: failed,
        http_statuses: Map.update(state.http_statuses, status, 1, &(&1 + 1)),
        response_ms: Distribution.add(state.response_ms, took_ms),
        samples: Enum.take([took_ms | state.samples], @evidence)
    }
  end

  @impl true
  def record(_event_of_another_metric, state) do
    state
  end

  @impl true
  def report(state) do
    state
    |> Map.take([:requests, :failed, :timeouts, :http_statuses])
    |> Map.merge(%{
      status: if(state.requests == 0, do: :waiting, else: :measured),
      response_ms: Distribution.summary(state.response_ms),
      recent_samples_ms: Enum.reverse(state.samples)
    })
  end
end
