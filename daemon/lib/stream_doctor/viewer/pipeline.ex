defmodule StreamDoctor.Viewer.Pipeline do
  @moduledoc """
  Reads HLS playlist and decodes markers.

  Options: `:url`, `:collector`.
  """

  use Membrane.Pipeline

  alias Membrane.{AAC, H264, HTTPAdaptiveStream, RawAudio, RawVideo}
  alias StreamDoctor.Probe.Fingerprint.Video

  @spec start_link(keyword()) :: Membrane.Pipeline.on_start()
  def start_link(opts) do
    Membrane.Pipeline.start_link(__MODULE__, opts)
  end

  @impl true
  def handle_init(_ctx, opts) do
    state = %{
      collector: Keyword.get(opts, :collector),
      awaiting_tracks: nil
    }

    spec =
      child(:hls_source, %HTTPAdaptiveStream.Source{
        url: Keyword.fetch!(opts, :url),
        live_edge_mode?: true
      })

    {[spec: spec], state}
  end

  @impl true
  def handle_child_notification({:new_tracks, tracks}, :hls_source, _ctx, state) do
    spec = Enum.map(tracks, &track_spec(&1, state))

    awaiting_tracks =
      MapSet.new(tracks, fn
        {:video_output, _format} -> :video
        {:audio_output, _format} -> :audio
      end)

    {[spec: spec], %{state | awaiting_tracks: awaiting_tracks}}
  end

  @impl true
  def handle_child_notification(_notification, _child, _ctx, state) do
    {[], state}
  end

  @impl true
  def handle_element_end_of_stream(child, :input, _ctx, state)
      when child in [:video_marker_decoder, :audio_marker_decoder] do
    kind = if child == :video_marker_decoder, do: :video, else: :audio
    awaiting_tracks = MapSet.delete(state.awaiting_tracks, kind)

    if MapSet.size(awaiting_tracks) == 0 do
      {[terminate: :normal], state}
    else
      {[], %{state | awaiting_tracks: awaiting_tracks}}
    end
  end

  @impl true
  def handle_element_end_of_stream(_child, _pad, _ctx, state) do
    {[], state}
  end

  defp track_spec({:video_output, _format}, state) do
    get_child(:hls_source)
    |> via_out(:video_output)
    |> child(:segment_tap, %StreamDoctor.BufferTap{
      on_buffer: fn buffer, _info -> report_segment(buffer, state.collector) end
    })
    |> child(:video_parser, %H264.Parser{
      output_alignment: :au,
      output_stream_structure: :annexb
    })
    |> child(:video_decoder, Membrane.H264.FFmpeg.Decoder)
    |> child(:video_tap, %StreamDoctor.BufferTap{
      on_buffer: fn buffer, %{stream_format: format} ->
        report_picture(buffer, format, state.collector)
      end
    })
    |> child(:video_marker_decoder, %StreamDoctor.Probe.Video.MarkerDecoder{
      collector: state.collector
    })
  end

  defp track_spec({:audio_output, _format}, state) do
    get_child(:hls_source)
    |> via_out(:audio_output)
    |> child(:audio_parser, %AAC.Parser{out_encapsulation: :ADTS})
    |> child(:audio_decoder, Membrane.AAC.FDK.Decoder)
    |> child(:audio_converter, %Membrane.FFmpeg.SWResample.Converter{
      output_stream_format: %RawAudio{sample_format: :s16le, channels: 1, sample_rate: 48_000}
    })
    |> child(:audio_tap, %StreamDoctor.BufferTap{
      on_buffer: fn buffer, _info -> report_samples(buffer, state.collector) end
    })
    |> child(:audio_marker_decoder, %StreamDoctor.Probe.Audio.MarkerDecoder{
      collector: state.collector
    })
  end

  defp report_segment(%{pts: pts, metadata: %{hls_segment_number: segment}}, collector) do
    StreamDoctor.Collector.record(collector, {:video_chunk_received, segment, pts})
  end

  defp report_picture(buffer, %RawVideo{width: width, height: height}, collector) do
    black? = StreamDoctor.Native.video_black?(buffer.payload, width, height)
    StreamDoctor.Collector.record(collector, {:video_picture_received, black?, buffer.pts})

    if StreamDoctor.Collector.method(collector) == :fingerprint do
      thumbnail = Video.describe(buffer.payload, width, height)
      StreamDoctor.Collector.record(collector, {:video_frame_observed, thumbnail, buffer.pts})
    end
  end

  defp report_samples(buffer, collector) do
    silent? = StreamDoctor.Metric.Content.silent?(buffer.payload)
    StreamDoctor.Collector.record(collector, {:audio_samples_received, silent?, buffer.pts})

    StreamDoctor.Collector.record(
      collector,
      {:audio_samples_observed, buffer.payload, buffer.pts}
    )
  end
end
