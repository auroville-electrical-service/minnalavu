defmodule Alavi.Copy.Run do
  @moduledoc """
  One night's copy of an endpoint's meters, and how far it has got: the
  poller runs one phase of it per step (`Alavi.Copy.Copier`). Per meter, a
  visit: its identity and clock, then per store a selector session opened,
  its stamps scanned newest first, the entries due copied one per step, and
  the session closed; then its clock again. After its nightly stores, the
  visit copies those the night's fills (`Alavi.Copy.Fill`) still owe for the
  serial the meter reported, one pass each, and `filled` collects each fill's
  meter and store that finished.

  A store that failed for a passing reason (`Alavi.Copy.Failure`), and what
  an ended visit or run did not get to, is `left`, per meter: the poller
  copies it again the same night (`again/2`).

  A run asked to stop (`stop/2`) stops at an entry boundary: a session open
  is closed first, and the visit's clock read, before it is done.
  """

  alias Alavi.Config.Meter
  alias Alavi.Copy.{Fill, Progress, Stores}
  alias Alavi.Profile.Stored
  alias Alavi.Selectors.Session

  @enforce_keys [:meters, :only, :fills, :filled, :phase, :stop, :fault, :unreached, :left]
  defstruct @enforce_keys

  @typedoc "Why a run stopped before its meters were done."
  @type stop :: :window | :retiring

  @typedoc "Meters, each with the nightly stores still to copy: none where only a fill is."
  @type left :: [{Meter.t(), [Stores.store()]}]

  @typedoc "A store's copy in a visit: the nightly one, from its progress, or a fill's."
  @type pass :: {Stores.store(), :nightly | Fill.t()}

  @typedoc "A meter visited: what it reported, its progress so far and the passes left."
  @type visit :: %{
          meter: Meter.t(),
          serial: String.t(),
          product_code: String.t(),
          progress: Progress.t(),
          clock: [0..0xFFFF],
          stores: [pass()]
        }

  @typedoc """
  A store with its session open: what the meter holds (`available`, the
  load survey's `mask`, interval and `parameters`), the slots left to scan
  and what the scan `found`, the entries `due`, `done` of `of`, and the day
  the load survey's day selector shows. `connection` is the poller's
  connection the session was opened on.
  """
  @type scope :: %{
          store: Stores.store(),
          pass: :nightly | Fill.t(),
          ended: :older | :exhausted | nil,
          session: Session.t(),
          connection: non_neg_integer(),
          available: non_neg_integer(),
          mask: non_neg_integer() | nil,
          interval: [0..0xFFFF] | nil,
          parameters: [Stored.parameter()] | nil,
          slots: [Stores.slot()],
          found: [{Stores.slot(), NaiveDateTime.t()}],
          due: [Stores.item()],
          done: non_neg_integer(),
          of: non_neg_integer(),
          day: Stores.slot() | nil,
          rescans: non_neg_integer()
        }

  @type phase ::
          {:visit, Meter.t()}
          | {:open, visit()}
          | {:scan, visit(), scope()}
          | {:copy, visit(), scope()}
          | {:close, visit(), scope()}
          | {:end_visit, visit()}
          | :done

  @typedoc """
  `fault`: a visit was cut short, or the run ended with a restore owed.
  `unreached`: the meters not visited because the endpoint could not be
  reached, the first of them the one whose identity read found it so.
  """
  @type t :: %__MODULE__{
          meters: [Meter.t()],
          only: left(),
          fills: [Fill.t()],
          filled: [{String.t(), String.t(), Stores.store()}],
          phase: phase(),
          stop: stop() | nil,
          fault: boolean(),
          unreached: boolean(),
          left: left()
        }

  # contract: test/alavi/copy/run_test.exs "new/1"
  @spec new([Meter.t()], [Fill.t()]) :: t()
  def new(meters, fills \\ []),
    do:
      next_meter(%__MODULE__{
        meters: meters,
        only: [],
        fills: fills,
        filled: [],
        phase: :done,
        stop: nil,
        fault: false,
        unreached: false,
        left: []
      })

  # contract: test/alavi/copy/run_test.exs "again/2"
  @doc "A run over what an earlier one `left`: those meters, and of their nightly stores those named."
  @spec again(left(), [Fill.t()]) :: t()
  def again(left, fills), do: %{new(Enum.map(left, &elem(&1, 0)), fills) | only: left}

  # contract: test/alavi/copy/run_test.exs "again/2"
  @doc "The nightly stores this run copies of `meter`."
  @spec stores(t(), Meter.t()) :: [Stores.store()]
  def stores(%__MODULE__{only: only}, meter) do
    {_meter, stores} = List.keyfind(only, meter, 0, {meter, Stores.all()})
    stores
  end

  # contract: test/alavi/copy/run_test.exs "again/2"
  @doc "`stores` of `meter` are to be copied again; none, when it was a fill's pass that failed."
  @spec leave(t(), Meter.t(), [Stores.store()]) :: t()
  def leave(%__MODULE__{left: left} = run, meter, stores) do
    {_meter, had} = List.keyfind(left, meter, 0, {meter, []})
    %{run | left: List.keystore(left, meter, 0, {meter, Enum.uniq(had ++ stores)})}
  end

  defp leave_rest(%__MODULE__{meters: meters} = run),
    do: Enum.reduce(meters, run, &leave(&2, &1, stores(run, &1)))

  # contract: test/alavi/copy_test.exs "fill"
  @doc "The passes a visit makes of `meter`, which reported `serial`: its nightly stores, then the fills'."
  @spec passes(t(), Meter.t(), String.t()) :: [pass()]
  def passes(%__MODULE__{fills: fills} = run, meter, serial),
    do:
      Enum.map(stores(run, meter), &{&1, :nightly}) ++
        for(fill <- fills, store <- Fill.due(fill, serial), do: {store, fill})

  # contract: test/alavi/copy_test.exs "fill"
  @doc "The fill `id`'s copy of `serial`'s `store` has finished."
  @spec filled(t(), String.t(), String.t(), Stores.store()) :: t()
  def filled(%__MODULE__{} = run, id, serial, store),
    do: %{run | filled: [{id, serial, store} | run.filled]}

  # contract: test/alavi/copy/run_test.exs "new/1"
  @doc "Stop at the next entry boundary; the first reason given stands."
  @spec stop(t(), stop()) :: t()
  def stop(%__MODULE__{stop: nil} = run, why), do: %{run | stop: why, phase: halted(run.phase)}
  def stop(%__MODULE__{} = run, _why), do: run

  # contract: test/alavi/copy/run_test.exs "new/1"
  @doc "On to the next meter's visit, or done: no visit starts once the run is stopping."
  @spec next_meter(t()) :: t()
  def next_meter(%__MODULE__{stop: nil, meters: [meter | rest]} = run),
    do: %{run | meters: rest, phase: {:visit, meter}}

  def next_meter(%__MODULE__{} = run), do: %{run | meters: [], phase: :done}

  @doc """
  Ended with a restore owed, from a failed close or a session that cannot
  open until it is done; the meters after this one are left.
  """
  @spec faulted(t()) :: t()
  def faulted(%__MODULE__{} = run),
    do: %{leave_rest(run) | meters: [], phase: :done, fault: true}

  # contract: test/alavi/copy_test.exs "copy"
  @doc """
  A visit cut short by a lost connection: on to the next meter. The poller
  does the restore owed first, so the next session opens on a clean meter.
  """
  @spec cut(t()) :: t()
  def cut(%__MODULE__{} = run), do: %{next_meter(run) | fault: true}

  @doc """
  The endpoint could not be reached in `meter`'s visit: the run ends, and
  these `stores` of it, and the meters after it, are left.
  """
  @spec unreached(t(), Meter.t(), [Stores.store()]) :: t()
  def unreached(%__MODULE__{} = run, meter, stores) do
    run = run |> leave(meter, stores) |> leave_rest()
    %{run | meters: [], phase: :done, unreached: true}
  end

  @spec done?(t()) :: boolean()
  def done?(%__MODULE__{phase: phase}), do: phase == :done

  @doc """
  How the run ended: done, stopped, faulted (a visit cut short on the way),
  or with the endpoint unreached. One done may still have `left` stores.
  """
  @spec outcome(t()) :: :done | stop() | :fault | :unreachable
  def outcome(%__MODULE__{fault: true}), do: :fault
  def outcome(%__MODULE__{unreached: true}), do: :unreachable
  def outcome(%__MODULE__{stop: nil}), do: :done
  def outcome(%__MODULE__{stop: why}), do: why

  # contract: test/alavi/copy/run_test.exs "again/2"
  @doc "Whether the run, once done, leaves nothing of its night's copy to do."
  @spec complete?(t()) :: boolean()
  def complete?(%__MODULE__{left: left} = run), do: outcome(run) == :done and left == []

  defp halted({:visit, _meter}), do: :done
  defp halted({:open, visit}), do: {:end_visit, visit}
  defp halted({:scan, visit, scope}), do: {:close, %{visit | stores: []}, scope}
  defp halted({:copy, visit, scope}), do: {:close, %{visit | stores: []}, scope}
  defp halted({:close, visit, scope}), do: {:close, %{visit | stores: []}, scope}
  defp halted(phase), do: phase
end
