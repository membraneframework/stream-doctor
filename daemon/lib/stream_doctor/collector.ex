defmodule StreamDoctor.Collector do
  @moduledoc """
  Holds `StreamDoctor.Metric`s, folds events into them and answers reports.
  """

  use GenServer

  alias StreamDoctor.Metric
  alias StreamDoctor.Probe.Audio.Listener
  alias StreamDoctor.Probe.Audio.Tone
  alias StreamDoctor.Probe.Video.Bar
  alias StreamDoctor.Probe.Video.FrameMatcher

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

  @impl true
  def init(metric_specs) do
    metrics = Enum.map(metric_specs, fn {module, opts} -> {module, module.new(opts)} end)
    {:ok, %{metrics: metrics, numbering: :markers}}
  end

  @impl true
  def handle_cast({:record, {:numbering, method, references} = event}, state) do
    {:noreply, fold(%{state | numbering: numbering(method, references)}, event)}
  end

  @impl true
  def handle_cast(
        {:record, {:video_frame_observed, wide, pts}},
        %{numbering: {:fingerprint, matcher, _listener}} = state
      ) do
    {:noreply, fold_numbered(state, FrameMatcher.observe(matcher, wide, pts))}
  end

  @impl true
  def handle_cast(
        {:record, {:audio_samples_observed, payload, pts}},
        %{numbering: {:fingerprint, _matcher, listener}} = state
      ) do
    {symbols, listener} = Listener.observe(listener, payload, pts)

    {:noreply,
     fold_symbols(%{state | numbering: put_elem(state.numbering, 2, listener)}, symbols)}
  end

  @impl true
  def handle_cast(
        {:record, :video_stream_ended},
        %{numbering: {:fingerprint, matcher, listener}} = state
      ) do
    state = fold_numbered(%{state | numbering: :finished}, FrameMatcher.finish(matcher))
    {:noreply, fold_symbols(state, Listener.finish(listener))}
  end

  @impl true
  def handle_cast({:record, {tag, _, _}}, %{numbering: numbering} = state)
      when numbering != :markers and
             tag in [
               :video_frame_received,
               :audio_symbol_received,
               :video_frame_observed,
               :audio_samples_observed
             ] do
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

  defp numbering(:markers, _references), do: :markers

  defp numbering(:fingerprint, references) do
    {:fingerprint, FrameMatcher.new(references.video), Listener.new(references.audio)}
  end

  defp fold(state, event) do
    metrics = Enum.map(state.metrics, fn {module, m} -> {module, module.record(event, m)} end)
    %{state | metrics: metrics}
  end

  defp fold_numbered(state, decided) do
    Enum.reduce(decided, state, fn {pts, sender_index}, state ->
      fold(state, {:video_frame_received, rem(sender_index, Bar.max_frame()), pts})
    end)
  end

  defp fold_symbols(state, symbols) do
    Enum.reduce(symbols, state, fn {symbol, pts}, state ->
      fold(state, {:audio_symbol_received, rem(symbol, Tone.max_symbol()), pts})
    end)
  end
end
