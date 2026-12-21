defmodule StreamDoctor.Server do
  @moduledoc """
  Holds state of the HTTP API session.
  """

  use GenServer

  alias StreamDoctor.Collector
  alias StreamDoctor.HLS.Description
  alias StreamDoctor.HLS.Watcher
  alias StreamDoctor.Metric
  alias StreamDoctor.OptionsParser.Input
  alias StreamDoctor.Restarter

  @metrics [
    Metric.BrowserLatency,
    Metric.BrowserDesync,
    Metric.Desync,
    Metric.TimeToFirstFrame,
    Metric.FrameSequence,
    Metric.AvailabilityLatency,
    Metric.PlaylistRequests,
    Metric.PlaylistAge,
    Metric.Content
  ]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @spec start_streamer(term(), String.t()) ::
          {:ok, map()} | {:error, :already_streaming | {:invalid_input, String.t()}}
  def start_streamer(input, rtmp_url) do
    GenServer.call(__MODULE__, {:start_streamer, input, rtmp_url})
  end

  @spec write_file(term(), String.t()) ::
          :ok | {:error, {:invalid_input, String.t()} | :too_many_files | String.t()}
  def write_file(input, path) do
    with {:ok, parsed} <- parse_file_input(input),
         {:ok, supervisor, pid} <- start_file_job(input: parsed, path: path) do
      job = Process.monitor(supervisor)
      ref = Process.monitor(pid)
      timeout = Application.fetch_env!(:stream_doctor, :file_timeout_ms)

      result =
        receive do
          {:DOWN, ^ref, :process, ^pid, :normal} ->
            :ok

          {:DOWN, ^ref, :process, ^pid, {:shutdown, reason}} when is_binary(reason) ->
            {:error, {:invalid_input, reason}}

          {:DOWN, ^ref, :process, ^pid, reason} ->
            {:error, inspect(reason)}
        after
          timeout ->
            DynamicSupervisor.terminate_child(StreamDoctor.FileSupervisor, supervisor)
            {:error, "the file was not written in #{timeout} ms"}
        end

      # the job holds its place in the FileSupervisor until its supervisor is down
      receive do
        {:DOWN, ^job, :process, ^supervisor, _reason} -> result
      end
    end
  end

  @spec stop_streamer() :: {:ok, map()} | {:error, :not_found}
  def stop_streamer do
    GenServer.call(__MODULE__, :stop_streamer, 15_000)
  end

  @spec streamer() :: {:ok, map()} | {:error, :not_found}
  def streamer do
    GenServer.call(__MODULE__, :streamer)
  end

  @spec start_viewer(String.t(), external_streamer: boolean()) :: {:ok, map()}
  def start_viewer(hls_url, opts \\ []) do
    GenServer.call(__MODULE__, {:start_viewer, hls_url, opts})
  end

  @spec stop_viewer(String.t()) :: {:ok, map()} | {:error, :not_found}
  def stop_viewer(id) do
    GenServer.call(__MODULE__, {:stop_viewer, id}, 15_000)
  end

  @spec viewer(String.t()) :: {:ok, map()} | {:error, :not_found}
  def viewer(id) do
    GenServer.call(__MODULE__, {:viewer, id})
  end

  @spec browser_frame({String.t(), non_neg_integer(), integer()}) :: :ok | {:error, :not_found}
  def browser_frame(info) do
    GenServer.call(__MODULE__, {:browser_frame, info})
  end

  @spec browser_marker({String.t(), :video | :audio, non_neg_integer(), number()}) ::
          :ok | {:error, :not_found}
  def browser_marker(info) do
    GenServer.call(__MODULE__, {:browser_marker, info})
  end

  @spec status() :: map()
  def status do
    GenServer.call(__MODULE__, :status)
  end

  @impl true
  def init(_opts) do
    {:ok, %{streamer: nil, viewers: %{}, next_id: 1}}
  end

  @impl true
  def handle_call({:start_streamer, input, rtmp_url}, _from, state) do
    with :ok <- idle(state),
         {:ok, parsed} <- parse_input(input) do
      if state.streamer, do: GenServer.stop(state.streamer.collector)

      started_at = Metric.now_ms()

      pipeline =
        {StreamDoctor.Streamer.Pipeline, input: parsed, rtmp_url: rtmp_url, on_live: self()}

      {:ok, _supervisor, pid} = start_child(pipeline)

      Process.monitor(pid)
      broadcast(state.viewers, {:streamer_started, {:watching, started_at}})

      {:ok, collector} = Collector.start_link([{Metric.RtmpPublish, []}])
      Collector.record(collector, {:streamer_started, {:watching, started_at}})

      streamer = %{
        pipeline: pid,
        collector: collector,
        input: Input.summary(parsed),
        rtmp_url: rtmp_url,
        status: :streaming,
        error: nil,
        live: false
      }

      {:reply, {:ok, streamer_summary(streamer)}, %{state | streamer: streamer}}
    else
      error -> {:reply, error, state}
    end
  end

  @impl true
  def handle_call(:stop_streamer, _from, %{streamer: nil} = state) do
    {:reply, {:error, :not_found}, state}
  end

  @impl true
  def handle_call(:stop_streamer, _from, state) do
    streamer = terminate_pipeline(state.streamer)
    {:reply, {:ok, streamer_summary(streamer)}, %{state | streamer: streamer}}
  end

  @impl true
  def handle_call(:streamer, _from, %{streamer: nil} = state) do
    {:reply, {:error, :not_found}, state}
  end

  @impl true
  def handle_call(:streamer, _from, state) do
    {:reply, {:ok, streamer_summary(state.streamer)}, state}
  end

  @impl true
  def handle_call({:start_viewer, hls_url, opts}, _from, state) do
    id = "viewer-#{state.next_id}"
    external_streamer = Keyword.get(opts, :external_streamer, false)
    metric_specs = Enum.map(@metrics, &{&1, external_streamer: external_streamer})
    {:ok, collector} = start_child({Collector, metric_specs})
    {:ok, watcher} = start_child({Watcher, url: hls_url, notify: {self(), id}})

    if state.streamer != nil do
      Collector.record(collector, {:streamer_started, :missed})
    end

    Process.monitor(watcher)

    viewer = %{
      id: id,
      hls_url: hls_url,
      pipeline: nil,
      watcher: watcher,
      status: :waiting_for_playlist,
      error: nil,
      playlist: nil,
      collector: collector
    }

    state = %{state | viewers: Map.put(state.viewers, id, viewer), next_id: state.next_id + 1}
    {:reply, {:ok, viewer_summary(viewer)}, state}
  end

  @impl true
  def handle_call({:stop_viewer, id}, _from, state) do
    case state.viewers[id] do
      nil ->
        {:reply, {:error, :not_found}, state}

      viewer ->
        for pid <- [viewer.watcher, viewer.pipeline], pid != nil, do: stop_child(pid)
        state = put_in(state.viewers[id].status, :stopped)
        {:reply, {:ok, viewer_summary(state.viewers[id])}, state}
    end
  end

  @impl true
  def handle_call({:viewer, id}, _from, state) do
    case state.viewers[id] do
      nil -> {:reply, {:error, :not_found}, state}
      viewer -> {:reply, {:ok, viewer_summary(viewer)}, state}
    end
  end

  @impl true
  def handle_call({:browser_frame, {id, frame_number, at_ms}}, _from, state) do
    at_ms = at_ms - (System.os_time(:millisecond) - System.monotonic_time(:millisecond))

    case state.viewers[id] do
      nil ->
        {:reply, {:error, :not_found}, state}

      viewer ->
        Collector.record(viewer.collector, {:browser_frame_shown, frame_number, at_ms})
        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_call({:browser_marker, {id, track, number, media_time_ms}}, _from, state) do
    case state.viewers[id] do
      nil ->
        {:reply, {:error, :not_found}, state}

      viewer ->
        event = {:browser_marker_played, track, number, media_time_ms}
        Collector.record(viewer.collector, event)
        {:reply, :ok, state}
    end
  end

  @impl true
  def handle_call(:status, _from, state) do
    status = %{
      streamer: state.streamer && streamer_summary(state.streamer),
      viewers: state.viewers |> Map.values() |> Enum.map(&viewer_summary/1)
    }

    {:reply, status, state}
  end

  @impl true
  def handle_info({:streamer_live, pid}, %{streamer: %{pipeline: pid} = streamer} = state) do
    {:noreply, %{state | streamer: %{streamer | live: true}}}
  end

  @impl true
  def handle_info({:streamer_live, _stale_pid}, state) do
    {:noreply, state}
  end

  @impl true
  def handle_info({:streamer_connected, pid, at}, %{streamer: %{pipeline: pid}} = state) do
    Collector.record(state.streamer.collector, {:streamer_connected, at})
    {:noreply, state}
  end

  @impl true
  def handle_info({:streamer_connected, _stale_pid, _at}, state) do
    {:noreply, state}
  end

  @impl true
  def handle_info({:video_frame_sent, _frame_number, _at} = event, state) do
    broadcast(state.viewers, event)
    {:noreply, state}
  end

  @impl true
  def handle_info({:hls, id, event}, state) do
    case state.viewers[id] do
      nil ->
        {:noreply, state}

      viewer ->
        Collector.record(viewer.collector, event)
        {:noreply, put_in(state.viewers[id], start_receiving(viewer, event))}
    end
  end

  @impl true
  def handle_info({:playlist_description, id, playlist}, state) do
    case state.viewers[id] do
      nil -> {:noreply, state}
      _viewer -> {:noreply, put_in(state.viewers[id].playlist, playlist)}
    end
  end

  @impl true
  def handle_info({:DOWN, _ref, :process, pid, reason}, state) do
    case Enum.find(state.viewers, fn {_id, viewer} -> viewer.watcher == pid end) do
      {id, viewer} ->
        {:noreply, put_in(state.viewers[id], watch_stopped(viewer, reason))}

      nil ->
        {:noreply,
         mark_down_pid(state, pid, if(reason == :normal, do: nil, else: inspect(reason)))}
    end
  end

  defp start_receiving(%{status: :waiting_for_playlist} = viewer, {:first_frame_arrived, _at}) do
    describe_playlist(viewer)

    pipeline = {StreamDoctor.Viewer.Pipeline, url: viewer.hls_url, collector: viewer.collector}

    restarts = [
      max_restarts: Application.fetch_env!(:stream_doctor, :viewer_restarts),
      delay_ms: Application.fetch_env!(:stream_doctor, :viewer_restart_delay_ms)
    ]

    {:ok, pid} = start_child_with_restarts(pipeline, restarts)
    Process.monitor(pid)

    %{viewer | pipeline: pid, status: :receiving}
  end

  defp start_receiving(viewer, _event), do: viewer

  defp start_child(spec) do
    spec = Supervisor.child_spec(spec, restart: :temporary)
    DynamicSupervisor.start_child(StreamDoctor.WorkerSupervisor, spec)
  end

  defp start_file_job(opts) do
    spec = Supervisor.child_spec({StreamDoctor.Streamer.Pipeline, opts}, restart: :temporary)

    case DynamicSupervisor.start_child(StreamDoctor.FileSupervisor, spec) do
      {:error, :max_children} -> {:error, :too_many_files}
      started -> started
    end
  end

  defp start_child_with_restarts(spec, restarts) do
    start_child({Restarter, [child: spec] ++ restarts})
  end

  defp stop_child(pid) do
    DynamicSupervisor.terminate_child(StreamDoctor.WorkerSupervisor, pid)
  end

  defp describe_playlist(viewer) do
    server = self()

    describe = fn ->
      send(server, {:playlist_description, viewer.id, playlist_description(viewer.hls_url)})
    end

    {:ok, _pid} = start_child({Task, describe})
  end

  defp playlist_description(hls_url) do
    case Description.variants(hls_url) do
      {:ok, variants} -> %{variants: variants, error: nil}
      {:error, reason} -> %{variants: [], error: reason}
    end
  end

  defp watch_stopped(%{status: status} = viewer, _already_over)
       when status in [:stopped, :ended, :failed] do
    viewer
  end

  defp watch_stopped(%{status: :waiting_for_playlist} = viewer, reason) do
    %{viewer | status: :failed, error: watch_error(reason)}
  end

  defp watch_stopped(%{status: :receiving} = viewer, reason) do
    %{viewer | error: watch_error(reason)}
  end

  defp watch_error({:shutdown, reason}) when is_binary(reason), do: reason
  defp watch_error(reason), do: inspect(reason)

  defp mark_down_pid(%{streamer: %{pipeline: pid} = streamer} = state, pid, error) do
    if error, do: Collector.record(streamer.collector, :streamer_failed)
    %{state | streamer: mark_down(streamer, error)}
  end

  defp mark_down_pid(state, pid, error) do
    case Enum.find(state.viewers, fn {_id, viewer} -> viewer.pipeline == pid end) do
      {id, viewer} ->
        stop_child(viewer.watcher)
        put_in(state.viewers[id], mark_down(viewer, error))

      nil ->
        state
    end
  end

  defp mark_down(%{status: :stopped} = entity, _error) do
    entity
  end

  defp mark_down(entity, error) do
    %{entity | status: :ended, error: error}
  end

  defp terminate_pipeline(%{pipeline: pid, status: status} = entity)
       when pid != nil and status in [:streaming, :receiving] do
    Membrane.Pipeline.terminate(pid)
    %{entity | status: :stopped}
  end

  defp terminate_pipeline(entity) do
    %{entity | status: :stopped}
  end

  defp idle(%{streamer: %{status: :streaming}}), do: {:error, :already_streaming}
  defp idle(_state), do: :ok

  defp parse_input(input) do
    case Input.parse(input) do
      {:ok, parsed} -> {:ok, parsed}
      {:error, reason} -> {:error, {:invalid_input, reason}}
    end
  end

  defp parse_file_input(input) do
    case parse_input(input) do
      {:ok, {:synthetic, %{duration: nil}}} ->
        {:error, {:invalid_input, "synthetic.duration is required to write a file"}}

      {:ok, {:file, path}} = parsed ->
        if File.regular?(path),
          do: parsed,
          else: {:error, {:invalid_input, "input.file #{path} does not exist"}}

      result ->
        result
    end
  end

  defp broadcast(viewers, event) do
    viewers
    |> Enum.filter(fn {_id, viewer} -> viewer.status in [:waiting_for_playlist, :receiving] end)
    |> Enum.each(fn {_id, viewer} -> Collector.record(viewer.collector, event) end)
  end

  defp streamer_summary(streamer) do
    streamer
    |> Map.take([:input, :rtmp_url, :status, :error, :live])
    |> Map.put(:metrics, safe_report(streamer.collector))
  end

  defp viewer_summary(viewer) do
    %{
      id: viewer.id,
      hls_url: viewer.hls_url,
      status: viewer.status,
      error: viewer.error,
      playlist: viewer.playlist,
      metrics: safe_report(viewer.collector)
    }
  end

  defp safe_report(collector) do
    Collector.report(collector)
  catch
    :exit, _reason -> %{error: "metrics collector down"}
  end
end
