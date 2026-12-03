defmodule StreamDoctor.HLS.WatcherTest do
  use ExUnit.Case, async: false

  alias StreamDoctor.HLS.Watcher
  alias StreamDoctor.Metric

  setup {Req.Test, :set_req_test_to_shared}

  @base "http://cdn.example/a/master.m3u8"
  @slow_response 60

  @empty """
  #EXTM3U
  #EXT-X-VERSION:3
  #EXT-X-TARGETDURATION:2
  """

  @segments """
  #EXTM3U
  #EXT-X-VERSION:3
  #EXT-X-TARGETDURATION:2
  #EXTINF:2.0,
  seg0.ts
  """

  @master """
  #EXTM3U
  #EXT-X-STREAM-INF:BANDWIDTH=100
  sub/index.m3u8
  """

  @uriless_master """
  #EXTM3U
  #EXT-X-STREAM-INF:BANDWIDTH=100
  """

  @self_referencing_master """
  #EXTM3U
  #EXT-X-STREAM-INF:BANDWIDTH=100
  master.m3u8
  """

  defp media(target, sequence, durations) do
    segments =
      durations
      |> Enum.with_index(sequence)
      |> Enum.map_join(fn {duration, number} -> "#EXTINF:#{duration},\nseg#{number}.ts\n" end)

    """
    #EXTM3U
    #EXT-X-VERSION:3
    #EXT-X-TARGETDURATION:#{target}
    #EXT-X-MEDIA-SEQUENCE:#{sequence}
    """ <> segments
  end

  defp serve(responses) do
    {:ok, script} = Agent.start_link(fn -> {responses, []} end)

    Req.Test.stub(:http, fn conn ->
      asked = {conn.request_path, Metric.now_ms()}

      response =
        Agent.get_and_update(script, fn
          {[last], seen} -> {last, {[last], [asked | seen]}}
          {[next | rest], seen} -> {next, {rest, [asked | seen]}}
        end)

      case response.(conn.request_path) do
        {:ok, body} -> Req.Test.text(conn, body)
        {:error, :timeout} -> Req.Test.transport_error(conn, :timeout)
        {:error, status} -> Plug.Conn.send_resp(conn, status, "")
      end
    end)

    script
  end

  defp requested(script), do: script |> asked() |> Enum.map(fn {path, _at} -> path end)

  defp gaps(script) do
    script |> asked() |> Enum.map(fn {_path, at} -> at end) |> Enum.chunk_every(2, 1, :discard)
  end

  defp asked(script), do: script |> Agent.get(fn {_rest, seen} -> seen end) |> Enum.reverse()

  defp watch(url, timeout \\ 1_000) do
    pid =
      start_supervised!({Watcher, url: url, timeout: timeout, notify: {self(), :watcher}},
        restart: :temporary
      )

    Process.monitor(pid)
  end

  defp assert_stopped(ref, pattern) do
    assert_receive {:DOWN, ^ref, :process, _pid, {:shutdown, message}}, 1_000
    assert message =~ pattern
  end

  test "the segment is stamped when it was asked for, not when the answer arrived" do
    serve([
      fn _path ->
        Process.sleep(@slow_response)
        {:ok, @segments}
      end
    ])

    asked_at = Metric.now_ms()
    watch(@base)

    assert_receive {:hls, _watcher, {:first_frame_arrived, at}}, 1_000
    answered_at = Metric.now_ms()

    assert at >= asked_at
    assert answered_at - at >= @slow_response
  end

  test "keeps polling through a playlist that is not served yet" do
    script =
      serve([
        fn _path -> {:error, 404} end,
        fn _path -> {:error, 404} end,
        fn _path -> {:ok, @segments} end
      ])

    watch(@base)

    assert_receive {:hls, _watcher, {:first_frame_arrived, _at}}, 1_000
    assert requested(script) == List.duplicate("/a/master.m3u8", 3)
  end

  test "a master playlist is followed into its first variant" do
    script =
      serve([
        fn "/a/master.m3u8" -> {:ok, @master} end,
        fn "/a/sub/index.m3u8" -> {:ok, @segments} end
      ])

    watch(@base)

    assert_receive {:hls, _watcher, {:first_frame_arrived, _at}}, 1_000
    assert requested(script) == ["/a/master.m3u8", "/a/sub/index.m3u8"]
  end

  test "a failing variant sends the watcher back to the master playlist" do
    script =
      serve([
        fn "/a/master.m3u8" -> {:ok, @master} end,
        fn "/a/sub/index.m3u8" -> {:error, 404} end,
        fn "/a/master.m3u8" -> {:ok, @master} end,
        fn "/a/sub/index.m3u8" -> {:ok, @segments} end
      ])

    watch(@base)

    assert_receive {:hls, _watcher, {:first_frame_arrived, _at}}, 1_000

    assert requested(script) == [
             "/a/master.m3u8",
             "/a/sub/index.m3u8",
             "/a/master.m3u8",
             "/a/sub/index.m3u8"
           ]
  end

  @tag timeout: 1_000
  test "a master playlist that points at itself does not spin" do
    serve([fn _path -> {:ok, @self_referencing_master} end])

    assert_stopped(watch(@base, 20), "no segments yet")
  end

  @tag timeout: 1_000
  test "a stream inf with no URI line does not spin" do
    serve([fn _path -> {:ok, @uriless_master} end])

    assert_stopped(watch(@base, 20), "no segments yet")
  end

  test "a playlist that never appears stops past the deadline" do
    serve([fn _path -> {:error, 404} end])

    assert_stopped(watch(@base, 5), "not available")
  end

  test "a master playlist whose variant never lists a segment stops past the deadline" do
    serve([
      fn
        "/a/master.m3u8" -> {:ok, @master}
        "/a/sub/index.m3u8" -> {:ok, @empty}
      end
    ])

    assert_stopped(watch(@base, 20), "no segments yet")
  end

  test "the segments listed before watching began are not timed" do
    serve([
      fn _path -> {:ok, media(1, 0, [1.0, 1.0])} end,
      fn _path -> {:ok, media(1, 0, [1.0, 1.0, 2.0])} end
    ])

    watch(@base)

    assert_receive {:hls, _watcher, {:first_frame_arrived, _at}}, 1_000
    assert_receive {:hls, _watcher, {:segment_available, 2, _at}}, 2_000
    refute_receive {:hls, _watcher, {:segment_available, _number, _at}}, 300
  end

  test "a media playlist with CRLF line endings is read, not crashed on" do
    serve([fn _path -> {:ok, String.replace(media(1, 0, [1.0, 1.0]), "\n", "\r\n")} end])

    watch(@base)

    assert_receive {:hls, _watcher, {:first_frame_arrived, _at}}, 1_000
    refute_receive {:DOWN, _ref, :process, _pid, _reason}, 300
  end

  test "segments that left the playlist window are not reported again" do
    serve([
      fn _path -> {:ok, media(1, 0, [1.0, 1.0])} end,
      fn _path -> {:ok, media(1, 1, [1.0, 1.0])} end
    ])

    watch(@base)

    assert_receive {:hls, _watcher, {:segment_available, 2, _at}}, 2_000
    refute_receive {:hls, _watcher, {:segment_available, _number, _at}}, 300
  end

  test "a reload that finds several new segments reports only the newest" do
    serve([
      fn _path -> {:ok, media(1, 0, [1.0])} end,
      fn _path -> {:ok, media(1, 0, [1.0, 1.0, 1.0])} end
    ])

    watch(@base)

    assert_receive {:hls, _watcher, {:segment_available, 2, _at}}, 2_000
    refute_receive {:hls, _watcher, {:segment_available, _number, _at}}, 300
  end

  test "a window that moved past an unseen segment reports the newest one" do
    serve([
      fn _path -> {:ok, media(1, 0, [1.0])} end,
      fn _path -> {:ok, media(1, 2, [1.0])} end
    ])

    watch(@base)

    assert_receive {:hls, _watcher, {:segment_available, 2, _at}}, 2_000
  end

  test "a playlist that fails once the watch is running is retried, not given up on" do
    serve([
      fn _path -> {:ok, media(1, 0, [1.0])} end,
      fn _path -> {:error, 503} end,
      fn _path -> {:ok, media(1, 0, [1.0, 1.0])} end
    ])

    watch(@base, 500)

    assert_receive {:hls, _watcher, {:segment_available, 1, _at}}, 2_000
  end

  test "every reload is reported with its status and how long the answer took" do
    serve([
      fn _path -> {:ok, media(1, 0, [0.2])} end,
      fn _path -> {:error, 503} end,
      fn _path -> {:error, :timeout} end,
      fn _path ->
        Process.sleep(@slow_response)
        {:ok, media(1, 0, [0.2, 0.2])}
      end
    ])

    watch(@base)

    assert_receive {:hls, _watcher, {:first_frame_arrived, _at}}, 1_000
    assert_receive {:hls, _watcher, {:playlist_requested, 503, _took_ms}}, 1_000
    assert_receive {:hls, _watcher, {:playlist_requested, :timeout, _took_ms}}, 1_000
    assert_receive {:hls, _watcher, {:playlist_requested, 200, took_ms}}, 1_000
    assert took_ms >= @slow_response
  end

  test "every read is reported with the newest segment and the target duration" do
    serve([
      fn _path -> {:ok, media(2, 0, [0.2])} end,
      fn _path -> {:error, 503} end,
      fn _path -> {:ok, media(2, 0, [0.2, 0.2])} end,
      fn _path -> {:ok, media(2, 0, [0.2, 0.2]) <> "#EXT-X-ENDLIST\n"} end
    ])

    watch(@base)

    assert_receive {:hls, _watcher, {:playlist_read, first_at, {0, 2_000}}}, 1_000
    assert_receive {:hls, _watcher, {:playlist_read, _at, :unreadable}}, 1_000
    assert_receive {:hls, _watcher, {:playlist_read, at, {1, 2_000}}}, 1_000
    assert_receive {:hls, _watcher, {:playlist_read, _at, :ended}}, 1_000
    assert at > first_at
  end

  test "a playlist that has already ended is read once" do
    script = serve([fn _path -> {:ok, media(2, 0, [0.2]) <> "#EXT-X-ENDLIST\n"} end])

    watch(@base)

    assert_receive {:hls, _watcher, {:first_frame_arrived, _at}}, 1_000
    assert_receive {:hls, _watcher, {:playlist_read, _at, :ended}}, 1_000
    Process.sleep(500)
    assert requested(script) == ["/a/master.m3u8"]
  end

  test "a playlist that ends while watched reports its last segment and is not reloaded" do
    script =
      serve([
        fn _path -> {:ok, media(2, 0, [0.2])} end,
        fn _path -> {:ok, media(2, 0, [0.2, 0.2]) <> "#EXT-X-ENDLIST\n"} end
      ])

    watch(@base)

    assert_receive {:hls, _watcher, {:playlist_read, _at, :ended}}, 1_000
    assert_receive {:hls, _watcher, {:segment_available, 1, _at}}, 1_000
    Process.sleep(500)
    assert length(requested(script)) == 2
  end

  test "the requests made before the playlist listed a segment are not reported" do
    serve([fn _path -> {:error, 404} end])

    ref = watch(@base, 300)

    assert_stopped(ref, "not available")
    refute_received {:hls, _watcher, {:playlist_requested, _status, _took_ms}}
  end

  test "a playlist whose first load already dropped segments is watched from there" do
    serve([
      fn _path -> {:ok, media(1, 3, [1.0])} end,
      fn _path -> {:ok, media(1, 3, [1.0, 1.0])} end
    ])

    watch(@base)

    assert_receive {:hls, _watcher, {:first_frame_arrived, _at}}, 1_000
    assert_receive {:hls, _watcher, {:segment_available, 4, _at}}, 2_000
  end

  test "a new segment is stamped when the answer arrived, so it is never reported early" do
    script =
      serve([
        fn _path -> {:ok, media(1, 0, [1.0])} end,
        fn _path ->
          Process.sleep(@slow_response)
          {:ok, media(1, 0, [1.0, 1.0])}
        end
      ])

    watch(@base)

    assert_receive {:hls, _watcher, {:segment_available, 1, at}}, 2_000
    assert [_first, {_path, asked_at}] = asked(script)
    assert at - asked_at >= @slow_response
  end

  test "reloads come just before the next segment is due and back off past a miss" do
    script =
      serve([
        fn _path -> {:ok, media(1, 0, [1.0])} end,
        fn _path -> {:ok, media(1, 0, [1.0])} end,
        fn _path -> {:ok, media(1, 0, [1.0, 1.0])} end
      ])

    watch(@base, 2_000)

    assert_receive {:hls, _watcher, {:segment_available, 1, _at}}, 3_000
    Process.sleep(800)

    assert [before_due, after_miss, past_miss] =
             script |> gaps() |> Enum.take(3) |> Enum.map(fn [from, to] -> to - from end)

    assert before_due in 950..1_100
    assert after_miss in 450..600
    assert past_miss in 500..650
  end

  test "a target duration far above the segment length does not hold reloads back" do
    script =
      serve([
        fn _path -> {:ok, media(6, 0, [1.0])} end,
        fn _path -> {:ok, media(6, 0, [1.0, 1.0])} end
      ])

    watch(@base, 2_000)

    assert_receive {:hls, _watcher, {:segment_available, 1, _at}}, 2_000
    assert [[from, to] | _rest] = gaps(script)
    assert (to - from) in 950..1_100
  end

  test "reloads stay 200 ms apart however short the segments are" do
    script =
      serve([
        fn _path -> {:ok, media(1, 0, [0.0])} end,
        fn _path -> {:ok, media(1, 0, [0.0, 0.1])} end,
        fn _path -> {:ok, media(1, 0, [0.0, 0.1, 0.1])} end
      ])

    watch(@base, 2_000)

    assert_receive {:hls, _watcher, {:segment_available, 2, _at}}, 2_000
    Process.sleep(500)

    for [from, to] <- gaps(script), do: assert((to - from) in 190..300)
  end

  test "a single long segment does not push the next reload back" do
    script =
      serve([
        fn _path -> {:ok, media(2, 0, [1.2, 1.2, 2.0])} end,
        fn _path -> {:ok, media(2, 0, [1.2, 1.2, 2.0, 1.2])} end
      ])

    watch(@base, 2_000)

    assert_receive {:hls, _watcher, {:segment_available, 3, _at}}, 3_000
    assert [[from, to] | _rest] = gaps(script)
    assert (to - from) in 1_150..1_300
  end

  test "a playlist that never changes is reloaded every half segment" do
    script = serve([fn _path -> {:ok, media(6, 0, [1.0])} end])

    watch(@base, 2_000)

    assert_receive {:hls, _watcher, {:first_frame_arrived, _at}}, 1_000
    Process.sleep(3_000)

    assert [from, to] = script |> gaps() |> List.last()
    assert (to - from) in 450..700
  end
end
