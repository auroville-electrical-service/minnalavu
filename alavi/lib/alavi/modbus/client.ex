defmodule Alavi.Modbus.Client do
  @moduledoc """
  A Modbus client for one TCP endpoint, one request in flight at a time. It
  sends reads, `Alavi.Modbus.UtcOffsetRead`'s among them, and the writes
  `Alavi.Modbus.Selector` and `Alavi.Modbus.ClockWrite` build. Reconnecting
  is not free: small bridges may hold a closed connection's slot for a while
  and refuse the next one.
  """

  alias Alavi.Modbus.{ClockWrite, CRC, Framing, PDU, Selector, UtcOffsetRead}

  @enforce_keys [:socket, :framing, :timeout, :max_timeouts]
  defstruct [
    :socket,
    :framing,
    :timeout,
    :max_timeouts,
    trailing_crc: false,
    gateway_retries: 0,
    two_byte_misses: false,
    transaction_id: 0,
    timeouts: 0,
    buffer: <<>>,
    anomalies: [],
    answered: false
  ]

  @typedoc """
  `timeouts` counts timeouts in a row; `anomalies` are those not yet taken,
  newest first; `answered`, whether the connection has sent a byte;
  `trailing_crc`, whether a TCP reply may carry its RTU CRC past its PDU;
  `gateway_retries`, how many times a request the gateway answers with
  exception 0A or 0B (it did not reach the meter) is sent again
  (`gateway_retries/2`); `two_byte_misses`, whether a read takes a gateway's
  two-byte reply as exception 0B (`two_byte_misses/2`).
  """
  @type t :: %__MODULE__{
          socket: :gen_tcp.socket() | nil,
          framing: Framing.t(),
          timeout: pos_integer(),
          max_timeouts: pos_integer(),
          trailing_crc: boolean(),
          gateway_retries: non_neg_integer(),
          two_byte_misses: boolean(),
          transaction_id: Framing.transaction_id(),
          timeouts: non_neg_integer(),
          buffer: binary(),
          anomalies: [anomaly()],
          answered: boolean()
        }

  @typedoc """
  Bytes from the endpoint that were not a usable reply as they came, during a
  request to `unit_id`. `:skipped` is what was dropped ahead of the reply (or
  of the timeout, if none came), with `late`, the stale replies among it
  (`Alavi.Modbus.Framing.stale_reply/1`); `:rejected` is what was in hand when
  the request failed on it; `:trimmed`, a reply taken without the RTU CRC it
  carried (`trailing_crc`). `bytes` is not capped here; capping what is logged
  is the caller's.
  """
  @type anomaly ::
          %{
            kind: :skipped,
            unit_id: 1..247,
            reasons: [Framing.skipped(), ...],
            bytes: binary(),
            late: [Framing.late()]
          }
          | %{kind: :rejected, unit_id: 1..247, reason: error() | :echo_mismatch, bytes: binary()}
          | %{kind: :trimmed, unit_id: 1..247}

  @typedoc """
  `timeout` is in ms, for the connect and for each request. `trailing_crc`
  (framing tcp, false when left out): a reply that does not parse is taken
  without its last one or two bytes when they are exactly the RTU CRC of its
  unit and what is left, and what is left parses.
  """
  @type option ::
          {:timeout, pos_integer()} | {:max_timeouts, pos_integer()} | {:trailing_crc, boolean()}

  @type error ::
          {:exception, PDU.exception_code()}
          | :invalid_request
          | :closed
          | :timeout
          | :unexpected_response
          | Framing.decode_error()
          | :malformed_response
          | {:socket, term()}

  @type write_error ::
          Selector.reply_error()
          | :closed
          | :timeout
          | :unexpected_response
          | Framing.decode_error()
          | {:socket, term()}

  @type offset_error :: error() | UtcOffsetRead.reply_error()

  @socket_opts [:binary, active: false, packet: :raw, nodelay: true]
  # The gateway's own answer that it did not reach the meter.
  @gateway [0x0A, 0x0B]

  @spec connect(String.t(), :inet.port_number(), Framing.t(), [option()]) ::
          {:ok, t()} | {:error, {:socket, term()}}
  def connect(host, port, framing, opts) when framing in [:tcp, :rtu_over_tcp] do
    timeout = Keyword.fetch!(opts, :timeout)
    max_timeouts = max_timeouts(framing, opts)

    case :gen_tcp.connect(String.to_charlist(host), port, @socket_opts, timeout) do
      {:ok, socket} ->
        {:ok,
         %__MODULE__{
           socket: socket,
           framing: framing,
           timeout: timeout,
           max_timeouts: max_timeouts,
           trailing_crc: framing == :tcp and Keyword.get(opts, :trailing_crc, false)
         }}

      # Windows retries a refused connect (about 2 s to a loopback port) before
      # reporting it, so with a shorter timeout a refusing endpoint gives
      # :timeout there, where Linux and macOS give :econnrefused.
      {:error, reason} ->
        {:error, {:socket, reason}}
    end
  end

  @spec close(t()) :: t()
  def close(%__MODULE__{socket: nil} = client), do: client

  def close(%__MODULE__{socket: socket} = client) do
    :ok = :gen_tcp.close(socket)
    %{client | socket: nil, timeouts: 0, buffer: <<>>}
  end

  # contract: test/alavi/modbus/client_test.exs "gateway_retries/2"
  @doc """
  From now on, a read or selector write the gateway answers with exception
  0A or 0B is sent again on the same connection, up to `retries` times,
  before the exception is returned. A selector write sent again carries the
  same value, so one that landed the first time changes nothing.
  """
  @spec gateway_retries(t(), non_neg_integer()) :: t()
  def gateway_retries(%__MODULE__{} = client, retries) when retries >= 0,
    do: %{client | gateway_retries: retries}

  # contract: test/alavi/modbus/client_test.exs "two_byte_misses/2"
  @doc """
  From now on, whether a read answered with 0B alone, no function code before
  it and under whatever unit byte, fails as exception 0B, which is what the
  gateway means by it, and so is sent again under `gateway_retries/2`. Such a
  reply is otherwise `:unexpected_response`, or `:malformed_response` under
  the unit asked. A write never takes it so.
  """
  @spec two_byte_misses(t(), boolean()) :: t()
  def two_byte_misses(%__MODULE__{} = client, on) when is_boolean(on),
    do: %{client | two_byte_misses: on}

  # contract: test/alavi/modbus/client_test.exs "take_anomalies/1"
  @spec take_anomalies(t()) :: {[anomaly()], t()}
  def take_anomalies(%__MODULE__{anomalies: anomalies} = client),
    do: {Enum.reverse(anomalies), %{client | anomalies: []}}

  # contract: test/alavi/modbus/client_test.exs "read/5"
  @doc "`address` is zero-based."
  @spec read(t(), 1..247, PDU.table(), non_neg_integer(), pos_integer()) ::
          {:ok, [PDU.word()], t()} | {:error, error(), t()}
  def read(%__MODULE__{socket: nil} = client, _unit_id, _table, _address, _count),
    do: {:error, :closed, client}

  def read(client, unit_id, table, address, count) when unit_id in 1..247 do
    case PDU.read_request(table, address, count) do
      {:ok, request} ->
        frame = &Framing.encode(&1, &2, unit_id, request)

        attempt(client, client.gateway_retries, fn client ->
          client
          |> exchange(unit_id, PDU.function_code(table), frame)
          |> parse(unit_id, table, count)
        end)

      {:error, :invalid_request} ->
        {:error, :invalid_request, client}
    end
  end

  def read(client, _unit_id, _table, _address, _count), do: {:error, :invalid_request, client}

  # contract: test/alavi/modbus/client_test.exs "read_again/5"
  @doc """
  As `read/5`, and repeated, up to `gateway_retries/2` times, after a failure
  that is no Modbus exception and left the connection open: a timeout, or a
  reply that does not parse. Never on another connection.
  """
  @spec read_again(t(), 1..247, PDU.table(), non_neg_integer(), pos_integer()) ::
          {:ok, [PDU.word()], t()} | {:error, error(), t()}
  def read_again(client, unit_id, table, address, count),
    do: read_again(client, {unit_id, table, address, count}, client.gateway_retries)

  defp read_again(client, {unit_id, table, address, count} = request, left) do
    case read(client, unit_id, table, address, count) do
      {:error, reason, %{socket: socket} = client}
      when is_atom(reason) and reason != :invalid_request and socket != nil and left > 0 ->
        read_again(client, request, left - 1)

      result ->
        result
    end
  end

  # contract: test/alavi/modbus/client_test.exs "write_selector/3"
  @doc """
  Sends one selector write. A write whose reply was lost is never sent again,
  since it may have landed unseen; only a gateway exception is, and only
  under `gateway_retries/2`. Any failure but a Modbus exception closes the
  connection, so a late echo cannot be taken for another reply. Returns after
  the selector's settle time.
  """
  @spec write_selector(t(), 1..247, Selector.t()) :: {:ok, t()} | {:error, write_error(), t()}
  def write_selector(%__MODULE__{socket: nil} = client, _unit_id, _request),
    do: {:error, :closed, client}

  def write_selector(client, unit_id, request) when unit_id in 1..247 do
    frame = &Framing.encode_selector(&1, &2, unit_id, request)

    attempt(client, client.gateway_retries, fn client ->
      client
      |> exchange(unit_id, Selector.function_code(request), frame)
      |> echoed(unit_id, &Selector.parse_reply(request, &1), Selector.settle_ms(request))
    end)
  end

  # contract: test/alavi/modbus/client_test.exs "write_clock/3"
  @doc """
  Sends one clock write, once: never again, not even after a gateway
  exception, since the time it carries goes stale. Any failure but a Modbus
  exception closes the connection, as for a selector write.
  """
  @spec write_clock(t(), 1..247, ClockWrite.t()) :: {:ok, t()} | {:error, write_error(), t()}
  def write_clock(%__MODULE__{socket: nil} = client, _unit_id, _request),
    do: {:error, :closed, client}

  def write_clock(client, unit_id, request) when unit_id in 1..247 do
    frame = &Framing.encode_clock(&1, &2, unit_id, request)

    client
    |> exchange(unit_id, ClockWrite.function_code(request), frame)
    |> echoed(unit_id, &ClockWrite.parse_reply(request, &1), 0)
  end

  # contract: test/alavi/modbus/client_test.exs "read_utc_offset/2"
  @doc """
  The UTC offset an Elite 500 is set to, in seconds, asked for once: never
  again here, whatever `gateway_retries/2`. Any failure but the meter's own
  refusal or a Modbus exception closes the connection, as for a write.
  """
  @spec read_utc_offset(t(), 1..247) :: {:ok, integer(), t()} | {:error, offset_error(), t()}
  def read_utc_offset(%__MODULE__{socket: nil} = client, _unit_id), do: {:error, :closed, client}

  def read_utc_offset(client, unit_id) when unit_id in 1..247 do
    frame = &Framing.encode_utc_offset(&1, &2, unit_id)

    case exchange(client, unit_id, UtcOffsetRead.function_code(), frame) do
      {:ok, pdu, client} -> offset(client, unit_id, pdu)
      {:error, {:in_step, reason}, client} -> {:error, reason, close(client)}
      {:error, reason, client} -> {:error, reason, close(client)}
    end
  end

  defp offset(client, unit_id, pdu) do
    case parsed(client, unit_id, pdu, &UtcOffsetRead.parse_reply/1) do
      {{:ok, seconds}, client} ->
        {:ok, seconds, %{client | timeouts: 0}}

      {{:error, reason}, client} when is_tuple(reason) ->
        {:error, reason, %{client | timeouts: 0}}

      {{:error, reason}, client} ->
        {:error, reason, client |> rejected(unit_id, reason, pdu) |> close()}
    end
  end

  defp attempt(client, left, request) do
    case request.(client) do
      {:error, {:exception, code}, client} when code in @gateway and left > 0 ->
        attempt(client, left - 1, request)

      result ->
        result
    end
  end

  defp max_timeouts(:tcp, opts), do: Keyword.fetch!(opts, :max_timeouts)
  # RTU frames carry no transaction id, so a late reply could not be told from the next one.
  defp max_timeouts(:rtu_over_tcp, _opts), do: 1

  defp exchange(client, unit_id, function_code, encode) do
    tid = client.transaction_id
    client = %{client | transaction_id: rem(tid + 1, 0x10000)}
    expected = %{transaction_id: tid, unit_id: unit_id, function_code: function_code}
    frame = encode.(client.framing, tid)

    case :gen_tcp.send(client.socket, frame) do
      :ok -> await(client, expected, deadline(client.timeout), nil)
      {:error, reason} -> {:error, socket_error(reason), client}
    end
  end

  defp parse({:ok, pdu, client}, unit_id, table, count) do
    {result, client} = parsed(client, unit_id, pdu, &PDU.parse_response(table, count, &1))

    case result do
      {:ok, words} -> {:ok, words, %{client | timeouts: 0}}
      {:error, {:exception, _} = reason} -> fail(client, reason)
      {:error, reason} -> client |> rejected(unit_id, reason, pdu) |> malformed(reason, pdu)
    end
  end

  # Refused in step is a gateway's two-byte reply, and nothing else.
  defp parse({:error, {:in_step, _}, %{two_byte_misses: true} = client}, _unit, _table, _count),
    do: fail(client, {:exception, 0x0B})

  # A read refused in step keeps the connection: a retry may be answered on it.
  defp parse({:error, {:in_step, reason}, client}, _unit_id, _table, _count),
    do: {:error, reason, client}

  defp parse({:error, reason, client}, _unit_id, _table, _count), do: fail(client, reason)

  defp malformed(%{two_byte_misses: true} = client, _reason, <<0x0B>>),
    do: fail(client, {:exception, 0x0B})

  # A TCP reply is taken whole by its length, under the request's transaction
  # id and unit, so one that does not parse (a gateway's trailing bytes) leaves
  # the stream in step: a retry may be answered on it. An RTU frame has no id
  # to tell a retry's reply from what this one left behind.
  defp malformed(%{framing: :tcp} = client, reason, _pdu),
    do: {:error, reason, %{client | timeouts: 0}}

  defp malformed(client, reason, _pdu), do: fail(client, reason)

  # A reply that parses as it came is never trimmed; one that does not is
  # judged on its own bytes, so the error and the logged bytes are the
  # reply's, not the trimmed one's. One taken trimmed is noted, to be counted.
  defp parsed(client, unit_id, pdu, parse) do
    case parse.(pdu) do
      {:error, reason} when is_atom(reason) ->
        trimmed(client, unit_id, without_crc(client, unit_id, pdu), parse, reason)

      result ->
        {result, client}
    end
  end

  # Both trims can match one reply: when its CRC's high byte is 0, its last
  # data byte and the CRC's low byte read as the CRC of the rest. Only the
  # right one parses.
  defp trimmed(client, unit_id, bodies, parse, reason) do
    case Enum.find_value(bodies, &taken(parse.(&1))) do
      nil -> {{:error, reason}, client}
      result -> {result, note(client, %{kind: :trimmed, unit_id: unit_id})}
    end
  end

  defp taken({:error, reason}) when is_atom(reason), do: nil
  defp taken(result), do: result

  defp without_crc(%{trailing_crc: true}, unit_id, pdu),
    do: for(n <- [2, 1], body = crc_tail(unit_id, pdu, n), body != nil, do: body)

  defp without_crc(_client, _unit_id, _pdu), do: []

  defp crc_tail(unit_id, pdu, n) when byte_size(pdu) > n do
    body = binary_part(pdu, 0, byte_size(pdu) - n)
    crc = <<CRC.checksum(<<unit_id, body::binary>>)::little-16>>
    if binary_part(crc, 0, n) == binary_part(pdu, byte_size(body), n), do: body
  end

  defp crc_tail(_unit_id, _pdu, _n), do: nil

  defp echoed({:ok, pdu, client}, unit_id, parse, settle_ms) do
    {result, client} = parsed(client, unit_id, pdu, parse)

    case result do
      :ok ->
        Process.sleep(settle_ms)
        {:ok, %{client | timeouts: 0}}

      {:error, {:exception, _} = reason} ->
        {:error, reason, %{client | timeouts: 0}}

      {:error, :echo_mismatch} ->
        {:error, :echo_mismatch, client |> rejected(unit_id, :echo_mismatch, pdu) |> close()}
    end
  end

  defp echoed({:error, {:in_step, reason}, client}, _unit_id, _parse, _settle_ms),
    do: {:error, reason, close(client)}

  defp echoed({:error, reason, client}, _unit_id, _parse, _settle_ms),
    do: {:error, reason, close(client)}

  # A deadline reached after a bad CRC reports the corruption, not a plain timeout.
  defp await(client, expected, deadline, skipped) do
    case Framing.take_reply(client.framing, client.buffer, expected) do
      {:ok, pdu, _rest} ->
        {:ok, pdu, %{client | buffer: <<>>} |> noted(expected, skipped)}

      {:skip, why, rest} ->
        dropped = binary_part(client.buffer, 0, byte_size(client.buffer) - byte_size(rest))
        await(%{client | buffer: rest}, expected, deadline, skip(skipped, why, dropped))

      :incomplete ->
        receive_more(client, expected, deadline, skipped)

      {:rejected, reason, rest} ->
        frame = binary_part(client.buffer, 0, byte_size(client.buffer) - byte_size(rest))

        client =
          %{client | buffer: rest}
          |> noted(expected, skipped)
          |> rejected(expected.unit_id, reason, frame)

        {:error, {:in_step, reason}, client}

      {:error, reason} ->
        client =
          client |> noted(expected, skipped) |> rejected(expected.unit_id, reason, client.buffer)

        {:error, reason, client}
    end
  end

  defp receive_more(client, expected, deadline, skipped) do
    remaining = deadline - System.monotonic_time(:millisecond)

    with true <- remaining > 0,
         {:ok, bytes} <- :gen_tcp.recv(client.socket, 0, remaining) do
      await(
        %{client | buffer: client.buffer <> bytes, answered: true},
        expected,
        deadline,
        skipped
      )
    else
      false -> {:error, expired(skipped), noted(client, expected, skipped)}
      {:error, :timeout} -> {:error, expired(skipped), noted(client, expected, skipped)}
      {:error, reason} -> {:error, socket_error(reason), noted(client, expected, skipped)}
    end
  end

  defp skip(nil, why, dropped), do: %{reasons: [why], bytes: dropped, late: late(why, dropped)}

  defp skip(%{reasons: reasons, bytes: bytes, late: late}, why, dropped),
    do: %{
      reasons: Enum.uniq(reasons ++ [why]),
      bytes: bytes <> dropped,
      late: late ++ late(why, dropped)
    }

  defp late(:stale, dropped) do
    case Framing.stale_reply(dropped) do
      nil -> []
      reply -> [reply]
    end
  end

  defp late(_why, _dropped), do: []

  defp noted(client, _expected, nil), do: client

  defp noted(client, %{unit_id: unit_id}, skipped),
    do: note(client, Map.merge(%{kind: :skipped, unit_id: unit_id}, skipped))

  defp rejected(client, unit_id, reason, bytes),
    do: note(client, %{kind: :rejected, unit_id: unit_id, reason: reason, bytes: bytes})

  defp note(client, anomaly), do: %{client | anomalies: [anomaly | client.anomalies]}

  defp deadline(timeout), do: System.monotonic_time(:millisecond) + timeout

  defp expired(nil), do: :timeout
  defp expired(%{reasons: reasons}), do: if(:bad_crc in reasons, do: :bad_crc, else: :timeout)

  defp socket_error(:closed), do: :closed
  defp socket_error(reason), do: {:socket, reason}

  defp fail(client, {:exception, _} = reason), do: {:error, reason, %{client | timeouts: 0}}

  defp fail(%{timeouts: timeouts, max_timeouts: max} = client, :timeout) when timeouts + 1 < max,
    do: {:error, :timeout, %{client | timeouts: timeouts + 1}}

  defp fail(client, reason), do: {:error, reason, close(client)}
end
