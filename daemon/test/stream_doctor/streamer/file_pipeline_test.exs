defmodule StreamDoctor.Streamer.FilePipelineTest do
  use ExUnit.Case, async: true

  import Membrane.Testing.Assertions

  alias Membrane.{AAC, H264, Testing}
  alias StreamDoctor.OptionsParser
  alias StreamDoctor.Streamer.{FilePipeline, Input}

  @synthetic %{"duration" => 2, "video" => %{"width" => 320, "height" => 240}}

  @tag :tmp_dir
  test "writes an MP4 with one H264 and one AAC track and ends normally", %{tmp_dir: dir} do
    path = Path.join(dir, "marked.mp4")

    write(path, %{"synthetic" => @synthetic})

    assert track_formats(path) == [AAC, H264]
  end

  @tag :tmp_dir
  test "marks an MP4 file into one with an H264 and an AAC track", %{tmp_dir: dir} do
    source = Path.join(dir, "source.mp4")
    marked = Path.join(dir, "marked.mp4")
    write(source, %{"synthetic" => @synthetic})

    write(marked, %{"file" => source})

    assert track_formats(marked) == [AAC, H264]
  end

  defp write(path, input) do
    {:ok, parsed} = OptionsParser.Input.parse(input)
    {:ok, _supervisor, pid} = FilePipeline.start_link(input: parsed, path: path)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 30_000
  end

  defp track_formats(path) do
    reader = Testing.Pipeline.start_link_supervised!(spec: Input.File.spec(path))
    assert_pipeline_notified(reader, :demuxer, {:new_tracks, tracks}, 15_000)

    tracks |> Enum.map(fn {_id, format} -> format.__struct__ end) |> Enum.sort()
  end
end
