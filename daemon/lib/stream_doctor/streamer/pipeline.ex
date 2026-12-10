defmodule StreamDoctor.Streamer.Pipeline do
  @moduledoc """
  Streams an input via RTMP.

  Options:
  * `:input`
  * `:rtmp_url`
  * `:on_live` - pid that gets:
    * `{:streamer_connected, pipeline_pid, at_ms}` once the ingest accepts the publish
    * `{:streamer_live, pipeline_pid}` once the first video frame reaches the sink
    * `{:video_frame_sent, frame_number, at_ms}` for each video frame
    * `{:video_frame_described, index, wide}` for each video frame, with method `:fingerprint`
    * `{:audio_sent, pts}` for each audio buffer
    * `{:audio_symbol_described, index, descriptor}` for each audio symbol, with method `:fingerprint`
  """

  use Membrane.Pipeline

  require Membrane.Pad

  alias Membrane.Pad
  alias StreamDoctor.Streamer.Output.RTMP
  alias StreamDoctor.Streamer.{Input, Processing}

  @spec start_link(keyword()) :: Membrane.Pipeline.on_start()
  def start_link(opts) do
    Membrane.Pipeline.start_link(__MODULE__, opts)
  end

  @impl true
  def handle_init(_ctx, opts) do
    %{source: source, method: method} = Keyword.fetch!(opts, :input)

    state = %{
      rtmp_url: Keyword.fetch!(opts, :rtmp_url),
      on_live: Keyword.get(opts, :on_live),
      method: method,
      awaiting_tracks: nil
    }

    case source do
      {:synthetic, config} ->
        config |> Input.Synthetic.tracks() |> stream(config, state)

      {:file, path} ->
        {[spec: Input.File.spec(path)], state}
    end
  end

  @impl true
  def handle_child_notification(
        {:new_tracks, tracks},
        :demuxer,
        _ctx,
        %{method: :fingerprint} = state
      ) do
    {builders, describe} = Input.File.passthrough(tracks, state.on_live)
    link(builders, describe, state)
  end

  @impl true
  def handle_child_notification({:new_tracks, tracks}, :demuxer, _ctx, state) do
    tracks |> Input.File.tracks() |> stream(%{}, state)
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
  def handle_element_end_of_stream(_child, _pad, _ctx, state) do
    {[], state}
  end

  defp stream(track_builders, config, state) do
    track_builders |> Processing.tracks(config) |> link([], state)
  end

  defp link(track_builders, extra_spec, state) do
    spec = RTMP.link(track_builders, state.rtmp_url, state.on_live) ++ extra_spec

    {[spec: spec], %{state | awaiting_tracks: track_builders |> Map.keys() |> MapSet.new()}}
  end
end
