defmodule Alavi.Copy.FailureTest do
  use ExUnit.Case, async: true

  alias Alavi.Copy.Failure

  describe "passing?/1" do
    test "what the link, the gateway or a busy meter failed passes, whichever step it was in" do
      for why <- [
            :closed,
            :connection_lost,
            {:socket, :econnrefused},
            {:exception, 0x06},
            {:session, {:read, :history, :timeout}},
            {:read, {1, :holding, 807, 2}, {:exception, 0x0B}},
            {:selector, :history, 3, {:write, :history, :timeout}},
            {:selector, :history, 3, {:read, :history, :malformed_response}},
            {:close, {:read, :snapshot, :timeout}}
          ],
          do: assert(Failure.passing?(why), inspect(why))
    end

    test "what the meter answered, and what failed here, does not" do
      for why <- [
            {:exception, 0x02},
            {:requires, "logger_type", 3, 2},
            {:session, {:moved, :history, 2, 1}},
            {:selector, :history, 3, {:write, :history, {:exception, 0x04}}},
            {:selector, :history, 3, {:read_back, :history, 3, 1}},
            {:profile_mismatch, "ELITE300"},
            {:decode, :bad_stamp},
            {:sink, :full}
          ],
          do: refute(Failure.passing?(why), inspect(why))
    end
  end
end
