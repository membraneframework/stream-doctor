defmodule StreamDoctor.Streamer.Output.MP4 do
  @moduledoc """
  The MP4 file output of a streamer pipeline.
  """

  import Membrane.ChildrenSpec

  require Membrane.Pad

  alias Membrane.{AAC, H264, MP4, Pad}
  alias StreamDoctor.Streamer.DropPriming
  alias StreamDoctor.Streamer.Output.RTMP

  @spec link(%{optional(RTMP.kind()) => Membrane.ChildrenSpec.t()}, String.t()) ::
          Membrane.ChildrenSpec.t()
  def link(track_builders, path) do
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
