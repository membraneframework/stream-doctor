defmodule StreamDoctor.Metric.TimeToFirstFrameTest do
  use ExUnit.Case, async: true

  alias StreamDoctor.Metric.TimeToFirstFrame

  defp report(events) do
    events
    |> Enum.reduce(TimeToFirstFrame.new([]), &TimeToFirstFrame.record/2)
    |> TimeToFirstFrame.report()
  end

  test "an external streamer declared before the first frame is not measured" do
    assert %{status: :not_measured, value_ms: nil} =
             report([{:streamer_started, :external}, {:first_frame_arrived, 500}])
  end

  test "an external streamer declared after the first frame is not measured" do
    assert %{status: :not_measured, value_ms: nil} =
             report([{:first_frame_arrived, 500}, {:streamer_started, :external}])
  end

  test "a first frame after the streamer started is measured" do
    assert %{status: :measured, value_ms: 400} =
             report([{:streamer_started, {:watching, 100}}, {:first_frame_arrived, 500}])
  end
end
