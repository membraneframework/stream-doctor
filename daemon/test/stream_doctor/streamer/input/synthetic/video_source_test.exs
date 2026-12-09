defmodule StreamDoctor.Streamer.Input.Synthetic.VideoSourceTest do
  use ExUnit.Case, async: true

  import Membrane.ChildrenSpec
  import Membrane.Testing.Assertions

  alias Membrane.RawVideo
  alias Membrane.Testing
  alias StreamDoctor.Probe.Video.Bar
  alias StreamDoctor.Streamer.Input.Synthetic.VideoSource

  @width 640
  @height 360

  defp start(opts) do
    spec =
      child(:source, struct!(VideoSource, opts))
      |> child(:marker, StreamDoctor.Probe.Video.MarkerEncoder)
      |> child(:sink, Testing.Sink)

    pid = Testing.Pipeline.start_link_supervised!(spec: spec)
    on_exit(fn -> Testing.Pipeline.terminate(pid) end)
    pid
  end

  defp source_opts(overrides \\ []) do
    Keyword.merge([width: @width, height: @height, framerate: {30, 1}], overrides)
  end

  test "the frame number drawn by the marker survives the generated frames" do
    pid = start(source_opts())
    bar = Bar.new(@width, @height)

    for n <- 0..39 do
      assert_sink_buffer(pid, :sink, buffer)
      assert {:ok, ^n} = Bar.decode(bar, buffer.payload)
    end
  end

  test "the frame number stays correct at a fractional frame rate" do
    pid = start(source_opts(framerate: {30_000, 1001}))
    bar = Bar.new(@width, @height)

    for n <- 0..39 do
      assert_sink_buffer(pid, :sink, buffer)
      assert {:ok, ^n} = Bar.decode(bar, buffer.payload)
    end
  end

  test "the stream format declares the configured size and frame rate" do
    pid = start(source_opts(width: 320, height: 240, framerate: {25, 1}))

    assert_sink_stream_format(pid, :sink, %RawVideo{
      width: 320,
      height: 240,
      pixel_format: :I420,
      framerate: {25, 1},
      aligned: true
    })
  end

  test "every payload is exactly one I420 frame" do
    pid = start(source_opts())
    {:ok, expected} = RawVideo.frame_size(:I420, @width, @height)

    for _n <- 0..9 do
      assert_sink_buffer(pid, :sink, buffer)
      assert byte_size(buffer.payload) == expected
    end
  end

  test "timestamps rise by one frame duration" do
    pid = start(source_opts(framerate: {25, 1}))
    expected = div(Membrane.Time.second(), 25)

    for n <- 0..9 do
      assert_sink_buffer(pid, :sink, buffer)
      assert buffer.pts == n * expected
    end
  end

  test "frames differ from one another so the encoder has motion to work with" do
    pid = start(source_opts())

    payloads =
      for _n <- 0..9 do
        assert_sink_buffer(pid, :sink, buffer)
        buffer.payload
      end

    assert payloads == Enum.uniq(payloads)
  end

  test "the jellyfish keeps moving and stays inside the frame" do
    pid = start(source_opts(width: 192, height: 108))

    payloads =
      for _n <- 0..299 do
        assert_sink_buffer(pid, :sink, buffer)
        assert byte_size(buffer.payload) == 192 * 108 * 3 / 2
        buffer.payload
      end

    assert payloads == Enum.uniq(payloads)
  end

  test "the jellyfish fits a frame taller than it is wide" do
    pid = start(source_opts(width: 320, height: 1440))
    bar = Bar.new(320, 1440)

    for n <- 0..9 do
      assert_sink_buffer(pid, :sink, buffer)
      assert {:ok, ^n} = Bar.decode(bar, buffer.payload)
    end
  end

  test "the smallest resolution the frame-number bar allows still works" do
    pid = start(source_opts(width: 172, height: 12))
    bar = Bar.new(172, 12)

    for n <- 0..9 do
      assert_sink_buffer(pid, :sink, buffer)
      assert {:ok, ^n} = Bar.decode(bar, buffer.payload)
    end
  end

  test "a frame as wide as the jellyfish leaves it nowhere to swim" do
    spec =
      child(:source, struct!(VideoSource, source_opts(width: 2, height: 2)))
      |> child(:sink, Testing.Sink)

    pid = Testing.Pipeline.start_link_supervised!(spec: spec)
    on_exit(fn -> Testing.Pipeline.terminate(pid) end)
    {:ok, expected} = RawVideo.frame_size(:I420, 2, 2)

    for _n <- 0..9 do
      assert_sink_buffer(pid, :sink, buffer)
      assert byte_size(buffer.payload) == expected
    end
  end

  test "a duration ends the stream once it is generated" do
    pid = start(source_opts(duration: Membrane.Time.seconds(1)))

    for _n <- 1..30, do: assert_sink_buffer(pid, :sink, %Membrane.Buffer{})

    assert_end_of_stream(pid, :sink)
  end
end
