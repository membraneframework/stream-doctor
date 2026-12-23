defmodule StreamDoctor.CollectorTest do
  use ExUnit.Case, async: true

  alias StreamDoctor.Collector
  alias StreamDoctor.Metric
  alias StreamDoctor.Probe.Audio.Tone

  test "folds reported events and serves reports" do
    {:ok, collector} =
      Collector.start_link([
        {Metric.StreamDesync, []},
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

    symbol_pts = Membrane.Time.milliseconds(Tone.symbol_ms())
    Collector.record(collector, {:audio_symbol_received, 1, symbol_pts})
    Collector.record(collector, {:first_frame_arrived, 1_700})
    Collector.record(collector, {:segment_available, 4, 1_000})

    assert %{
             stream_desync: %{status: :measured, audio_ahead_ms: %{median: 0}},
             time_to_first_frame: %{status: :measured, value_ms: 1_200},
             frame_sequence: %{
               status: :measured,
               video: %{
                 reordered: %{total_count: 0},
                 missing: %{total_count: 0},
                 duplicated: %{total_count: 0}
               },
               audio: %{
                 reordered: %{total_count: 0},
                 missing: %{total_count: 0},
                 duplicated: %{total_count: 0}
               }
             },
             availability_latency: %{status: :measured, latency_ms: %{median: 420}}
           } = Collector.report(collector)
  end
end
