defmodule StreamDoctor.CollectorTest do
  use ExUnit.Case, async: true

  alias StreamDoctor.Collector
  alias StreamDoctor.Metric

  test "folds reported events and serves reports" do
    {:ok, collector} =
      Collector.start_link([
        {Metric.Desync, []},
        {Metric.TimeToFirstFrame, []},
        {Metric.FrameSequence, []},
        {Metric.AvailabilityLatency, []}
      ])

    Collector.record(collector, {:streamer_started, {:watching, 500}})
    Collector.record(collector, {:video_frame_sent, 2, 580})

    Collector.record(collector, {:video_chunk_received, 4, Membrane.Time.milliseconds(80)})

    for i <- 0..2 do
      Collector.record(
        collector,
        {:video_frame_received, i, Membrane.Time.milliseconds(i * 40)}
      )
    end

    Collector.record(collector, {:audio_symbol_received, 1, Membrane.Time.milliseconds(30)})
    Collector.record(collector, {:first_frame_arrived, 1_700})
    Collector.record(collector, {:segment_available, 4, 1_000})

    assert %{
             desync: %{status: :measured, audio_ahead_ms: %{median: 0}},
             time_to_first_frame: %{status: :measured, value_ms: 1_200},
             frame_sequence: %{
               status: :measured,
               video: %{
                 reordered: %{total_frame_count: 0},
                 missing: %{total_frame_count: 0},
                 duplicated: %{total_frame_count: 0}
               },
               audio: %{
                 reordered: %{total_frame_count: 0},
                 missing: %{total_frame_count: 0},
                 duplicated: %{total_frame_count: 0}
               }
             },
             availability_latency: %{status: :measured, latency_ms: %{median: 420}}
           } = Collector.report(collector)
  end
end
