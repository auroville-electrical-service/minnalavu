defmodule Alavi.Modbus.ClientTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Alavi.Modbus.{Client, ClockWrite, CRC, Selector}
  alias Alavi.{Profile, Reader}
  alias Simulator.Meter

  @timeout 200
  @max_timeouts 3
  @profiles Simulator.Profile.dir()

  describe "read/5" do
    for framing <- [:tcp, :rtu_over_tcp] do
      test "#{framing}: reads every meter on a daisy chain behind one endpoint" do
        ctx = start_chain(unquote(framing))
        {:ok, client} = connect(ctx)

        client =
          Enum.reduce(
            [
              {1, "elite_440", "123456"},
              {2, "elite_440", "7.5"},
              {3, "elite_500", "1234.5"}
            ],
            client,
            fn {unit, name, expected}, client ->
              {:ok, register} = Profile.register(ctx.profiles[name], "active_energy_import")
              assert {:ok, %{value: value}, client} = Reader.read(client, unit, register)
              assert Decimal.to_string(value) == expected
              client
            end
          )

        Client.close(client)
      end

      test "#{framing}: an unmapped address is a Modbus exception and keeps the connection" do
        ctx = start_chain(unquote(framing))
        {:ok, client} = connect(ctx)
        assert {:error, {:exception, 2}, client} = Client.read(client, 1, :input, 0, 2)
        assert {:ok, [_, _], _client} = Client.read(client, 1, :holding, 199, 2)
      end

      test "#{framing}: a missing meter behind a gateway is exception 0B and keeps the connection" do
        ctx = start_chain(unquote(framing), missing_units: :gateway_error)
        {:ok, client} = connect(ctx)
        assert {:error, {:exception, 0x0B}, client} = Client.read(client, 9, :holding, 199, 2)
        assert {:ok, [_, _], _client} = Client.read(client, 1, :holding, 199, 2)
      end

      test "#{framing}: many reads on one connection stay matched to their requests" do
        ctx = start_chain(unquote(framing))
        {:ok, register} = Profile.register(ctx.profiles["elite_440"], "active_energy_import")
        expected = %{1 => "123456", 2 => "7.5"}

        Enum.reduce(1..50, client!(ctx), fn i, client ->
          unit = rem(i, 2) + 1
          assert {:ok, %{value: value}, client} = Reader.read(client, unit, register)
          assert Decimal.to_string(value) == expected[unit]
          client
        end)
      end

      test "#{framing}: a busy endpoint answers exception 06" do
        ctx = start_chain(unquote(framing))
        Simulator.faults(ctx.sim, busy: true)
        {:ok, client} = connect(ctx)
        assert {:error, {:exception, 6}, _} = Client.read(client, 1, :holding, 199, 2)
      end

      test "#{framing}: a slow response past the timeout is a timeout" do
        ctx = start_chain(unquote(framing))
        Simulator.faults(ctx.sim, delay_ms: @timeout * 2)
        {:ok, client} = connect(ctx)
        assert {:error, :timeout, _} = Client.read(client, 1, :holding, 199, 2)
      end

      test "#{framing}: a second connection to a one-connection endpoint is refused" do
        ctx = start_chain(unquote(framing))
        {:ok, first} = connect(ctx)
        {:ok, second} = connect(ctx)
        assert {:error, reason, _} = Client.read(second, 1, :holding, 199, 2)
        # Windows can report the endpoint closing the second connection as
        # an aborted connection.
        assert reason in [:closed, {:socket, :econnreset}, {:socket, :econnaborted}]
        assert {:ok, _, _} = Client.read(first, 1, :holding, 199, 2)
      end

      test "#{framing}: a meter configured with the other word order reads differently" do
        ctx = start_chain(unquote(framing))
        {:ok, client} = connect(ctx)
        {:ok, register} = Profile.register(ctx.profiles["elite_500"], "active_energy_import")
        assert {:ok, %{value: value}, _} = Reader.read(client, 4, register)
        refute Decimal.to_string(value) == "1234.5"
      end
    end

    test "tcp: a missing meter times out and the next meter reads on the same connection" do
      {:ok, client} = connect(start_chain(:tcp))

      assert {:error, :timeout, %Client{socket: socket} = client} =
               Client.read(client, 9, :holding, 199, 2)

      assert socket != nil
      assert {:ok, [_, _], _} = Client.read(client, 1, :holding, 199, 2)
    end

    test "tcp: closes after max_timeouts timeouts in a row, and an answer resets the count" do
      {:ok, client} = connect(start_chain(:tcp))
      missing = fn client -> Client.read(client, 9, :holding, 199, 2) end

      assert {:error, :timeout, client} = missing.(client)
      assert {:error, :timeout, client} = missing.(client)
      assert {:ok, _, client} = Client.read(client, 1, :holding, 199, 2)
      assert {:error, :timeout, client} = missing.(client)
      assert {:error, :timeout, %Client{socket: socket} = client} = missing.(client)
      assert socket != nil
      assert {:error, :timeout, %Client{socket: nil}} = missing.(client)
    end

    test "tcp: a late reply to a timed-out request is skipped" do
      ctx = start_chain(:tcp)
      {:ok, register} = Profile.register(ctx.profiles["elite_440"], "active_energy_import")
      Simulator.faults(ctx.sim, delay_ms: div(@timeout * 3, 2))
      {:ok, client} = connect(ctx)
      assert {:error, :timeout, client} = Reader.read(client, 1, register)

      # The reply to unit 1 arrives during this read, ahead of unit 2's.
      Simulator.clear_faults(ctx.sim)
      assert {:ok, %{value: value}, _} = Reader.read(client, 2, register)
      assert Decimal.to_string(value) == "7.5"
    end

    test "rtu_over_tcp: a missing meter times out and closes the connection" do
      {:ok, client} = connect(start_chain(:rtu_over_tcp))
      assert {:error, :timeout, %Client{socket: nil}} = Client.read(client, 9, :holding, 199, 2)
    end

    test "rtu_over_tcp: a silent meter does not block the others after reconnecting" do
      ctx = start_chain(:rtu_over_tcp)
      Simulator.faults(ctx.sim, silent_units: [2])
      {:ok, client} = connect(ctx)
      assert {:error, :timeout, closed} = Client.read(client, 2, :holding, 199, 2)
      assert {:error, :closed, _} = Client.read(closed, 1, :holding, 199, 2)

      assert {:ok, _, _} = reconnect_and_read(ctx, 1, 10)
    end

    test "rtu_over_tcp: noise before each reply is skipped, even noise that starts like one" do
      ctx = start_chain(:rtu_over_tcp)
      {:ok, register} = Profile.register(ctx.profiles["elite_440"], "active_energy_import")
      expected = %{1 => "123456", 2 => "7.5"}
      # <<1, 4>> is how unit 1's reply to a function 04 read begins.
      Simulator.faults(ctx.sim, noise: <<0xFF, 1, 4>>)

      Enum.reduce(1..10, client!(ctx), fn i, client ->
        unit = rem(i, 2) + 1
        assert {:ok, %{value: value}, client} = Reader.read(client, unit, register)
        assert Decimal.to_string(value) == expected[unit]
        client
      end)
    end

    test "rtu_over_tcp: a corrupted CRC is rejected and closes the connection" do
      ctx = start_chain(:rtu_over_tcp)
      Simulator.faults(ctx.sim, bad_crc: true)
      {:ok, client} = connect(ctx)
      assert {:error, :bad_crc, %Client{socket: nil}} = Client.read(client, 1, :holding, 199, 2)
    end

    test "a read on a closed client returns :closed" do
      ctx = start_chain(:tcp)
      client = ctx |> connect() |> elem(1) |> Client.close()
      assert {:error, :closed, ^client} = Client.read(client, 1, :holding, 199, 2)
    end
  end

  describe "gateway_retries/2" do
    test "tcp: a read the gateway answers with 0B is sent again, up to the count, on the same connection" do
      miss = tcp_reply(1, <<0x83, 0x0B>>)
      port = replies([miss, miss, tcp_reply(1, <<3, 2, 0, 7>>), miss, miss, miss])
      {:ok, client} = crc_client(port, false)
      client = Client.gateway_retries(client, 2)

      assert {:ok, [7], client} = Client.read(client, 1, :holding, 0, 1)
      assert {:error, {:exception, 0x0B}, client} = Client.read(client, 1, :holding, 0, 1)
      assert client.socket != nil
    end

    test "tcp: a selector write the gateway answers with 0A is sent again, the same write" do
      {:ok, day} = Selector.request("elite_440", :load_survey_day, 8, 35)
      echo = <<6, 0x03, 0x21, 0x00, 0x08>>
      me = self()

      port =
        replies([
          fn request ->
            send(me, {:sent, request})
            tcp_reply(8, <<0x86, 0x0A>>).(request)
          end,
          fn request ->
            send(me, {:sent, request})
            tcp_reply(8, echo).(request)
          end
        ])

      {:ok, client} = crc_client(port, false)
      assert {:ok, _client} = client |> Client.gateway_retries(1) |> Client.write_selector(8, day)
      assert_received {:sent, <<_::16, 0::16, 6::16, 8, ^echo::binary>>}
      assert_received {:sent, <<_::16, 0::16, 6::16, 8, ^echo::binary>>}
    end

    test "tcp: left at its default, a gateway exception is returned at once" do
      port = replies([tcp_reply(1, <<0x83, 0x0B>>)])
      {:ok, client} = crc_client(port, false)
      assert {:error, {:exception, 0x0B}, _client} = Client.read(client, 1, :holding, 0, 1)
    end

    test "tcp: any other exception is not sent again" do
      port = replies([tcp_reply(1, <<0x83, 0x02>>)])
      {:ok, client} = crc_client(port, false)
      client = Client.gateway_retries(client, 2)
      assert {:error, {:exception, 0x02}, _client} = Client.read(client, 1, :holding, 0, 1)
    end
  end

  describe "two_byte_misses/2" do
    test "tcp: a selector write answered with a two-byte 0B is not sent again, and closes" do
      {:ok, day} = Selector.request("elite_440", :load_survey_day, 8, 35)

      for {byte, reason} <- [{7, :unexpected_response}, {8, :echo_mismatch}] do
        {:ok, client} = crc_client(reply_once(tcp_reply(byte, <<0x0B>>)), false)
        client = client |> Client.gateway_retries(1) |> Client.two_byte_misses(true)

        assert {:error, ^reason, %Client{socket: nil, transaction_id: 1}} =
                 Client.write_selector(client, 8, day)
      end
    end

    test "tcp: any other reply that is not the read's stays what it was" do
      for {unit, pdu, reason} <- [
            {7, <<0x0A>>, :unexpected_response},
            {7, <<0x83, 0x0B>>, :unexpected_response},
            {1, <<0x0A>>, :malformed_response},
            {1, <<3, 0>>, :malformed_response}
          ] do
        {:ok, client} = crc_client(reply_once(tcp_reply(unit, pdu)), false)
        client = client |> Client.gateway_retries(1) |> Client.two_byte_misses(true)

        assert {:error, ^reason, %Client{transaction_id: 1}} =
                 Client.read(client, 1, :holding, 0, 1)
      end
    end
  end

  describe "read_again/5" do
    test "a read not answered is sent again on the same connection, up to gateway_retries" do
      ctx = start_chain(:tcp)
      client = Client.gateway_retries(client!(ctx), 1)
      socket = client.socket

      Simulator.faults(ctx.sim, unanswered: [{{1, 199}, 1}])
      assert {:ok, [_, _], client} = Client.read_again(client, 1, :holding, 199, 2)
      assert client.socket == socket

      Simulator.faults(ctx.sim, unanswered: [{{1, 199}, 2}])
      assert {:error, :timeout, client} = Client.read_again(client, 1, :holding, 199, 2)
      assert client.socket == socket
    end

    test "left at its default, or refused by the meter, a read is made once" do
      ctx = start_chain(:tcp)
      Simulator.faults(ctx.sim, unanswered: [{{1, 199}, 1}])
      assert {:error, :timeout, client} = Client.read_again(client!(ctx), 1, :holding, 199, 2)
      client = Client.gateway_retries(client, 2)
      tid = client.transaction_id
      assert {:error, {:exception, 2}, client} = Client.read_again(client, 1, :input, 0, 2)
      assert client.transaction_id == tid + 1
    end
  end

  describe "take_anomalies/1" do
    test "rtu_over_tcp: noise skipped before a reply is kept as data, for the caller" do
      ctx = start_chain(:rtu_over_tcp)
      Simulator.faults(ctx.sim, noise: <<0xFF, 0xFE>>)
      {:ok, client} = connect(ctx)

      assert {:ok, [_, _], client} = Client.read(client, 1, :holding, 199, 2)

      assert {[%{kind: :skipped, unit_id: 1, reasons: [:noise], bytes: <<0xFF, 0xFE>>}], client} =
               Client.take_anomalies(client)

      assert {[], _} = Client.take_anomalies(client)
    end

    test "rtu_over_tcp: a frame with a bad CRC is kept whole, with what came before it" do
      ctx = start_chain(:rtu_over_tcp)
      Simulator.faults(ctx.sim, bad_crc: true, noise: <<0xAA>>)
      {:ok, client} = connect(ctx)

      assert {:error, :bad_crc, client} = Client.read(client, 1, :holding, 199, 2)

      assert {[%{kind: :skipped, reasons: reasons, bytes: bytes}], _} =
               Client.take_anomalies(client)

      assert :bad_crc in reasons and :noise in reasons
      # noise, then unit 1, function 04, 4 data bytes, and the corrupted CRC
      assert <<0xAA, 1, 3, 4, _::binary-size(4), _crc::16>> = bytes
    end

    test "tcp: a late reply skipped as stale is kept, under the unit being read" do
      ctx = start_chain(:tcp)
      Simulator.faults(ctx.sim, delay_ms: div(@timeout * 3, 2))
      {:ok, client} = connect(ctx)
      assert {:error, :timeout, client} = Client.read(client, 1, :holding, 199, 2)
      Simulator.clear_faults(ctx.sim)

      assert {:ok, _, client} = Client.read(client, 2, :holding, 199, 2)

      assert {[%{kind: :skipped, unit_id: 2, reasons: [:stale], bytes: stale, late: late}], _} =
               Client.take_anomalies(client)

      # Counted as unit 1's late data reply.
      assert late == [{1, :data}]

      # The MBAP header of transaction 0, from unit 1.
      assert <<0::16, 0::16, _len::16, 1, 3, _::binary>> = stale
    end

    test "tcp: a reply that does not parse is kept as its PDU" do
      pdu = <<4, 3, 1, 2, 3>>

      port =
        reply_once(fn <<tid::16, _::binary>> -> <<tid::16, 0::16, 6::16, 1, pdu::binary>> end)

      {:ok, client} = Client.connect("127.0.0.1", port, :tcp, timeout: @timeout, max_timeouts: 1)

      assert {:error, :malformed_response, client} = Client.read(client, 1, :holding, 199, 2)

      assert {[%{kind: :rejected, unit_id: 1, reason: :malformed_response, bytes: ^pdu}], _} =
               Client.take_anomalies(client)
    end

    test "tcp: a reply with bytes past its data keeps the connection, and a retry is answered on it" do
      padded = <<3, 4, 0, 1, 0, 2, 0xAB, 0xCD>>
      good = <<3, 4, 0, 1, 0, 2>>

      frame = fn pdu ->
        fn <<tid::16, _::binary>> ->
          <<tid::16, 0::16, byte_size(pdu) + 1::16, 1, pdu::binary>>
        end
      end

      port = replies([frame.(padded), frame.(good)])
      {:ok, client} = Client.connect("127.0.0.1", port, :tcp, timeout: @timeout, max_timeouts: 1)

      assert {:error, :malformed_response, client} = Client.read(client, 1, :holding, 199, 2)
      assert client.socket != nil
      assert {:ok, [1, 2], client} = Client.read(client, 1, :holding, 199, 2)

      assert {[%{kind: :rejected, unit_id: 1, reason: :malformed_response, bytes: ^padded}], _} =
               Client.take_anomalies(client)
    end

    # Replies two gateways sent on 2026-12-03, each with its RTU CRC past its data.
    test "tcp, trailing_crc: a reply with its CRC's low byte or both bytes past its data is taken without them" do
      port =
        replies([
          tcp_reply(6, <<3, 4, 0x7A, 0x80, 0x49, 0x34, 0xA2>>),
          tcp_reply(10, <<3, 2, 0x00, 0x1E, 0x9D>>),
          tcp_reply(7, <<3, 4, 0x7A, 0x80, 0x49, 0x34, 0xB2, 0x84>>)
        ])

      {:ok, client} = crc_client(port, true)
      assert {:ok, [0x7A80, 0x4934], client} = Client.read(client, 6, :holding, 803, 2)
      assert {:ok, [0x001E], client} = Client.read(client, 10, :holding, 801, 1)
      assert {:ok, [0x7A80, 0x4934], client} = Client.read(client, 7, :holding, 803, 2)

      assert {[%{kind: :trimmed, unit_id: 6}, %{kind: :trimmed, unit_id: 10}] ++
                [%{kind: :trimmed, unit_id: 7}], _} = Client.take_anomalies(client)
    end

    test "tcp, trailing_crc: a reply that parses as it came is taken as it is, and noted as nothing" do
      port = replies([tcp_reply(6, <<3, 4, 0x7A, 0x80, 0x49, 0x34>>)])
      {:ok, client} = crc_client(port, true)
      assert {:ok, [0x7A80, 0x4934], client} = Client.read(client, 6, :holding, 803, 2)
      assert {[], _} = Client.take_anomalies(client)
    end

    property "tcp, trailing_crc: a read's reply with its CRC's low byte or both bytes past it reads as without them" do
      check all(
              unit_id <- integer(1..247),
              words <- list_of(integer(0..0xFFFF), min_length: 1, max_length: 8),
              n <- member_of([1, 2]),
              max_runs: 50
            ) do
        data = for w <- words, into: <<>>, do: <<w::16>>
        pdu = <<3, byte_size(data), data::binary>>
        crc = binary_part(<<CRC.checksum(<<unit_id, pdu::binary>>)::little-16>>, 0, n)
        port = reply_once(tcp_reply(unit_id, pdu <> crc))
        {:ok, client} = crc_client(port, true)
        assert {:ok, ^words, _client} = Client.read(client, unit_id, :holding, 0, length(words))
      end
    end

    test "tcp, trailing_crc: a low CRC byte past a reply whose CRC's high byte is 0 reads, though a two-byte trim matches too" do
      # CRC 0x0019; the last data byte (0x56) and 0x19 are also the CRC of the rest.
      words = [0x2BBD, 0x48FE, 0xB3F5, 0x3821, 0x3E40, 0x529C, 0xD356]
      data = for w <- words, into: <<>>, do: <<w::16>>
      port = reply_once(tcp_reply(193, <<3, 14, data::binary, 0x19>>))
      {:ok, client} = crc_client(port, true)
      assert {:ok, ^words, client} = Client.read(client, 193, :holding, 0, 7)
      assert {[%{kind: :trimmed, unit_id: 193}], _} = Client.take_anomalies(client)
    end

    test "tcp, trailing_crc: bytes past the data that are not the reply's CRC are still rejected" do
      padded = <<3, 4, 0x7A, 0x80, 0x49, 0x34, 0xA3>>
      port = replies([tcp_reply(6, padded), tcp_reply(5, <<3, 4, 0x7A, 0x80, 0x49, 0x34, 0xA2>>)])
      {:ok, client} = crc_client(port, true)

      assert {:error, :malformed_response, client} = Client.read(client, 6, :holding, 803, 2)
      # A CRC over another unit's ID is not this reply's.
      assert {:error, :malformed_response, client} = Client.read(client, 5, :holding, 803, 2)

      assert {[%{reason: :malformed_response, bytes: ^padded}, _], _} =
               Client.take_anomalies(client)
    end

    test "tcp: without trailing_crc, a reply padded with its CRC is rejected" do
      port = reply_once(tcp_reply(6, <<3, 4, 0x7A, 0x80, 0x49, 0x34, 0xA2>>))
      {:ok, client} = crc_client(port, false)
      assert {:error, :malformed_response, _client} = Client.read(client, 6, :holding, 803, 2)
    end

    test "rtu_over_tcp: trailing_crc is not taken up" do
      {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
      {:ok, port} = :inet.port(listen)

      {:ok, client} =
        Client.connect("127.0.0.1", port, :rtu_over_tcp, timeout: @timeout, trailing_crc: true)

      refute client.trailing_crc
    end

    test "rtu_over_tcp: a reply that does not parse closes the connection" do
      port = replies([fn _request -> CRC.append(<<1, 3, 5, 0, 1, 0, 2, 0>>) end])

      {:ok, client} =
        Client.connect("127.0.0.1", port, :rtu_over_tcp, timeout: @timeout, max_timeouts: 1)

      assert {:error, :malformed_response, client} = Client.read(client, 1, :holding, 199, 2)
      assert client.socket == nil
    end

    test "tcp: a malformed frame is kept as the bytes received" do
      frame = <<0, 0, 0, 7, 0, 3, 1, 4, 0>>
      port = reply_once(fn _request -> frame end)
      {:ok, client} = Client.connect("127.0.0.1", port, :tcp, timeout: @timeout, max_timeouts: 1)

      assert {:error, :malformed_frame, client} = Client.read(client, 1, :holding, 199, 2)

      assert {[%{kind: :rejected, reason: :malformed_frame, bytes: ^frame}], _} =
               Client.take_anomalies(client)
    end
  end

  describe "write_clock/3" do
    setup do
      {:ok, write} = ClockWrite.set("elite_500", ~N[2026-12-06 12:00:00], 0)
      %{write: write, echo: <<16, 1871::16, 2::16>>}
    end

    test "tcp: the write goes out as its bytes, and its echo is success", %{write: w, echo: echo} do
      me = self()
      sent = ClockWrite.bytes(w)

      port =
        reply_once(fn request ->
          send(me, {:sent, request})
          tcp_reply(3, echo).(request)
        end)

      {:ok, client} = crc_client(port, false)
      assert {:ok, %Client{socket: socket}} = Client.write_clock(client, 3, w)
      assert socket != nil
      assert_received {:sent, <<_::16, 0::16, 11::16, 3, ^sent::binary>>}
    end

    test "a meter's exception is returned, and keeps the connection", %{write: w} do
      port = reply_once(tcp_reply(3, <<0x90, 0x03>>))
      {:ok, client} = crc_client(port, false)

      assert {:error, {:exception, 3}, %Client{socket: socket}} = Client.write_clock(client, 3, w)
      assert socket != nil
    end

    test "a gateway exception is not sent again, whatever gateway_retries says", %{
      write: w,
      echo: echo
    } do
      me = self()

      port =
        replies([
          fn request ->
            send(me, :sent)
            tcp_reply(3, <<0x90, 0x0A>>).(request)
          end,
          fn request ->
            send(me, :sent)
            tcp_reply(3, echo).(request)
          end
        ])

      {:ok, client} = crc_client(port, false)

      assert {:error, {:exception, 0x0A}, _client} =
               client |> Client.gateway_retries(2) |> Client.write_clock(3, w)

      assert_received :sent
      refute_received :sent
    end

    test "a reply that is not the exact echo fails and closes the connection", %{write: w} do
      port = reply_once(tcp_reply(3, <<16, 173::16, 2::16>>))
      {:ok, client} = crc_client(port, false)

      assert {:error, :echo_mismatch, %Client{socket: nil}} = Client.write_clock(client, 3, w)
    end

    test "tcp: a write that times out closes the connection", %{write: w} do
      ctx = start_chain(:tcp)
      Simulator.faults(ctx.sim, delay_ms: @timeout * 2)
      {:ok, client} = connect(ctx)
      assert {:error, :timeout, %Client{socket: nil}} = Client.write_clock(client, 3, w)
    end
  end

  describe "read_utc_offset/2" do
    for framing <- [:tcp, :rtu_over_tcp] do
      test "#{framing}: a 500 gives its offset, and the connection goes on" do
        ctx = start_chain(unquote(framing))
        {:ok, client} = connect(ctx)
        assert {:ok, 0, client} = Client.read_utc_offset(client, 3)
        assert {:ok, [_, _], _client} = Client.read(client, 1, :holding, 199, 2)
      end

      test "#{framing}: a meter without the code refuses it, and keeps the connection" do
        ctx = start_chain(unquote(framing))
        {:ok, client} = connect(ctx)

        assert {:error, {:exception, 1}, %Client{socket: socket}} =
                 Client.read_utc_offset(client, 1)

        assert socket != nil
      end
    end

    test "is sent once, though the gateway missed the meter, and closes on no reply or a bad one" do
      me = self()

      miss = fn request ->
        send(me, :sent)
        tcp_reply(3, <<0xC1, 0x0B>>).(request)
      end

      {:ok, client} = crc_client(replies([miss, miss]), false)

      assert {:error, {:exception, 0x0B}, _client} =
               client |> Client.gateway_retries(2) |> Client.read_utc_offset(3)

      assert_received :sent
      refute_received :sent

      {:ok, client} = crc_client(reply_once(tcp_reply(3, <<65, 1, 0, 5, 0, 0, 0, 0, 0>>)), false)

      assert {:error, :malformed_response, %Client{socket: nil}} =
               Client.read_utc_offset(client, 3)

      ctx = start_chain(:tcp)
      Simulator.faults(ctx.sim, silent_units: [3])
      {:ok, client} = connect(ctx)
      assert {:error, :timeout, %Client{socket: nil}} = Client.read_utc_offset(client, 3)
    end
  end

  describe "write_selector/3" do
    for framing <- [:tcp, :rtu_over_tcp] do
      test "#{framing}: each model's selector is written with its own code, and reads back" do
        ctx = start_chain(unquote(framing))
        {:ok, client} = connect(ctx)

        {:ok, w440} = Selector.request("elite_440", :history, 4, 6)
        assert {:ok, client} = Client.write_selector(client, 1, w440)
        assert {:ok, [4], client} = Client.read(client, 1, :holding, 520, 1)

        {:ok, w500} = Selector.request("elite_500", :snapshot, 9, 52)
        assert {:ok, client} = Client.write_selector(client, 3, w500)
        assert {:ok, [9], _client} = Client.read(client, 3, :holding, 1500, 1)
      end
    end

    test "tcp, trailing_crc: an echo with its CRC past it is the write's echo" do
      # As a gateway sent it on 2026-12-03.
      port = reply_once(tcp_reply(8, <<6, 0x03, 0x21, 0x00, 0x08, 0xD8, 0xDB>>))
      {:ok, client} = crc_client(port, true)
      {:ok, day} = Selector.request("elite_440", :load_survey_day, 8, 35)
      assert {:ok, %Client{socket: socket}} = Client.write_selector(client, 8, day)
      assert socket != nil
    end

    test "tcp: without trailing_crc, an echo with its CRC past it is a mismatch and closes" do
      port = reply_once(tcp_reply(8, <<6, 0x03, 0x21, 0x00, 0x08, 0xD8, 0xDB>>))
      {:ok, client} = crc_client(port, false)
      {:ok, day} = Selector.request("elite_440", :load_survey_day, 8, 35)

      assert {:error, :echo_mismatch, %Client{socket: nil}} =
               Client.write_selector(client, 8, day)
    end

    test "a 500 load-survey selector write returns no sooner than 100 ms after its echo" do
      {:ok, client} = connect(start_chain(:tcp))
      {:ok, day} = Selector.request("elite_500", :load_survey_day, 1, 333)
      {elapsed, {:ok, client}} = :timer.tc(fn -> Client.write_selector(client, 3, day) end)
      assert elapsed >= 100_000

      {:ok, history} = Selector.request("elite_500", :history, 1, 6)
      {elapsed, {:ok, _}} = :timer.tc(fn -> Client.write_selector(client, 3, history) end)
      assert elapsed < 100_000
    end

    test "a 440 selector written to a 500 is the meter's exception, and keeps the connection" do
      {:ok, client} = connect(start_chain(:tcp))
      {:ok, w440} = Selector.request("elite_440", :history, 1, 6)

      assert {:error, {:exception, 1}, %Client{socket: socket} = client} =
               Client.write_selector(client, 3, w440)

      assert socket != nil
      assert {:ok, [0], _} = Client.read(client, 3, :holding, 900, 1)
    end

    test "a reply that is not the exact echo fails, is kept, and closes the connection" do
      echo = <<6, 520::16, 2::16>>

      port =
        reply_once(fn <<tid::16, _::binary>> -> <<tid::16, 0::16, 6::16, 1, echo::binary>> end)

      {:ok, client} = Client.connect("127.0.0.1", port, :tcp, timeout: @timeout, max_timeouts: 3)
      {:ok, write} = Selector.request("elite_440", :history, 1, 6)

      assert {:error, :echo_mismatch, %Client{socket: nil} = client} =
               Client.write_selector(client, 1, write)

      assert {[%{kind: :rejected, reason: :echo_mismatch, bytes: ^echo}], _} =
               Client.take_anomalies(client)
    end

    test "tcp: a write that times out closes the connection, though reads would keep it" do
      ctx = start_chain(:tcp)
      Simulator.faults(ctx.sim, delay_ms: @timeout * 2)
      {:ok, client} = connect(ctx)
      {:ok, write} = Selector.request("elite_440", :history, 1, 6)
      assert {:error, :timeout, %Client{socket: nil}} = Client.write_selector(client, 1, write)
    end
  end

  # A Modbus TCP reply carrying `pdu` from `unit_id`, under the request's transaction id.
  defp tcp_reply(unit_id, pdu) do
    fn <<tid::16, _::binary>> ->
      <<tid::16, 0::16, byte_size(pdu) + 1::16, unit_id, pdu::binary>>
    end
  end

  defp crc_client(port, trailing_crc),
    do:
      Client.connect("127.0.0.1", port, :tcp,
        timeout: @timeout,
        max_timeouts: 1,
        trailing_crc: trailing_crc
      )

  # An endpoint that answers one request with `reply.(request)`.
  defp reply_once(reply), do: replies([reply])

  # Answers each request on one connection with the next of `replies`, each given the request.
  defp replies(replies) do
    {:ok, listen} = :gen_tcp.listen(0, [:binary, active: false, ip: {127, 0, 0, 1}])
    {:ok, port} = :inet.port(listen)

    start_supervised!(
      {Task,
       fn ->
         {:ok, socket} = :gen_tcp.accept(listen)

         for reply <- replies do
           {:ok, request} = :gen_tcp.recv(socket, 0)
           :ok = :gen_tcp.send(socket, reply.(request))
         end

         Process.sleep(:infinity)
       end},
      id: make_ref()
    )

    port
  end

  defp start_chain(framing, sim_opts \\ []) do
    sim_440 = Simulator.Profile.load!("elite_440", @profiles)
    sim_500 = Simulator.Profile.load!("elite_500", @profiles)
    import_ = "active_energy_import"

    meters = [
      Meter.new(1, sim_440, %{import_ => Decimal.new("123456.000")}),
      Meter.new(2, sim_440, %{import_ => Decimal.new("7.500")}),
      Meter.new(3, sim_500, %{import_ => Decimal.new("1234.500")}),
      %{Meter.new(4, sim_500, %{import_ => Decimal.new("1234.500")}) | word_order: :high_first}
    ]

    # A unique id, so a test can start a second endpoint beside its setup's.
    opts = [framing: framing, meters: meters] ++ sim_opts
    sim = start_supervised!(Supervisor.child_spec({Simulator, opts}, id: make_ref()))

    profiles =
      Map.new(["elite_440", "elite_500"], fn name ->
        {:ok, profile} = Profile.load(Path.join(@profiles, "#{name}.json"))
        {name, profile}
      end)

    %{sim: sim, port: Simulator.port(sim), framing: framing, profiles: profiles}
  end

  defp connect(ctx),
    do:
      Client.connect("127.0.0.1", ctx.port, ctx.framing,
        timeout: @timeout,
        max_timeouts: @max_timeouts
      )

  defp client!(ctx) do
    {:ok, client} = connect(ctx)
    client
  end

  # The endpoint frees its one connection slot only once it notices the close.
  defp reconnect_and_read(ctx, unit, tries) do
    {:ok, client} = connect(ctx)

    case Client.read(client, unit, :holding, 199, 2) do
      {:error, :closed, _} when tries > 1 ->
        Process.sleep(20)
        reconnect_and_read(ctx, unit, tries - 1)

      result ->
        result
    end
  end
end
