defmodule StreamDoctor.Streamer.Input.File do
  @moduledoc """
  Reads an MP4 file and decodes its tracks to raw video and audio, or passes them on as encoded.
  """

  import Membrane.ChildrenSpec

  require Logger
  require Membrane.Pad

  alias Membrane.{AAC, H264, H265, MP4, Pad, RawAudio, RawVideo, Transcoder}
  alias StreamDoctor.BufferTap
  alias StreamDoctor.Probe.Fingerprint.Audio
  alias StreamDoctor.Probe.Fingerprint.Video
  alias StreamDoctor.Streamer.Output.RTMP

  @raw_video_frames_autodemand_size 3
  @raw_audio_format %RawAudio{sample_format: :s16le, channels: 1, sample_rate: 48_000}

  @spec spec(String.t()) :: Membrane.ChildrenSpec.t()
  def spec(path) do
    child(:file_source, %Membrane.File.Source{location: path, seekable?: true})
    |> child(:demuxer, %MP4.Demuxer.ISOM{optimize_for_non_fast_start?: true})
  end

  @spec tracks([{term(), struct()}]) :: %{optional(RTMP.kind()) => Membrane.ChildrenSpec.t()}
  def tracks(tracks), do: collect(tracks, &track/3)

  @doc """
  Builders that leave the encoded tracks as they are, and the spec that decodes a copy of the
  video and audio to describe them to `notify`.
  """
  @spec passthrough([{term(), struct()}], pid()) ::
          {%{optional(RTMP.kind()) => Membrane.ChildrenSpec.t()}, [Membrane.ChildrenSpec.t()]}
  def passthrough(tracks, notify) do
    builders = collect(tracks, &passthrough_track/3)
    {builders, descriptions(builders, notify)}
  end

  defp descriptions(builders, notify) do
    for kind <- [:video, :audio], Map.has_key?(builders, kind), do: describe(kind, notify)
  end

  defp collect(tracks, track_fun) do
    Enum.reduce(tracks, %{}, fn {track_id, format}, builders ->
      put_track(builders, track_id, format, track_fun)
    end)
  end

  defp put_track(builders, track_id, format, track_fun) do
    case kind(format) do
      nil ->
        Logger.warning(
          "skipping a #{inspect(format.__struct__)} track, RTMP carries H264 or H265 video and AAC audio"
        )

        builders

      kind ->
        if Map.has_key?(builders, kind) do
          raise "RTMP carries one #{kind} track, the file has more than one"
        end

        Map.put(builders, kind, track_fun.(kind, track_id, format))
    end
  end

  defp kind(%AAC{}), do: :audio
  defp kind(%H264{}), do: :video
  defp kind(%H265{}), do: :video
  defp kind(_format), do: nil

  defp track(:video, track_id, _format) do
    get_child(:demuxer)
    |> via_out(Pad.ref(:output, track_id))
    |> child(:video_decoder, %Transcoder{output_stream_format: RawVideo})
  end

  defp track(:audio, track_id, _format) do
    get_child(:demuxer)
    |> via_out(Pad.ref(:output, track_id))
    |> child(:aac_parser, AAC.Parser)
    |> child(:audio_decoder, %Transcoder{output_stream_format: RawAudio})
    |> child(:audio_converter, %Membrane.FFmpeg.SWResample.Converter{
      output_stream_format: @raw_audio_format
    })
  end

  defp passthrough_track(:video, _track_id, %H265{}) do
    raise "H.265 cannot be sent unchanged over RTMP, use method: markers to re-encode it as H.264"
  end

  defp passthrough_track(:video, track_id, %H264{}) do
    get_child(:demuxer)
    |> via_out(Pad.ref(:output, track_id))
    |> child(:video_tee, Membrane.Tee.Parallel)
    |> via_out(Pad.ref(:output, :sent))
  end

  defp passthrough_track(:audio, track_id, _format) do
    get_child(:demuxer)
    |> via_out(Pad.ref(:output, track_id))
    |> child(:audio_tee, Membrane.Tee.Parallel)
    |> via_out(Pad.ref(:output, :sent))
    |> child(:aac_parser, %AAC.Parser{out_encapsulation: :none})
  end

  defp describe(:video, notify) do
    get_child(:video_tee)
    |> via_out(Pad.ref(:output, :decoded))
    |> child(:video_decoder, %Transcoder{output_stream_format: RawVideo})
    |> via_in(:input, auto_demand_size: @raw_video_frames_autodemand_size)
    |> child(:video_description_tap, %BufferTap{
      on_buffer: fn buffer, %{index: index, stream_format: %RawVideo{width: w, height: h}} ->
        send(notify, {:video_frame_described, index, Video.describe(buffer.payload, w, h)})
      end
    })
    |> child(:video_discard, Membrane.Fake.Sink)
  end

  defp describe(:audio, notify) do
    describer = Audio.describer()

    get_child(:audio_tee)
    |> via_out(Pad.ref(:output, :decoded))
    |> child(:described_aac_parser, AAC.Parser)
    |> child(:described_audio_decoder, %Transcoder{output_stream_format: RawAudio})
    |> child(:described_audio_converter, %Membrane.FFmpeg.SWResample.Converter{
      output_stream_format: @raw_audio_format
    })
    |> child(:audio_description_tap, %BufferTap{
      on_buffer: fn buffer, _metadata ->
        for {index, descriptor} <- Audio.describe(describer, buffer.payload, buffer.pts) do
          send(notify, {:audio_symbol_described, index, descriptor})
        end
      end
    })
    |> child(:audio_discard, Membrane.Fake.Sink)
  end
end
