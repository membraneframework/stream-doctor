defmodule StreamDoctor.Metric.FrameSequence do
  @moduledoc """
  Reports what happened to each track's sequence of decoded marker numbers, under `video` and `audio`, in three groups:

    * `reordered` - the numbers that arrived in the wrong order, as permutations with how deep each went
    * `missing` - the numbers that never arrived, as runs of `count` numbers from `frame`
    * `duplicated` - the numbers that arrived more than once, with how many extra times each did

  For example, if the viewer saw video frames 110, 112, 111, 113, 113, 117 the `video` report would be:
      %{
        reordered: %{total_frame_count: 1, max_depth: 1, events: [%{frames: [112, 111, 113], depth: 1}]},
        missing: %{total_frame_count: 3, max_in_a_row: 3, events: [%{frame: 114, count: 3}]},
        duplicated: %{total_frame_count: 1, max_repeated: 1, events: [%{frame: 113, count: 1}]}
      }
  """

  @behaviour StreamDoctor.Metric

  alias StreamDoctor.Metric
  alias StreamDoctor.Probe.Audio.Tone
  alias StreamDoctor.Probe.Video.Bar

  # How far the infrastructure may displace a frame before it counts as loss, not reordering.
  @reorder_depth 16
  @settle_lag 2 * @reorder_depth

  @evidence 10

  @impl true
  def name do
    :frame_sequence
  end

  @impl true
  def new(_opts) do
    %{video: new_track(Bar.max_frame()), audio: new_track(Tone.max_symbol()), method: :markers}
  end

  @impl true
  def record({:video_frame_received, frame_number, _pts}, state) do
    Map.update!(state, :video, &see_number(&1, frame_number))
  end

  @impl true
  def record({:audio_symbol_received, symbol_number, _pts}, state) do
    Map.update!(state, :audio, &see_number(&1, symbol_number))
  end

  @impl true
  def record({:video_numbering, method, _references}, state) do
    %{state | method: method}
  end

  @impl true
  def record(_event, state) do
    state
  end

  @impl true
  def report(state) do
    seen? = state.video.previous != nil or state.audio.previous != nil

    %{
      status: if(seen?, do: :measured, else: :waiting),
      method: state.method,
      video: track_report(state.video),
      audio: track_report(state.audio)
    }
  end

  defp new_track(max) do
    %{
      max: max,
      previous: nil,
      highest: nil,
      join: nil,
      open_permutation: nil,
      seen: MapSet.new(),
      reordered: %{total_frame_count: 0, max_depth: 0, events: []},
      missing: %{total_frame_count: 0, max_in_a_row: 0, events: []},
      duplicated: %{total_frame_count: 0, max_repeated: 0, events: []}
    }
  end

  defp see_number(track, wrapped_number) do
    number = Metric.unwrap(wrapped_number, track.previous, track.max)

    track
    |> count_descent(number)
    |> count_missing_and_duplicated(number)
    |> collect_permutations(number)
    |> advance_cursors(number)
  end

  defp track_report(%{previous: nil}) do
    %{
      reordered: %{total_frame_count: nil, max_depth: nil, events: nil},
      missing: %{total_frame_count: nil, max_in_a_row: nil, events: nil},
      duplicated: %{total_frame_count: nil, max_repeated: nil, events: nil}
    }
  end

  defp track_report(track) do
    %{
      reordered: %{track.reordered | events: reorderings_so_far(track)},
      missing: settle(track, track.highest).missing,
      duplicated: track.duplicated
    }
  end

  defp count_descent(%{previous: previous} = track, number)
       when previous != nil and number < previous do
    %{track | reordered: record_descent(track.reordered, previous - number)}
  end

  defp count_descent(track, _number) do
    track
  end

  defp record_descent(reordered, depth) do
    %{
      reordered
      | total_frame_count: reordered.total_frame_count + 1,
        max_depth: max(depth, reordered.max_depth)
    }
  end

  defp count_missing_and_duplicated(%{join: join} = track, number)
       when join == nil or (number < join and join - number <= @settle_lag) do
    mark_seen(%{track | join: number}, number)
  end

  defp count_missing_and_duplicated(%{highest: highest} = track, number)
       when number > highest do
    track
    |> settle(horizon(number))
    |> mark_seen(number)
  end

  defp count_missing_and_duplicated(track, number) do
    if settled?(track, number), do: duplicate(track, number), else: mark_seen(track, number)
  end

  defp settled?(track, number) do
    MapSet.member?(track.seen, number) or number <= horizon(track.highest)
  end

  defp mark_seen(track, number) do
    %{track | seen: MapSet.put(track.seen, number)}
  end

  defp horizon(number), do: number - @settle_lag

  defp settle(track, horizon) do
    track.join
    |> max(horizon(track.highest) + 1)
    |> Range.new(horizon, 1)
    |> Enum.reject(&MapSet.member?(track.seen, &1))
    |> Enum.reduce(track, fn lost, acc -> %{acc | missing: record_loss(acc.missing, lost)} end)
    |> forget_settled(horizon)
  end

  defp forget_settled(track, horizon) do
    %{track | seen: MapSet.filter(track.seen, &(&1 > horizon))}
  end

  defp record_loss(missing, number) do
    events = extend_run(missing.events, number, &(&1.frame + &1.count))

    %{
      missing
      | total_frame_count: missing.total_frame_count + 1,
        max_in_a_row: max(missing.max_in_a_row, List.last(events).count),
        events: events
    }
  end

  defp duplicate(track, number) do
    %{track | duplicated: record_repeat(track.duplicated, number)}
  end

  defp record_repeat(duplicated, number) do
    events = extend_run(duplicated.events, number, & &1.frame)

    %{
      duplicated
      | total_frame_count: duplicated.total_frame_count + 1,
        max_repeated: max(duplicated.max_repeated, List.last(events).count),
        events: events
    }
  end

  defp extend_run(events, number, continued_by) do
    run = List.last(events)

    if run != nil and continued_by.(run) == number,
      do: List.replace_at(events, -1, %{run | count: run.count + 1}),
      else: keep_last(events, %{frame: number, count: 1})
  end

  defp collect_permutations(%{open_permutation: open, highest: highest} = track, number)
       when open != nil and number > highest do
    close_permutation(track, number)
  end

  defp collect_permutations(%{open_permutation: nil, highest: highest} = track, number)
       when highest != nil and number < highest do
    open_permutation(track, number)
  end

  defp collect_permutations(%{open_permutation: open} = track, number) when open != nil do
    %{track | open_permutation: [number | open]}
  end

  defp collect_permutations(track, _number) do
    track
  end

  # Entries go in newest first and are reversed when the permutation closes.
  defp open_permutation(track, number) do
    %{track | open_permutation: [number, track.highest]}
  end

  defp close_permutation(%{open_permutation: open} = track, number) do
    %{
      track
      | open_permutation: nil,
        reordered: record_permutation(track.reordered, Enum.reverse([number | open]))
    }
  end

  defp record_permutation(reordered, permutation) do
    %{reordered | events: keep_last(reordered.events, reordering(permutation))}
  end

  defp reorderings_so_far(%{open_permutation: nil} = track) do
    track.reordered.events
  end

  defp reorderings_so_far(track) do
    keep_last(track.reordered.events, reordering(Enum.reverse(track.open_permutation)))
  end

  defp reordering(permutation) do
    depth =
      permutation
      |> Enum.chunk_every(2, 1, :discard)
      |> Enum.map(fn [earlier, later] -> earlier - later end)
      |> Enum.max()

    %{frames: permutation, depth: depth}
  end

  defp advance_cursors(track, number) do
    %{track | previous: number, highest: max(number, track.highest || number)}
  end

  defp keep_last(kept, entry), do: Enum.take(kept ++ [entry], -@evidence)
end
