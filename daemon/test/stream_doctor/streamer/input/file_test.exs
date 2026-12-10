defmodule StreamDoctor.Streamer.Input.FileTest do
  use ExUnit.Case, async: true

  import Membrane.ChildrenSpec
  import Membrane.Testing.Assertions

  require Membrane.Pad

  alias Membrane.{AAC, H264, H265, Pad, Testing}
  alias StreamDoctor.Streamer.Input.File

  @fixture Path.expand("../../../fixtures/media/bframes.mp4", __DIR__)

  defmodule PayloadSink do
    use Membrane.Sink

    def_input_pad :input, accepted_format: _any
    def_options pid: [spec: pid()], tag: [spec: term()]

    @impl true
    def handle_init(_ctx, opts), do: {[], Map.from_struct(opts)}

    @impl true
    def handle_buffer(:input, buffer, _ctx, state) do
      send(state.pid, {:payload, state.tag, buffer.payload})
      {[], state}
    end

    @impl true
    def handle_end_of_stream(:input, _ctx, state) do
      send(state.pid, {:end_of_stream, state.tag})
      {[], state}
    end
  end

  defp run(builders_for) do
    pid = Testing.Pipeline.start_link_supervised!(spec: File.spec(@fixture))
    assert_pipeline_notified(pid, :demuxer, {:new_tracks, tracks})
    Testing.Pipeline.execute_actions(pid, spec: builders_for.(tracks))
  end

  defp sinks(builders, tag) do
    for {kind, builder} <- builders do
      child(builder, {:sink, kind}, %PayloadSink{pid: self(), tag: {tag, kind}})
    end
  end

  defp payloads(tag) do
    receive do
      {:payload, ^tag, payload} -> [payload | payloads(tag)]
      {:end_of_stream, ^tag} -> []
    end
  end

  test "an audio and a video track each become a builder of their kind" do
    assert %{video: _video, audio: _audio} = File.tracks([{1, %H264{}}, {2, %AAC{}}])
  end

  test "a second track of the same kind is refused instead of silently dropped" do
    assert_raise RuntimeError, ~r/one audio track/, fn ->
      File.tracks([{1, %H264{}}, {2, %AAC{}}, {3, %AAC{}}])
    end
  end

  test "H.265 is refused when passed through, with the way out" do
    assert_raise RuntimeError, ~r/H\.265 cannot be sent unchanged.*method: markers/, fn ->
      File.passthrough([{1, %H265{}}], self())
    end
  end

  test "passthrough delivers the demuxed frames unchanged and describes each video frame" do
    run(fn tracks ->
      for {id, format} <- tracks do
        kind = if match?(%H264{}, format), do: :video, else: :audio

        get_child(:demuxer)
        |> via_out(Pad.ref(:output, id))
        |> child({:reference, kind}, %PayloadSink{pid: self(), tag: {:reference, kind}})
      end
    end)

    reference = for kind <- [:video, :audio], into: %{}, do: {kind, payloads({:reference, kind})}

    run(fn tracks ->
      {builders, describe} = File.passthrough(tracks, self())
      sinks(builders, :sent) ++ describe
    end)

    assert payloads({:sent, :video}) == reference.video
    assert payloads({:sent, :audio}) == reference.audio

    frames = length(reference.video)

    for index <- 0..(frames - 1) do
      assert_receive {:video_frame_described, ^index, wide}, 5_000
      assert byte_size(wide) == 128 * 72
    end

    refute_receive {:video_frame_described, _, _}, 500

    symbols = described_audio_symbols()
    assert Enum.map(symbols, &elem(&1, 0)) == Enum.to_list(0..(length(symbols) - 1))
    assert symbols |> Enum.map(&byte_size(elem(&1, 1))) |> Enum.uniq() |> length() == 1
    assert length(symbols) in 45..55
  end

  test "the described audio symbols are as many on every run" do
    counts =
      for _run <- 1..2 do
        run(fn tracks ->
          {builders, describe} = File.passthrough(tracks, self())
          sinks(builders, :sent) ++ describe
        end)

        assert_receive {:end_of_stream, {:sent, :audio}}, 5_000
        length(described_audio_symbols())
      end

    assert [count, count] = counts
  end

  defp described_audio_symbols do
    receive do
      {:audio_symbol_described, index, descriptor} ->
        [{index, descriptor} | described_audio_symbols()]
    after
      500 -> []
    end
  end
end
