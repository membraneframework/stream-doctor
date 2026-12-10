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

    assert {:ok, %{metrics: %{frames: %{video: %{missing: %{count: 0}}}}}} = Server.viewer(id)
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

  test "audio descriptions are held until the audio that carries them was sent" do
    {:ok, _streamer} =
      Server.start_streamer(
        %{"file" => "clip.mp4", "method" => "fingerprint"},
        "rtmp://127.0.0.1:1/x"
      )

    on_exit(fn -> Server.stop_streamer() end)

    for {index, bytes} <- Enum.take(AudioSignal.describe(AudioSignal.generate(1)), 3) do
      send(Server, {:audio_symbol_described, index, bytes})
    end

    assert [0, 1, 2] = held_audio_indexes()

    send(Server, {:audio_sent, Membrane.Time.milliseconds(60)})
    assert [2] = held_audio_indexes()

    send(Server, {:audio_sent, Membrane.Time.milliseconds(30)})
    assert [2] = held_audio_indexes()

    send(Server, {:audio_sent, Membrane.Time.milliseconds(90)})
    assert [] = held_audio_indexes()
  end

  test "a viewer joining a fingerprint streamer is numbered from audio described before it" do
    Req.Test.stub(:http, fn conn -> Plug.Conn.send_resp(conn, 404, "") end)

    {:ok, _streamer} =
      Server.start_streamer(
        %{"file" => "clip.mp4", "method" => "fingerprint"},
        "rtmp://127.0.0.1:1/x"
      )

    on_exit(fn -> Server.stop_streamer() end)

    signal = AudioSignal.generate(6)
    descriptors = AudioSignal.describe(signal)
    for {index, bytes} <- descriptors, do: send(Server, {:audio_symbol_described, index, bytes})
    send(Server, {:audio_sent, Membrane.Time.seconds(6)})

    {:ok, %{id: id}} = Server.start_viewer("http://cdn.example/live.m3u8")
    on_exit(fn -> Server.stop_viewer(id) end)

    %{collector: collector} = :sys.get_state(Server).viewers[id]

    for {chunk, index} <- Enum.with_index(AudioSignal.chunks(signal)) do
      pts = div(index * 1024 * Membrane.Time.second(), 48_000)
      Collector.record(collector, {:audio_samples_observed, chunk, pts})
    end

    Collector.record(collector, :video_stream_ended)

    assert {:ok,
            %{metrics: %{frames: %{audio: %{missing: %{count: 0}, duplicated: %{count: 0}}}}}} =
             Server.viewer(id)
  end

  test "audio events do not disturb a streamer sent with markers" do
    {:ok, _streamer} =
      Server.start_streamer(
        %{"file" => "clip.mp4", "method" => "markers"},
        "rtmp://127.0.0.1:1/x"
      )

    on_exit(fn -> Server.stop_streamer() end)

    send(Server, {:audio_symbol_described, 0, :rand.bytes(8)})
    send(Server, {:audio_sent, 0})

    assert %{audio_held: [], audio_sent: nil} = :sys.get_state(Server).streamer
  end

  defp held_audio_indexes do
    for {index, _descriptor} <- :sys.get_state(Server).streamer.audio_held, do: index
  end

  defp held_indexes do
    for {index, _wide} <- :sys.get_state(Server).streamer.held, do: index
  end
end
