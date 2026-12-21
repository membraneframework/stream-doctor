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

  @long_file %{"synthetic" => %{"duration" => 600}}

  test "writing a file without a duration is refused" do
    assert {:error, {:invalid_input, reason}} =
             Server.write_file(%{"synthetic" => %{}}, "never.mp4")

    assert reason =~ "duration"
  end

  test "writing a file from one that was not uploaded is refused" do
    assert {:error, {:invalid_input, reason}} =
             Server.write_file(%{"file" => "clip.mp4"}, "never.mp4")

    assert reason =~ "multipart"
  end

  # ffmpeg -f lavfi -i testsrc=d=1:s=64x64:r=5 -map 0 -map 0 -c:v libx264 -pix_fmt yuv420p two_videos.mp4
  @tag :tmp_dir
  test "writing a file from one with two video tracks is refused", %{tmp_dir: dir} do
    assert {:error, {:invalid_input, reason}} =
             Server.write_file(
               %{"file" => "two_videos.mp4"},
               Path.join(dir, "t.mp4"),
               "test/fixtures/mp4/two_videos.mp4"
             )

    assert reason =~ "more than one"
  end

  # ffmpeg -f lavfi -i sine=d=1 -c:a libopus -b:a 16k opus.mp4
  @tag :tmp_dir
  test "writing a file from one with an unsupported track is refused", %{tmp_dir: dir} do
    assert {:error, {:invalid_input, reason}} =
             Server.write_file(
               %{"file" => "opus.mp4"},
               Path.join(dir, "o.mp4"),
               "test/fixtures/mp4/opus.mp4"
             )

    assert reason =~ "track"
  end

  @tag :tmp_dir
  test "writing a file gives up after the timeout and stops the pipeline", %{tmp_dir: dir} do
    timeout = Application.fetch_env!(:stream_doctor, :file_timeout_ms)
    Application.put_env(:stream_doctor, :file_timeout_ms, 100)
    on_exit(fn -> Application.put_env(:stream_doctor, :file_timeout_ms, timeout) end)

    assert {:error, reason} = Server.write_file(@long_file, Path.join(dir, "long.mp4"))

    assert reason =~ "100 ms"
    assert %{active: 0} = DynamicSupervisor.count_children(StreamDoctor.FileSupervisor)
  end

  @tag :tmp_dir
  test "writing more files at once than the limit is refused", %{tmp_dir: dir} do
    limit = Application.fetch_env!(:stream_doctor, :max_file_jobs)

    for n <- 1..limit do
      start_supervised!(
        {Task, fn -> Server.write_file(@long_file, Path.join(dir, "#{n}.mp4")) end},
        id: n
      )
    end

    on_exit(fn ->
      for {_id, pid, _type, _modules} <-
            DynamicSupervisor.which_children(StreamDoctor.FileSupervisor) do
        DynamicSupervisor.terminate_child(StreamDoctor.FileSupervisor, pid)
      end
    end)

    wait_until(fn ->
      DynamicSupervisor.count_children(StreamDoctor.FileSupervisor).active == limit
    end)

    assert {:error, :too_many_files} = Server.write_file(@long_file, Path.join(dir, "over.mp4"))
  end

  @tag :tmp_dir
  test "writing a file replies once it is written", %{tmp_dir: dir} do
    path = Path.join(dir, "marked.mp4")
    synthetic = %{"duration" => 1, "video" => %{"width" => 320, "height" => 240}}

    assert :ok = Server.write_file(%{"synthetic" => synthetic}, path)
    assert File.stat!(path).size > 0
  end

  test "a file input without an upload is refused" do
    assert {:error, {:invalid_input, ~s(input.file is sent as a multipart "file" part)}} =
             Server.start_streamer(%{"file" => "clip.mp4"}, "rtmp://localhost:1/live/key")
  end

  test "a streamer's upload is deleted once the pipeline stops" do
    upload = Plug.Upload.random_file!("clip")

    assert {:ok, _streamer} =
             Server.start_streamer(%{"file" => "clip.mp4"}, "rtmp://localhost:1/live/key", upload)

    Server.stop_streamer()
    wait_until(fn -> not File.exists?(upload) end)
  end

  defp wait_until(condition, attempts \\ 100) do
    cond do
      condition.() -> :ok
      attempts == 0 -> flunk("condition not met")
      true -> Process.sleep(20) && wait_until(condition, attempts - 1)
    end
  end
end
