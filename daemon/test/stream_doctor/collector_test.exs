defmodule StreamDoctor.CollectorTest do
  use ExUnit.Case, async: true

  alias StreamDoctor.AudioSignal
  alias StreamDoctor.Collector
  alias StreamDoctor.Metric
  alias StreamDoctor.Probe.Fingerprint.Audio
  alias StreamDoctor.Probe.Fingerprint.Video

  defp thumbnails(count), do: for(_frame <- 1..count, do: :rand.bytes(9216))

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

  defp record_fingerprinted_stream(collector, thumbnails, received, descriptors \\ []) do
    references = Video.references()
    audio_references = AudioSignal.references(descriptors)

    for {thumbnail, index} <- Enum.with_index(thumbnails) do
      :ok = Video.add_reference(references, index, thumbnail)
    end

    Collector.record(
      collector,
      {:streamer_method, :fingerprint, %{video: references, audio: audio_references}}
    )

    for {thumbnail, index} <- received do
      Collector.record(
        collector,
        {:video_frame_observed, thumbnail, Membrane.Time.milliseconds(index * 33)}
      )
    end
  end

  defp references do
    %{video: Video.references(), audio: Audio.references()}
  end

  defp observe_audio(collector, audio, offset \\ 0) do
    for {chunk, pts} <- AudioSignal.observed(audio, offset) do
      Collector.record(collector, {:audio_samples_observed, chunk, pts})
    end
  end

  defp frames_audio(collector), do: Collector.report(collector).frame_sequence.audio

  defp start_frames_collector do
    {:ok, collector} = Collector.start_link([{Metric.FrameSequence, []}])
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

  setup_all do
    signal = AudioSignal.generate(12)
    [signal: signal, descriptors: AudioSignal.describe(signal)]
  end

  test "the method is markers until the fingerprint method is announced" do
    {:ok, collector} = Collector.start_link([])

    assert Collector.method(collector) == :markers

    Collector.record(collector, {:streamer_method, :fingerprint, references()})
    assert Collector.method(collector) == :fingerprint
  end

  test "bar numbers do not reach frames under the fingerprint method" do
    collector = start_frames_collector()
    Collector.record(collector, {:streamer_method, :fingerprint, references()})
    record_marker_numbers(collector)

    assert %{
             frame_sequence: %{
               method: :fingerprint,
               video: %{missing: %{total_count: nil}},
               audio: %{missing: %{total_count: nil}}
             }
           } =
             Collector.report(collector)
  end

  test "frame numbers are decided from fingerprints" do
    collector = start_frames_collector()
    thumbnails = thumbnails(200)

    record_fingerprinted_stream(
      collector,
      thumbnails,
      thumbnails |> Enum.with_index() |> List.delete_at(100)
    )

    assert %{
             frame_sequence: %{
               video: %{missing: %{total_count: 1}, duplicated: %{total_count: 0}}
             }
           } =
             Collector.report(collector)
  end

  test "announcing the fingerprint method again starts from a fresh matcher" do
    collector = start_frames_collector()
    thumbnails = thumbnails(200)

    record_fingerprinted_stream(collector, thumbnails, Enum.with_index(Enum.take(thumbnails, 20)))
    record_fingerprinted_stream(collector, thumbnails, Enum.with_index(thumbnails))

    assert %{
             frame_sequence: %{
               video: %{missing: %{total_count: 0}, duplicated: %{total_count: 0}}
             }
           } =
             Collector.report(collector)
  end

  test "frames still waiting for a decision are numbered when the stream ends" do
    {:ok, collector} = Collector.start_link([{Numbers, []}, {Metric.FrameSequence, []}])
    thumbnails = thumbnails(200)
    record_fingerprinted_stream(collector, thumbnails, Enum.with_index(thumbnails))

    assert length(Collector.report(collector).numbers) == 140

    Collector.record(collector, :stream_ended)

    assert %{
             numbers: numbers,
             frame_sequence: %{
               video: %{
                 missing: %{total_count: 0},
                 duplicated: %{total_count: 0},
                 reordered: %{total_count: 0}
               }
             }
           } = Collector.report(collector)

    assert numbers == for(index <- 0..199, do: {index, Membrane.Time.milliseconds(index * 33)})
  end

  test "a second end of the stream numbers nothing more" do
    {:ok, collector} = Collector.start_link([{Numbers, []}])
    thumbnails = thumbnails(100)
    record_fingerprinted_stream(collector, thumbnails, Enum.with_index(thumbnails))
    Collector.record(collector, :stream_ended)
    Collector.record(collector, :stream_ended)
    Collector.record(collector, {:video_frame_observed, hd(thumbnails), 0})
    Collector.record(collector, {:video_frame_received, 7, 0})

    assert length(Collector.report(collector).numbers) == 100
  end

  test "the end of the stream changes nothing under the markers method" do
    {:ok, collector} = Collector.start_link([{Numbers, []}])
    Collector.record(collector, {:video_frame_received, 3, 0})
    Collector.record(collector, :stream_ended)
    Collector.record(collector, {:video_frame_received, 4, 1})

    assert Collector.report(collector).numbers == [{3, 0}, {4, 1}]
  end

  test "audio removed from the viewer's stream is counted as missing symbols", ctx do
    collector = start_frames_collector()
    record_fingerprinted_stream(collector, [], [], ctx.descriptors)
    cut = 6 * 48_000 * 2
    <<head::binary-size(^cut), _removed::binary-size(28_800), tail::binary>> = ctx.signal
    observe_audio(collector, head <> tail)
    Collector.record(collector, :stream_ended)

    assert %{missing: %{total_count: missing}} = frames_audio(collector)
    assert_in_delta missing, 10, 1
  end

  test "desync is measured between fingerprinted audio and video", ctx do
    for {shift_ms, expected_ms} <- [{0, 0}, {100, -100}] do
      {:ok, collector} = Collector.start_link([{Metric.Desync, []}])
      thumbnails = thumbnails(200)

      record_fingerprinted_stream(
        collector,
        thumbnails,
        Enum.with_index(thumbnails),
        ctx.descriptors
      )

      observe_audio(collector, ctx.signal, Membrane.Time.milliseconds(shift_ms))
      Collector.record(collector, :stream_ended)

      assert %{desync: %{audio_ahead_ms: %{median: ahead_ms}}} = Collector.report(collector)
      assert_in_delta ahead_ms, expected_ms, 5
    end
  end

  test "audio samples change nothing under the markers method", ctx do
    {:ok, collector} = Collector.start_link([{Numbers, []}, {Metric.FrameSequence, []}])
    Collector.record(collector, {:streamer_method, :markers, nil})
    before = Collector.report(collector)
    observe_audio(collector, ctx.signal)
    Collector.record(collector, :stream_ended)

    assert Collector.report(collector) == before
  end
end
