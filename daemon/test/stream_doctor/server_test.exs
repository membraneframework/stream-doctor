defmodule StreamDoctor.ServerTest do
  use ExUnit.Case, async: false

  alias StreamDoctor.AudioSignal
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

  test "a viewer of an external streamer does not measure what needs our streamer" do
    Req.Test.stub(:http, fn conn -> Req.Test.text(conn, @playlist) end)

    {:ok, %{id: id}} =
      Server.start_viewer("http://cdn.example/live.m3u8", external_streamer: true)

    on_exit(fn -> Server.stop_viewer(id) end)

    assert {:ok, %{metrics: metrics}} = Server.viewer(id)
    assert %{status: :not_measured} = metrics.time_to_first_frame
    assert %{status: :not_measured} = metrics.availability_latency
  end

  test "a viewer joining a fingerprint streamer is numbered from descriptions sent before it" do
    Req.Test.stub(:http, fn conn -> Plug.Conn.send_resp(conn, 404, "") end)

    start_file_streamer("fingerprint")

    thumbnails = describe_sent_frames(150)

    {:ok, %{id: id}} = Server.start_viewer("http://cdn.example/live.m3u8")
    on_exit(fn -> Server.stop_viewer(id) end)

    %{collector: collector} = :sys.get_state(Server).viewers[id]

    for {thumbnail, index} <- Enum.with_index(thumbnails) do
      Collector.record(collector, {:video_frame_observed, thumbnail, index * 33_000_000})
    end

    assert {:ok, %{metrics: %{frame_sequence: %{video: %{missing: %{total_count: 0}}}}}} =
             Server.viewer(id)
  end

  test "descriptions of frames not yet sent are held back and released once they are sent" do
    start_file_streamer("fingerprint")

    for index <- 0..2, do: send(Server, {:video_frame_described, index, :rand.bytes(9216)})
    assert [0, 1, 2] = held_indexes(:video)

    send(Server, {:video_frame_sent, 1, 0})
    assert [2] = held_indexes(:video)
  end

  test "frame and audio events do not disturb a streamer sent with markers" do
    start_file_streamer("markers")

    send(Server, {:video_frame_described, 0, :rand.bytes(9216)})
    send(Server, {:video_frame_sent, 0, 0})
    send(Server, {:audio_symbol_described, 0, :rand.bytes(8)})
    send(Server, {:audio_sent, 0})

    assert %{fingerprint: nil} = :sys.get_state(Server).streamer
  end

  test "a waiting viewer is numbered by fingerprint once such a streamer starts" do
    Req.Test.stub(:http, fn conn -> Plug.Conn.send_resp(conn, 404, "") end)

    {:ok, _streamer} = Server.start_streamer(%{"file" => "clip.mp4"}, "rtmp://127.0.0.1:1/x")
    Server.stop_streamer()

    {:ok, %{id: id}} = Server.start_viewer("http://cdn.example/live.m3u8")
    on_exit(fn -> Server.stop_viewer(id) end)

    assert {:ok, %{metrics: %{frame_sequence: %{method: :markers}}}} = Server.viewer(id)

    start_file_streamer("fingerprint")

    assert {:ok, %{metrics: %{frame_sequence: %{method: :fingerprint}}}} = Server.viewer(id)
  end

  test "descriptions are still released after the sent frame counter wraps" do
    start_file_streamer("fingerprint")

    max = StreamDoctor.Probe.Video.Bar.max_frame()
    send(Server, {:video_frame_sent, max - 1, 0})
    send(Server, {:video_frame_described, max, :rand.bytes(9216)})
    assert [^max] = held_indexes(:video)

    send(Server, {:video_frame_sent, 0, 0})
    assert [] = held_indexes(:video)
  end

  test "audio descriptions are held until the audio that carries them was sent" do
    start_file_streamer("fingerprint")

    for {index, bytes} <- Enum.take(AudioSignal.describe(AudioSignal.generate(1)), 3) do
      send(Server, {:audio_symbol_described, index, bytes})
    end

    assert [0, 1, 2] = held_indexes(:audio)

    send(Server, {:audio_sent, Membrane.Time.milliseconds(60)})
    assert [2] = held_indexes(:audio)

    send(Server, {:audio_sent, Membrane.Time.milliseconds(30)})
    assert [2] = held_indexes(:audio)

    send(Server, {:audio_sent, Membrane.Time.milliseconds(90)})
    assert [] = held_indexes(:audio)
  end

  test "a viewer joining a fingerprint streamer is numbered from audio described before it" do
    Req.Test.stub(:http, fn conn -> Plug.Conn.send_resp(conn, 404, "") end)

    start_file_streamer("fingerprint")

    signal = AudioSignal.generate(6)
    descriptors = AudioSignal.describe(signal)
    for {index, bytes} <- descriptors, do: send(Server, {:audio_symbol_described, index, bytes})
    send(Server, {:audio_sent, Membrane.Time.seconds(6)})

    {:ok, %{id: id}} = Server.start_viewer("http://cdn.example/live.m3u8")
    on_exit(fn -> Server.stop_viewer(id) end)

    %{collector: collector} = :sys.get_state(Server).viewers[id]

    for {chunk, pts} <- AudioSignal.observed(signal) do
      Collector.record(collector, {:audio_samples_observed, chunk, pts})
    end

    Collector.record(collector, :stream_ended)

    assert {:ok,
            %{
              metrics: %{
                frame_sequence: %{
                  audio: %{missing: %{total_count: 0}, duplicated: %{total_count: 0}}
                }
              }
            }} =
             Server.viewer(id)
  end

  test "stopping a fingerprint viewer numbers the frames still held by the matcher" do
    Req.Test.stub(:http, fn conn -> Plug.Conn.send_resp(conn, 404, "") end)

    start_file_streamer("fingerprint")

    thumbnails = describe_sent_frames(150)

    {:ok, %{id: id}} = Server.start_viewer("http://cdn.example/live.m3u8")
    %{collector: collector} = :sys.get_state(Server).viewers[id]

    for {thumbnail, index} <- Enum.with_index(thumbnails), index not in 140..144 do
      Collector.record(collector, {:video_frame_observed, thumbnail, index * 33_000_000})
    end

    assert {:ok, %{metrics: %{frame_sequence: %{video: %{missing: %{total_count: 5}}}}}} =
             Server.stop_viewer(id)
  end

  defp start_file_streamer(method) do
    {:ok, _streamer} =
      Server.start_streamer(%{"file" => "clip.mp4", "method" => method}, "rtmp://127.0.0.1:1/x")

    on_exit(fn -> Server.stop_streamer() end)
  end

  defp describe_sent_frames(count) do
    thumbnails = for _frame <- 1..count, do: :rand.bytes(9216)

    for {thumbnail, index} <- Enum.with_index(thumbnails) do
      send(Server, {:video_frame_described, index, thumbnail})
    end

    send(Server, {:video_frame_sent, count - 1, 0})
    thumbnails
  end

  defp held_indexes(track) do
    for {index, _descriptor} <- :sys.get_state(Server).streamer.fingerprint.held[track], do: index
  end
end
