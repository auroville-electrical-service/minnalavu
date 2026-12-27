defmodule Alavi.Status.SearchTest do
  use ExUnit.Case, async: true
  use ExUnitProperties

  import Alavi.PollerCase, only: [config!: 1, endpoint: 4, meter: 3]

  alias Alavi.Status.{Search, Snapshot}

  @now ~U[2026-11-14 10:00:00Z]

  # Two lines, 192.0.2.18 and 192.0.2.118, and a gateway by name.
  defp snapshot do
    config!([
      endpoint(502, "tcp", [unit(1, "X0410018"), unit(5, "X0410022")], %{"host" => "192.0.2.18"}),
      endpoint(502, "tcp", [unit(5, "X0977001")], %{"host" => "192.0.2.118"}),
      endpoint(5020, "tcp", [unit(18, "77")], %{"host" => "gw-east.example"})
    ])
    |> Snapshot.new([], "0.1.0", @now)
  end

  defp unit(id, serial), do: meter(id, "elite_440", %{"serial" => serial})

  defp found(query, snapshot \\ snapshot()),
    do: for({n, _e, m} <- Search.meters(snapshot, query), do: {n, m.unit_id})

  describe "meters/2" do
    test "finds by a serial or three characters in a row of it, whatever the case" do
      assert found("x0410022") == [{1, 5}]
      assert found("0410") == [{1, 1}, {1, 5}]
      assert found("77") == [{3, 18}]
      assert found("97") == []
    end

    test "finds by a serial read that is not the one expected, and by either" do
      snapshot =
        update_in(snapshot().endpoints, fn [%{meters: [m | rest]} = e | others] ->
          [%{e | meters: [%{m | serial: "Z9990001"} | rest]} | others]
        end)

      assert found("z999", snapshot) == [{1, 1}]
      assert found("X0410018", snapshot) == [{1, 1}]
    end

    test "finds by an address or whole parts of it, never part of a number" do
      assert found("192.0.2.18") == [{1, 1}, {1, 5}]
      assert found("192.0.2.18:502") == [{1, 1}, {1, 5}]
      assert found(".18") == [{1, 1}, {1, 5}]
      assert found("192.0.2.") == [{1, 1}, {1, 5}, {2, 5}]
      assert found("GW-East.example") == [{3, 18}]
      assert found(":5020") == [{3, 18}]
      assert found("192.0.2.18:5020") == []
    end

    test "finds by unit ID, a bare number being an address's part as well" do
      assert found("u5") == [{1, 5}, {2, 5}]
      assert found("18") == [{1, 1}, {1, 5}, {3, 18}]
      assert found("u18") == [{3, 18}]
    end

    test "every word must match" do
      assert found(" .18  5 ") == [{1, 5}]
      assert found("x0410 u5") == [{1, 5}]
      assert found("x0977 .18") == []
    end

    test "nothing is found by no word, or by dots alone" do
      for query <- ["", "  ", ".", "..", ":"], do: assert(found(query) == [])
    end

    property "whatever is typed, a word more never finds a meter more" do
      snapshot = snapshot()

      check all first <- string(:alphanumeric, min_length: 1),
                rest <- string(:utf8),
                word <- string(:utf8),
                words = first <> rest do
        assert found(words <> " " <> word, snapshot) -- found(words, snapshot) == []
      end
    end
  end
end
