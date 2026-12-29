defmodule Simulator.Server do
  # Handlers ask this process for every response, so values and faults changed
  # mid-test take effect on the next request.

  use GenServer

  alias Simulator.{Faults, Meter, Protocol}

  @listen_opts [:binary, active: false, reuseaddr: true, ip: {127, 0, 0, 1}]

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    case :gen_tcp.listen(Keyword.fetch!(opts, :port), @listen_opts) do
      {:ok, listen} ->
        {:ok, port} = :inet.port(listen)
        now = Keyword.fetch!(opts, :now)
        started = now.()

        {:ok,
         %{
           listen: listen,
           port: port,
           acceptor: acceptor(listen),
           offline: nil,
           framing: Keyword.fetch!(opts, :framing),
           meters: opts |> Keyword.fetch!(:meters) |> Enum.map(&Meter.anchor(&1, started)),
           now: now,
           max_connections: Keyword.fetch!(opts, :max_connections),
           missing_units: Keyword.fetch!(opts, :missing_units),
           faults: %Faults{},
           handlers: MapSet.new()
         }}

      {:error, reason} ->
        {:stop, {:listen, reason}}
    end
  end

  @impl true
  def handle_call(:port, _from, state), do: {:reply, state.port, state}

  def handle_call(:admit, _from, state) do
    if MapSet.size(state.handlers) < state.max_connections do
      framing = state.framing
      server = self()
      handler = spawn_link(fn -> handle(framing, server) end)
      {:reply, {:ok, handler}, %{state | handlers: MapSet.put(state.handlers, handler)}}
    else
      {:reply, :reject, state}
    end
  end

  def handle_call({:respond, _unit_id, _pdu}, _from, %{offline: fillers} = state)
      when fillers != nil,
      do: {:reply, {:silent, state.faults}, state}

  def handle_call({:respond, unit_id, <<fc, address::16, _::binary>>}, _from, state)
      when is_map_key(state.faults.gateway_misses, {unit_id, address}) and
             :erlang.map_get({unit_id, address}, state.faults.gateway_misses) > 0 do
    misses = Map.update!(state.faults.gateway_misses, {unit_id, address}, &(&1 - 1))
    faults = %{state.faults | gateway_misses: misses}
    {:reply, {{:reply, <<fc + 0x80, 0x0B>>}, faults}, %{state | faults: faults}}
  end

  def handle_call({:respond, unit_id, <<_fc, address::16, _::binary>>}, _from, state)
      when is_map_key(state.faults.two_byte_misses, {unit_id, address}) do
    {{n, as}, misses} = Map.pop!(state.faults.two_byte_misses, {unit_id, address})
    misses = if n > 1, do: Map.put(misses, {unit_id, address}, {n - 1, as}), else: misses
    faults = %{state.faults | two_byte_misses: misses}
    {:reply, {{:reply_as, as, <<0x0B>>}, faults}, %{state | faults: faults}}
  end

  def handle_call({:respond, unit_id, <<_fc, address::16, _::binary>>}, _from, state)
      when is_map_key(state.faults.unanswered, {unit_id, address}) and
             :erlang.map_get({unit_id, address}, state.faults.unanswered) > 0 do
    left = Map.update!(state.faults.unanswered, {unit_id, address}, &(&1 - 1))
    faults = %{state.faults | unanswered: left}
    {:reply, {:silent, faults}, %{state | faults: faults}}
  end

  def handle_call({:respond, unit_id, pdu}, _from, state) do
    host_ms = state.now.()

    case Protocol.respond(state.meters, state.faults, unit_id, pdu, state.missing_units, host_ms) do
      {:write, reply, meter} ->
        padded({:reply, reply}, unit_id, pdu, change(state, unit_id, fn _ -> meter end))

      response ->
        padded(response, unit_id, pdu, state)
    end
  end

  def handle_call({:put, unit_id, key, value}, _from, state),
    do: {:reply, :ok, change(state, unit_id, &Meter.put(&1, key, value))}

  def handle_call({:identify, unit_id, check, value}, _from, state),
    do: {:reply, :ok, change(state, unit_id, &Meter.identify(&1, check, value))}

  def handle_call({:select, unit_id, address, value}, _from, state),
    do: {:reply, :ok, change(state, unit_id, &Meter.select(&1, address, value))}

  def handle_call({:live, unit_id, key, value}, _from, state),
    do: {:reply, :ok, change(state, unit_id, &Meter.live(&1, key, value))}

  def handle_call({:name, unit_id, name, value}, _from, state),
    do: {:reply, :ok, change(state, unit_id, &Meter.name(&1, name, value))}

  def handle_call({:faults, changes}, _from, state),
    do: {:reply, :ok, %{state | faults: struct!(state.faults, changes)}}

  # The listener is replaced by one with the shortest queue, filled by
  # connections never accepted, so the kernel drops each new SYN: a connect
  # times out, as to a host that is gone, rather than being refused.
  def handle_call(:offline, _from, %{offline: nil} = state) do
    :ok = :gen_tcp.close(state.listen)
    {:ok, listen} = :gen_tcp.listen(state.port, [{:backlog, 0} | @listen_opts])
    {:reply, :ok, %{state | listen: listen, acceptor: nil, offline: fill(state.port, [])}}
  end

  def handle_call(:offline, _from, state), do: {:reply, :ok, state}

  def handle_call(:online, _from, %{offline: nil} = state), do: {:reply, :ok, state}

  def handle_call(:online, _from, %{offline: fillers} = state) do
    Enum.each(fillers, &:gen_tcp.close/1)
    :ok = :gen_tcp.close(state.listen)
    {:ok, listen} = :gen_tcp.listen(state.port, @listen_opts)
    {:reply, :ok, %{state | listen: listen, acceptor: acceptor(listen), offline: nil}}
  end

  @impl true
  def handle_info({:EXIT, acceptor, reason}, %{acceptor: acceptor} = state),
    do: {:stop, reason, state}

  def handle_info({:EXIT, pid, _reason}, state),
    do: {:noreply, %{state | handlers: MapSet.delete(state.handlers, pid)}}

  # The fill's last connect times out, and that can leave gen_tcp's timer
  # message behind (`inet:stop_timer/1` flushes it with `after 0`).
  def handle_info({:timeout, _timer, :inet}, state), do: {:noreply, state}

  # A reply with its RTU CRC past its data, while its fault counts any left.
  defp padded({:reply, <<fc, _::binary>> = reply}, unit_id, <<fc, address::16, _::binary>>, state) do
    case state.faults.padded_replies do
      %{{^unit_id, ^address} => n} when n > 0 ->
        replies = Map.put(state.faults.padded_replies, {unit_id, address}, n - 1)
        faults = %{state.faults | padded_replies: replies}
        crc = Protocol.crc(<<unit_id, reply::binary>>)
        {:reply, {{:reply, reply <> <<crc::little-16>>}, faults}, %{state | faults: faults}}

      _ ->
        {:reply, {{:reply, reply}, state.faults}, state}
    end
  end

  defp padded(response, _unit_id, _pdu, state), do: {:reply, {response, state.faults}, state}

  @impl true
  def terminate(_reason, state), do: :gen_tcp.close(state.listen)

  # Connects until one times out: the queue is then full. The bound only
  # stops a kernel that never drops a SYN from hanging the simulator.
  defp fill(port, fillers) when length(fillers) < 16 do
    case :gen_tcp.connect(~c"127.0.0.1", port, [active: false], 50) do
      {:ok, socket} -> fill(port, [socket | fillers])
      {:error, :timeout} -> fillers
    end
  end

  defp fill(_port, _fillers),
    do: raise("the listener's queue never filled, so new connects are not timing out")

  defp acceptor(listen) do
    server = self()
    spawn_link(fn -> accept(listen, server) end)
  end

  defp change(state, unit_id, change) do
    meters =
      Enum.map(state.meters, fn
        %Meter{unit_id: ^unit_id} = meter -> change.(meter)
        meter -> meter
      end)

    %{state | meters: meters}
  end

  defp accept(listen, server) do
    case :gen_tcp.accept(listen) do
      {:ok, socket} ->
        hand_over(socket, GenServer.call(server, :admit))
        accept(listen, server)

      {:error, :closed} ->
        :ok
    end
  end

  # A full endpoint closes extra connections at once, as many Ethernet bridges do.
  defp hand_over(socket, :reject), do: :gen_tcp.close(socket)

  defp hand_over(socket, {:ok, handler}) do
    :ok = :gen_tcp.controlling_process(socket, handler)
    send(handler, {:socket, socket})
  end

  defp handle(framing, server) do
    receive do
      {:socket, socket} -> serve(socket, framing, server, <<>>)
    end
  end

  defp serve(socket, framing, server, buffer) do
    case Protocol.decode_request(framing, buffer) do
      {:ok, request, rest} ->
        case reply(socket, framing, server, request) do
          :drop -> :gen_tcp.close(socket)
          :ok -> serve(socket, framing, server, rest)
        end

      :incomplete ->
        receive_more(socket, framing, server, buffer)

      {:error, :bad_crc} ->
        # A meter ignores a corrupted frame; the stream is lost, so drop it.
        serve(socket, framing, server, <<>>)
    end
  end

  defp receive_more(socket, framing, server, buffer) do
    case :gen_tcp.recv(socket, 0) do
      {:ok, bytes} -> serve(socket, framing, server, buffer <> bytes)
      {:error, _closed} -> :gen_tcp.close(socket)
    end
  end

  defp reply(socket, framing, server, request) do
    case GenServer.call(server, {:respond, request.unit_id, request.pdu}) do
      {:silent, _faults} ->
        :ok

      {:drop, _faults} ->
        :drop

      {{:reply, pdu}, faults} ->
        send_response(socket, framing, faults, request, pdu)

      {{:reply_as, unit_id, pdu}, faults} ->
        send_response(socket, framing, faults, %{request | unit_id: unit_id}, pdu)
    end
  end

  defp send_response(socket, framing, faults, request, pdu) do
    Process.sleep(faults.delay_ms)
    _ = :gen_tcp.send(socket, Protocol.encode_response(framing, faults, request, pdu))
    :ok
  end
end
