defmodule StreamDoctor.Metric.PlaylistAge do
  @evidence 10

  @moduledoc """
  Measures how long the media playlist goes without listing a new segment, against the target
  duration it declares. The age is counted from when watching began, and stops at `EXT-X-ENDLIST`.

  Returns a report with six fields:
    * `status` - `:waiting` until a second segment appears, `:measured` from then on
    * `target_duration_ms` - the `EXT-X-TARGETDURATION` of the newest playlist read
    * `current_age_ms` - how long ago the newest segment appeared, as of the last reload
    * `age_ms` - the `min`, `max`, `median`, `avg` and `std_dev` age at which every segment appeared
    * `stale` - how many times the age went past one and a half target durations
    * `recent_samples_ms` - the ages at which the #{@evidence} newest segments appeared, oldest first
  """

  @behaviour StreamDoctor.Metric

  alias StreamDoctor.Metric.Distribution

  @impl true
  def name do
    :playlist_age
  end

  @impl true
  def new(_opts) do
    %{
      target_ms: nil,
      newest: nil,
      changed_at: nil,
      age_ms: nil,
      stale: 0,
      stale?: false,
      ended?: false,
      ages: Distribution.new(),
      samples: []
    }
  end

  @impl true
  def record({:playlist_read, _at, _listing}, %{ended?: true} = state) do
    state
  end

  @impl true
  def record({:playlist_read, _at, :ended}, state) do
    %{state | ended?: true}
  end

  @impl true
  def record({:playlist_read, at, {newest, target_ms}}, %{changed_at: nil} = state) do
    %{state | target_ms: target_ms, newest: newest, changed_at: at, age_ms: 0}
  end

  @impl true
  def record({:playlist_read, _at, :unreadable}, %{changed_at: nil} = state) do
    state
  end

  @impl true
  def record({:playlist_read, at, {newest, target_ms}}, %{newest: listed} = state)
      when newest != listed do
    state = update_age(%{state | target_ms: target_ms}, at)

    %{
      state
      | newest: newest,
        changed_at: at,
        age_ms: 0,
        stale?: false,
        ages: Distribution.add(state.ages, state.age_ms),
        samples: Enum.take([state.age_ms | state.samples], @evidence)
    }
  end

  @impl true
  def record({:playlist_read, at, _nothing_new}, state) do
    update_age(state, at)
  end

  @impl true
  def record(_event_of_another_metric, state) do
    state
  end

  @impl true
  def report(state) do
    %{
      status: if(state.samples == [], do: :waiting, else: :measured),
      target_duration_ms: state.target_ms,
      current_age_ms: state.age_ms,
      age_ms: Distribution.summary(state.ages),
      stale: state.stale,
      recent_samples_ms: Enum.reverse(state.samples)
    }
  end

  defp update_age(state, at) do
    age_ms = at - state.changed_at
    # RFC 8216 gives the server one and a half target durations to list the next segment.
    stale? = 2 * age_ms > 3 * state.target_ms
    stale = if stale? and not state.stale?, do: state.stale + 1, else: state.stale

    %{state | age_ms: age_ms, stale: stale, stale?: stale?}
  end
end
