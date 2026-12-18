defmodule StreamDoctor.Metric.Desync do
  @moduledoc """
  Measures A/V desync the way a pts-syncing player would see it:

      audio_ahead = (video pts - frame_number * frame duration) - (audio pts - symbol_number * symbol duration)

  Positive result means that audio content is earlier than video.
  """

  @behaviour StreamDoctor.Metric

  alias StreamDoctor.Metric
  alias StreamDoctor.Metric.Distribution
  alias StreamDoctor.Probe.Audio.Tone
  alias StreamDoctor.Probe.Video.Bar

  @evidence 10

  @impl true
  def name do
    :desync
  end

  @impl true
  def new(_opts) do
    %{
      video_first: nil,
      video: nil,
      frame_duration: nil,
      video_offset: nil,
      audio: nil,
      aheads: Distribution.new(),
      samples: [],
      method: :markers
    }
  end

  @impl true
  def record({:video_frame_received, _frame_number, _pts = nil}, state) do
    state
  end

  @impl true
  def record({:video_frame_received, frame_number, pts}, state) do
    frame_number = Metric.unwrap(frame_number, state.video, Bar.max_frame())
    {first_frame_number, first_pts} = state.video_first || {frame_number, pts}

    frame_duration =
      if frame_number > first_frame_number and pts > first_pts,
        do: div(pts - first_pts, frame_number - first_frame_number),
        else: state.frame_duration

    video_offset = frame_duration && pts - frame_number * frame_duration

    %{
      state
      | video_first: {first_frame_number, first_pts},
        video: frame_number,
        frame_duration: frame_duration,
        video_offset: video_offset
    }
  end

  @impl true
  def record({:audio_symbol_received, _symbol_number, _pts = nil}, state) do
    state
  end

  @impl true
  def record(
        {:audio_symbol_received, symbol_number, pts},
        %{video_offset: video_offset} = state
      )
      when video_offset != nil do
    symbol_number =
      case state.audio do
        nil -> unwrap_against_video(symbol_number, pts, video_offset)
        last -> Metric.unwrap(symbol_number, last, Tone.max_symbol())
      end

    ahead_ms = to_ms(round(video_offset - (pts - symbol_number * symbol_duration())))

    %{
      state
      | audio: symbol_number,
        aheads: Distribution.add(state.aheads, ahead_ms),
        samples: Enum.take([ahead_ms | state.samples], @evidence)
    }
  end

  @impl true
  def record({:streamer_method, method, _references}, state) do
    %{state | method: method}
  end

  @impl true
  def record(_event, state) do
    state
  end

  @impl true
  def report(state) do
    %{
      status: if(state.samples == [], do: :waiting, else: :measured),
      method: state.method,
      video_frame_duration_ms: to_ms(state.frame_duration),
      audio_ahead_ms: Distribution.summary_with_recent(state.aheads, Enum.reverse(state.samples))
    }
  end

  defp unwrap_against_video(symbol_number, pts, video_offset) do
    max = Tone.max_symbol()

    k =
      round((pts - video_offset - symbol_number * symbol_duration()) / (max * symbol_duration()))

    symbol_number + k * max
  end

  defp symbol_duration do
    Membrane.Time.milliseconds(Tone.symbol_ms())
  end

  defp to_ms(nil) do
    nil
  end

  defp to_ms(time) do
    Membrane.Time.as_milliseconds(time, :round)
  end
end
