defmodule Alavi.Poller.Job do
  @moduledoc """
  A job on one endpoint, and how far it has got: the poller runs one step of
  it per message. A poll round's steps are one per meter (its identity and
  registers), then one per meter identified in the round (its firmware
  names), in the order the meters were read.

  A read on demand's steps are one per named meter, the same as a round's
  meter steps, and no names: those are read daily (`Alavi.Poller.Names`), and
  the round that follows reads them when due, so a read on demand asked to
  answer in seconds is not lengthened by them.

  A copy (`copy/2`) runs an `Alavi.Copy.Run` a phase per step: an entry
  copied, a selector session opened or closed, a meter's clock read, so polls
  and reads on demand go between them.

  A probe (`probe/2`) is one step per unit it probes: every loaded
  profile's identity reads at that unit.

  A watch (`watch/2`) is an operator's live view of one meter
  (`Alavi.Live.Watch`), a step per second until it is over; `not_before`
  holds back each next one.

  A clock pass (`clock/2`) is one step per meter (`Alavi.ClockPass`), each
  meter held back until its own time, the first due first.

  A restore (`restore/2`) is one step, putting back the selectors a session
  saved (`Alavi.Selectors.Session.restore/3`); while it waits to be retried,
  `not_before` holds it back, and `held` says whether for a connection or
  for its backoff.
  """

  # contract: test/alavi/poller/job_test.exs "poll_round/2"

  alias Alavi.Config.Meter
  alias Alavi.Copy.{Fill, Run}
  alias Alavi.Live.Watch
  alias Alavi.{MissedRead, Reading}
  alias Alavi.Profile.Identity

  @enforce_keys [
    :kind,
    :meters,
    :started,
    :meters_left,
    :names_left,
    :events,
    :down,
    :requester,
    :request_id,
    :not_before,
    :held,
    :copy,
    :answered,
    :unreached,
    :probe_left,
    :watch,
    :clock_left
  ]
  defstruct @enforce_keys

  @type kind :: :poll_round | :read_on_demand | :restore | :copy | :probe | :watch | :clock
  @type held :: :connection | :backoff
  @typedoc "Who asked for a read on demand, and the reference they are told it by."
  @type requester :: {pid(), reference()}
  @type event :: Reading.t() | MissedRead.t()
  @typedoc """
  A meter whose identity was read, what it reported, and why its register
  reads stopped (`nil` when they did not), for its names step.
  """
  @type identified :: {Meter.t(), Identity.observed(), term()}
  @typedoc """
  How a meter's step went. `:answered`: every read got a reply, if only an
  exception a retry cannot change. The rest missed reads for want of an answer:
  `:cut_short` after some answer, `:silent` with none, `:unreachable` with none
  because the connection failed, which says nothing about the meter.
  """
  @type outcome :: :answered | :cut_short | :silent | :unreachable
  @type step ::
          {:meter, Meter.t()}
          | {:names, identified()}
          | {:copy, Run.t()}
          | {:probe, 1..247}
          | {:watch, Watch.t()}
          | {:clock, Meter.t()}

  @type t :: %__MODULE__{
          kind: kind(),
          meters: [Meter.t()],
          started: integer(),
          meters_left: [Meter.t()],
          names_left: [identified()],
          events: [[event()]],
          down: term(),
          requester: requester() | nil,
          request_id: String.t() | nil,
          not_before: integer() | nil,
          held: held() | nil,
          copy: Run.t() | nil,
          answered: MapSet.t(1..247),
          unreached: %{(1..247) => term()},
          probe_left: [1..247],
          watch: Watch.t() | nil,
          clock_left: [{Meter.t(), not_before :: integer()}]
        }

  @doc "A round over `meters`, started at `started` (monotonic milliseconds)."
  @spec poll_round([Meter.t()], integer()) :: t()
  def poll_round(meters, started) do
    %__MODULE__{
      kind: :poll_round,
      meters: meters,
      started: started,
      meters_left: meters,
      names_left: [],
      events: [],
      down: nil,
      requester: nil,
      request_id: nil,
      not_before: nil,
      held: nil,
      copy: nil,
      answered: MapSet.new(),
      unreached: %{},
      probe_left: [],
      watch: nil,
      clock_left: []
    }
  end

  # contract: test/alavi/poller/job_test.exs "copy/2"
  @doc """
  A copy of the stored entries of `meters`, and of what `fills` still owe,
  started at `started` (monotonic milliseconds).
  """
  @spec copy([Meter.t()], [Fill.t()], integer()) :: t()
  def copy(meters, fills, started),
    do: %{poll_round([], started) | kind: :copy, copy: Run.new(meters, fills)}

  @doc "A copy, the same night, of what an earlier one `left`."
  @spec copy_again(Run.left(), [Fill.t()], integer()) :: t()
  def copy_again(left, fills, started),
    do: %{poll_round([], started) | kind: :copy, copy: Run.again(left, fills)}

  @doc "The copy's run after its step."
  @spec copied(t(), Run.t()) :: t()
  def copied(%__MODULE__{kind: :copy} = job, run), do: %{job | copy: run}

  # contract: test/alavi/poller/job_test.exs "probe/2"
  @doc "A probe of `units`, started at `started` (monotonic milliseconds)."
  @spec probe([1..247, ...], integer()) :: t()
  def probe([_ | _] = units, started),
    do: %{poll_round([], started) | kind: :probe, probe_left: units}

  @doc "The probe's step at its first unit left done."
  @spec probed(t()) :: t()
  def probed(%__MODULE__{kind: :probe, probe_left: [_ | rest]} = job),
    do: %{job | probe_left: rest}

  # contract: test/alavi/poller/job_test.exs "watch/2"
  @doc "A watch, its next step not before `not_before` (monotonic milliseconds)."
  @spec watch(Watch.t(), integer()) :: t()
  def watch(%Watch{} = watch, not_before),
    do: %{poll_round([], not_before) | kind: :watch, watch: watch, not_before: not_before}

  # contract: test/alavi/poller/job_test.exs "clock/2"
  @doc "A clock pass over `meters`, started at `started` (monotonic milliseconds)."
  @spec clock([Meter.t(), ...], integer()) :: t()
  def clock([_ | _] = meters, started),
    do: clock_left(%{poll_round([], started) | kind: :clock}, Enum.map(meters, &{&1, started}))

  @doc "The clock pass's step at its first meter left done."
  @spec clocked(t()) :: t()
  def clocked(%__MODULE__{kind: :clock, clock_left: [_ | rest]} = job), do: clock_left(job, rest)

  @doc "The clock pass's first meter left tried again, not before `at`."
  @spec clock_later(t(), integer()) :: t()
  def clock_later(%__MODULE__{kind: :clock, clock_left: [{meter, _} | rest]} = job, at),
    do: clock_left(job, [{meter, at} | rest])

  @doc "None of the clock pass's meters left tried before `at`."
  @spec clocks_later(t(), integer()) :: t()
  def clocks_later(%__MODULE__{kind: :clock, clock_left: left} = job, at),
    do: clock_left(job, Enum.map(left, fn {meter, held} -> {meter, max(held, at)} end))

  # A pass held back is not down when it goes on: the endpoint is tried afresh.
  defp clock_left(job, []), do: %{job | clock_left: [], not_before: nil}

  defp clock_left(job, left) do
    [{_meter, at} | _] = left = Enum.sort_by(left, &elem(&1, 1))
    down = if job.not_before == at, do: job.down
    %{job | clock_left: left, not_before: at, down: down}
  end

  # contract: test/alavi/poller/job_test.exs "restore/2"
  @doc "A restore of an endpoint's owed selectors, not run before `not_before` (monotonic milliseconds)."
  @spec restore(integer(), held()) :: t()
  def restore(not_before, held),
    do: %{poll_round([], not_before) | kind: :restore, not_before: not_before, held: held}

  @doc "Whether the job may run at `now`."
  @spec ready?(t(), integer()) :: boolean()
  def ready?(%__MODULE__{not_before: nil}, _now), do: true
  def ready?(%__MODULE__{not_before: at}, now), do: at <= now

  # contract: test/alavi/poller/job_test.exs "read_on_demand/4"
  @doc """
  A read on demand of the `units` named, from the endpoint's `meters`, in
  their chain order, started at `started` (monotonic milliseconds). Its
  readings and missed reads carry `request_id`.
  """
  @spec read_on_demand([Meter.t()], [1..247], integer(), requester(), String.t() | nil) ::
          {:ok, t()} | {:error, :no_units | {:unknown_units, [term()]}}
  def read_on_demand(meters, units, started, requester, request_id \\ nil)

  def read_on_demand(_meters, [], _started, _requester, _request_id), do: {:error, :no_units}

  def read_on_demand(meters, units, started, requester, request_id) when is_list(units) do
    known = Enum.map(meters, & &1.unit_id)

    case Enum.reject(units, &(&1 in known)) do
      [] ->
        named = Enum.filter(meters, &(&1.unit_id in units))
        job = poll_round(named, started)
        {:ok, %{job | kind: :read_on_demand, requester: requester, request_id: request_id}}

      unknown ->
        {:error, {:unknown_units, Enum.uniq(unknown)}}
    end
  end

  @spec next(t()) :: step() | :done
  def next(%__MODULE__{kind: :copy, copy: run}),
    do: if(Run.done?(run), do: :done, else: {:copy, run})

  def next(%__MODULE__{kind: :probe, probe_left: [unit | _]}), do: {:probe, unit}
  def next(%__MODULE__{kind: :watch, watch: %Watch{phase: {:ended, _why}}}), do: :done
  def next(%__MODULE__{kind: :watch, watch: watch}), do: {:watch, watch}
  def next(%__MODULE__{kind: :clock, clock_left: [{meter, _at} | _]}), do: {:clock, meter}
  def next(%__MODULE__{meters_left: [meter | _]}), do: {:meter, meter}
  def next(%__MODULE__{names_left: [identified | _]}), do: {:names, identified}
  def next(%__MODULE__{}), do: :done

  @doc "The meter step done, with its events, and the meter if it was identified."
  @spec polled(t(), [event()], identified() | nil) :: t()
  def polled(%__MODULE__{meters_left: [_ | rest]} = job, events, identified) do
    %{
      job
      | meters_left: rest,
        events: [events | job.events],
        names_left: job.names_left ++ named(job.kind, identified)
    }
  end

  defp named(:poll_round, identified), do: List.wrap(identified)
  defp named(:read_on_demand, _identified), do: []

  @doc """
  The meter at `unit` answered a request, with data or with an exception reply
  of its own, not a busy or gateway one.
  """
  @spec answered(t(), 1..247) :: t()
  def answered(%__MODULE__{} = job, unit), do: %{job | answered: MapSet.put(job.answered, unit)}

  @doc """
  The meter at `unit` missed reads in its step for want of an answer, before
  or after readings: a timeout, a lost or refused connection, or a busy or
  gateway exception that ended the meter's reads (`Alavi.Poller.Policy`),
  not exception replies alone. `reason` is what ended its reads.
  """
  @spec unreached(t(), 1..247, term()) :: t()
  def unreached(%__MODULE__{} = job, unit, reason),
    do: %{job | unreached: Map.put(job.unreached, unit, reason)}

  # contract: test/alavi/poller/job_test.exs "outcome/2"
  @doc "How the step of the meter at `unit` went, once it is done."
  @spec outcome(t(), 1..247) :: outcome()
  def outcome(%__MODULE__{answered: answered, unreached: unreached}, unit) do
    case unreached do
      %{^unit => reason} -> if unit in answered, do: :cut_short, else: unanswered(reason)
      _reached -> :answered
    end
  end

  defp unanswered({:unreachable, _reason}), do: :unreachable
  defp unanswered({:socket, _reason}), do: :unreachable
  defp unanswered(:closed), do: :unreachable
  defp unanswered(_reason), do: :silent

  @doc "The names step done."
  @spec named(t()) :: t()
  def named(%__MODULE__{meters_left: [], names_left: [_ | rest]} = job),
    do: %{job | names_left: rest}

  @doc "The endpoint could not be reached: the round's later reads are not tried."
  @spec down(t(), term()) :: t()
  def down(%__MODULE__{} = job, reason), do: %{job | down: reason}

  @doc "Every meter step's events so far, in the order the steps ran."
  @spec events(t()) :: [event()]
  def events(%__MODULE__{events: events}), do: events |> Enum.reverse() |> Enum.concat()
end
