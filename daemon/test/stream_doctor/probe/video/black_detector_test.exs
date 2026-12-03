defmodule StreamDoctor.Probe.Video.BlackDetectorTest do
  use ExUnit.Case, async: true

  import Membrane.ChildrenSpec
  import Membrane.Testing.Assertions

  alias Membrane.{Buffer, H264, RawVideo, Testing}
  alias StreamDoctor.{Collector, Metric}
  alias StreamDoctor.Probe.Video.{Bar, BlackDetector}
  alias StreamDoctor.SenderPipeline.Ingest.Synthetic.VideoSource

  defp moving_pictures(count, width, height) do
    source = %VideoSource{width: width, height: height, framerate: {30, 1}}
    {[], state} = VideoSource.handle_init(nil, source)

    {pictures, _state} =
      Enum.map_reduce(1..count, state, fn _number, state ->
        {[buffer: {:output, buffer}, redemand: :output], state} =
          VideoSource.handle_demand(:output, 1, :buffers, nil, state)

        {buffer.payload, state}
      end)

    pictures
  end

  defp watch(pictures, width, height, fps, kbps) do
    {:ok, collector} = Collector.start_link([{Metric.Content, []}])
    bar = Bar.new(width, height)

    buffers =
      for {picture, number} <- Enum.with_index(pictures) do
        pts = div(number * Membrane.Time.second(), fps)
        %Buffer{payload: Bar.encode(bar, picture, number), pts: pts}
      end

    format = %RawVideo{
      width: width,
      height: height,
      pixel_format: :I420,
      framerate: {fps, 1},
      aligned: true
    }

    spec =
      child(:source, %Testing.Source{output: buffers, stream_format: format})
      |> child(:encoder, %H264.FFmpeg.Encoder{
        preset: :veryfast,
        tune: :zerolatency,
        ffmpeg_params: %{"x264-params" => "bitrate=#{kbps}"}
      })
      |> child(:parser, %H264.Parser{output_alignment: :au, output_stream_structure: :annexb})
      |> child(:decoder, H264.FFmpeg.Decoder)
      |> child(:black_detector, %BlackDetector{collector: collector})
      |> child(:sink, Testing.Sink)

    pid = Testing.Pipeline.start_link_supervised!(spec: spec)
    assert_end_of_stream(pid, :sink, :input, 30_000)
    Testing.Pipeline.terminate(pid)

    Collector.report(collector).content.video.black
  end

  test "black frames are black, whatever their frame number" do
    moving = moving_pictures(20, 640, 360)
    black = :binary.copy(<<16>>, 640 * 360) <> :binary.copy(<<128>>, 320 * 360)
    pictures = Enum.take(moving, 10) ++ List.duplicate(black, 10) ++ Enum.drop(moving, 10)

    assert watch(pictures, 640, 360, 30, 500) == %{
             total_ms: 334,
             max_ms: 334,
             events: [%{start_ms: 333, duration_ms: 334}]
           }
  end
end
