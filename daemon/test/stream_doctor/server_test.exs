defmodule StreamDoctor.ServerTest do
  use ExUnit.Case, async: false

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

  test "a viewer of an external streamer does not measure what needs our streamer" do
    Req.Test.stub(:http, fn conn -> Req.Test.text(conn, @playlist) end)

    {:ok, %{id: id}} =
      Server.start_viewer("http://cdn.example/live.m3u8", external_streamer: true)

    on_exit(fn -> Server.stop_viewer(id) end)

    assert {:ok, %{metrics: metrics}} = Server.viewer(id)
    assert %{status: :not_measured} = metrics.time_to_first_frame
    assert %{status: :not_measured} = metrics.availability_latency
  end

  test "writing a file without a duration is refused" do
    assert {:error, {:invalid_input, reason}} =
             Server.write_file("never.mp4", %{"synthetic" => %{}})

    assert reason =~ "duration"
  end

  @tag :tmp_dir
  test "writing a file replies with its path once it is written", %{tmp_dir: dir} do
    path = Path.join(dir, "marked.mp4")
    synthetic = %{"duration" => 1, "video" => %{"width" => 320, "height" => 240}}

    assert {:ok, %{path: ^path}} = Server.write_file(path, %{"synthetic" => synthetic})
    assert File.stat!(path).size > 0
  end

  test "writing a file over its own input is refused" do
    assert {:error, {:invalid_input, reason}} =
             Server.write_file("./clip.mp4", %{"file" => "clip.mp4"})

    assert reason =~ "differ"
  end
end
