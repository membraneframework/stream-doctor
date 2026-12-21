defmodule StreamDoctor.MetricTest do
  use ExUnit.Case, async: true

  alias StreamDoctor.Metric

  import Membrane.Time, only: [milliseconds: 1]

  defp run(module, opts, events) do
    Enum.reduce(events, module.new(opts), &module.record/2)
  end

  describe "Desync" do
    # Viewer-side events of a stream whose timestamps start at 1400 ms.
    # Frame i has pts 1400 ms + i / fps. Audio symbol m has pts
    # 1400 + m * symbol_ms + shift_ms (the audio content shifted against the
    # video's). Counters are emitted wrapped, as the decoders produce them.
    defp video_recv(range, fps \\ 25) do
      max_frame = StreamDoctor.Probe.Video.Bar.max_frame()

      Enum.map(range, fn i ->
        pts = milliseconds(1400) + div(i * Membrane.Time.second(), fps)
        {:video_frame_received, rem(i, max_frame), pts}
      end)
    end

    defp audio_recv(range, shift_ms \\ 0) do
      max_symbol = StreamDoctor.Probe.Audio.Tone.max_symbol()
      symbol_ms = StreamDoctor.Probe.Audio.Tone.symbol_ms()

      Enum.map(range, fn m ->
        {:audio_symbol_received, rem(m, max_symbol),
         milliseconds(1400 + m * symbol_ms + shift_ms)}
      end)
    end

    # segment-like interleaving: a burst of video, then the matching audio
    defp av_events(seconds, shift_ms \\ 0, first_second \\ 0, fps \\ 25) do
      symbol_ms = StreamDoctor.Probe.Audio.Tone.symbol_ms()

      Enum.flat_map(first_second..(first_second + seconds - 1)//1, fn s ->
        video_recv((s * fps)..(s * fps + fps - 1), fps) ++
          audio_recv(div(s * 1000, symbol_ms)..div((s + 1) * 1000 - 1, symbol_ms), shift_ms)
      end)
    end

    defp desync(events), do: Metric.Desync.report(run(Metric.Desync, [], events))
    defp ahead(events), do: desync(events).audio_ahead_ms.median

    test "in-sync tracks report 0 desync (crossing the audio wrap point)" do
      # 130 s of stream; the audio counter wraps at 92.2 s
      assert %{
               status: :measured,
               video_frame_duration_ms: 40,
               audio_ahead_ms: %{
                 min: 0,
                 median: 0,
                 max: 0,
                 recent: [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
               }
             } = desync(av_events(130))
    end

    test "a frame duration that isn't whole milliseconds doesn't ramp" do
      # 30 fps for 10 minutes, across the video counter's wrap at 16384
      assert ahead(av_events(600, 0, 0, 30)) == 0
      assert_in_delta ahead(av_events(600, 200, 0, 30)), -200, 1
      assert_in_delta ahead(av_events(60, 200, 300, 30)), -200, 1
    end

    test "audio content later than the video's is not ahead of it" do
      assert_in_delta ahead(av_events(10, 200)), -200, 1
      assert_in_delta ahead(av_events(10, -120)), 120, 1
    end

    test "joining mid-stream resolves the wrapped symbol against the video" do
      # first symbol seen is deep into the counter's cycles
      assert_in_delta ahead(av_events(6, 150, 30)), -150, 1
      # ...even at the largest resolvable desync
      assert_in_delta ahead(av_events(6, 1800, 30)), -1800, 1
      assert_in_delta ahead(av_events(6, -1800, 30)), 1800, 1
    end

    test "waits until both tracks are decoded" do
      assert %{status: :waiting, audio_ahead_ms: nil} = desync(video_recv(0..50))
      assert %{status: :waiting, audio_ahead_ms: nil} = desync(audio_recv(0..50))

      assert %{status: :waiting, audio_ahead_ms: nil} =
               desync(audio_recv(0..50) ++ video_recv(0..50))
    end
  end

  describe "FrameSequence" do
    defp frames(numbers) do
      max = StreamDoctor.Probe.Video.Bar.max_frame()
      Enum.map(numbers, &{:video_frame_received, rem(&1, max), milliseconds(0)})
    end

    defp report(events), do: Metric.FrameSequence.report(run(Metric.FrameSequence, [], events))

    defp video_order(events), do: report(events).video

    test "frames arriving in order report no fault" do
      assert %{
               reordered: %{total_count: 0, max_depth: 0, events: []},
               missing: %{total_count: 0, max_in_a_row: 0, events: []},
               duplicated: %{total_count: 0, max_repeated: 0, events: []}
             } = video_order(frames(0..99))
    end

    test "a swapped pair counts once" do
      assert %{
               reordered: %{
                 total_count: 1,
                 max_depth: 1,
                 events: [%{frames: [12, 11, 13], depth: 1}]
               }
             } =
               video_order(frames([10, 12, 11, 13]))
    end

    test "a frame displaced over several others counts once, not once per frame it passed" do
      assert %{
               reordered: %{
                 total_count: 1,
                 max_depth: 2,
                 events: [%{frames: [13, 11, 12, 14], depth: 2}]
               }
             } =
               video_order(frames([10, 13, 11, 12, 14]))
    end

    test "a permutation follows a descent however long it runs" do
      descending = [1_000 | Enum.to_list(999..900//-1)]

      assert %{reordered: %{events: [%{frames: permutation}]}} = video_order(frames(descending))
      assert length(permutation) == length(descending)
    end

    test "a frame displaced over several others is late, not lost" do
      assert %{missing: %{total_count: 0, events: []}, duplicated: %{total_count: 0}} =
               video_order(frames([10, 13, 11, 12, 14]))
    end

    test "gaps are not reordering" do
      assert %{
               reordered: %{total_count: 0},
               missing: %{total_count: 47, events: [%{frame: 3, count: 47}]}
             } =
               video_order(frames([0, 1, 2, 50, 51]))
    end

    test "repeated numbers are not reordering" do
      assert %{
               reordered: %{total_count: 0},
               duplicated: %{
                 total_count: 2,
                 events: [%{frame: 5, count: 1}, %{frame: 6, count: 1}]
               }
             } =
               video_order(frames([5, 5, 6, 6, 7]))
    end

    test "a single missing frame is written as one number" do
      assert %{missing: %{total_count: 1, events: [%{frame: 2, count: 1}]}} =
               video_order(frames([0, 1, 3, 4]))
    end

    test "separate outages are listed separately" do
      assert %{
               missing: %{
                 total_count: 15,
                 max_in_a_row: 8,
                 events: [%{frame: 3, count: 7}, %{frame: 12, count: 8}]
               }
             } =
               video_order(frames([0, 1, 2, 10, 11, 20, 21]))
    end

    test "a long outage is one run, not thousands of numbers" do
      assert %{missing: %{total_count: 4998, events: [%{frame: 2, count: 4998}]}} =
               video_order(frames([0, 1, 5000]))
    end

    test "a hole still open when the stream ends is counted missing" do
      assert %{missing: %{total_count: 8, events: [%{frame: 12, count: 8}]}} =
               video_order(frames([10, 11, 20]))
    end

    test "nothing below the first frame seen is missing" do
      assert %{missing: %{total_count: 0, events: []}} =
               video_order(frames([100, 101, 102]))
    end

    test "a frame below the first one seen is a late join, not a duplicate" do
      assert %{duplicated: %{total_count: 0}, missing: %{total_count: 0}} =
               video_order(frames([10, 11, 9, 12]))
    end

    test "a number far below the join does not move the join point" do
      assert %{
               duplicated: %{
                 total_count: 2,
                 events: [%{frame: 3, count: 1}, %{frame: 4, count: 1}]
               },
               missing: %{total_count: 0}
             } =
               video_order(frames([100, 101, 3, 4, 102]))
    end

    test "a frozen frame is one entry with many repeats" do
      assert %{duplicated: %{total_count: 3, events: [%{frame: 7, count: 3}]}} =
               video_order(frames([7, 7, 7, 7, 8]))
    end

    test "two frames repeating different numbers of times keep their own counts" do
      assert %{
               duplicated: %{
                 total_count: 5,
                 max_repeated: 3,
                 events: [%{frame: 5, count: 2}, %{frame: 6, count: 3}]
               }
             } =
               video_order(frames([5, 5, 5, 6, 6, 6, 6]))
    end

    test "the same number repeating after another frame starts a second run" do
      assert %{
               duplicated: %{
                 total_count: 3,
                 events: [%{frame: 5, count: 1}, %{frame: 6, count: 1}, %{frame: 5, count: 1}]
               }
             } =
               video_order(frames([5, 5, 6, 6, 5]))
    end

    test "a replayed run shows up as duplicates and as one deep reordering" do
      assert %{
               reordered: %{total_count: 1, max_depth: 2},
               duplicated: %{
                 total_count: 3,
                 events: [%{frame: 1, count: 1}, %{frame: 2, count: 1}, %{frame: 3, count: 1}]
               }
             } = video_order(frames([0, 1, 2, 3, 1, 2, 3, 4]))
    end

    test "a frame arriving after its gap settled is counted as a duplicate too" do
      assert %{
               missing: %{total_count: 78},
               duplicated: %{total_count: 1, events: [%{frame: 1, count: 1}]}
             } =
               video_order(frames([0, 40, 80, 1]))
    end

    test "a truncated list keeps the newest entries and still totals correctly" do
      assert %{missing: %{total_count: 88, max_in_a_row: 8, events: runs}} =
               video_order(frames(Enum.flat_map(0..11, &[&1 * 10, &1 * 10 + 1])))

      assert length(runs) == 10
      assert Enum.sum(Enum.map(runs, & &1.count)) < 88
      assert List.last(runs) == %{frame: 102, count: 8}
      refute %{frame: 2, count: 8} in runs
    end

    test "an in-order run across the counter wrap reports nothing" do
      max = StreamDoctor.Probe.Video.Bar.max_frame()

      assert %{
               reordered: %{total_count: 0},
               missing: %{total_count: 0},
               duplicated: %{total_count: 0}
             } = video_order(frames(0..(max + 500)))
    end

    test "reordering across the counter wrap is still detected" do
      max = StreamDoctor.Probe.Video.Bar.max_frame()
      unwrapped = [max, max - 1, max + 1]

      assert %{
               reordered: %{
                 total_count: 1,
                 max_depth: 1,
                 events: [%{frames: ^unwrapped, depth: 1}]
               }
             } =
               video_order(frames([max - 2, max, max - 1, max + 1]))
    end

    test "a gap across the counter wrap is one run" do
      max = StreamDoctor.Probe.Video.Bar.max_frame()

      assert %{missing: %{total_count: 5, events: [%{frame: ^max, count: 5}]}} =
               video_order(frames([max - 2, max - 1, max + 5]))
    end

    test "a repeat across the counter wrap is still a duplicate" do
      max = StreamDoctor.Probe.Video.Bar.max_frame()

      assert %{duplicated: %{total_count: 1, events: [%{frame: ^max, count: 1}]}} =
               video_order(frames([max - 1, max, max, max + 1]))
    end

    test "decode order instead of display order shows up as a repeating permutation" do
      assert %{
               reordered: %{
                 total_count: 3,
                 max_depth: 2,
                 events: [
                   %{frames: [3, 1, 2, 6], depth: 2},
                   %{frames: [6, 4, 5, 9], depth: 2},
                   %{frames: [9, 7, 8], depth: 2}
                 ]
               }
             } = video_order(frames([0, 3, 1, 2, 6, 4, 5, 9, 7, 8]))
    end

    test "a reordering still open when the stream ends is still reported" do
      assert %{reordered: %{events: [%{frames: [13, 12], depth: 1}]}} =
               video_order(frames([10, 11, 13, 12]))
    end

    test "a frame that jumped far ahead does not drag its distance into the permutation" do
      assert %{reordered: %{max_depth: 99, events: [%{frames: [102, 3, 103], depth: 99}]}} =
               video_order(frames([100, 101, 102, 3, 103, 104]))
    end

    test "the deepest descent is the one reported" do
      assert %{
               reordered: %{total_count: 2, max_depth: 50},
               missing: %{total_count: 117}
             } =
               video_order(frames([100, 90, 200, 150, 210]))
    end

    test "a frame without a pts still counts" do
      events = [{:video_frame_received, 7, nil}, {:video_frame_received, 9, nil}]

      assert %{missing: %{total_count: 1, events: [%{frame: 8, count: 1}]}} =
               video_order(events)
    end

    test "the status waits for the first number of either track, the method is markers" do
      assert %{status: :waiting, method: :markers} = report([])
      assert %{status: :measured, method: :markers} = report(frames([1]))
    end

    test "nothing is reported before the first frame" do
      assert %{
               reordered: %{total_count: nil, max_depth: nil, events: nil},
               missing: %{total_count: nil, max_in_a_row: nil, events: nil},
               duplicated: %{total_count: nil, max_repeated: nil, events: nil}
             } = video_order([])

      assert %{reordered: %{total_count: nil}} = video_order([{:streamer_started, :missed}])
    end

    test "audio and lifecycle events leave the report alone" do
      events = [
        {:video_frame_received, 1, nil},
        {:audio_symbol_received, 9, milliseconds(0)},
        {:streamer_started, :missed},
        {:first_frame_arrived, 1},
        {:video_frame_received, 2, nil}
      ]

      assert %{
               reordered: %{total_count: 0},
               missing: %{total_count: 0},
               duplicated: %{total_count: 0}
             } = video_order(events)
    end
  end

  describe "FrameSequence, audio track" do
    defp symbols(numbers) do
      max = StreamDoctor.Probe.Audio.Tone.max_symbol()
      Enum.map(numbers, &{:audio_symbol_received, rem(&1, max), milliseconds(0)})
    end

    defp symbol_order(events), do: report(events).audio

    test "symbols arriving in order report no fault" do
      assert %{
               reordered: %{total_count: 0, max_depth: 0, events: []},
               missing: %{total_count: 0, max_in_a_row: 0, events: []},
               duplicated: %{total_count: 0, max_repeated: 0, events: []}
             } = symbol_order(symbols(0..99))
    end

    test "the symbol counter wrapping is unwrapped, not read as loss" do
      max = StreamDoctor.Probe.Audio.Tone.max_symbol()

      assert %{reordered: %{total_count: 0}, missing: %{total_count: 0}} =
               symbol_order(symbols((max - 50)..(max + 50)))
    end

    test "a symbol that never arrived is reported missing" do
      assert %{missing: %{total_count: 1, events: [%{frame: 12, count: 1}]}} =
               symbol_order(symbols([10, 11, 13, 14]))
    end

    test "a symbol arriving twice is reported duplicated" do
      assert %{duplicated: %{total_count: 1, events: [%{frame: 5, count: 1}]}} =
               symbol_order(symbols([5, 6, 5]))
    end

    test "video and lifecycle events leave the report alone" do
      events = [
        {:audio_symbol_received, 1, milliseconds(0)},
        {:video_frame_received, 9, nil},
        {:streamer_started, :missed},
        {:first_frame_arrived, 1},
        {:audio_symbol_received, 2, milliseconds(30)}
      ]

      assert %{
               reordered: %{total_count: 0},
               missing: %{total_count: 0},
               duplicated: %{total_count: 0}
             } = symbol_order(events)
    end

    test "nothing is reported before the first symbol" do
      assert %{
               reordered: %{total_count: nil, max_depth: nil, events: nil},
               missing: %{total_count: nil, max_in_a_row: nil, events: nil},
               duplicated: %{total_count: nil, max_repeated: nil, events: nil}
             } = symbol_order([])
    end

    test "each track keeps its own counters in one fold" do
      events = frames([10, 12, 11, 13]) ++ symbols([20, 22])

      assert %{
               video: %{reordered: %{total_count: 1}, missing: %{total_count: 0}},
               audio: %{
                 reordered: %{total_count: 0},
                 missing: %{total_count: 1, events: [%{frame: 21, count: 1}]}
               }
             } = report(events)
    end
  end

  describe "TimeToFirstFrame" do
    defp ttff(events),
      do: Metric.TimeToFirstFrame.report(run(Metric.TimeToFirstFrame, [], events))

    defp watching(at), do: {:streamer_started, {:watching, at}}

    defp missed, do: {:streamer_started, :missed}

    defp arrived(at), do: {:first_frame_arrived, at}

    test "measures from the streamer starting to the first frame" do
      assert %{status: :measured, value_ms: 1_900} = ttff([watching(1_500), arrived(3_400)])
    end

    test "a viewer that started after the streamer does not measure" do
      assert %{status: :missed_first_frame, value_ms: nil} = ttff([missed(), arrived(3_400)])
    end

    test "a frame older than the streamer is rejected when the start is known first" do
      assert %{status: :missed_first_frame, value_ms: nil} =
               ttff([watching(5_000), arrived(2_000)])
    end

    test "a frame older than the streamer is rejected when the frame arrives first" do
      assert %{status: :missed_first_frame, value_ms: nil} =
               ttff([arrived(2_000), watching(5_000)])
    end

    test "a frame without a streamer has nothing to measure from" do
      assert %{status: :no_streamer, value_ms: nil} = ttff([arrived(1_200)])
    end

    test "a viewer that joined a running stream says so before any frame arrives" do
      assert %{status: :missed_first_frame, value_ms: nil} = ttff([missed()])
    end

    test "reports waiting until a frame arrives" do
      assert %{status: :waiting, value_ms: nil} = ttff([])
      assert %{status: :waiting, value_ms: nil} = ttff([watching(1_500)])
    end

    test "a republished streamer is measured from its own start" do
      assert %{status: :measured, value_ms: 2_000} =
               ttff([watching(0), watching(30_000), arrived(32_000)])
    end

    test "a viewer watching when the second streamer started measures that one" do
      assert %{status: :measured, value_ms: 2_000} =
               ttff([missed(), watching(30_000), arrived(32_000)])
    end

    test "a streamer restart does not move a finished measurement" do
      events = [watching(1_500), arrived(3_400), watching(9_000)]

      assert %{status: :measured, value_ms: 1_900} = ttff(events)
    end

    test "a second frame cannot arrive" do
      assert_raise RuntimeError, ~r/twice/, fn ->
        ttff([watching(1_500), arrived(3_400), arrived(9_000)])
      end
    end

    test "an external streamer is not measured whatever happens" do
      events = [watching(100), missed(), arrived(500)]

      report =
        Metric.TimeToFirstFrame.report(
          run(Metric.TimeToFirstFrame, [external_streamer: true], events)
        )

      assert report == %{status: :not_measured, value_ms: nil}
    end

    test "a missed start cannot follow another event" do
      assert_raise RuntimeError, ~r/viewer is created/, fn ->
        ttff([watching(1_500), missed()])
      end
    end
  end

  describe "BrowserLatency" do
    # Send times as the daemon stamps them: System.monotonic_time/1 is negative in practice
    @sent_at -576_460_751_000

    defp browser_latency(events) do
      Metric.BrowserLatency.report(run(Metric.BrowserLatency, [], events))
    end

    defp measured(ms) do
      %{
        status: :measured,
        latency_ms: %{min: ms, median: ms, max: ms, avg: ms * 1.0, std_dev: 0.0},
        recent_samples_ms: [ms]
      }
    end

    test "a frame is measured from when it was sent to when the browser showed it" do
      events = [
        {:video_frame_sent, 1, @sent_at},
        {:browser_frame_shown, 1, @sent_at + 1717}
      ]

      assert browser_latency(events) == measured(1717)
    end

    test "a sent frame the browser has not shown yields no sample" do
      assert browser_latency([{:video_frame_sent, 1, @sent_at}]) == %{
               status: :waiting,
               latency_ms: nil,
               recent_samples_ms: []
             }
    end

    test "a frame shown again is measured only the first time" do
      events = [
        {:video_frame_sent, 1, @sent_at},
        {:browser_frame_shown, 1, @sent_at + 1717},
        {:browser_frame_shown, 1, @sent_at + 1750}
      ]

      assert browser_latency(events) == measured(1717)
    end
  end

  describe "BrowserDesync" do
    test "audio played 40 ms late is 40 ms behind, joining mid-stream past the symbol wrap" do
      events =
        Enum.flat_map(0..99, fn i ->
          [
            {:browser_marker_played, :video, 5000 + i, (5000 + i) * 1000 / 30},
            {:browser_marker_played, :audio,
             rem(1852 + i, StreamDoctor.Probe.Audio.Tone.max_symbol()), (1852 + i) * 90 + 40.4}
          ]
        end)

      report = Metric.BrowserDesync.report(run(Metric.BrowserDesync, [], events))
      assert %{status: :measured, audio_ahead_ms: %{median: -40}} = report
    end
  end

  describe "AvailabilityLatency" do
    defp latency(events) do
      Metric.AvailabilityLatency.report(run(Metric.AvailabilityLatency, [], events))
    end

    defp frame(number, segment, sent_at) do
      pts = milliseconds(number * 40)

      [
        {:video_frame_sent, number, sent_at},
        {:video_chunk_received, segment, pts},
        {:video_frame_received, number, pts}
      ]
    end

    test "an external streamer is not measured" do
      events = frame(60, 37, 2500) ++ [{:segment_available, 37, 3000}]
      state = run(Metric.AvailabilityLatency, [external_streamer: true], events)

      assert %{status: :not_measured} = Metric.AvailabilityLatency.report(state)
    end

    test "without samples the status is waiting" do
      assert %{status: :waiting} = latency([])
    end

    test "a segment is measured from when its frame was sent to when it was listed" do
      listed = {:segment_available, 37, 3000}

      measured = %{
        status: :measured,
        latency_ms: %{min: 500, median: 500, max: 500, avg: 500.0, std_dev: 0.0, recent: [500]}
      }

      assert latency(frame(60, 37, 2500) ++ [listed]) == measured
      assert latency([listed | frame(60, 37, 2500)]) == measured
    end

    test "each segment is measured on the last of its frames to be sent" do
      events =
        frame(58, 37, 2420) ++
          [{:segment_available, 37, 3000}] ++
          frame(60, 37, 2500) ++
          frame(59, 37, 2460) ++
          frame(120, 38, 4500) ++ [{:segment_available, 38, 5100}]

      assert %{latency_ms: %{median: 600, recent: [500, 600]}} = latency(events)
    end

    test "a frame is matched to its segment by PTS, not by the order of arrival" do
      events = [
        {:video_frame_sent, 60, 2500},
        {:video_frame_sent, 61, 2540},
        {:video_chunk_received, 37, milliseconds(2400)},
        {:video_chunk_received, 38, milliseconds(2440)},
        {:video_frame_received, 61, milliseconds(2440)},
        {:video_frame_received, 60, milliseconds(2400)},
        {:segment_available, 37, 3000}
      ]

      assert %{latency_ms: %{recent: [500]}} = latency(events)
    end

    test "a segment that was only listed or only decoded yields no sample" do
      events = [{:segment_available, 36, 3000} | frame(60, 37, 2500)]

      assert latency(events) == %{
               status: :waiting,
               latency_ms: nil
             }
    end

    test "a frame sent before the viewer attached yields no sample" do
      [_sent | received] = frame(60, 37, 2500)

      assert %{status: :waiting} = latency(received ++ [{:segment_available, 37, 3000}])
    end

    test "a restarted streamer is measured on its own frames" do
      events =
        frame(60, 37, 2500) ++
          [{:segment_available, 37, 3000}] ++
          frame(60, 52, 42_500) ++ [{:segment_available, 52, 43_200}]

      assert %{latency_ms: %{recent: [500, 700]}} = latency(events)
    end

    test "the median covers every segment, the latest samples only the newest" do
      segments =
        Enum.flat_map(1..60, &(frame(&1, &1, &1 * 1000) ++ [{:segment_available, &1, &1 * 1001}]))

      report = latency(segments)

      assert report.latency_ms == %{
               min: 1,
               median: 31,
               max: 60,
               avg: 30.5,
               std_dev: 17.3,
               recent: Enum.to_list(51..60)
             }
    end
  end

  describe "PlaylistRequests" do
    defp requests(events) do
      Metric.PlaylistRequests.report(run(Metric.PlaylistRequests, [], events))
    end

    test "nothing is reported before the first reload" do
      assert requests([]) == %{
               status: :waiting,
               requests: 0,
               failed: 0,
               timeouts: 0,
               http_statuses: %{},
               response_ms: nil
             }
    end

    test "answers are counted per status and anything but a 200 has failed" do
      events = [
        {:playlist_requested, 200, 10},
        {:playlist_requested, 404, 30},
        {:playlist_requested, 200, 20}
      ]

      assert requests(events) == %{
               status: :measured,
               requests: 3,
               failed: 1,
               timeouts: 0,
               http_statuses: %{200 => 2, 404 => 1},
               response_ms: %{
                 min: 10,
                 max: 30,
                 median: 20,
                 avg: 20.0,
                 std_dev: 8.2,
                 recent: [10, 30, 20]
               }
             }
    end

    test "a timeout and a connection error fail without a status or a time" do
      events = [
        {:playlist_requested, 200, 10},
        {:playlist_requested, :timeout, 5000},
        {:playlist_requested, :unreachable, 1}
      ]

      assert requests(events) == %{
               status: :measured,
               requests: 3,
               failed: 2,
               timeouts: 1,
               http_statuses: %{200 => 1},
               response_ms: %{
                 min: 10,
                 max: 10,
                 median: 10,
                 avg: 10.0,
                 std_dev: 0.0,
                 recent: [10]
               }
             }
    end

    test "reloads that all go unanswered are measured without a response time" do
      events = [{:playlist_requested, :timeout, 5000}, {:playlist_requested, :unreachable, 1}]

      assert %{status: :measured, requests: 2, response_ms: nil} = requests(events)
    end

    test "response_ms covers every answer, the latest samples only the newest" do
      report = requests(Enum.map(1..60, &{:playlist_requested, 200, &1}))

      assert report.requests == 60

      assert report.response_ms == %{
               min: 1,
               max: 60,
               median: 31,
               avg: 30.5,
               std_dev: 17.3,
               recent: Enum.to_list(51..60)
             }
    end

    test "the report encodes to JSON" do
      assert JSON.encode!(requests([{:playlist_requested, 200, 10}])) =~ ~s("200":1)
    end
  end

  describe "PlaylistAge" do
    defp age(events) do
      Metric.PlaylistAge.report(run(Metric.PlaylistAge, [], events))
    end

    defp read(at, listing) do
      {:playlist_read, at, listing}
    end

    test "nothing is reported before the playlist is read" do
      assert age([]) == %{
               status: :waiting,
               target_duration_ms: nil,
               current_age_ms: nil,
               age_ms: nil,
               stale: 0
             }
    end

    test "a playlist updated on time is never stale" do
      events = [read(0, {5, 2000}), read(1900, {5, 2000}), read(2100, {6, 2000})]

      assert age(events ++ [read(3000, {6, 2000})]) == %{
               status: :measured,
               target_duration_ms: 2000,
               current_age_ms: 900,
               age_ms: %{
                 min: 2100,
                 max: 2100,
                 median: 2100,
                 avg: 2100.0,
                 std_dev: 0.0,
                 recent: [2100]
               },
               stale: 0
             }
    end

    test "a playlist is stale past one and a half target durations, once per stall" do
      events = [
        read(0, {5, 2000}),
        read(3000, {5, 2000}),
        read(3001, {5, 2000}),
        read(4000, {5, 2000})
      ]

      assert %{status: :waiting, stale: 1, current_age_ms: 4000, age_ms: nil} = age(events)

      assert %{stale: 2, current_age_ms: 3500, age_ms: %{max: 4500, recent: [4500]}} =
               age(events ++ [read(4500, {6, 2000}), read(8000, {6, 2000})])
    end

    test "a stall nobody read the playlist during is counted when the segment shows up" do
      assert %{stale: 1, current_age_ms: 0, age_ms: %{recent: [9000]}} =
               age([read(0, {5, 2000}), read(9000, {6, 2000})])
    end

    test "an unreadable playlist keeps ageing" do
      events = [read(0, {5, 2000}), read(3500, :unreadable)]

      assert %{stale: 1, current_age_ms: 3500} = age(events)
    end

    test "an ended playlist stops ageing" do
      events = [read(0, {5, 2000}), read(1000, :ended), read(60_000, :ended)]

      assert %{stale: 0, current_age_ms: 0} = age(events)
    end

    test "age_ms covers every segment, the latest samples only the newest" do
      events = Enum.map(0..20, &read(&1 * &1, {&1, 2000}))

      assert age(events).age_ms == %{
               min: 1,
               max: 39,
               median: 21,
               avg: 20.0,
               std_dev: 11.5,
               recent: Enum.map(11..20, &(2 * &1 - 1))
             }
    end
  end

  describe "RtmpPublish" do
    defp publish(events) do
      Metric.RtmpPublish.report(run(Metric.RtmpPublish, [], events))
    end

    @started {:streamer_started, {:watching, 1000}}

    test "a publish the ingest has not accepted yet is connecting" do
      assert publish([@started]) == %{
               status: :waiting,
               connection_status: :connecting,
               connect_ms: nil
             }
    end

    test "an accepted publish reports how long the ingest took" do
      assert publish([@started, {:streamer_connected, 1250}]) ==
               %{status: :measured, connection_status: :connected, connect_ms: 250}
    end

    test "a streamer failing before the ingest accepted it has failed" do
      assert publish([@started, :streamer_failed]) == %{
               status: :waiting,
               connection_status: :failed,
               connect_ms: nil
             }
    end

    test "a streamer failing after the ingest accepted it was dropped" do
      assert publish([@started, {:streamer_connected, 1250}, :streamer_failed]) ==
               %{status: :measured, connection_status: :dropped, connect_ms: 250}
    end
  end

  describe "Content" do
    @no_faults %{
      duration_ms: %{min: nil, max: nil, median: nil, avg: nil, std_dev: nil, total: 0},
      events: []
    }

    defp content(events), do: Metric.Content.report(run(Metric.Content, [], events))

    defp pictures(blacks) do
      events =
        for {black?, index} <- Enum.with_index(blacks) do
          {:video_picture_received, black?, milliseconds(index * 40)}
        end

      content(events).video.black
    end

    defp sounds(amplitudes, buffer_ms \\ 20) do
      events =
        for {amplitude, index} <- Enum.with_index(amplitudes) do
          pcm = :binary.copy(<<amplitude::signed-little-16>>, 960)
          {:audio_samples_received, Metric.Content.silent?(pcm), milliseconds(index * buffer_ms)}
        end

      content(events).audio.silence
    end

    test "each track is measured from its first frame or audio decoded" do
      unseen = %{duration_ms: nil, events: nil}
      picture = {:video_picture_received, false, 0}
      samples = {:audio_samples_received, false, 0}

      assert content([]) == %{
               status: :waiting,
               video: %{black: unseen},
               audio: %{silence: unseen}
             }

      assert content([picture]) ==
               %{status: :measured, video: %{black: @no_faults}, audio: %{silence: unseen}}

      assert content([samples]) ==
               %{status: :measured, video: %{black: unseen}, audio: %{silence: @no_faults}}
    end

    test "a black picture lasts until the first frame with a picture, or to now" do
      blacks = [false, true, true, false, true, true]

      assert pictures(blacks) == %{
               duration_ms: %{min: 40, max: 80, median: 80, avg: 60.0, std_dev: 20.0, total: 120},
               events: [%{start_ms: 40, duration_ms: 80}, %{start_ms: 160, duration_ms: 40}]
             }
    end

    test "frames and audio without a pts are skipped" do
      picture = {:video_picture_received, true, nil}
      samples = {:audio_samples_received, true, nil}

      assert %{status: :waiting} = content([picture, samples])
    end

    test "a black picture that has only just begun is not reported yet" do
      assert pictures([false, true]) == @no_faults
    end

    test "a gap in pts while the picture is black counts as black" do
      events =
        for {black?, ms} <- [{false, 0}, {true, 40}, {true, 60_040}, {false, 60_080}] do
          {:video_picture_received, black?, milliseconds(ms)}
        end

      assert content(events).video.black == %{
               duration_ms: %{
                 min: 60_040,
                 max: 60_040,
                 median: 60_040,
                 avg: 60_040.0,
                 std_dev: 0.0,
                 total: 60_040
               },
               events: [%{start_ms: 40, duration_ms: 60_040}]
             }
    end

    test "a pts going backwards drops the black picture under way, the next one is measured" do
      back = [{true, 1000}, {true, 1040}, {true, 200}, {false, 240}]
      after_it = [{true, 280}, {true, 320}, {false, 360}]

      events =
        for {black?, ms} <- back ++ after_it do
          {:video_picture_received, black?, milliseconds(ms)}
        end

      assert content(events).video.black == %{
               duration_ms: %{min: 80, max: 80, median: 80, avg: 80.0, std_dev: 0.0, total: 80},
               events: [%{start_ms: 280, duration_ms: 80}]
             }
    end

    test "audio at -60 dBFS or above is not silence" do
      assert sounds(List.duplicate(-33, 50)) == @no_faults

      assert sounds(List.duplicate(32, 50)) == %{
               duration_ms: %{
                 min: 980,
                 max: 980,
                 median: 980,
                 avg: 980.0,
                 std_dev: 0.0,
                 total: 980
               },
               events: [%{start_ms: 0, duration_ms: 980}]
             }
    end

    test "a silence lasts until the first sound after it, or to now" do
      amplitudes = [3000] ++ List.duplicate(0, 20) ++ [3000] ++ List.duplicate(0, 11)

      assert sounds(amplitudes) == %{
               duration_ms: %{
                 min: 200,
                 max: 400,
                 median: 400,
                 avg: 300.0,
                 std_dev: 100.0,
                 total: 600
               },
               events: [%{start_ms: 20, duration_ms: 400}, %{start_ms: 440, duration_ms: 200}]
             }
    end

    test "a gap shorter than 200 ms is not silence" do
      assert sounds([3000] ++ List.duplicate(0, 9) ++ [3000]) == @no_faults
      assert %{duration_ms: %{total: 0}} = sounds([3000, 0, 3000], 199)
      assert %{duration_ms: %{total: 200}} = sounds([3000, 0, 3000], 200)
    end

    test "only the newest events are kept, all of them are summed" do
      blacks = Enum.flat_map(1..12, fn _run -> List.duplicate(true, 4) ++ [false] end)
      amplitudes = Enum.flat_map(1..12, fn _run -> List.duplicate(0, 10) ++ [3000] end)

      assert %{
               duration_ms: %{total: 1920, max: 160},
               events: [%{start_ms: 400, duration_ms: 160} | _] = black
             } = pictures(blacks)

      assert %{
               duration_ms: %{total: 2400, max: 200},
               events: [%{start_ms: 440, duration_ms: 200} | _] = silence
             } =
               sounds(amplitudes)

      assert length(black) == 10
      assert length(silence) == 10
    end

    test "min, max, median and total cover every fault" do
      long_then_short =
        List.duplicate(true, 10) ++ [false] ++ List.flatten(List.duplicate([true, false], 50))

      assert %{duration_ms: %{min: 40, max: 400, median: 40, total: 2400}} =
               pictures(long_then_short)
    end
  end
end
