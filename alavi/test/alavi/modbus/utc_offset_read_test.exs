defmodule Alavi.Modbus.UtcOffsetReadTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias Alavi.Modbus.UtcOffsetRead

  # A reply giving 19,800 s (0x4D58), its CRC worked out apart from the code.
  @ist <<65, 7, 0, 5, 0, 0x86, 3, 6, 0, 0x58, 0x4D, 0, 0, 0x4D16::16>>

  describe "bytes/0" do
    # A write differs by one bit of the seventh byte: 7 for 3.
    test "is the one read of section 25, subsection 1, whole" do
      assert UtcOffsetRead.bytes() == <<65, 3, 0, 5, 0, 0x86, 0x03, 25, 1, 0x81, 0x4F>>
    end
  end

  describe "reply_size/1" do
    test "is the reply's own length, known from its third byte" do
      for n <- 0..2, do: assert(UtcOffsetRead.reply_size(binary_part(@ist, 0, n)) == :incomplete)

      for n <- 3..byte_size(@ist),
          do: assert(UtcOffsetRead.reply_size(binary_part(@ist, 0, n)) == {:ok, 15})
    end

    test "one longer than any known reply is none" do
      assert UtcOffsetRead.reply_size(<<65, 0, 1>>) == :error
      assert UtcOffsetRead.reply_size(<<65, 32, 0>>) == :error
    end
  end

  describe "parse_reply/1" do
    test "an offset east or west of UTC, to the second" do
      assert UtcOffsetRead.parse_reply(@ist) == {:ok, 19_800}

      west = <<65, 7, 0, 5, 0, 0x86, 3, 6, 0, 0xB0, 0xB9, 0xFF, 0xFF, 0x6EA2::16>>
      assert UtcOffsetRead.parse_reply(west) == {:ok, -18_000}
    end

    test "the meter's refusal, inside a reply or as an exception" do
      assert UtcOffsetRead.parse_reply(<<65, 1, 0, 5, 0, 0xFF, 2, 0xDA58::16>>) ==
               {:error, {:rejected, 2}}

      assert UtcOffsetRead.parse_reply(<<0xC1, 1>>) == {:error, {:exception, 1}}
    end

    test "more parts to come, or not the last block, is no offset" do
      parts = <<65, 7, 0, 5, 1, 0x86, 3, 6, 0, 0x58, 0x4D, 0, 0, 0xA635::16>>
      block = <<65, 7, 0, 5, 0, 0x86, 1, 6, 0, 0x58, 0x4D, 0, 0, 0x2DF5::16>>
      assert UtcOffsetRead.parse_reply(parts) == {:error, :malformed_response}
      assert UtcOffsetRead.parse_reply(block) == {:error, :malformed_response}
    end

    property "a reply with any one bit wrong gives no offset" do
      check all bit <- integer(0..(bit_size(@ist) - 1)) do
        <<before::bitstring-size(^bit), b::1, rest::bitstring>> = @ist
        wrong = <<before::bitstring, 1 - b::1, rest::bitstring>>
        assert {:error, _} = UtcOffsetRead.parse_reply(wrong)
      end
    end

    property "any bytes parse to an offset or an error" do
      check all bytes <- binary() do
        assert elem(UtcOffsetRead.parse_reply(<<65, bytes::binary>>), 0) in [:ok, :error]
      end
    end
  end
end
