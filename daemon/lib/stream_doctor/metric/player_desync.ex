defmodule StreamDoctor.Metric.PlayerDesync do
  @moduledoc """
  `StreamDoctor.Metric.StreamDesync` over the media times at which a player played the markers.
  """

  @behaviour StreamDoctor.Metric

  alias StreamDoctor.Metric.StreamDesync

  @events %{video: :video_frame_received, audio: :audio_symbol_received}

  @impl true
  def name do
    :player_desync
  end

  @impl true
  defdelegate new(opts), to: StreamDesync

  @impl true
  def record({:player_marker_played, track, number, media_time_ms, _at_ms}, state) do
    pts = round(media_time_ms * Membrane.Time.millisecond())
    StreamDesync.record({@events[track], number, pts}, state)
  end

  @impl true
  def record(_event, state) do
    state
  end

  @impl true
  defdelegate report(state), to: StreamDesync
end
