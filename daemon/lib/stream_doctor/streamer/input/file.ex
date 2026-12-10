defmodule StreamDoctor.Streamer.Input.File do
  @moduledoc """
  Reads an MP4 file and decodes its tracks to raw video and audio, or passes them on as encoded.
  """

  import Membrane.ChildrenSpec

  require Logger
  require Membrane.Pad

  alias Membrane.{AAC, H264, H265, MP4, Pad, RawAudio, RawVideo, Transcoder}
  alias StreamDoctor.BufferTap
  alias StreamDoctor.Probe.Audio.Describer
  alias StreamDoctor.Probe.Video.FrameMatcher
  alias StreamDoctor.Streamer.Output.RTMP

  @raw_video_frames_autodemand_size 3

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
  @spec passthrough([{term(), struct()}], pid() | nil) ::
          {%{optional(RTMP.kind()) => Membrane.ChildrenSpec.t()}, [Membrane.ChildrenSpec.t()]}
  def passthrough(tracks, notify) do
    builders = collect(tracks, &passthrough_track/3)

    describe =
      for {kind, describe} <- [video: &describe_video/1, audio: &describe_audio/1],
          builders[kind],
          do: describe.(notify)

    {builders, describe}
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
    |> decode_audio(:track)
  end

  defp decode_audio(builder, name) do
    builder
    |> child({:aac_parser, name}, AAC.Parser)
    |> child({:audio_decoder, name}, %Transcoder{output_stream_format: RawAudio})
    |> child({:audio_converter, name}, %Membrane.FFmpeg.SWResample.Converter{
      output_stream_format: %RawAudio{sample_format: :s16le, channels: 1, sample_rate: 48_000}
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

  defp describe_video(notify) do
    get_child(:video_tee)
    |> via_out(Pad.ref(:output, :decoded))
    |> child(:video_decoder, %Transcoder{output_stream_format: RawVideo})
    |> via_in(:input, auto_demand_size: @raw_video_frames_autodemand_size)
    |> child(:video_description_tap, description_tap(notify))
    |> child(:video_discard, Membrane.Fake.Sink)
  end

  defp describe_audio(notify) do
    get_child(:audio_tee)
    |> via_out(Pad.ref(:output, :decoded))
    |> decode_audio(:described)
    |> child(:audio_describer, %Describer{notify: notify})
  end

  defp description_tap(notify) do
    %BufferTap{
      on_buffer: fn buffer, %{index: index, stream_format: %RawVideo{width: w, height: h}} ->
        send(notify, {:video_frame_described, index, FrameMatcher.describe(buffer.payload, w, h)})
      end
    }
  end
end
