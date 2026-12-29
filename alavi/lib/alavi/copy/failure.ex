defmodule Alavi.Copy.Failure do
  @moduledoc """
  Whether a copy that failed is worth trying again the same night: only when
  the link, the gateway or a busy meter failed it. What the meter answered
  (a refusal, a setting its profile does not take, a selector moved by
  another client) and what failed here (the sink, a file) wait for the next
  night. A reason not known to pass does not.
  """

  @transport [
    :timeout,
    :closed,
    :connection_lost,
    :bad_crc,
    :malformed_frame,
    :malformed_response,
    :unexpected_response
  ]
  # Busy (05, 06), and the gateway's own answer that it did not reach the meter (0A, 0B).
  @passing_exceptions [0x05, 0x06, 0x0A, 0x0B]

  # contract: test/alavi/copy/failure_test.exs "passing?/1"
  @doc "`why` as `Alavi.Copy.Copier` meets it, in whatever step it failed."
  @spec passing?(term()) :: boolean()
  def passing?(why) when why in @transport, do: true
  def passing?({:socket, _reason}), do: true
  def passing?({:exception, code}), do: code in @passing_exceptions
  def passing?({step, why}) when step in [:session, :close], do: passing?(why)
  def passing?({step, _what, why}) when step in [:read, :write], do: passing?(why)
  def passing?({:selector, _name, _value, why}), do: passing?(why)
  def passing?(_why), do: false
end
