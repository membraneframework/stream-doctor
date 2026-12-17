defmodule StreamDoctor.Metric.ContentTest do
  use ExUnit.Case, async: true

  import Membrane.ChildrenSpec
  import Membrane.Testing.Assertions

  alias Membrane.{AAC, Buffer, H264, RawAudio, RawVideo, Testing}
  alias StreamDoctor.{BufferTap, Collector, Metric}
  alias StreamDoctor.Probe.Video.Bar
  alias StreamDoctor.Streamer.Input.Synthetic.VideoSource

  defp sine(ms, sample_rate) do
    for n <- 1..div(ms * sample_rate, 1000), into: <<>> do
      <<round(3000 * :math.sin(2 * :math.pi() * 440 * n / sample_rate))::signed-little-16>>
    end
  end

  defp listen(pcm, sample_rate, marker \\ []) do
    {:ok, collector} = Collector.start_link([{Metric.Content, []}])
    format = %RawAudio{sample_format: :s16le, channels: 1, sample_rate: sample_rate}

    buffers =
      for offset <- 0..(byte_size(pcm) - 1)//2048 do
        payload = binary_part(pcm, offset, min(2048, byte_size(pcm) - offset))
        %Buffer{payload: payload, pts: div(div(offset, 2) * Membrane.Time.second(), sample_rate)}
      end

    spec =
      [child(:source, %Testing.Source{output: buffers, stream_format: format})]
      |> Enum.concat(marker)
      |> Enum.reduce(&child(&2, &1))
      |> child(:encoder, AAC.FDK.Encoder)
      |> child(:parser, %AAC.Parser{out_encapsulation: :ADTS})
      |> child(:decoder, AAC.FDK.Decoder)
      |> child(:converter, %Membrane.FFmpeg.SWResample.Converter{
        output_stream_format: %{format | sample_rate: 48_000}
      })
      |> child(:tap, %BufferTap{
        on_buffer: fn %{payload: pcm, pts: pts}, _info ->
          Collector.record(collector, {:audio_samples_received, Metric.Content.silent?(pcm), pts})
        end
      })
      |> child(:sink, Testing.Sink)

    pid = Testing.Pipeline.start_link_supervised!(spec: spec)
    assert_end_of_stream(pid, :sink, :input, 30_000)
    Testing.Pipeline.terminate(pid)

    Collector.report(collector).content
  end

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

  defp marked(pictures, width, height) do
    bar = Bar.new(width, height)
    for {picture, number} <- Enum.with_index(pictures), do: Bar.encode(bar, picture, number)
  end

  defp watch(frames, width, height, fps, kbps) do
    {:ok, collector} = Collector.start_link([{Metric.Content, []}])

    buffers =
      for {frame, number} <- Enum.with_index(frames) do
        %Buffer{payload: frame, pts: div(number * Membrane.Time.second(), fps)}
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
      |> child(:tap, %BufferTap{
        on_buffer: fn %{payload: frame, pts: pts}, %{stream_format: %RawVideo{} = format} ->
          black? = StreamDoctor.Native.video_black?(frame, format.width, format.height)
          Collector.record(collector, {:video_picture_received, black?, pts})
        end
      })
      |> child(:sink, Testing.Sink)

    pid = Testing.Pipeline.start_link_supervised!(spec: spec)
    assert_end_of_stream(pid, :sink, :input, 30_000)
    Testing.Pipeline.terminate(pid)

    Collector.report(collector).content.video.black
  end

  defp black_between_moving_pictures do
    moving = moving_pictures(20, 640, 360)
    black = :binary.copy(<<16>>, 640 * 360) <> :binary.copy(<<128>>, 320 * 360)
    {black, Enum.take(moving, 10) ++ List.duplicate(black, 10) ++ Enum.drop(moving, 10)}
  end

  test "the marker tones are not silence" do
    silence = :binary.copy(<<0, 0>>, 2 * 48_000)

    assert %{status: :measured, audio: %{silence: %{duration_ms: %{total: 0}, events: []}}} =
             listen(silence, 48_000, [StreamDoctor.Probe.Audio.MarkerEncoder])
  end

  test "half a second without sound is silence, at any sample rate" do
    for sample_rate <- [48_000, 44_100, 32_000] do
      gap = :binary.copy(<<0, 0>>, div(sample_rate, 2))
      pcm = sine(2000, sample_rate) <> gap <> sine(2000, sample_rate)

      assert %{duration_ms: %{total: ms, max: ms}, events: [%{start_ms: from, duration_ms: ms}]} =
               listen(pcm, sample_rate).audio.silence

      assert_in_delta ms, 500, 60
      assert_in_delta from, 2000, 80
    end
  end

  test "black frames that lost the bar are black" do
    {black, pictures} = black_between_moving_pictures()
    frames = marked(pictures, 640, 360)
    frames = Enum.take(frames, 10) ++ List.duplicate(black, 10) ++ Enum.drop(frames, 20)

    assert watch(frames, 640, 360, 30, 500) == %{
             duration_ms: %{min: 334, max: 334, median: 334, avg: 334.0, std_dev: 0.0, total: 334},
             events: [%{start_ms: 333, duration_ms: 334}]
           }
  end

  test "black pictures sent with the bar are not black, whatever their frame number" do
    {_black, pictures} = black_between_moving_pictures()

    assert watch(marked(pictures, 640, 360), 640, 360, 30, 500) == %{
             duration_ms: %{min: nil, max: nil, median: nil, avg: nil, std_dev: nil, total: 0},
             events: []
           }
  end
end
