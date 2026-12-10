defmodule StreamDoctor.Viewer.AccessUnitAlignerTest do
  use ExUnit.Case, async: true

  import Membrane.ChildrenSpec
  import Membrane.Testing.Assertions

  alias Membrane.{Buffer, H264, RemoteStream, Testing}
  alias StreamDoctor.Viewer.AccessUnitAligner

  @fixture "test/fixtures/hls/frames.h264"
  @frame_duration Membrane.Time.milliseconds(33)

  test "every parsed frame carries the pts of the buffer it arrived in" do
    buffers =
      @fixture
      |> File.read!()
      |> access_units()
      |> Enum.with_index()
      |> Enum.map(fn {payload, index} ->
        pts = index * @frame_duration
        %Buffer{payload: payload, pts: pts, dts: pts}
      end)

    spec =
      child(:source, %Testing.Source{
        output: buffers,
        stream_format: %RemoteStream{content_format: H264}
      })
      |> child(:aligner, AccessUnitAligner)
      |> child(:parser, %H264.Parser{output_alignment: :au, output_stream_structure: :annexb})
      |> child(:sink, Testing.Sink)

    pipeline = Testing.Pipeline.start_link_supervised!(spec: spec)

    for %Buffer{pts: pts} <- buffers do
      assert_sink_buffer(pipeline, :sink, %Buffer{pts: ^pts})
    end

    assert_end_of_stream(pipeline, :sink)
    Testing.Pipeline.terminate(pipeline)
  end

  defp access_units(stream) do
    ~r/(?<!\x00)(?=\x00\x00\x00?\x01)/
    |> Regex.split(stream, trim: true)
    |> Enum.chunk_while(
      [],
      fn nalu, acc ->
        if nalu_type(nalu) in [1, 5],
          do: {:cont, IO.iodata_to_binary(Enum.reverse([nalu | acc])), []},
          else: {:cont, [nalu | acc]}
      end,
      fn [] -> {:cont, []} end
    )
  end

  defp nalu_type(<<0, 0, 1, _forbidden::3, type::5, _rest::binary>>), do: type
  defp nalu_type(<<0, 0, 0, 1, _forbidden::3, type::5, _rest::binary>>), do: type
end
