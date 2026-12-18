defmodule StreamDoctor.Collector do
  @moduledoc """
  Holds `StreamDoctor.Metric`s, folds events into them and answers reports.
  """

  use GenServer

  alias StreamDoctor.Metric
  alias StreamDoctor.Probe.Audio.Tone
  alias StreamDoctor.Probe.Fingerprint
  alias StreamDoctor.Probe.Video.Bar

  @observed %{video_frame_observed: :video, audio_samples_observed: :audio}

  @spec start_link([{module(), keyword()}]) :: GenServer.on_start()
  def start_link(metric_specs) do
    GenServer.start_link(__MODULE__, metric_specs)
  end

  @spec record(pid(), Metric.event()) :: :ok
  def record(collector, event) do
    GenServer.cast(collector, {:record, event})
  end

  @spec report(pid()) :: map()
  def report(collector) do
    GenServer.call(collector, :report)
  end

  @spec method(pid()) :: StreamDoctor.OptionsParser.Input.method()
  def method(collector) do
    GenServer.call(collector, :method)
  end

  @impl true
  def init(metric_specs) do
    metrics = Enum.map(metric_specs, fn {module, opts} -> {module, module.new(opts)} end)
    {:ok, %{metrics: metrics, method: :markers, matcher: nil}}
  end

  @impl true
  def handle_cast({:record, {:streamer_method, method, references} = event}, state) do
    {:noreply, fold(%{state | method: method, matcher: matcher(method, references)}, event)}
  end

  @impl true
  def handle_cast({:record, {tag, payload, pts}}, %{method: :fingerprint} = state)
      when is_map_key(@observed, tag) do
    track = @observed[tag]

    {:noreply,
     fold_numbered(state, track, Fingerprint.observe(state.matcher, track, payload, pts))}
  end

  @impl true
  def handle_cast({:record, :stream_ended}, %{method: :fingerprint, matcher: matcher} = state) do
    {:noreply, state |> fold_finished(matcher, :video) |> fold_finished(matcher, :audio)}
  end

  @impl true
  def handle_cast({:record, {tag, _, _}}, %{method: :fingerprint} = state)
      when tag in [:video_frame_received, :audio_symbol_received] do
    {:noreply, state}
  end

  @impl true
  def handle_cast({:record, event}, state) do
    {:noreply, fold(state, event)}
  end

  @impl true
  def handle_call(:report, _from, %{metrics: metrics} = state) do
    {:reply, Map.new(metrics, fn {module, state} -> {module.name(), module.report(state)} end),
     state}
  end

  @impl true
  def handle_call(:method, _from, state), do: {:reply, state.method, state}

  defp matcher(:markers, _references), do: nil
  defp matcher(:fingerprint, references), do: Fingerprint.matcher(references)

  defp fold(state, event) do
    metrics =
      Enum.map(state.metrics, fn {module, metric} -> {module, module.record(event, metric)} end)

    %{state | metrics: metrics}
  end

  defp fold_numbered(state, track, decided) do
    Enum.reduce(decided, state, fn {index, pts}, state ->
      fold(state, received(track, index, pts))
    end)
  end

  defp fold_finished(state, matcher, track),
    do: fold_numbered(state, track, Fingerprint.finish(matcher, track))

  defp received(:video, index, pts), do: {:video_frame_received, rem(index, Bar.max_frame()), pts}

  defp received(:audio, index, pts),
    do: {:audio_symbol_received, rem(index, Tone.max_symbol()), pts}
end
