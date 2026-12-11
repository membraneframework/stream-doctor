defmodule StreamDoctor.ServerTest do
  use ExUnit.Case, async: false

  alias StreamDoctor.Collector
  alias StreamDoctor.Server

  @moduletag :capture_log

  setup {Req.Test, :set_req_test_to_shared}

  @playlist """
  #EXTM3U
  #EXT-X-VERSION:3
  #EXT-X-TARGETDURATION:2
  #EXTINF:2.0,
  seg0.ts
  """

  test "a viewer keeps receiving when the playlist it has just seen answers 404" do
    test = self()
    {:ok, playlist_requests} = Agent.start_link(fn -> 0 end)

    Req.Test.stub(:http, fn conn ->
      if conn.request_path == "/live.m3u8" do
        case Agent.get_and_update(playlist_requests, &{&1, &1 + 1}) do
          request when request in 1..2 -> Plug.Conn.send_resp(conn, 404, "")
          _first_or_later -> Req.Test.text(conn, @playlist)
        end
      else
        send(test, :segment_requested)
        Plug.Conn.send_resp(conn, 404, "")
      end
    end)

    {:ok, %{id: id}} = Server.start_viewer("http://cdn.example/live.m3u8")
    on_exit(fn -> Server.stop_viewer(id) end)

    # Only the viewer pipeline asks for segments, and it does so once it has read the playlist.
    assert_receive :segment_requested, 5_000
    assert {:ok, %{status: :receiving, error: nil}} = Server.viewer(id)
  end

  test "a viewer joining a fingerprint streamer is numbered from descriptions sent before it" do
    Req.Test.stub(:http, fn conn -> Plug.Conn.send_resp(conn, 404, "") end)

    {:ok, _streamer} =
      Server.start_streamer(
        %{"file" => "clip.mp4", "method" => "fingerprint"},
        "rtmp://127.0.0.1:1/x"
      )

    on_exit(fn -> Server.stop_streamer() end)

    wides = for _frame <- 1..150, do: :rand.bytes(9216)

    for {wide, index} <- Enum.with_index(wides) do
      send(Server, {:video_frame_described, index, wide})
    end

    send(Server, {:video_frame_sent, 149, 0})

    {:ok, %{id: id}} = Server.start_viewer("http://cdn.example/live.m3u8")
    on_exit(fn -> Server.stop_viewer(id) end)

    %{collector: collector} = :sys.get_state(Server).viewers[id]

    for {wide, index} <- Enum.with_index(wides) do
      Collector.record(collector, {:video_frame_observed, wide, index * 33_000_000})
    end

    assert {:ok, %{metrics: %{frame_sequence: %{video: %{missing: %{total_frame_count: 0}}}}}} =
             Server.viewer(id)
  end

  test "descriptions of frames not yet sent are held back and released once they are sent" do
    {:ok, _streamer} =
      Server.start_streamer(
        %{"file" => "clip.mp4", "method" => "fingerprint"},
        "rtmp://127.0.0.1:1/x"
      )

    on_exit(fn -> Server.stop_streamer() end)

    for index <- 0..2, do: send(Server, {:video_frame_described, index, :rand.bytes(9216)})
    assert [0, 1, 2] = held_indexes()

    send(Server, {:video_frame_sent, 1, 0})
    assert [2] = held_indexes()
  end

  test "frame events do not disturb a streamer sent with markers" do
    {:ok, _streamer} =
      Server.start_streamer(
        %{"file" => "clip.mp4", "method" => "markers"},
        "rtmp://127.0.0.1:1/x"
      )

    on_exit(fn -> Server.stop_streamer() end)

    send(Server, {:video_frame_described, 0, :rand.bytes(9216)})
    send(Server, {:video_frame_sent, 0, 0})

    assert [] = held_indexes()
  end

  test "a waiting viewer is numbered by fingerprint once such a streamer starts" do
    Req.Test.stub(:http, fn conn -> Plug.Conn.send_resp(conn, 404, "") end)

    {:ok, _streamer} = Server.start_streamer(%{"file" => "clip.mp4"}, "rtmp://127.0.0.1:1/x")
    Server.stop_streamer()

    {:ok, %{id: id}} = Server.start_viewer("http://cdn.example/live.m3u8")
    on_exit(fn -> Server.stop_viewer(id) end)

    assert {:ok, %{metrics: %{frame_sequence: %{method: :markers}}}} = Server.viewer(id)

    {:ok, _streamer} =
      Server.start_streamer(
        %{"file" => "clip.mp4", "method" => "fingerprint"},
        "rtmp://127.0.0.1:1/x"
      )

    on_exit(fn -> Server.stop_streamer() end)

    assert {:ok, %{metrics: %{frame_sequence: %{method: :fingerprint}}}} = Server.viewer(id)
  end

  test "descriptions are still released after the sent frame counter wraps" do
    {:ok, _streamer} =
      Server.start_streamer(
        %{"file" => "clip.mp4", "method" => "fingerprint"},
        "rtmp://127.0.0.1:1/x"
      )

    on_exit(fn -> Server.stop_streamer() end)

    max = StreamDoctor.Probe.Video.Bar.max_frame()
    send(Server, {:video_frame_sent, max - 1, 0})
    send(Server, {:video_frame_described, max, :rand.bytes(9216)})
    assert [^max] = held_indexes()

    send(Server, {:video_frame_sent, 0, 0})
    assert [] = held_indexes()
  end

  defp held_indexes do
    for {index, _wide} <- :sys.get_state(Server).streamer.held, do: index
  end
end
