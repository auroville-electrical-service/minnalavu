defmodule Alavi.Modbus.UtcOffsetRead do
  @moduledoc """
  The one request outside function codes 03 and 04 that is not a write: a read
  of the UTC offset an Elite 500 is set to, by the vendor's function code 65
  (source `elite_500-a`).

  Code 65 also writes the meter's configuration, and a write differs from this
  read by one bit, so the request is a constant: nothing here takes an
  argument that reaches the wire.

  A message is its length, a type, the parts left, the information, and a
  CRC-16 of all that, high byte first. The length is of the information, less
  1, its low 5 bits in the first byte and the rest in the second. A reply so
  says itself where it ends (`reply_size/1`).
  """

  import Bitwise

  @request <<65, 3, 0, 5, 0, 0x86, 3, 25, 1, 0x81, 0x4F>>
  # Longer than either information `parse_reply/1` knows.
  @max_information 32
  @last_block 0b10

  @type reply_error :: {:exception, 1..255} | {:rejected, byte()} | :malformed_response

  @spec function_code() :: 65
  def function_code, do: 65

  # contract: test/alavi/modbus/utc_offset_read_test.exs "bytes/0"
  @spec bytes() :: binary()
  def bytes, do: @request

  # contract: test/alavi/modbus/utc_offset_read_test.exs "reply_size/1"
  @doc "How many bytes the reply PDU that `bytes` start is, by its own length; `:error` if none is that long."
  @spec reply_size(binary()) :: {:ok, pos_integer()} | :incomplete | :error
  def reply_size(<<65, low, high, _::binary>>)
      when low < 32 and low + high * 32 < @max_information,
      do: {:ok, 1 + 4 + information_size(low, high) + 2}

  def reply_size(<<65, _low, _high, _::binary>>), do: :error
  def reply_size(_bytes), do: :incomplete

  # contract: test/alavi/modbus/utc_offset_read_test.exs "parse_reply/1"
  @doc "The offset in seconds, ahead of UTC. `{:rejected, code}` is the meter's own refusal, inside a reply."
  @spec parse_reply(binary()) :: {:ok, integer()} | {:error, reply_error()}
  def parse_reply(<<0xC1, code>>) when code > 0, do: {:error, {:exception, code}}

  def parse_reply(<<65, low, high, _type, 0, _::binary>> = pdu) do
    size = 4 + information_size(low, high)

    with <<_code, message::binary-size(^size), crc::16>> <- pdu,
         ^crc <- crc16(message) do
      <<_head::binary-4, information::binary>> = message
      information(information)
    else
      _ -> {:error, :malformed_response}
    end
  end

  def parse_reply(_pdu), do: {:error, :malformed_response}

  defp information(<<0x86, flags, 6::little-16, seconds::little-signed-32>>)
       when (flags &&& @last_block) != 0,
       do: {:ok, seconds}

  defp information(<<0xFF, code>>), do: {:error, {:rejected, code}}
  defp information(_other), do: {:error, :malformed_response}

  defp information_size(low, high), do: low + high * 32 + 1

  defp crc16(data) do
    for <<byte <- data>>, reduce: 0 do
      crc -> Enum.reduce(1..8, bxor(crc, byte <<< 8), fn _, c -> shift(c) end)
    end
  end

  defp shift(c) when (c &&& 0x8000) != 0, do: bxor(c <<< 1, 0x1021) &&& 0xFFFF
  defp shift(c), do: c <<< 1 &&& 0xFFFF
end
