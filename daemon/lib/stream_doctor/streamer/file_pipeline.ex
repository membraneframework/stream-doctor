defmodule StreamDoctor.Streamer.FilePipeline do
  @moduledoc """
  Writes a marked synthetic stream, or a marked copy of an MP4 file, to an MP4 file as fast as it
  encodes.

  Options:
  * `:input` - the parsed `{:synthetic, config}` or `{:file, path}`
  * `:path` - where to write the file

  Terminates normally once the file is complete.
  """

  use Membrane.Pipeline

  import Membrane.ChildrenSpec

  require Membrane.Pad

  alias Membrane.{AAC, H264, MP4, Pad}
  alias StreamDoctor.Streamer.{DropPriming, Input, Processing}

  @spec start_link(keyword()) :: Membrane.Pipeline.on_start()
  def start_link(opts) do
    Membrane.Pipeline.start_link(__MODULE__, opts)
  end

  @impl true
  def handle_init(_ctx, opts) do
    state = %{path: Keyword.fetch!(opts, :path)}

    case Keyword.fetch!(opts, :input) do
      {:synthetic, config} ->
        {[spec: config |> Input.Synthetic.tracks() |> Processing.tracks(config) |> write(state)],
         state}

      {:file, path} ->
        {[spec: Input.File.spec(path)], state}
    end
  end

  @impl true
  def handle_child_notification({:new_tracks, tracks}, :demuxer, _ctx, state) do
    {[spec: tracks |> Input.File.tracks() |> Processing.tracks(%{}) |> write(state)], state}
  end

  @impl true
  def handle_child_notification(_notification, _child, _ctx, state) do
    {[], state}
  end

  @impl true
  def handle_element_end_of_stream(:file_sink, _pad, _ctx, state) do
    {[terminate: :normal], state}
  end

  @impl true
  def handle_element_end_of_stream(_child, _pad, _ctx, state) do
    {[], state}
  end

  defp write(track_builders, %{path: path}) do
    [
      child(:muxer, %MP4.Muxer.ISOM{fast_start: true})
      |> child(:file_sink, %Membrane.File.Sink{location: path})
      | Enum.map(track_builders, &track/1)
    ]
  end

  defp track({:video, builder}) do
    builder
    |> child(:video_parser, %H264.Parser{output_stream_structure: :avc1})
    |> via_in(Pad.ref(:input, :video))
    |> get_child(:muxer)
  end

  defp track({:audio, builder}) do
    builder
    |> child(:drop_priming, DropPriming)
    |> child(:audio_parser, %AAC.Parser{out_encapsulation: :none, output_config: :esds})
    |> via_in(Pad.ref(:input, :audio))
    |> get_child(:muxer)
  end
end
