defmodule StreamDoctor.Streamer.FilePipelineTest do
  use ExUnit.Case, async: true

  import Membrane.Testing.Assertions

  alias Membrane.{AAC, H264, Testing}
  alias StreamDoctor.OptionsParser
  alias StreamDoctor.Streamer.{FilePipeline, Input}

  @tag :tmp_dir
  test "writes an MP4 with one H264 and one AAC track and ends normally", %{tmp_dir: dir} do
    path = Path.join(dir, "marked.mp4")

    {:ok, {:synthetic, config}} =
      OptionsParser.Input.parse(%{
        "synthetic" => %{"duration" => 2, "video" => %{"width" => 320, "height" => 240}}
      })

    {:ok, _supervisor, pid} = FilePipeline.start_link(synthetic: config, path: path)
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, :normal}, 30_000

    reader = Testing.Pipeline.start_link_supervised!(spec: Input.File.spec(path))
    assert_pipeline_notified(reader, :demuxer, {:new_tracks, tracks}, 15_000)

    assert tracks |> Enum.map(fn {_id, format} -> format.__struct__ end) |> Enum.sort() ==
             [AAC, H264]
  end
end
