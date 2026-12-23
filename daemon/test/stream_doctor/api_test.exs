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

  @tag :tmp_dir
  test "POST /files marks an uploaded MP4", %{tmp_dir: dir} do
    source = Path.join(dir, "source.mp4")
    synthetic = %{"duration" => 1, "video" => %{"width" => 320, "height" => 240}}
    write_synthetic(source, synthetic)

    boundary = "stream-doctor-boundary"

    body =
      "--#{boundary}\r\nContent-Disposition: form-data; name=\"input\"\r\n\r\n" <>
        ~s({"file": "clip.mp4"}\r\n) <>
        "--#{boundary}\r\nContent-Disposition: form-data; name=\"file\"; filename=\"clip.mp4\"\r\n" <>
        "Content-Type: video/mp4\r\n\r\n" <>
        File.read!(source) <> "\r\n--#{boundary}--\r\n"

    conn =
      :post
      |> conn("/files", body)
      |> Plug.Conn.put_req_header("content-type", "multipart/form-data; boundary=#{boundary}")
      |> Api.call(Api.init([]))

    assert conn.status == 200
    assert Plug.Conn.get_resp_header(conn, "content-type") == ["video/mp4"]
    assert <<_size::32, "ftyp", _rest::binary>> = conn.resp_body
  end

  test "POST /files refuses a file input sent as JSON" do
    conn =
      :post
      |> conn("/files", JSON.encode!(%{input: %{file: "clip.mp4"}}))
      |> Plug.Conn.put_req_header("content-type", "application/json")
      |> Api.call(Api.init([]))

    assert conn.status == 400
  end

  defp write_synthetic(path, synthetic) do
    {:ok, parsed} = StreamDoctor.OptionsParser.Input.parse(%{"synthetic" => synthetic})
    {:ok, _supervisor, pid} = StreamDoctor.Streamer.Pipeline.start_link(input: parsed, path: path)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 30_000
  end
end
