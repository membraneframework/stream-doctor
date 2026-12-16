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

  test "an external streamer is reported, refuses a started one and is cleared by stopping" do
    on_exit(&Server.stop_streamer/0)

    assert {:ok, %{status: :external, metrics: %{}, input: nil, rtmp_url: nil, live: false}} =
             Server.declare_external_streamer()

    assert {:ok, %{status: :external}} = Server.declare_external_streamer()
    assert {:ok, %{status: :external, metrics: %{}}} = Server.streamer()
    assert {:error, :external_streamer} = Server.start_streamer(%{"file" => "x.mp4"}, "rtmp://x")
    assert {:ok, %{status: :stopped}} = Server.stop_streamer()
    assert {:error, :not_found} = Server.streamer()
  end

  describe "with an external streamer" do
    setup do
      Req.Test.stub(:http, fn conn -> Req.Test.text(conn, @playlist) end)
      on_exit(&Server.stop_streamer/0)
    end

    test "a viewer started after the declaration does not measure the streamer's metrics" do
      {:ok, _streamer} = Server.declare_external_streamer()
      {:ok, %{id: id}} = Server.start_viewer("http://cdn.example/live.m3u8")
      on_exit(fn -> Server.stop_viewer(id) end)

      assert {:ok, %{metrics: %{time_to_first_frame: ttff, availability_latency: latency}}} =
               Server.viewer(id)

      assert %{status: :not_measured} = ttff
      assert %{status: :not_measured} = latency
    end

    test "a viewer started before the declaration does not measure them either" do
      {:ok, %{id: id}} = Server.start_viewer("http://cdn.example/live.m3u8")
      on_exit(fn -> Server.stop_viewer(id) end)
      {:ok, _streamer} = Server.declare_external_streamer()

      assert {:ok, %{metrics: %{time_to_first_frame: ttff, availability_latency: latency}}} =
               Server.viewer(id)

      assert %{status: :not_measured} = ttff
      assert %{status: :not_measured} = latency
    end
  end
end
