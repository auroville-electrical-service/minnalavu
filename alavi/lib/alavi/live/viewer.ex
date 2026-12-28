defmodule Alavi.Live.Viewer do
  @forget_ms 60_000

  @moduledoc """
  Holds what the watches started from the status page last had to tell, since
  a page's request ends long before its watch does. Nothing is stored: a
  watch is forgotten #{div(@forget_ms, 1000)} s after it is over.

  The calls to `Alavi.Pollers` are made by the process that asks, never by
  this one: a poller answers `watch/4` only when its step under way ends,
  which other watches' pages do not wait for.
  """

  use GenServer

  alias Alavi.Live.{Sample, Watch}
  alias Alavi.{Poller, Pollers}

  @typedoc "Names a watch to the page that started it; not to be guessed."
  @type id :: String.t()
  @type endpoint :: {String.t(), :inet.port_number()}
  @typedoc """
  The watch's last event, and how long ago it came; `sample`, its last sample,
  whatever came after it, and how long ago that came. `:poller_down`: the
  poller crashed, and the watch with it.
  """
  @type look :: %{
          profile: String.t(),
          event:
            :none
            | {:sample, Sample.t()}
            | {:missed, term(), DateTime.t()}
            | {:ended, Watch.ended() | :poller_down},
          age_ms: non_neg_integer(),
          sample: {Sample.t(), non_neg_integer()} | nil
        }
  @type refusal ::
          :not_running
          | :unknown_endpoint
          | :polled_by_other_system
          | :restarting
          | :poller_down
          | Poller.watch_refusal()

  @type option :: {:name, atom()}

  @spec start_link([option()]) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(__MODULE__, [], Keyword.take(opts, [:name]))

  # contract: test/alavi/live/viewer_test.exs "watch/4"
  @doc """
  Start a watch of the meter at `unit`, of `profile`. Returns when the
  endpoint's poller has finished the step it is in.
  """
  @spec watch(GenServer.name(), Supervisor.supervisor(), endpoint(), {1..247, String.t()}) ::
          {:ok, id()} | {:error, refusal()}
  def watch(viewer, pollers, endpoint, {unit, profile}) do
    with {:ok, to} <- running(viewer),
         {:ok, poller} <- found(pollers, endpoint),
         {:ok, ref} <- Pollers.watch(pollers, endpoint, unit, to),
         do: {:ok, GenServer.call(viewer, {:hold, ref, poller, endpoint, profile})}
  end

  # contract: test/alavi/live/viewer_test.exs "look/3"
  @doc "What the watch last told. Looking keeps it going; `:error` for one not known, or forgotten."
  @spec look(GenServer.server(), Supervisor.supervisor(), id()) :: {:ok, look()} | :error
  def look(viewer, pollers, id) do
    with {:ok, held, look} <- GenServer.call(viewer, {:look, id}) do
      to_poller(look, fn -> Pollers.keep_watch(pollers, held.endpoint, held.ref) end)
      {:ok, look}
    end
  end

  # contract: test/alavi/live/viewer_test.exs "stop/3"
  @spec stop(GenServer.server(), Supervisor.supervisor(), id()) :: :ok | :error
  def stop(viewer, pollers, id) do
    with {:ok, held, look} <- GenServer.call(viewer, {:look, id}),
         do: to_poller(look, fn -> Pollers.unwatch(pollers, held.endpoint, held.ref) end)
  end

  defp to_poller(%{event: {:ended, _why}}, _tell), do: :ok

  # Pollers that are not there have no watch left to tell of.
  defp to_poller(_look, tell) do
    _told = tell.()
    :ok
  catch
    :exit, _reason -> :ok
  end

  # A poller given no process to tell would crash telling it.
  defp running(viewer) do
    case GenServer.whereis(viewer) do
      nil -> {:error, :not_running}
      to -> {:ok, to}
    end
  end

  # Found before the watch starts, so that no crash after goes unnoticed.
  defp found(pollers, endpoint) do
    Pollers.poller(pollers, endpoint)
  catch
    :exit, _reason -> {:error, :not_running}
  end

  # `last`: each watch's last event and last sample, and when each came, by
  # its ref; its first may come before it is held. `held`: what `watch/4`
  # gave, by ID.
  @impl true
  def init([]), do: {:ok, %{last: %{}, held: %{}}}

  @impl true
  def handle_call({:hold, ref, poller, endpoint, profile}, _from, state) do
    id = Base.url_encode64(:crypto.strong_rand_bytes(16), padding: false)
    monitor = Process.monitor(poller)
    held = %{ref: ref, endpoint: endpoint, profile: profile, monitor: monitor}
    state = %{state | last: Map.put_new(state.last, ref, %{event: :none, at: now(), sample: nil})}
    {:reply, id, put_in(state.held[id], held)}
  end

  def handle_call({:look, id}, _from, state) do
    case state.held do
      %{^id => held} ->
        {:reply, {:ok, held, look_at(held, Map.fetch!(state.last, held.ref), now())}, state}

      _ ->
        {:reply, :error, state}
    end
  end

  @impl true
  def handle_info({:alavi_watch, ref, event}, state), do: {:noreply, told(state, ref, event)}

  def handle_info({:DOWN, monitor, :process, _pid, _reason}, state) do
    case Enum.find(state.held, fn {_id, held} -> held.monitor == monitor end) do
      {_id, %{ref: ref}} -> {:noreply, down(state, ref)}
      nil -> {:noreply, state}
    end
  end

  def handle_info({:forget, ref}, state) do
    {gone, held} = Map.split_with(state.held, fn {_id, held} -> held.ref == ref end)
    for {_id, %{monitor: monitor}} <- gone, do: Process.demonitor(monitor, [:flush])
    {:noreply, %{state | held: held, last: Map.delete(state.last, ref)}}
  end

  defp look_at(held, %{event: event, at: at, sample: sample}, now) do
    aged = with {sample, sampled_at} <- sample, do: {sample, now - sampled_at}
    %{profile: held.profile, event: event, age_ms: now - at, sample: aged}
  end

  # A poller that stops as told ends its watch first, and that is the reason to show.
  defp down(state, ref) do
    case state.last[ref] do
      %{event: {:ended, _why}} -> state
      _ -> told(state, ref, {:ended, :poller_down})
    end
  end

  defp told(state, ref, event) do
    if match?({:ended, _}, event), do: Process.send_after(self(), {:forget, ref}, @forget_ms)
    at = now()
    put_in(state.last[ref], %{event: event, at: at, sample: sampled(event, at, state.last[ref])})
  end

  defp sampled({:sample, sample}, at, _last), do: {sample, at}
  defp sampled(_event, _at, %{sample: sample}), do: sample
  defp sampled(_event, _at, nil), do: nil

  defp now, do: System.monotonic_time(:millisecond)
end
