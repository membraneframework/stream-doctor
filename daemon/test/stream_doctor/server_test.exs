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

    # Only the receiver asks for segments, and it does so once it has read the playlist.
    assert_receive :segment_requested, 5_000
    assert {:ok, %{status: :receiving, error: nil}} = Server.viewer(id)
  end

  defp post_viewer(body) do
    :post
    |> Plug.Test.conn("/viewers", JSON.encode!(body))
    |> Plug.Conn.put_req_header("content-type", "application/json")
    |> StreamDoctor.Api.call(StreamDoctor.Api.init([]))
  end

  test "a viewer gives up on a missing playlist after the timeout it was started with" do
    Req.Test.stub(:http, &Plug.Conn.send_resp(&1, 404, ""))

    conn = post_viewer(%{hls_url: "http://cdn.example/live.m3u8", playlist_timeout_ms: 50})
    assert %{status: 201, resp_body: body} = conn
    %{"id" => id} = JSON.decode!(body)
    on_exit(fn -> Server.stop_viewer(id) end)

    Process.sleep(600)
    assert {:ok, %{status: :failed, error: error}} = Server.viewer(id)
    assert error =~ "within timeout"
  end

  test "a playlist timeout that is not a positive integer is refused" do
    for timeout <- [0, -5, "60000", 1.5] do
      conn = post_viewer(%{hls_url: "http://cdn.example/live.m3u8", playlist_timeout_ms: timeout})
      assert %{status: 400} = conn
      assert conn.resp_body =~ "playlist_timeout_ms"
    end
  end
end
