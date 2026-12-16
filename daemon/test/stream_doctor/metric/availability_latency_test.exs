defmodule StreamDoctor.Metric.AvailabilityLatencyTest do
  use ExUnit.Case, async: true

  alias StreamDoctor.Metric.AvailabilityLatency

  defp status(events) do
    events
    |> Enum.reduce(AvailabilityLatency.new([]), &AvailabilityLatency.record/2)
    |> AvailabilityLatency.report()
    |> Map.fetch!(:status)
  end

  test "an external streamer without samples is not measured" do
    assert status([{:streamer_started, :external}]) == :not_measured
  end

  test "without an external streamer and samples it is waiting" do
    assert status([]) == :waiting
  end
end
