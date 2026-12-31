defmodule Alavi.Pollers do
  @moduledoc """
  One `Alavi.Poller` per endpoint of the config. Given a config, they poll it
  until they stop; given `{:keeper, keeper}`, they start from the config the
  `Alavi.ConfigKeeper` applies now and follow each it applies after
  (`Alavi.Pollers.Applier`), whichever of them restarts.

  Each poller rechecks the clock at least every `recheck_ms`, a minute
  unless given (tests give less). Pollers started together connect
  `connect_spacing_ms` apart, 200 ms unless given: with all 79 of a site's
  gateways connected at once, three that answer one at a time timed out
  (2026-11-22). An endpoint with units to probe probes them again every
  `probe_every_ms`, a day unless given. A watch reads its meter once a
  second, and ends after 5 s without being kept, or 10 min, unless `watch`
  gives other limits. `ntp_offset` is each poller's, `:none` unless given.
  """

  use Supervisor

  alias Alavi.{Config, ConfigKeeper, Poller, Sink}
  alias Alavi.Copy.Fill
  alias Alavi.Live.Watch
  alias Alavi.Poller.RawLog
  alias Alavi.Pollers.Applier

  @recheck_ms 60_000
  @connect_spacing_ms 200
  @probe_every_ms 86_400_000
  @watch %{every_ms: 1_000, keep_ms: 5_000, limit_ms: 600_000}

  @type option ::
          {:config, Config.t() | {:keeper, GenServer.server()}}
          | {:sink, Sink.t()}
          | {:clock, Poller.clock()}
          | {:raw_log, RawLog.limits()}
          | {:status, GenServer.server()}
          | {:uplink, GenServer.server() | :none}
          | {:selectors_dir, Path.t()}
          | {:recheck_ms, pos_integer()}
          | {:connect_spacing_ms, non_neg_integer()}
          | {:probe_every_ms, pos_integer()}
          | {:watch, Watch.limits()}
          | {:ntp_offset, (-> {:ok, integer()} | {:error, :unanswered}) | :none}
          | {:name, atom()}

  # contract: test/alavi/poller_test.exs "Pollers.start_link/1"
  @spec start_link([option()]) :: Supervisor.on_start()
  def start_link(opts), do: Supervisor.start_link(__MODULE__, opts, Keyword.take(opts, [:name]))

  @impl true
  def init(opts) do
    shared =
      for key <- [:sink, :clock, :raw_log, :status, :selectors_dir],
          do: {key, Keyword.fetch!(opts, key)}

    # No uplink to nudge (tests that read the sink) unless one is named.
    shared = [
      {:uplink, Keyword.get(opts, :uplink, :none)},
      {:recheck_ms, Keyword.get(opts, :recheck_ms, @recheck_ms)},
      {:probe_every_ms, Keyword.get(opts, :probe_every_ms, @probe_every_ms)},
      {:watch, Keyword.get(opts, :watch, @watch)},
      {:ntp_offset, Keyword.get(opts, :ntp_offset, :none)},
      {:connect_spacing_ms, Keyword.get(opts, :connect_spacing_ms, @connect_spacing_ms)} | shared
    ]

    {%Config{endpoints: endpoints, copy_window: window}, follow} =
      config(Keyword.fetch!(opts, :config), shared)

    children =
      endpoints
      |> Enum.with_index()
      |> Enum.map(fn {endpoint, n} -> {Poller, child(endpoint, window, n, shared)} end)

    Supervisor.init(children ++ follow, strategy: :one_for_one)
  end

  @doc false
  @spec child(Config.Endpoint.t(), Config.CopyWindow.t(), non_neg_integer(), keyword()) ::
          keyword()
  def child(endpoint, window, n, shared) do
    first = n * Keyword.fetch!(shared, :connect_spacing_ms)
    [{:endpoint, endpoint}, {:copy_window, window}, {:first_connect_ms, first} | shared]
  end

  # In a supervisor's `init/1`, `self()` is the supervisor.
  defp config(%Config{} = config, _shared), do: {config, []}

  defp config({:keeper, keeper}, shared) do
    {config, _digest} = ConfigKeeper.current(keeper)
    status = Keyword.fetch!(shared, :status)
    {config, [{Applier, pollers: self(), keeper: keeper, shared: shared, status: status}]}
  end

  # contract: test/alavi/pollers/applier_test.exs "start_link/1"
  @doc "Each poller's child ID and pid, `:undefined` or `:restarting`."
  @spec pollers(Supervisor.supervisor()) ::
          [{{Poller, String.t(), :inet.port_number()}, pid() | :undefined | :restarting}]
  def pollers(pollers),
    do:
      for(
        {{Poller, _, _} = id, child, _, _} <- Supervisor.which_children(pollers),
        do: {id, child}
      )

  # contract: test/alavi/poller_test.exs "Pollers.record_latency/2"
  @doc """
  `Alavi.Poller.record_latency/2` on every poller, together; one that does not
  answer within `timeout` ms, or is not running, is passed over.
  """
  @spec record_latency(Supervisor.supervisor(), timeout()) :: :ok
  def record_latency(pollers, timeout) do
    pids = for {_id, pid} <- pollers(pollers), is_pid(pid), do: pid

    pids
    |> Task.async_stream(&recorded(&1, timeout),
      timeout: :infinity,
      max_concurrency: max(length(pids), 1)
    )
    |> Stream.run()
  end

  defp recorded(pid, timeout) do
    Poller.record_latency(pid, timeout)
  catch
    :exit, _reason -> :ok
  end

  # contract: test/alavi/copy_test.exs "Pollers.stop/2"
  @doc """
  Retire every poller `:stopping` and wait up to `timeout` ms for them all to
  stop: each at its round boundary, a copy at its next entry boundary with
  its session closed. One still running then is passed over. Config applied
  meanwhile starts no poller: the applier is stopped first.
  """
  @spec stop(Supervisor.supervisor(), timeout()) :: :ok
  def stop(pollers, timeout) do
    _absent = Supervisor.terminate_child(pollers, Applier)
    pids = for {_id, pid} <- pollers(pollers), is_pid(pid), do: pid
    monitors = Enum.map(pids, &Process.monitor/1)
    Enum.each(pids, &Poller.retire(&1, :stopping))
    deadline = System.monotonic_time(:millisecond) + timeout
    Enum.each(monitors, &stopped(&1, deadline))
  end

  defp stopped(monitor, deadline) do
    left = max(deadline - System.monotonic_time(:millisecond), 0)

    receive do
      {:DOWN, ^monitor, :process, _pid, _reason} -> :ok
    after
      left -> Process.demonitor(monitor, [:flush])
    end
  end

  # contract: test/alavi/read_on_demand_test.exs "Pollers.read_now/3"
  @doc """
  `Alavi.Poller.read_now/3` on the poller of the endpoint at `host` and
  `port`. A poller that exits before it replies gives `:poller_down`.
  """
  @spec read_now(
          Supervisor.supervisor(),
          {String.t(), :inet.port_number()},
          [1..247],
          String.t() | nil
        ) ::
          {:ok, reference()}
          | {:error,
             :unknown_endpoint
             | :polled_by_other_system
             | :restarting
             | :poller_down
             | :no_units
             | {:unknown_units, [term()]}
             | :busy
             | :retiring}
  def read_now(pollers, endpoint, units, request_id \\ nil),
    do: on(pollers, endpoint, &Poller.read_now(&1, units, request_id))

  # contract: test/alavi/copy_test.exs "fill"
  @doc "`Alavi.Poller.fill/2` on the poller of the endpoint at `host` and `port`, as `read_now/4` finds it."
  @spec fill(Supervisor.supervisor(), {String.t(), :inet.port_number()}, Fill.t()) ::
          :ok
          | {:error,
             :unknown_endpoint
             | :polled_by_other_system
             | :restarting
             | :poller_down
             | :not_copied
             | :retiring}
  def fill(pollers, endpoint, %Fill{} = fill), do: on(pollers, endpoint, &Poller.fill(&1, fill))

  # contract: test/alavi/live/watch_test.exs "Pollers.watch/4"
  @doc "`Alavi.Poller.watch/3` on the poller of the endpoint at `host` and `port`, as `read_now/4` finds it."
  @spec watch(Supervisor.supervisor(), {String.t(), :inet.port_number()}, 1..247, pid()) ::
          {:ok, reference()}
          | {:error,
             :unknown_endpoint
             | :polled_by_other_system
             | :restarting
             | :poller_down
             | Poller.watch_refusal()}
  def watch(pollers, endpoint, unit, to), do: on(pollers, endpoint, &Poller.watch(&1, unit, to))

  @doc "`Alavi.Poller.keep_watch/2` on the poller of the endpoint at `host` and `port`."
  @spec keep_watch(Supervisor.supervisor(), {String.t(), :inet.port_number()}, reference()) ::
          :ok | {:error, :unknown_endpoint | :polled_by_other_system | :restarting | :poller_down}
  def keep_watch(pollers, endpoint, ref), do: on(pollers, endpoint, &Poller.keep_watch(&1, ref))

  @doc "`Alavi.Poller.unwatch/2` on the poller of the endpoint at `host` and `port`."
  @spec unwatch(Supervisor.supervisor(), {String.t(), :inet.port_number()}, reference()) ::
          :ok | {:error, :unknown_endpoint | :polled_by_other_system | :restarting | :poller_down}
  def unwatch(pollers, endpoint, ref), do: on(pollers, endpoint, &Poller.unwatch(&1, ref))

  defp on(pollers, endpoint, call) do
    with {:ok, pid} <- poller(pollers, endpoint), do: called(pid, call)
  end

  @doc "The poller of the endpoint at `host` and `port`, as it runs now."
  @spec poller(Supervisor.supervisor(), {String.t(), :inet.port_number()}) ::
          {:ok, pid()} | {:error, :unknown_endpoint | :polled_by_other_system | :restarting}
  def poller(pollers, {host, port}) do
    case List.keyfind(pollers(pollers), {Poller, host, port}, 0) do
      {_id, pid} when is_pid(pid) -> {:ok, pid}
      {_id, :undefined} -> {:error, :polled_by_other_system}
      {_id, :restarting} -> {:error, :restarting}
      nil -> {:error, :unknown_endpoint}
    end
  end

  defp called(pid, call) do
    call.(pid)
  catch
    :exit, _reason -> {:error, :poller_down}
  end

  # contract: test/alavi/intake_test.exs "Pollers.serials/1"
  @doc """
  `Alavi.Poller.serials/1` of every running poller, asked at once, by its
  endpoint's host and port. A poller that is not running, or exits before
  it replies, is absent.
  """
  @spec serials(Supervisor.supervisor()) ::
          %{{String.t(), :inet.port_number()} => %{(1..247) => String.t()}}
  def serials(pollers) do
    running =
      for {{Poller, host, port}, pid} <- pollers(pollers), is_pid(pid), do: {{host, port}, pid}

    running
    |> Task.async_stream(fn {endpoint, pid} -> {endpoint, serials_of(pid)} end,
      timeout: :infinity,
      max_concurrency: max(length(running), 1)
    )
    |> Enum.flat_map(fn
      {:ok, {_endpoint, nil}} -> []
      {:ok, found} -> [found]
    end)
    |> Map.new()
  end

  defp serials_of(pid) do
    Poller.serials(pid)
  catch
    :exit, _reason -> nil
  end
end
