defmodule StreamDoctor.ApiTest do
  use ExUnit.Case, async: true

  import Plug.Test

  alias StreamDoctor.Api

  test "POST /files responds with the marked MP4" do
    synthetic = %{"duration" => 1, "video" => %{"width" => 320, "height" => 240}}

    conn =
      :post
      |> conn("/files", JSON.encode!(%{input: %{synthetic: synthetic}}))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Api.call(Api.init([]))

    assert conn.status == 200
    assert Plug.Conn.get_resp_header(conn, "content-type") == ["video/mp4"]
    assert <<_size::32, "ftyp", _rest::binary>> = conn.resp_body
  end
end
