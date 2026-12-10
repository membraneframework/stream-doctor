defmodule StreamDoctor.CollectorTest do
  use ExUnit.Case, async: true

  alias StreamDoctor.Collector
  alias StreamDoctor.Metric
  alias StreamDoctor.Probe.Video.FrameMatcher
  alias StreamDoctor.Streamer.Input.Synthetic.VideoSource

  @width 320
  @height 180

  defp wides(count) do
    source = %VideoSource{width: @width, height: @height, framerate: {30, 1}}
    {[], state} = VideoSource.handle_init(nil, source)

    {wides, _state} =
      Enum.map_reduce(1..count, state, fn _number, state ->
        {[buffer: {:output, buffer}, redemand: :output], state} =
          VideoSource.handle_demand(:output, 1, :buffers, nil, state)

        {FrameMatcher.describe(buffer.payload, @width, @height), state}
      end)

    wides
  end

  defmodule Numbers do
    @behaviour StreamDoctor.Metric

    @impl true
    def name, do: :numbers

    @impl true
    def new(_opts), do: []

    @impl true
    def record({:video_frame_received, number, pts}, state), do: [{number, pts} | state]

    @impl true
    def record(_event, state), do: state

    @impl true
    def report(state), do: Enum.reverse(state)
  end

  defp record_fingerprinted_stream(collector, wides, received) do
    references = FrameMatcher.references()

    for {wide, index} <- Enum.with_index(wides) do
      :ok = FrameMatcher.reference(references, index, wide)
    end

    Collector.record(collector, {:video_numbering, :fingerprint, references})

    for {wide, index} <- received do
      Collector.record(
        collector,
        {:video_frame_observed, wide, Membrane.Time.milliseconds(index * 33)}
      )
    end
  end

  defp start_frames_collector do
    {:ok, collector} = Collector.start_link([{Metric.Frames, []}])
    collector
  end

  defp record_marker_numbers(collector) do
    for i <- 0..2 do
      Collector.record(collector, {:video_frame_received, i, Membrane.Time.milliseconds(i * 40)})
    end

    Collector.record(collector, {:audio_symbol_received, 1, Membrane.Time.milliseconds(30)})
  end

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

  test "bar numbers do not reach frames in fingerprint numbering" do
    collector = start_frames_collector()
    Collector.record(collector, {:video_numbering, :fingerprint, FrameMatcher.references()})
    record_marker_numbers(collector)

    assert %{
             frames: %{
               method: :fingerprint,
               video: %{missing: %{count: nil}},
               audio: %{missing: %{count: nil}}
             }
           } =
             Collector.report(collector)
  end

  test "bar numbers reach frames in markers numbering" do
    collector = start_frames_collector()
    Collector.record(collector, {:video_numbering, :markers, nil})
    record_marker_numbers(collector)

    assert %{
             frames: %{
               method: :markers,
               video: %{missing: %{count: 0}},
               audio: %{missing: %{count: 0}}
             }
           } =
             Collector.report(collector)
  end

  test "frame numbers are decided from fingerprints" do
    collector = start_frames_collector()
    wides = wides(200)

    record_fingerprinted_stream(
      collector,
      wides,
      wides |> Enum.with_index() |> List.delete_at(100)
    )

    assert %{frames: %{video: %{missing: %{count: 1}, duplicated: %{count: 0}}}} =
             Collector.report(collector)
  end

  test "announcing fingerprint numbering again starts from a fresh matcher" do
    collector = start_frames_collector()
    wides = wides(200)

    record_fingerprinted_stream(collector, wides, Enum.with_index(Enum.take(wides, 20)))
    record_fingerprinted_stream(collector, wides, Enum.with_index(wides))

    assert %{frames: %{video: %{missing: %{count: 0}, duplicated: %{count: 0}}}} =
             Collector.report(collector)
  end

  test "frames still waiting for a decision are numbered when the stream ends" do
    {:ok, collector} = Collector.start_link([{Numbers, []}, {Metric.Frames, []}])
    wides = wides(200)
    record_fingerprinted_stream(collector, wides, Enum.with_index(wides))

    assert length(Collector.report(collector).numbers) == 140

    Collector.record(collector, :video_stream_ended)

    assert %{
             numbers: numbers,
             frames: %{
               video: %{
                 missing: %{count: 0},
                 duplicated: %{count: 0},
                 reordered: %{count: 0}
               }
             }
           } = Collector.report(collector)

    assert numbers == for(index <- 0..199, do: {index, Membrane.Time.milliseconds(index * 33)})
  end

  test "a viewer whose last frame is the sender's last frame gets no gap" do
    collector = start_frames_collector()
    wides = wides(200)
    record_fingerprinted_stream(collector, wides, Enum.drop(Enum.with_index(wides), 100))
    Collector.record(collector, :video_stream_ended)

    assert %{frames: %{video: %{missing: %{count: 0}, duplicated: %{count: 0}}}} =
             Collector.report(collector)
  end

  test "frames arriving after the stream ended are ignored" do
    {:ok, collector} = Collector.start_link([{Numbers, []}])
    wides = wides(100)
    record_fingerprinted_stream(collector, wides, Enum.with_index(wides))
    Collector.record(collector, :video_stream_ended)
    Collector.record(collector, :video_stream_ended)
    Collector.record(collector, {:video_frame_observed, hd(wides), 0})
    Collector.record(collector, {:video_frame_received, 7, 0})

    assert length(Collector.report(collector).numbers) == 100
  end

  test "the end of the stream changes nothing under markers numbering" do
    {:ok, collector} = Collector.start_link([{Numbers, []}])
    Collector.record(collector, {:video_frame_received, 3, 0})
    Collector.record(collector, :video_stream_ended)
    Collector.record(collector, {:video_frame_received, 4, 1})

    assert Collector.report(collector).numbers == [{3, 0}, {4, 1}]
  end
end
