defmodule StreamDoctor.Streamer.Pipeline do
  @moduledoc """
  Streams an input via RTMP, or writes it to an MP4 file as fast as it encodes.

  Options:
  * `:input`
  * `:rtmp_url` or `:path`
  * `:on_live` - pid that gets:
    * `{:streamer_connected, pipeline_pid, at_ms}` once the ingest accepts the publish
    * `{:streamer_live, pipeline_pid}` once the first video frame reaches the sink
    * `{:video_frame_sent, frame_number, at_ms}` for each video frame
  """

  use Membrane.Pipeline

  require Membrane.Pad

  alias Membrane.Pad
  alias StreamDoctor.Streamer.Output.{MP4, RTMP}
  alias StreamDoctor.Streamer.{Input, Processing}

  @file_kinds %{Membrane.AAC => :audio, Membrane.H264 => :video, Membrane.H265 => :video}

  @spec start_link(keyword()) :: Membrane.Pipeline.on_start()
  def start_link(opts) do
    Membrane.Pipeline.start_link(__MODULE__, opts)
  end

  @impl true
  def handle_init(_ctx, opts) do
    state = %{
      rtmp_url: Keyword.get(opts, :rtmp_url),
      path: Keyword.get(opts, :path),
      on_live: Keyword.get(opts, :on_live),
      awaiting_tracks: nil
    }

    case Keyword.fetch!(opts, :input) do
      {:synthetic, config} ->
        config |> Input.Synthetic.tracks() |> stream(config, state)

      {:file, path} ->
        {[spec: Input.File.spec(path)], state}
    end
  end

  @impl true
  def handle_child_notification({:new_tracks, tracks}, :demuxer, _ctx, %{path: nil} = state) do
    tracks |> Input.File.tracks() |> stream(%{}, state)
  end

  @impl true
  def handle_child_notification({:new_tracks, tracks}, :demuxer, _ctx, state) do
    case unwritable_tracks(tracks) do
      nil -> tracks |> Input.File.tracks() |> stream(%{}, state)
      reason -> {[terminate: {:shutdown, reason}], state}
    end
  end

  @impl true
  def handle_child_notification(_notification, _child, _ctx, state) do
    {[], state}
  end

  @impl true
  def handle_child_setup_completed(:rtmp_sink, _ctx, state) do
    if state.on_live do
      send(state.on_live, {:streamer_connected, self(), StreamDoctor.Metric.now_ms()})
    end

    {[], state}
  end

  @impl true
  def handle_child_setup_completed(_child, _ctx, state) do
    {[], state}
  end

  @impl true
  def handle_element_start_of_stream(:rtmp_sink, Pad.ref(:video, _id), _ctx, state) do
    if state.on_live, do: send(state.on_live, {:streamer_live, self()})
    {[], state}
  end

  @impl true
  def handle_element_start_of_stream(_child, _pad, _ctx, state) do
    {[], state}
  end

  @impl true
  def handle_element_end_of_stream(:rtmp_sink, Pad.ref(kind, _id), _ctx, state) do
    awaiting_tracks = MapSet.delete(state.awaiting_tracks, kind)

    if MapSet.size(awaiting_tracks) == 0 do
      {[terminate: :normal], state}
    else
      {[], %{state | awaiting_tracks: awaiting_tracks}}
    end
  end

  @impl true
  def handle_element_end_of_stream(:file_sink, _pad, _ctx, state) do
    {[terminate: :normal], state}
  end

  @impl true
  def handle_element_end_of_stream(_child, _pad, _ctx, state) do
    {[], state}
  end

  defp stream(track_builders, config, state) do
    spec = track_builders |> Processing.tracks(config) |> link(state)

    {[spec: spec], %{state | awaiting_tracks: track_builders |> Map.keys() |> MapSet.new()}}
  end

  defp unwritable_tracks(tracks) do
    kinds = Enum.map(tracks, fn {_id, %format{}} -> Map.get(@file_kinds, format) end)

    cond do
      nil in kinds -> "the file has a track that is not H264 or H265 video or AAC audio"
      kinds != Enum.uniq(kinds) -> "the file has more than one video or audio track"
      true -> nil
    end
  end

  defp link(tracks, %{path: path}) when is_binary(path), do: MP4.link(tracks, path)
  defp link(tracks, state), do: RTMP.link(tracks, state.rtmp_url, state.on_live)
end
