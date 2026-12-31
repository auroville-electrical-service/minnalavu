defmodule Alavi.Poller do
  @moduledoc """
  Polls one endpoint's meters. Each round, per meter: the identity, then the
  registers, recorded to the sink. Then, once every meter's readings are
  recorded, the firmware names of each meter whose identity was read, when
  `Alavi.Poller.Names` says they are due, unless the meter stopped answering
  during its register reads or the endpoint went down in the round.

  Rounds fall on each meter's slots of the collector's local wall clock, the
  first at once on start, with a retry after a round that got no answer
  from a meter, until it has been silent through two slots in a row
  (`Alavi.Poller.Schedule`); no wait is longer than
  `recheck_ms`, so a clock set while waiting is seen within it. Each
  meter's next due time goes to the status at start and after each round
  (`Alavi.Status.schedule/3`).

  A round is an `Alavi.Poller.Job`, run one step per `:step` message, so the
  mailbox is served between steps. Each meter's names are a step of their
  own: a names read is as many reads as a meter's registers, so no step is
  longer than a meter's. `Alavi.Poller.Schedule` chooses, from the queue of
  jobs, what each message does. One wake-up is outstanding at a time: a
  `:step` message, or the poll timer while nothing is due.

  A read on demand (`read_now/2`) is a job of its own, run before the rest of
  a round under way, which then resumes where it stopped, unless a meter is
  overdue by its interval (`Alavi.Poller.Schedule.next/4`); it leaves when each
  meter is next due as it was, but a silent meter that answers it is retried
  again after its later misses (`Alavi.Poller.Schedule.after_read/2`). Its
  events go to the status page as reads, not as a round
  (`Alavi.Status.on_demand/2`), so that a round's outcomes stay a whole
  chain's, and once they are recorded the uplink is nudged
  (`Alavi.Uplink.nudge/1`).

  An owed selector restore (`Alavi.Selectors.Session.restore/3`), found on
  disk when the poller starts, or left by a session, runs before any other
  job. One that fails is retried after a backoff (the endpoint's reconnect
  backoff, doubling), at once when the endpoint was unreachable and the
  connection comes back; meanwhile rounds and reads on demand go on, and
  the status shows the endpoint faulted (`Alavi.Status.selectors/3`). It
  records no readings and no missed reads.

  On an endpoint whose `copy` is set, a copy of its meters' stored entries
  (`Alavi.Copy.Run`) starts each night once the copy window opens, by the
  collector's local time, and not while a restore is owed; it ranks below
  every other job, a step at a time, so rounds and reads on demand go on
  between its entries. Its selector sessions hold the poller's connection: a
  session whose connection is lost leaves its restore owed and ends that
  meter's visit. What a copy left for a reason that may pass is copied again
  the same night: after the meter's `retry_ms`, then after twice as long each
  time; after `retry_ms` each time while the endpoint is not reached. When the
  window closes the copy stops at an entry boundary, its session closed, and the next night's resumes from the progress kept
  on disk, in `copied/` under the selectors directory. When a pass ended with
  nothing left to copy again is kept there too (`Alavi.Copy.LastPass`), so that
  a poller started again in the same window, with the same units and profile
  versions, starts no second one. Fills it keeps
  (`fill/2`) ride the next night's copy, and each meter and store a fill
  finishes is not copied for it again. Once a day, with the
  firmware names, each meter's clock is read and recorded beside ours.

  On an endpoint with units to probe (`probe`), a probe of them runs when
  the poller starts and then daily, ranked
  below rounds and reads on demand, a unit per step, and not while a
  restore is owed. Each unit gets every probe profile's identity reads,
  recorded to the sink as `Alavi.ProbeRead`s; a failure that ends a meter's
  reads ends that profile's, not the unit's.

  On an endpoint whose `adjust_clocks` is set, a clock pass
  (`Alavi.ClockPass`) runs when the poller starts and then once a local day,
  ranked below every other job, a meter per step, and not while a restore is
  owed: one owed drops the pass under way, which starts again once nothing
  is. A meter whose clock is near a quarter hour is tried again once clear of
  it, and with no NTP answer the whole pass waits half an hour. A write a poller
  before this one sent and did not record is recorded at start, whether or not
  `adjust_clocks` is still set.

  A watch (`watch/3`) shows an operator one meter's live values, about once a
  second, ranked below rounds and reads on demand. Its samples go to the
  process that asked and nowhere else: nothing to the sink, and its requests
  are not in the latency counts, which are sent. Each of its requests is made
  once, for the next is a second away, but for one the gateway answers with
  exception 0A or 0B, which is sent once more at once. It never runs beside a
  copy: a night's copy ends it, and one under way refuses it, so that no
  operator's request can cost a copy its connection, and with it an open
  selector session.

  While the endpoint is down, its last connect having failed, the log gets
  the lines of `Alavi.Poller.Outage`, and not one for each thing that then
  cannot be done: a copy, a names read, or a restore tried again. The status
  is still told of the copy and the restore, and the sink of each missed read.

  A poller retired (`retire/2`) starts no more rounds, and stops once the job
  under way and the reads on demand already queued are done: at a round
  boundary, never mid-round, and so never inside a selector session, which
  runs within one step, or a copy's, which stops at its next entry boundary
  and closes its session first. Waiting out a reconnect backoff, it waits no
  more: the job's reads left are missed, unreachable. Retired `:removed`, it first puts back any owed
  selectors, retrying as before however long that takes; retired
  `:replaced`, it leaves them owed on disk, for the poller that replaces it
  finds them at start; retired `:stopping`, as the collector stops, it leaves
  them for the next start the same way. Its latency so far is recorded as
  when the collector stops.

  Each request's round trip, from send to reply, not the connect, counts in
  its meter's `Alavi.Poller.Latency`: shown on the status page after each
  job (`Alavi.Status.latency/3`); and when a UTC day ends, and on
  `record_latency/2`, recorded to the sink as an `Alavi.LatencyDay` per
  meter, under the time the poller started.
  """

  use GenServer

  require Logger

  alias Alavi.{
    ClockPass,
    Decode,
    FirmwareRead,
    LatencyDay,
    LocalTime,
    MissedRead,
    ProbeRead,
    Reading,
    Sink,
    Status
  }

  alias Alavi.Config.{CopyWindow, Endpoint, Meter}
  alias Alavi.Copy.{Copier, Fill, LastPass, Run}
  alias Alavi.Live.{Maps, Watch}
  alias Alavi.Modbus.Client
  alias Alavi.Poller.{Job, Latency, Names, Outage, Policy, RawLog, Schedule}
  alias Alavi.Profile.{Firmware, Identity, Register}
  alias Alavi.Selectors.{Session, Store}
  alias Alavi.Uplink

  @typedoc "Wall clock for reading timestamps, UTC."
  @type clock :: (-> DateTime.t())

  @typedoc """
  `copy_window` is the config's, for its endpoint's `copy`. `recheck_ms`
  bounds each wait, so that a wall clock set while waiting moves the next
  round to its slot within that time. `first_connect_ms`: how long after
  start the first connect waits, so that pollers started together connect
  apart; jobs due meanwhile wait for it. `ntp_offset` is
  `Alavi.Clock.Check.offset/1`, or `:none` with no NTP servers, and then no
  clock is written.
  """
  @type option ::
          {:endpoint, Endpoint.t()}
          | {:copy_window, CopyWindow.t()}
          | {:sink, Sink.t()}
          | {:clock, clock()}
          | {:raw_log, RawLog.limits()}
          | {:status, GenServer.server()}
          | {:uplink, GenServer.server() | :none}
          | {:selectors_dir, Path.t()}
          | {:recheck_ms, pos_integer()}
          | {:first_connect_ms, non_neg_integer()}
          | {:connect_spacing_ms, non_neg_integer()}
          | {:probe_every_ms, pos_integer()}
          | {:watch, Watch.limits()}
          | {:ntp_offset, (-> {:ok, integer()} | {:error, :unanswered}) | :none}

  # As long as `Alavi.Clock.Check` waits before it tries a failed check again.
  @no_time_ms 30 * 60 * 1_000

  @type watch_refusal ::
          {:unknown_units, [term()]}
          | :no_live_map
          | {:watching, unit_id :: 1..247}
          | :copying
          | :retiring

  # contract: test/alavi/poller_test.exs "start_link/1"
  # contract: test/alavi/poller/slots_test.exs "start_link/1"
  # contract: test/alavi/restore_test.exs "start_link/1"
  # contract: test/alavi/clock_pass_test.exs "Poller.start_link/1"
  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts)

  # contract: test/alavi/read_on_demand_test.exs "read_now/2"
  @doc """
  Queue a read on demand of the meters with these unit IDs, or `:busy` past
  the bound of `Alavi.Poller.Schedule.queue_read/2`. It runs next, once the
  step under way ends, unless a round is overdue, and the caller is then sent
  `{:alavi_read, ref, events}`: the readings and missed reads it recorded,
  in the order read. The reply waits for that step.

  The caller is not monitored: if it is gone by then, the read still runs
  and its events are recorded like a round's; only the answer is lost.
  Its readings and missed reads carry `request_id`.
  """
  @spec read_now(GenServer.server(), [1..247], String.t() | nil) ::
          {:ok, reference()}
          | {:error, :no_units | {:unknown_units, [term()]} | :busy | :retiring}
  def read_now(server, units, request_id \\ nil),
    do: GenServer.call(server, {:read_now, units, request_id}, :infinity)

  # contract: test/alavi/live/watch_test.exs "Poller.watch/3"
  @doc """
  Watch the meter at `unit`: `to` is sent `{:alavi_watch, ref, event}` for
  each sample and each miss (`Alavi.Live.Watch`), and `{:ended, why}` last,
  once, unless the poller crashes. It ends when it is not kept
  (`keep_watch/2`), stopped (`unwatch/2`) or at its time limit. An endpoint
  has one watch at a time. The reply waits for the step under way.
  """
  @spec watch(GenServer.server(), 1..247, pid()) ::
          {:ok, reference()} | {:error, watch_refusal()}
  def watch(server, unit, to), do: GenServer.call(server, {:watch, unit, to}, :infinity)

  @doc "Someone is still looking: the watch goes on. One that is over is left so."
  @spec keep_watch(GenServer.server(), reference()) :: :ok
  def keep_watch(server, ref), do: GenServer.cast(server, {:keep_watch, ref})

  @doc "End the watch, if it is not over."
  @spec unwatch(GenServer.server(), reference()) :: :ok
  def unwatch(server, ref), do: GenServer.cast(server, {:unwatch, ref})

  # contract: test/alavi/copy_test.exs "fill"
  @doc """
  Keep a fill request until it expires, for the copy window's runs to copy
  what it owes (`Alavi.Copy.Fill`). One already kept is left as it is, with
  what it has done. Only an endpoint whose `copy` is set takes one.
  """
  @spec fill(GenServer.server(), Fill.t()) :: :ok | {:error, :not_copied | :retiring}
  def fill(server, %Fill{} = fill), do: GenServer.call(server, {:fill, fill}, :infinity)

  # contract: test/alavi/intake_test.exs "Pollers.serials/1"
  @doc """
  The serial last read at each unit since the poller started, by unit ID;
  a unit none was read at is absent. The reply waits for the step under way.
  """
  @spec serials(GenServer.server()) :: %{(1..247) => String.t()}
  def serials(server), do: GenServer.call(server, :serials, :infinity)

  # contract: test/alavi/poller_test.exs "Pollers.record_latency/2"
  @doc """
  Record each meter's latency for the day so far to the sink, as when a day
  ends: for a collector about to stop, whose latency is otherwise lost. The
  reply waits for the step under way.
  """
  @spec record_latency(GenServer.server(), timeout()) :: :ok
  def record_latency(server, timeout), do: GenServer.call(server, :record_latency, timeout)

  # contract: test/alavi/poller_test.exs "retire/2"
  # contract: test/alavi/restore_test.exs "retire/2"
  @doc """
  Stop at the next round boundary: `:removed`, the endpoint is no longer
  polled; `:replaced`, a poller with new settings takes it over; `:stopping`,
  the collector is stopping. Retiring again changes only which.
  """
  @spec retire(GenServer.server(), :removed | :replaced | :stopping) :: :ok
  def retire(server, why) when why in [:removed, :replaced, :stopping],
    do: GenServer.cast(server, {:retire, why})

  # Transient: a poller that stops once retired is not started again.
  @spec child_spec([option()]) :: Supervisor.child_spec()
  def child_spec(opts) do
    %Endpoint{host: host, port: port} = Keyword.fetch!(opts, :endpoint)

    %{
      id: {__MODULE__, host, port},
      start: {__MODULE__, :start_link, [opts]},
      restart: :transient
    }
  end

  @impl true
  def init(opts) do
    endpoint = Keyword.fetch!(opts, :endpoint)
    sink = Keyword.fetch!(opts, :sink)
    clock = Keyword.fetch!(opts, :clock)
    raw_log = RawLog.new("#{endpoint.host}:#{endpoint.port}", Keyword.fetch!(opts, :raw_log))
    feeds = {sink, Keyword.fetch!(opts, :status), Keyword.fetch!(opts, :uplink)}
    local = {raw_log, Keyword.fetch!(opts, :selectors_dir), Keyword.fetch!(opts, :copy_window)}

    extras = %{
      probe_every_ms: Keyword.fetch!(opts, :probe_every_ms),
      watch_limits: Keyword.fetch!(opts, :watch),
      ntp_offset: Keyword.fetch!(opts, :ntp_offset)
    }

    timing = {clock, Keyword.fetch!(opts, :recheck_ms), Keyword.get(opts, :first_connect_ms, 0)}
    start(endpoint, feeds, timing, local, extras)
  end

  @impl true
  def handle_continue(:poll, state), do: wake(state)

  @impl true
  def handle_call({:read_now, _units, _request_id}, _from, %{retiring: why} = state)
      when why != nil,
      do: {:reply, {:error, :retiring}, state}

  def handle_call({:read_now, units, request_id}, {pid, _tag}, state) do
    ref = make_ref()

    with {:ok, job} <-
           Job.read_on_demand(state.endpoint.meters, units, now(), {pid, ref}, request_id),
         {:ok, queue} <- Schedule.queue_read(state.queue, job) do
      queued(%{state | queue: queue}, ref)
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call({:fill, _fill}, _from, %{retiring: why} = state) when why != nil,
    do: {:reply, {:error, :retiring}, state}

  def handle_call({:fill, _fill}, _from, %{endpoint: %Endpoint{copy: false}} = state),
    do: {:reply, {:error, :not_copied}, state}

  def handle_call({:fill, fill}, _from, state),
    do: {:reply, :ok, %{state | fills: Map.put_new(state.fills, fill.id, fill)}}

  def handle_call({:watch, _unit, _to}, _from, %{retiring: why} = state) when why != nil,
    do: {:reply, {:error, :retiring}, state}

  def handle_call({:watch, unit, to}, _from, state) do
    state = watch_over(state)

    with {:ok, meter} <- metered(state.endpoint.meters, unit),
         {:ok, live} <- Maps.fetch(meter.profile.name),
         :ok <- unwatched(state.queue) do
      watch = Watch.new(to, meter, live, state.watch_limits, now())
      Logger.info("alavi poller #{label(state)} unit #{unit}: a watch began")
      queued(%{state | queue: state.queue ++ [Job.watch(watch, now())]}, watch.ref)
    else
      {:error, _reason} = error -> {:reply, error, state}
    end
  end

  def handle_call(:serials, _from, state), do: {:reply, state.serials, state}

  def handle_call(:record_latency, _from, state), do: {:reply, record_days(state), state}

  @impl true
  def handle_cast({:keep_watch, ref}, state) do
    queue =
      Enum.map(state.queue, fn
        %Job{kind: :watch, watch: %Watch{ref: ^ref} = watch} = job ->
          %{job | watch: Watch.keep(watch, now())}

        job ->
          job
      end)

    {:noreply, %{state | queue: queue}}
  end

  def handle_cast({:unwatch, ref}, state),
    do: {:noreply, end_watch(state, fn watch -> if watch.ref == ref, do: :stopped end)}

  def handle_cast({:retire, why}, state) do
    state = end_watch(state, fn _watch -> :retiring end)
    state = %{state | retiring: why, queue: Schedule.retired(state.queue)}

    cond do
      retired?(state) -> stop(state)
      state.timer == nil -> {:noreply, state}
      true -> {:noreply, %{state | timer: nil}, {:continue, :poll}}
    end
  end

  @impl true
  def handle_info(:step, state), do: wake(state)

  def handle_info({:poll, timer}, %{timer: timer} = state), do: wake(%{state | timer: nil})

  # A timer whose wake-up came another way: nothing to do.
  def handle_info({:poll, _stale}, state), do: {:noreply, state}

  # A connect timeout that races the connect can leave gen_tcp's timer message
  # behind (`inet:stop_timer/1` flushes it with `after 0`); it means nothing here.
  def handle_info({:timeout, _timer, :inet}, state), do: {:noreply, state}

  defp start(%Endpoint{polled_by_other_system: true}, _feeds, _clock, _logs, _extras), do: :ignore

  defp start(endpoint, {sink, status, uplink}, timing, local, extras) do
    {clock, recheck_ms, first_connect_ms} = timing
    {raw_log, selectors_dir, copy_window} = local
    now = now()

    state = %{
      endpoint: endpoint,
      copy_window: copy_window,
      sink: sink,
      status: status,
      uplink: uplink,
      clock: clock,
      recheck_ms: recheck_ms,
      raw_log: raw_log,
      outage: Outage.new("#{endpoint.host}:#{endpoint.port}"),
      client: nil,
      queue: [],
      job: nil,
      selectors_dir: selectors_dir,
      copies_dir: Path.join(selectors_dir, "copied"),
      clocks_dir: Path.join(selectors_dir, "clocks"),
      clocks_on: nil,
      ntp_offset: extras.ntp_offset,
      copy_done_at: nil,
      copy_retry: nil,
      copy_backoff: nil,
      fills: %{},
      connections: 0,
      restore: nil,
      timer: nil,
      due: %{},
      names: Map.new(endpoint.meters, &{&1.unit_id, Names.new()}),
      latency:
        Map.new(Enum.map(endpoint.meters, & &1.unit_id) ++ endpoint.probe, &{&1, Latency.new()}),
      probe_at: nil,
      probe_every_ms: extras.probe_every_ms,
      watch_limits: extras.watch_limits,
      today: nil,
      started: clock.(),
      serials: %{},
      backoff: endpoint.reconnect_backoff_ms.min,
      reconnect_at: now + first_connect_ms,
      retiring: nil
    }

    state = %{
      state
      | due: Schedule.start(endpoint.meters, clocks(state)),
        copy_done_at: last_pass(state)
    }

    scheduled(state)
    settled(state)
    {:ok, owed_at_start(state, now), {:continue, :poll}}
  end

  defp last_pass(%{endpoint: %Endpoint{copy: false}}), do: nil

  defp last_pass(%{endpoint: endpoint} = state) do
    LastPass.ended_at(
      state.copies_dir,
      endpoint_ref(endpoint),
      endpoint.meters,
      local_now(state)
    )
  end

  defp settled(state) do
    with {:error, why} <- ClockPass.settle(state) do
      Logger.warning(
        "alavi poller #{label(state)}: a clock write not recorded, kept: #{inspect(why)}"
      )
    end
  end

  defp owed_at_start(state, now) do
    case Store.owed(state.selectors_dir, endpoint_ref(state.endpoint)) do
      :none ->
        state

      owed ->
        Logger.warning(
          "alavi poller #{label(state)}: a selector restore is owed: #{inspect(owed)}"
        )

        Status.selectors(state.status, endpoint_ref(state.endpoint), {:owed, "found at start", 0})
        owe_restore(state, now)
    end
  end

  defp owe_restore(state, at) do
    restore = state.restore || %{attempts: 0, backoff: state.endpoint.reconnect_backoff_ms.min}
    clocks_on = unless Enum.any?(state.queue, &(&1.kind == :clock)), do: state.clocks_on
    queue = Schedule.restore(state.queue, at, :backoff)
    %{state | queue: queue, restore: restore, clocks_on: clocks_on}
  end

  # Waiting on the timer, wake now and leave the timer stale; with no timer a
  # `:step` is already on its way, and a second would break the one wake-up.
  # No test shows it: a second `:step` reorders nothing (the schedule picks
  # each step), it only delays later calls in the mailbox by a step.
  defp queued(%{timer: nil} = state, ref), do: {:reply, {:ok, ref}, state}
  defp queued(state, ref), do: {:reply, {:ok, ref}, %{state | timer: nil}, {:continue, :poll}}

  defp wake(state) do
    state = act(state)
    if retired?(state), do: stop(state), else: {:noreply, rearm(state)}
  end

  # Between steps, `state.job` is nil and the job under way is in the queue.
  defp retired?(%{retiring: nil}), do: false
  defp retired?(%{retiring: :removed, queue: queue}), do: queue == []

  defp retired?(%{queue: queue}), do: Enum.all?(queue, &(&1.kind == :restore))

  defp stop(state) do
    record_days(state)

    Logger.info(
      "alavi poller #{label(state)}: stopped at a round boundary, the endpoint #{retired_line(state)}"
    )

    {:stop, :normal, state}
  end

  defp retired_line(%{retiring: :removed}), do: "no longer polled"

  defp retired_line(%{retiring: :replaced}),
    do: "polled with new settings, any owed restore left to them"

  defp retired_line(%{retiring: :stopping}),
    do: "not polled while the collector stops, any owed restore left for its next start"

  defp act(state) do
    state = state |> watch_over() |> copy_due() |> probe_due() |> clocks_due()

    case decide(state) do
      {:step, job, rest} -> run(job, %{state | queue: rest})
      {:start, round} -> begin_round(round, state)
      {:wait, _ms} -> state
    end
  end

  defp rearm(state) do
    case decide(state) do
      {:wait, ms} ->
        timer = make_ref()

        Process.send_after(
          self(),
          {:poll, timer},
          Enum.min([ms, copy_wait(state), probe_wait(state), state.recheck_ms])
        )

        %{state | timer: timer}

      _work ->
        send(self(), :step)
        state
    end
  end

  # Retiring, no meter is due: no round starts, and the queue drains.
  defp decide(%{retiring: nil} = state),
    do: Schedule.next(state.queue, clocks(state), state.due, state.endpoint.meters)

  defp decide(state), do: Schedule.next(state.queue, clocks(state), %{}, [])

  defp metered(meters, unit) do
    case Enum.find(meters, &(&1.unit_id == unit)) do
      nil -> {:error, {:unknown_units, [unit]}}
      meter -> {:ok, meter}
    end
  end

  defp unwatched(queue) do
    Enum.find_value(queue, :ok, fn
      %Job{kind: :watch, watch: watch} -> {:error, {:watching, watch.meter.unit_id}}
      %Job{kind: :copy} -> {:error, :copying}
      _job -> nil
    end)
  end

  defp watch_over(state) do
    now = now()
    end_watch(state, &Watch.over(&1, now))
  end

  # Between steps the watch, if any, is in the queue; `why` gives its reason to
  # end, or nil.
  defp end_watch(state, why) do
    {ended, queue} =
      Enum.split_with(state.queue, &(&1.kind == :watch and why.(&1.watch) != nil))

    Enum.each(ended, &watch_ended(state, &1.watch, why.(&1.watch)))
    %{state | queue: queue}
  end

  defp watch_ended(state, watch, why) do
    Logger.info(
      "alavi poller #{label(state)} unit #{watch.meter.unit_id}: the watch ended: #{inspect(why)}"
    )

    tell(watch, {:ended, why})
  end

  defp tell(%Watch{to: to, ref: ref}, event), do: send(to, {:alavi_watch, ref, event})

  # A copy is queued once a night, when the window has opened since the last
  # one ended, unless one is queued, a restore is owed or the poller retiring;
  # and again, for what a copy left, once its retry is due.
  defp copy_due(%{endpoint: %Endpoint{copy: true}, retiring: nil, restore: nil} = state) do
    opened = CopyWindow.opened_at(state.copy_window, local_now(state))

    cond do
      opened == nil -> state
      Enum.any?(state.queue, &(&1.kind == :copy)) -> state
      not copied_since?(state.copy_done_at, opened) -> queue_copy(state, :night)
      retry_due?(state.copy_retry) -> queue_copy(state, {:again, state.copy_retry.left})
      true -> state
    end
  end

  defp copy_due(state), do: state

  defp copied_since?(nil, _opened), do: false
  defp copied_since?(done_at, opened), do: not NaiveDateTime.before?(done_at, opened)

  defp retry_due?(nil), do: false
  defp retry_due?(%{at: at}), do: now() >= at

  # Fills expired by now are dropped; the rest ride tonight's copy.
  defp queue_copy(state, what) do
    now = state.clock.()
    fills = Map.reject(state.fills, fn {_id, fill} -> Fill.expired?(fill, now) end)
    {copy, backoff} = copy_job(what, state, Map.values(fills))
    state = end_watch(state, fn _watch -> :copying end)
    queue = state.queue ++ [copy]
    %{state | fills: fills, queue: queue, copy_retry: nil, copy_backoff: backoff}
  end

  defp copy_job(:night, state, fills), do: {Job.copy(state.endpoint.meters, fills, now()), nil}

  defp copy_job({:again, left}, state, fills),
    do: {Job.copy_again(left, fills, now()), state.copy_backoff}

  # A stopped run is not taken up again: its window has closed, or its poller is going.
  defp copy_left(state, %Run{stop: stop, left: left}) when stop != nil or left == [], do: state

  defp copy_left(state, %Run{unreached: true, left: [{first, _stores} | _] = left}),
    do: %{state | copy_retry: %{at: now() + first.retry_ms, left: left}}

  defp copy_left(state, %Run{left: [{first, _stores} | _] = left}) do
    wait = state.copy_backoff || first.retry_ms
    units = Enum.map_join(left, ", ", fn {meter, _stores} -> meter.unit_id end)
    Logger.info("alavi poller #{label(state)}: units #{units} copied again in #{wait} ms")
    %{state | copy_retry: %{at: now() + wait, left: left}, copy_backoff: 2 * wait}
  end

  # A probe is queued at the poller's first step, then `probe_every_ms` after the last
  # was queued, unless one is queued, a restore is owed or the poller retiring.
  defp probe_due(%{endpoint: %Endpoint{probe: [_ | _]}, retiring: nil, restore: nil} = state) do
    cond do
      Enum.any?(state.queue, &(&1.kind == :probe)) -> state
      state.probe_at != nil and now() < state.probe_at -> state
      true -> queue_probe(state)
    end
  end

  defp probe_due(state), do: state

  defp queue_probe(state) do
    probe = Job.probe(state.endpoint.probe, now())
    %{state | queue: state.queue ++ [probe], probe_at: now() + state.probe_every_ms}
  end

  # A clock pass is queued at the poller's first step and at the first of each
  # local date, unless one is queued, a restore is owed or the poller retiring.
  # `Alavi.ClockPass` holds each meter to one write a day, whatever is queued.
  defp clocks_due(
         %{endpoint: %Endpoint{adjust_clocks: true}, retiring: nil, restore: nil} = state
       )
       when state.ntp_offset != :none do
    today = NaiveDateTime.to_date(local_now(state))

    if state.clocks_on == today or Enum.any?(state.queue, &(&1.kind == :clock)),
      do: state,
      else: queue_clocks(%{state | clocks_on: today})
  end

  defp clocks_due(state), do: state

  defp queue_clocks(state) do
    case Enum.filter(state.endpoint.meters, &ClockPass.writes?/1) do
      [] -> state
      meters -> %{state | queue: state.queue ++ [Job.clock(meters, now())]}
    end
  end

  # Milliseconds until the next probe is due, for a poller that would sleep past it.
  defp probe_wait(%{endpoint: %Endpoint{probe: [_ | _]}, retiring: nil, probe_at: at})
       when at != nil,
       do: max(at - now(), 1)

  defp probe_wait(_state), do: :infinity

  # Milliseconds until the window next opens, for a poller that would sleep past it.
  defp copy_wait(%{endpoint: %Endpoint{copy: true}, retiring: nil} = state) do
    local = local_now(state)

    max(
      NaiveDateTime.diff(CopyWindow.next_open(state.copy_window, local), local, :millisecond),
      1
    )
  end

  defp copy_wait(_state), do: :infinity

  # The collector's local wall clock, which the copy window and the slots are set in.
  defp local_now(state), do: LocalTime.of(state.clock.())

  defp clocks(state), do: %{monotonic: now(), local: local_now(state)}

  defp begin_round(%Job{started: started} = round, state) do
    state = log_raw(state, &RawLog.flush(&1, started))
    due = Schedule.started(state.due, round, clocks(state))
    %{state | queue: state.queue ++ [round], due: due}
  end

  defp scheduled(state) do
    now = state.clock.()
    clocks = %{monotonic: now(), local: LocalTime.of(now)}

    by_unit =
      Map.new(state.endpoint.meters, fn %Meter{unit_id: unit} = meter ->
        %{at: at, retrying: retrying} = Schedule.due_at(state.due[unit], meter, clocks)
        {unit, %{next_due_at: LocalTime.iso8601(at, now), retrying: retrying}}
      end)

    Status.schedule(state.status, endpoint_ref(state.endpoint), by_unit)
  end

  defp run(%Job{kind: :restore} = job, state) do
    state = for_job(%{dated(state) | job: job})

    case connected(state) do
      {:ok, state} ->
        reply = Session.restore(state.client, state.selectors_dir, endpoint_ref(state.endpoint))
        {reply, state} = anomalies(reply, state)
        restored(reply, %{state | job: nil})

      {:error, reason, state} ->
        restore_failed(%{state | job: nil}, {:unreachable, reason})
    end
  end

  # The job is `state.job` while its step runs; resumed, it goes back at the head.
  defp run(job, state) do
    job = stopping(job, state)
    state = for_job(%{dated(state) | job: job})

    state =
      case Job.next(job) do
        :done -> state
        next -> step(next, state)
      end

    case Job.next(state.job) do
      :done -> done(state)
      _step -> %{state | queue: [state.job | state.queue], job: nil}
    end
  end

  defp step({:meter, meter}, state) do
    {events, identified, unanswered, state} = poll_meter(meter, state)
    job = Job.polled(state.job, events, identified)

    case unanswered do
      nil -> %{state | job: job}
      reason -> %{state | job: Job.unreached(job, meter.unit_id, reason)}
    end
  end

  defp step({:names, identified}, state) do
    state = names(identified, state)
    %{state | job: Job.named(state.job)}
  end

  defp step({:probe, unit}, state) do
    {events, state} = probe_unit(unit, state)
    if events != [], do: recorded(events, state)
    %{state | job: Job.probed(state.job)}
  end

  defp step({:copy, run}, state) do
    {run, state} = Copier.step(run, state, copy_io())
    %{state | job: Job.copied(state.job, run)}
  end

  defp step({:clock, meter}, state) do
    {result, state} = ClockPass.step(meter, state, clock_io(state))

    job =
      case result do
        :done -> Job.clocked(state.job)
        {:wait, ms} -> Job.clock_later(state.job, now() + ms)
        :no_time -> Job.clocks_later(state.job, now() + @no_time_ms)
      end

    %{state | job: job}
  end

  defp step({:watch, watch}, state) do
    began = now()
    {watch, event, state} = Watch.step(watch, state, watch_io(state))
    if event != nil, do: tell(watch, event)
    %{state | job: Job.watch(watch, watch_due(state, Watch.due(watch, event, began, now())))}
  end

  # With no connection, not before the next may be tried: waited for here, it
  # would hold up the mailbox.
  defp watch_due(%{client: %Client{socket: socket}}, at) when socket != nil, do: at
  defp watch_due(%{reconnect_at: reconnect_at}, at), do: max(at, reconnect_at)

  defp watch_io(state), do: %{identify: &identify/2, read: &plain_read/2, clock: state.clock}

  defp clock_io(state) do
    %{
      identify: &identify/2,
      read: &plain_read/2,
      client: &with_client/2,
      offset: state.ntp_offset
    }
  end

  defp plain_read(state, read) do
    case read_words(state, read, 1) do
      {{:ok, words, _n}, state} -> {{:ok, words}, state}
      {{:skip_register, error, _n}, state} -> {{:refused, error}, state}
      {{:skip_meter, reason, _n}, state} -> {{:error, reason}, state}
    end
  end

  # A copy's requests, and a restore's, are sent again on a gateway exception:
  # on a meter that answers polls it is transient, and giving up costs the
  # meter's night, where a poll loses one round. Set for each job's step and
  # on each connect, so no request runs under another job's setting.
  defp gateway_retries(%{job: %Job{kind: kind}, endpoint: endpoint})
       when kind in [:copy, :restore],
       do: endpoint.retries

  # Some gateways answer a watched meter's read with 0B every few seconds.
  defp gateway_retries(%{job: %Job{kind: :watch}}), do: 1
  defp gateway_retries(_state), do: 0

  # A watch alone takes a gateway's two-byte reply as the 0B it means. A poll
  # stores it as it came, and as 0B would no longer retry it.
  defp two_byte_misses(state), do: match?(%{job: %Job{kind: :watch}}, state)

  defp for_job(%{client: %Client{} = client} = state) do
    client =
      client
      |> Client.gateway_retries(gateway_retries(state))
      |> Client.two_byte_misses(two_byte_misses(state))

    %{state | client: client}
  end

  defp for_job(state), do: state

  defp stopping(%Job{kind: :copy, copy: run} = job, state) do
    cond do
      state.retiring != nil -> Job.copied(job, Run.stop(run, :retiring))
      not copy_open?(state) -> Job.copied(job, Run.stop(run, :window))
      true -> job
    end
  end

  defp stopping(job, _state), do: job

  defp copy_open?(state),
    do: CopyWindow.open?(state.copy_window, NaiveDateTime.to_time(local_now(state)))

  defp copy_io do
    %{
      identify: &identify/2,
      read: &held_read/2,
      connect: &connected/1,
      answers: fn meter, state -> Map.has_key?(state.serials, meter.unit_id) end,
      client: &with_client/2,
      owe_restore: &copy_left_owed/1
    }
  end

  defp copy_left_owed(state) do
    Status.selectors(state.status, endpoint_ref(state.endpoint), {:owed, "left by a copy", 0})
    owe_restore(state, now())
  end

  defp done(%{job: %Job{kind: :poll_round} = job} = state) do
    Status.round(state.status, Job.events(job))
    latency(state)
    state = %{state | due: Schedule.after_round(state.due, job, now()), job: nil}
    scheduled(state)
    state
  end

  defp done(%{job: %Job{kind: :copy, copy: run}} = state) do
    outcome = Run.outcome(run)
    ended_at = local_now(state)
    if Run.complete?(run), do: keep_pass(state, ended_at)
    Status.copy(state.status, endpoint_ref(state.endpoint), {:finished, outcome})

    unless outcome == :unreachable and Outage.down?(state.outage),
      do: Logger.info("alavi poller #{label(state)}: tonight's copy ended: #{outcome}")

    latency(state)

    fills = filled(state.fills, run.filled)
    copy_left(%{state | job: nil, copy_done_at: ended_at, fills: fills}, run)
  end

  defp done(%{job: %Job{kind: :watch, watch: watch}} = state) do
    watch_ended(state, watch, Watch.over(watch, now()))
    %{state | job: nil}
  end

  defp done(%{job: %Job{kind: kind}} = state) when kind in [:probe, :clock] do
    latency(state)
    %{state | job: nil}
  end

  defp done(%{job: %Job{kind: :read_on_demand, requester: {pid, ref}} = job} = state) do
    events = Job.events(job)
    Status.on_demand(state.status, events)
    latency(state)
    nudge(state.uplink)
    send(pid, {:alavi_read, ref, events})
    %{state | due: Schedule.after_read(state.due, job), job: nil}
  end

  # All of the endpoint's meters, though a run may be over only what an earlier
  # one left: what that one did not leave, it copied.
  defp keep_pass(%{endpoint: endpoint} = state, at) do
    case LastPass.save(state.copies_dir, endpoint_ref(endpoint), endpoint.meters, at) do
      :ok ->
        :ok

      {:error, {:file, reason}} ->
        Logger.warning(
          "alavi poller #{label(state)}: the copy's end not kept, " <>
            "so a restart in this window copies again: #{:file.format_error(reason)}"
        )
    end
  end

  defp filled(fills, finished) do
    Enum.reduce(finished, fills, fn {id, serial, store}, fills ->
      if Map.has_key?(fills, id),
        do: Map.update!(fills, id, &Fill.done(&1, serial, store)),
        else: fills
    end)
  end

  defp restored({:ok, outcome, client}, state) do
    Logger.info("alavi poller #{label(state)}: #{restore_line(outcome)}")
    Status.selectors(state.status, endpoint_ref(state.endpoint), :restored)
    %{state | client: client, restore: nil}
  end

  defp restored({:error, reason, client}, state),
    do: restore_failed(%{state | client: client}, reason)

  defp restore_line(:restored), do: "selectors restored and read back; nothing owed"
  defp restore_line(:none), do: "the owed selector restore record is gone; nothing owed"

  defp restore_failed(state, reason) do
    %{attempts: attempts, backoff: backoff} = state.restore
    attempts = attempts + 1

    # The first is logged even so, for the endpoint may have gone down before the
    # restore was owed, its line then not saying that one is.
    unless attempts > 1 and out_of_reach?(state, reason) do
      Logger.warning(
        "alavi poller #{label(state)}: selector restore failed (attempt #{attempts}), " <>
          "again in #{backoff} ms; polls go on: #{inspect(reason)}"
      )
    end

    Status.selectors(
      state.status,
      endpoint_ref(state.endpoint),
      {:owed, inspect(reason), attempts}
    )

    restore = %{
      attempts: attempts,
      backoff: Policy.backoff(backoff, state.endpoint.reconnect_backoff_ms)
    }

    held = if match?({:unreachable, _}, reason), do: :connection, else: :backoff
    %{state | queue: Schedule.restore(state.queue, now() + backoff, held), restore: restore}
  end

  # Whether `reason` is only what the outage's own lines already say.
  defp out_of_reach?(state, {:unreachable, _}), do: Outage.down?(state.outage)
  defp out_of_reach?(_state, _reason), do: false

  defp nudge(:none), do: :ok
  defp nudge(uplink), do: Uplink.nudge(uplink)

  # The meter, with what it reported, when identified, for its names step,
  # and why its reads stopped for want of an answer: nil when they did not, each
  # giving a reading or a reply that a retry cannot change.
  defp poll_meter(meter, state) do
    case reach(meter, state) do
      {{:ok, seen}, state} ->
        state = serial_read(state, meter, seen.serial)
        {events, skip, state} = read_registers(meter, seen, state)
        recorded(events, state)

        {events, {meter, seen, skip}, skip, state}

      {{tag, reason, n, serial}, state} ->
        state = serial_read(state, meter, serial)
        events = missed_all(state, meter, serial, reason, n)
        recorded(events, state)
        {events, nil, if(tag == :unreached, do: reason), state}
    end
  end

  defp serial_read(state, _meter, nil), do: state

  defp serial_read(state, %Meter{unit_id: unit}, serial),
    do: %{state | serials: Map.put(state.serials, unit, serial)}

  # A refusal is the sink's to report (see `Alavi.Sink`); the round goes on.
  defp recorded(events, state), do: Sink.record(state.sink, events)

  defp read_registers(meter, seen, state) do
    {events, {state, skip}} =
      Enum.map_reduce(meter.profile.registers, {state, nil}, &register(&1, &2, meter, seen))

    {events, skip, state}
  end

  # After every meter's readings in the round are recorded, so that no reading
  # waits on the names, and a names read that fails costs no meter its readings.
  defp names({%Meter{profile: %{firmware: nil}}, _seen, _skip}, state), do: state

  defp names({%Meter{unit_id: unit} = meter, seen, skip}, state) do
    names = Names.observe(state.names[unit], {seen.serial, seen.product_code}, state.clock.())

    {names, state} =
      if names.due and skip == nil,
        do: read_names(meter, seen, names, state),
        else: {names, state}

    %{state | names: Map.put(state.names, unit, names)}
  end

  defp read_names(meter, _seen, names, %{job: %Job{down: down}} = state) when down != nil do
    not_read(state, meter, {:unreachable, down})
    {names, state}
  end

  defp read_names(meter, seen, names, state) do
    case name_words(meter, state) do
      {{:ok, results}, state} ->
        read = firmware_read(state, meter, seen, results)
        Status.firmware(state.status, read)
        names = sent(Names.read(names, read.timestamp), read, state)
        {names, daily_clock(meter, seen, state)}

      {{:error, reason}, state} ->
        not_read(state, meter, reason)
        {names, state}
    end
  end

  defp name_words(%Meter{unit_id: unit, profile: %{firmware: firmware}}, state) do
    firmware
    |> Firmware.reads()
    |> Enum.reduce_while({{:ok, %{}}, state}, fn {name, table, address, count},
                                                 {{:ok, acc}, state} ->
      case name_result(read_words(state, {unit, table, address, count}, 1)) do
        {{:ok, result}, state} -> {:cont, {{:ok, Map.put(acc, name, result)}, state}}
        {{:error, reason}, state} -> {:halt, {{:error, reason}, state}}
      end
    end)
  end

  # Exception 02, illegal data address: the meter has no such register, so the
  # name is not given. Any other refusal may pass, so the read is tried again.
  defp name_result({{:ok, words, _n}, state}), do: {{:ok, {:ok, words}}, state}

  defp name_result({{:skip_register, {:exception, 2} = error, _n}, state}),
    do: {{:ok, error}, state}

  defp name_result({{_skip, reason, _n}, state}), do: {{:error, reason}, state}

  # The meter's clock, read once a day with its names.
  defp daily_clock(meter, seen, state) do
    case Copier.meter_clock(meter, seen.serial, state, &held_read/2) do
      {{:ok, _words}, state} ->
        state

      {{:error, :no_meter_clock}, state} ->
        state

      {{:error, why}, state} ->
        warn(state, meter, "meter clock not read, again with the names: #{inspect(why)}")
        state
    end
  end

  defp not_read(state, meter, reason) do
    unless out_of_reach?(state, reason),
      do: warn(state, meter, "firmware names not read, again next round: #{inspect(reason)}")
  end

  defp firmware_read(state, meter, seen, results) do
    names = Map.new(results, fn {name, result} -> {name, name(state, meter, name, result)} end)

    struct!(
      FirmwareRead,
      Map.merge(names, %{
        endpoint: endpoint_ref(state.endpoint),
        unit_id: meter.unit_id,
        meter_serial: seen.serial,
        product_code: seen.product_code,
        timestamp: state.clock.()
      })
    )
  end

  defp name(state, meter, name, {:ok, words}) do
    case Firmware.decode(Map.fetch!(meter.profile.firmware, name), words) do
      {:ok, text} -> text
      {:error, why} -> name(state, meter, name, {:decode, why})
    end
  end

  defp name(state, meter, name, why) do
    warn(state, meter, "firmware name #{name} not given, sent as null: #{inspect(why)}")
    nil
  end

  defp sent(names, read, state) do
    cond do
      not Names.changed?(names, read) -> names
      recorded([read], state) == :ok -> Names.sent(names, read)
      true -> Names.refused(names)
    end
  end

  defp warn(state, meter, message),
    do: Logger.warning("alavi poller #{label(state)} unit #{meter.unit_id}: #{message}")

  # The attempts were made once, for the meter: they count on its first register.
  defp missed_all(state, meter, serial, reason, n) do
    [first | rest] = meter.profile.registers

    [
      missed(state, meter, serial, first, reason, n)
      | Enum.map(rest, &missed(state, meter, serial, &1, reason, 0))
    ]
  end

  # Every probe profile's identity reads at `unit`, in the profile's order,
  # each kept as it came; a failure that ends a meter's reads ends that
  # profile's. With the endpoint down in this job, one unreachable read per profile.
  defp probe_unit(unit, state) do
    probed_at = state.clock.()

    {events, state} =
      Enum.flat_map_reduce(state.endpoint.probe_profiles, state, fn profile, state ->
        probe_profile(unit, profile, probed_at, state)
      end)

    {events, state}
  end

  defp probe_profile(unit, profile, probed_at, state) do
    probe_read = fn check, outcome ->
      %ProbeRead{
        endpoint: endpoint_ref(state.endpoint),
        unit_id: unit,
        probed_at: probed_at,
        profile: profile.name,
        profile_version: profile.version,
        check: check,
        outcome: outcome
      }
    end

    {reads, state} =
      profile.identity
      |> Identity.reads()
      |> Enum.reduce_while({[], state}, fn {check, table, address, count}, {acc, state} ->
        case probe_words(state, {unit, table, address, count}) do
          {:cont, outcome, state} -> {:cont, {[probe_read.(check, outcome) | acc], state}}
          {:halt, outcome, state} -> {:halt, {[probe_read.(check, outcome) | acc], state}}
        end
      end)

    {Enum.reverse(reads), state}
  end

  defp probe_words(%{job: %Job{down: down}} = state, _read) when down != nil,
    do: {:halt, {:error, {:unreachable, down}}, state}

  defp probe_words(state, read) do
    case read_words(state, read, 1) do
      {{:ok, words, _n}, state} -> {:cont, {:ok, words}, state}
      {{:skip_register, error, _n}, state} -> {:cont, {:error, error}, state}
      {{:skip_meter, reason, _n}, state} -> {:halt, {:error, reason}, state}
    end
  end

  # A copy's, a watch's or a clock pass's identity read: missed, whether answered or not.
  defp identify(meter, state) do
    case reach(meter, state) do
      {{:unreached, reason, n, serial}, state} -> {{:missed, reason, n, serial}, state}
      identified -> identified
    end
  end

  # Read every round, so each reading carries what the meter reported in its
  # own round. `:unreached` when the meter did not answer, `:missed` when its
  # answers did not identify it.
  defp reach(_meter, %{job: %Job{down: down}} = state) when down != nil,
    do: {{:unreached, {:unreachable, down}, 0, nil}, state}

  defp reach(meter, state) do
    case read_identity(meter, state) do
      {{:unreached, _reason, _n, _serial} = unreached, state} -> {unreached, state}
      {results, state} -> judged(Identity.verdict(meter.profile.identity, results), meter, state)
    end
  end

  defp read_identity(%Meter{unit_id: unit, profile: %{identity: identity}}, state) do
    identity
    |> Identity.requests()
    |> Enum.reduce_while({%{}, state}, &identity_request(&1, &2, unit, identity))
  end

  defp identity_request({_, _, _, [read]}, acc, unit, identity),
    do: identity_read(read, acc, unit, identity)

  defp identity_request(
         {table, address, count, reads} = request,
         {results, state},
         unit,
         identity
       ) do
    case read_words(state, {unit, table, address, count}, 1) do
      {{:ok, words, _n}, state} ->
        {:cont, {Map.merge(results, Identity.split(request, words)), state}}

      # A meter refuses the whole request if any register in it is missing (an
      # Elite 440 without the unit setting), so each read is made alone, as if never merged.
      {{:skip_register, _error, _n}, state} ->
        identity_reads(reads, {results, state}, unit, identity)

      {{:skip_meter, reason, n}, state} ->
        serial = Identity.observed(identity, results).serial
        {:halt, {{:unreached, reason, n, serial}, state}}
    end
  end

  defp identity_reads(reads, acc, unit, identity) do
    case Enum.reduce_while(reads, acc, &identity_read(&1, &2, unit, identity)) do
      {{:unreached, _reason, _n, _serial}, _state} = unreached -> {:halt, unreached}
      acc -> {:cont, acc}
    end
  end

  defp identity_read({check, table, address, count}, {results, state}, unit, identity) do
    case read_words(state, {unit, table, address, count}, 1) do
      {{:ok, words, _n}, state} ->
        {:cont, {Map.put(results, check, {:ok, words}), state}}

      {{:skip_register, error, _n}, state} ->
        {:cont, {Map.put(results, check, {:error, error}), state}}

      {{:skip_meter, reason, n}, state} ->
        serial = Identity.observed(identity, results).serial
        {:halt, {{:unreached, reason, n, serial}, state}}
    end
  end

  defp judged({outcome, observed}, meter, state) do
    compare_serial(meter, observed.serial, state)
    outcome(outcome, observed, meter, state)
  end

  defp outcome(:ok, %{serial: serial, product_code: code} = seen, _meter, state)
       when is_binary(serial) and is_binary(code),
       do: {{:ok, seen}, state}

  defp outcome({:mismatch, detail}, observed, meter, state) do
    Logger.warning(
      "alavi poller #{label(state)} unit #{meter.unit_id}: profile mismatch: #{detail}"
    )

    {{:missed, {:profile_mismatch, detail}, 0, observed.serial}, state}
  end

  defp outcome({:error, error}, observed, _meter, state),
    do: {{:missed, error, 0, observed.serial}, state}

  defp compare_serial(%Meter{serial: expected} = meter, read, state)
       when is_binary(expected) and is_binary(read) and expected != read do
    Logger.warning(
      "alavi poller #{label(state)} unit #{meter.unit_id}: serial #{inspect(read)} read, " <>
        "#{inspect(expected)} configured; its readings go under the serial read"
    )
  end

  defp compare_serial(_meter, _read, _state), do: :ok

  defp label(%{endpoint: %Endpoint{host: host, port: port}}), do: "#{host}:#{port}"

  defp register(reg, {state, nil}, meter, seen) do
    read = {meter.unit_id, reg.table, reg.address, Register.word_count(reg)}

    case read_words(state, read, 1) do
      {{:ok, words, n}, state} ->
        {decoded(state, meter, seen, reg, words, n), {state, nil}}

      {{:skip_register, error, n}, state} ->
        {missed(state, meter, seen.serial, reg, error, n), {state, nil}}

      {{:skip_meter, reason, n}, state} ->
        {missed(state, meter, seen.serial, reg, reason, n), {state, reason}}
    end
  end

  defp register(reg, {state, skip}, meter, seen),
    do: {missed(state, meter, seen.serial, reg, skip, 0), {state, skip}}

  defp decoded(state, meter, seen, reg, words, n) do
    case Decode.value(reg, words) do
      {:ok, value} ->
        reading(state, meter, seen, reg, value)

      {:error, reason} ->
        %{missed(state, meter, seen.serial, reg, {:decode, reason}, n) | raw_words: words}
    end
  end

  # One read under `Alavi.Poller.Policy`, attempt `n`.
  defp read_words(state, {unit, table, address, count} = read, n) do
    case connected(state) do
      {:ok, state} ->
        sent = now()
        reply = Client.read(state.client, unit, table, address, count)
        state = timed(state, unit, n, now() - sent, reply)
        {result, state} = anomalies(reply, state)
        retried(result, state, read, n)

      {:error, reason, state} ->
        {{:skip_meter, {:unreachable, reason}, n}, state}
    end
  end

  defp retried({:ok, words, client}, state, {unit, _, _, _}, n) do
    state = %{state | client: client, backoff: state.endpoint.reconnect_backoff_ms.min}
    {{:ok, words, n}, answered(state, unit)}
  end

  # Closed on a connection that never sent a byte: the endpoint takes
  # connections and drops them (a gateway whose one connection another client
  # held, 2026-11-22). Unreachable for the rest of this job, as a failed connect
  # is, rather than tried again after each backoff, meter by meter.
  defp retried({:error, :closed, %Client{answered: false} = client}, state, _read, n) do
    why = {:socket, :closed}
    {{:skip_meter, {:unreachable, why}, n}, %{state | client: client, job: down(state.job, why)}}
  end

  defp retried({:error, error, client}, state, {unit, _, _, _} = read, n) do
    state = %{state | client: client}

    case Policy.next(error, n, retry_policy(state)) do
      :retry ->
        read_words(state, read, n + 1)

      {:retry_after, ms} ->
        Process.sleep(ms)
        read_words(state, read, n + 1)

      :skip_meter ->
        {{:skip_meter, error, n}, state}

      :skip_register ->
        {{:skip_register, error, n}, refused(state, unit, error)}
    end
  end

  defp refused(state, unit, {:exception, _code}), do: answered(state, unit)
  defp refused(state, _unit, _not_sent), do: state

  defp answered(state, unit), do: %{state | job: Job.answered(state.job, unit)}

  defp retry_policy(%{job: %Job{kind: :watch}, endpoint: endpoint}), do: %{endpoint | retries: 0}
  defp retry_policy(%{endpoint: endpoint}), do: endpoint

  # One read on the connection held, never reconnecting: a copy's selector
  # session must not move to another connection unseen.
  defp held_read(%{client: %Client{socket: socket}} = state, read) when socket != nil,
    do: held_read(state, read, 1)

  defp held_read(state, _read), do: {{:error, :closed}, state}

  defp held_read(state, {unit, table, address, count} = read, n) do
    sent = now()
    reply = Client.read(state.client, unit, table, address, count)
    state = timed(state, unit, n, now() - sent, reply)

    case anomalies(reply, state) do
      {{:ok, words, client}, state} ->
        {{:ok, words}, %{state | client: client}}

      {{:error, error, client}, state} ->
        held_retry(%{state | client: client}, read, n, error)
    end
  end

  defp held_retry(%{client: %Client{socket: socket}} = state, read, n, error) do
    case Policy.next(error, n, state.endpoint) do
      :retry when socket != nil ->
        held_read(state, read, n + 1)

      {:retry_after, ms} when socket != nil ->
        Process.sleep(ms)
        held_read(state, read, n + 1)

      _skip ->
        {{:error, error}, state}
    end
  end

  defp with_client(state, call) do
    {result, client} = call.(state.client)
    {anomalies, client} = Client.take_anomalies(client)
    {result, noted(%{state | client: client}, anomalies)}
  end

  # The counts are sent, as evidence for the endpoint's timeout; a watch's
  # reads, longer and a second apart, would swamp the polls'.
  defp timed(%{job: %Job{kind: :watch}} = state, _unit, _n, _ms, _reply), do: state

  defp timed(state, unit, n, ms, reply) do
    record = &Latency.record(&1, state.today, n, ms, outcome(reply))
    %{state | latency: Map.update!(state.latency, unit, record)}
  end

  defp outcome({:ok, _words, _client}), do: :ok
  defp outcome({:error, error, _client}), do: error

  # The day each step counts in, from the wall clock; it only moves forward,
  # so a clock set back does not record a day twice.
  defp dated(%{today: nil} = state), do: %{state | today: today(state)}

  defp dated(state) do
    today = today(state)

    if Date.after?(today, state.today) do
      record_days(state)
      %{state | today: today}
    else
      state
    end
  end

  defp today(state), do: DateTime.to_date(state.clock.())

  defp latency(state) do
    by_unit = Map.new(state.latency, fn {unit, latency} -> {unit, Latency.summary(latency)} end)
    Status.latency(state.status, endpoint_ref(state.endpoint), by_unit)
  end

  # A refusal is the sink's to report, as for readings.
  defp record_days(%{today: nil}), do: :ok

  defp record_days(state) do
    days =
      for %Meter{unit_id: unit} <- state.endpoint.meters,
          counts = Latency.counts(state.latency[unit], state.today),
          counts != nil,
          do:
            LatencyDay.new(endpoint_ref(state.endpoint), unit, state.started, state.today, counts)

    if days != [], do: recorded(days, state)
    :ok
  end

  defp anomalies({tag, value, client}, state) do
    {anomalies, client} = Client.take_anomalies(client)
    {{tag, value, client}, noted(state, anomalies)}
  end

  # Logged raw, and each late reply and each reply taken without its CRC
  # counted on the day of the unit it came from, unless in a watch's step,
  # which counts nothing.
  defp noted(state, anomalies),
    do: state |> log_raw(&RawLog.note(&1, anomalies, now())) |> count(anomalies)

  defp count(%{job: %Job{kind: :watch}} = state, _anomalies), do: state

  defp count(state, anomalies) do
    day = state.today || today(state)

    counted =
      for anomaly <- anomalies,
          {unit, count} <- counted(anomaly, day),
          Map.has_key?(state.latency, unit),
          do: {unit, count}

    Enum.reduce(counted, state, fn {unit, count}, state ->
      %{state | latency: Map.update!(state.latency, unit, count)}
    end)
  end

  defp counted(%{kind: :skipped, late: late}, day),
    do: Enum.map(late, fn {unit, kind} -> {unit, &Latency.late(&1, day, kind)} end)

  defp counted(%{kind: :trimmed, unit_id: unit}, day), do: [{unit, &Latency.trimmed(&1, day)}]
  defp counted(_anomaly, _day), do: []

  defp log_raw(state, step) do
    {lines, raw_log} = step.(state.raw_log)
    Enum.each(lines, &Logger.warning/1)
    Status.raw_lines(state.status, lines)
    %{state | raw_log: raw_log}
  end

  defp connected(%{client: %Client{socket: socket}} = state) when socket != nil, do: {:ok, state}

  defp connected(%{endpoint: endpoint} = state) do
    case waited(state.reconnect_at - now()) do
      :ok ->
        connect(state, endpoint)

      :retiring ->
        {:error, {:socket, :retiring}, %{state | job: down(state.job, {:socket, :retiring})}}
    end
  end

  # The reconnect backoff is waited out in this process, which answers nothing
  # meanwhile; a retirement cut it short (an endpoint that closes every
  # connection kept its poller from stopping for minutes, 2026-11-22). The cast
  # goes back in the mailbox for the loop, and the job's reads left are missed,
  # unreachable. With no wait due the job goes on, as a retiring one does.
  defp waited(ms) when ms <= 0, do: :ok

  defp waited(ms) do
    receive do
      {:"$gen_cast", {:retire, _why}} = retire ->
        send(self(), retire)
        :retiring
    after
      ms -> :ok
    end
  end

  defp down(%Job{} = job, reason), do: Job.down(job, reason)
  defp down(nil, _reason), do: nil

  defp connect(state, endpoint) do
    result = Client.connect(endpoint.host, endpoint.port, endpoint.framing, client_opts(endpoint))

    state = %{
      state
      | reconnect_at: now() + state.backoff,
        backoff: Policy.backoff(state.backoff, endpoint.reconnect_backoff_ms)
    }

    case result do
      {:ok, client} ->
        {lines, outage} = Outage.connected(state.outage, now())
        Enum.each(lines, &Logger.info/1)
        {:ok, reconnected(for_job(%{state | client: client, outage: outage}))}

      {:error, reason} ->
        at = %{monotonic: now(), utc: state.clock.()}
        {lines, outage} = Outage.failed(state.outage, reason, state.restore != nil, at)
        Enum.each(lines, &Logger.warning/1)
        job = Job.down(state.job, reason)
        {:error, reason, %{state | client: nil, outage: outage, job: job}}
    end
  end

  defp reconnected(state),
    do: %{
      state
      | queue: Schedule.reconnected(state.queue, now()),
        connections: state.connections + 1
    }

  defp client_opts(%Endpoint{framing: :tcp} = e),
    do: [timeout: e.timeout_ms, max_timeouts: e.max_timeouts, trailing_crc: e.trailing_crc]

  defp client_opts(%Endpoint{framing: :rtu_over_tcp} = e), do: [timeout: e.timeout_ms]

  defp reading(state, %Meter{} = meter, seen, %Register{} = reg, value) do
    %Reading{
      endpoint: endpoint_ref(state.endpoint),
      unit_id: meter.unit_id,
      meter_serial: seen.serial,
      product_code: seen.product_code,
      profile: meter.profile.name,
      profile_version: meter.profile.version,
      register_key: reg.key,
      timestamp: state.clock.(),
      value: value,
      request_id: state.job.request_id
    }
  end

  defp missed(state, %Meter{} = meter, serial, %Register{} = reg, reason, attempts) do
    %MissedRead{
      endpoint: endpoint_ref(state.endpoint),
      unit_id: meter.unit_id,
      meter_serial: serial,
      profile: meter.profile.name,
      profile_version: meter.profile.version,
      register_key: reg.key,
      timestamp: state.clock.(),
      reason: reason,
      attempts: attempts,
      raw_words: nil,
      request_id: state.job.request_id
    }
  end

  defp endpoint_ref(%Endpoint{host: host, port: port}), do: %{host: host, port: port}

  defp now, do: System.monotonic_time(:millisecond)
end
