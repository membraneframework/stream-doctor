defmodule StreamDoctor.Streamer.PipelineTest do
  use ExUnit.Case, async: true

  import Membrane.ChildrenSpec
  import Membrane.Testing.Assertions

  alias Membrane.Testing
  alias StreamDoctor.OptionsParser
  alias StreamDoctor.Streamer.{Input, Processing}

  defp start(settings) do
    {:ok, %{source: {:synthetic, config}}} = OptionsParser.Input.parse(%{"synthetic" => settings})

    spec =
      config
      |> Input.Synthetic.tracks()
      |> Processing.tracks(config)
      |> Enum.map(fn {kind, builder} -> child(builder, {:sink, kind}, Testing.Sink) end)

    pid = Testing.Pipeline.start_link_supervised!(spec: spec)
    on_exit(fn -> Testing.Pipeline.terminate(pid) end)
    pid
  end

  defp video_encoder(settings) do
    {:ok, %{source: {:synthetic, config}}} =
      OptionsParser.Input.parse(%{"synthetic" => %{"video" => settings}})

    %{video: %Membrane.ChildrenSpec.Builder{children: children}} =
      config |> Input.Synthetic.tracks() |> Processing.tracks(config)

    Enum.find_value(children, fn {name, struct, _opts} -> name == :encoder && struct end)
  end

  test "video settings reach the encoder, with the bitrate rounded to whole kbit/s" do
    assert %{crf: 18, gop_size: 15, ffmpeg_params: %{"x264-params" => "bitrate=2"}} =
             video_encoder(%{"crf" => 18, "gop_size" => 15, "bitrate" => 1_500})

    assert %{ffmpeg_params: %{"x264-params" => "bitrate=400"}} =
             video_encoder(%{"bitrate" => 400_000})

    assert %{ffmpeg_params: params} = video_encoder(%{})
    assert params == %{}
  end

  test "the encoder keeps its low-latency defaults until the settings say otherwise" do
    assert %{preset: :veryfast, tune: :zerolatency} = video_encoder(%{})

    assert %{preset: :slow, tune: :film} =
             video_encoder(%{"preset" => "slow", "tune" => "film"})
  end

  test "a synthetic input reaches the sink as encoded video and audio" do
    pid = start(%{"video" => %{"width" => 320, "height" => 240}})

    assert_sink_stream_format(pid, {:sink, :video}, %Membrane.H264{}, 15_000)
    assert_sink_stream_format(pid, {:sink, :audio}, %Membrane.AAC{}, 15_000)
  end

  test "a duration ends both tracks" do
    pid = start(%{"duration" => 1, "video" => %{"width" => 320, "height" => 240}})

    assert_end_of_stream(pid, {:sink, :video}, :input, 15_000)
    assert_end_of_stream(pid, {:sink, :audio}, :input, 15_000)
  end
end
