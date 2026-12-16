defmodule StreamDoctor.Streamer.FilePipeline do
  @moduledoc """
  Writes a marked synthetic stream to an MP4 file, as fast as it encodes.

  Options:
  * `:synthetic` - the parsed synthetic settings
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
    config = Keyword.fetch!(opts, :synthetic)
    tracks = config |> Input.Synthetic.tracks() |> Processing.tracks(config)

    spec = [
      child(:muxer, %MP4.Muxer.ISOM{fast_start: true})
      |> child(:file_sink, %Membrane.File.Sink{location: Keyword.fetch!(opts, :path)})
      | Enum.map(tracks, &track/1)
    ]

    {[spec: spec], %{}}
  end

  @impl true
  def handle_element_end_of_stream(:file_sink, _pad, _ctx, state) do
    {[terminate: :normal], state}
  end

  @impl true
  def handle_element_end_of_stream(_child, _pad, _ctx, state) do
    {[], state}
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
