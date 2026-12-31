defmodule Alavi.ConfigTest do
  use ExUnit.Case, async: true

  import Alavi.PollerCase

  alias Alavi.ConfigCases

  alias Alavi.Config
  alias Alavi.Config.{CopyWindow, Endpoint, Meter}

  defp doc(endpoints), do: document(endpoints)

  defp valid,
    do:
      doc([
        endpoint(502, "tcp", [meter(1, "elite_440"), meter(3, "elite_500", %{"interval_ms" => 5})]),
        endpoint(503, "rtu_over_tcp", [meter(1, "elite_440", %{"serial" => "B-1"})])
      ])

  describe "parse/2" do
    test "parses endpoints and meters; a meter without an interval takes its endpoint's" do
      assert {:ok, %Config{endpoints: [tcp, rtu]}} = Config.parse(valid(), profiles())

      assert %Endpoint{framing: :tcp, max_timeouts: 3, port: 502, retries: 2} = tcp
      assert %Endpoint{framing: :rtu_over_tcp, max_timeouts: nil} = rtu
      assert tcp.reconnect_backoff_ms == %{min: 10, max: 40}

      assert [%Meter{unit_id: 1, interval_ms: 86_400_000}, %Meter{unit_id: 3, interval_ms: 5}] =
               tcp.meters

      assert hd(tcp.meters).profile.name == "elite_440"
    end

    test "a meter without a retry takes its endpoint's, and one with its own keeps it" do
      json = put_in(valid(), ["endpoints", Access.at(0), "meters", Access.at(1), "retry_ms"], 7)

      assert {:ok, %Config{endpoints: [%Endpoint{meters: [first, own]}, _]}} =
               Config.parse(json, profiles())

      assert {first.retry_ms, own.retry_ms} == {60_000, 7}
    end

    test "parses the copy window into times of day, and each endpoint's copy" do
      json = valid() |> put_in(["endpoints", Access.at(1), "copy"], true)
      json = put_in(json, ["copy_window"], %{"start" => "23:30", "end" => "00:30"})

      assert {:ok, %Config{copy_window: window, endpoints: [tcp, rtu]}} =
               Config.parse(json, profiles())

      assert window == %CopyWindow{start: ~T[23:30:00], end: ~T[00:30:00]}
      assert {tcp.copy, rtu.copy} == {false, true}
    end

    test "trailing_crc is false when left out, and true only as true on framing tcp" do
      json = put_in(valid(), ["endpoints", Access.at(0), "trailing_crc"], true)
      assert {:ok, %Config{endpoints: [tcp, rtu]}} = Config.parse(json, profiles())
      assert {tcp.trailing_crc, rtu.trailing_crc} == {true, false}
    end

    test "adjust_clocks is false when left out, and true only as true" do
      json = put_in(valid(), ["endpoints", Access.at(0), "adjust_clocks"], true)
      assert {:ok, %Config{endpoints: [first, second]}} = Config.parse(json, profiles())
      assert {first.adjust_clocks, second.adjust_clocks} == {true, false}
    end

    # {name, path into the valid document, new value or :delete, expected error fragment}.
    @broken [
      {"schema version 2", ["schema_version"], 2, "schema_version 2"},
      {"no endpoints", ["endpoints"], [], "endpoints must be a non-empty list"},
      {"an unknown field", ["endpoints", 0, "intervall"], 5,
       "endpoints[0]: unknown field(s) intervall"},
      {"a missing field (no defaults)", ["endpoints", 0, "retries"], :delete,
       "endpoints[0]: retries must be an integer"},
      {"an unknown framing", ["endpoints", 0, "framing"], "udp", "framing must be one of"},
      {"tcp without max_timeouts", ["endpoints", 0, "max_timeouts"], :delete,
       "max_timeouts must be"},
      {"rtu with max_timeouts", ["endpoints", 1, "max_timeouts"], 3,
       "endpoints[1]: max_timeouts applies only to framing tcp"},
      {"trailing_crc false (left out instead)", ["endpoints", 0, "trailing_crc"], false,
       "endpoints[0]: trailing_crc must be true, or left out"},
      {"rtu with trailing_crc", ["endpoints", 1, "trailing_crc"], true,
       "endpoints[1]: trailing_crc applies only to framing tcp"},
      {"adjust_clocks false (left out instead)", ["endpoints", 0, "adjust_clocks"], false,
       "endpoints[0]: adjust_clocks must be true, or left out"},
      {"no copy window", ["copy_window"], :delete,
       "copy_window must be an object with start and end"},
      {"a copy window time without its leading zero", ["copy_window", "start"], "2:00",
       ~s(copy_window: start "2:00" is not a time of day as HH:MM on a 24-hour clock)},
      {"a copy window at 24:00", ["copy_window", "end"], "24:00", ~s(copy_window: end "24:00")},
      {"an empty copy window", ["copy_window", "end"], "02:00",
       "copy_window: start and end are both 02:00"},
      {"an endpoint without copy", ["endpoints", 1, "copy"], :delete,
       "endpoints[1]: copy must be true or false"},
      {"an endpoint interval that does not divide a day", ["endpoints", 0, "interval_ms"], 7,
       "endpoints[0]: interval_ms 7 does not divide a day (86400000 ms)"},
      {"a meter interval that does not divide a day",
       ["endpoints", 0, "meters", 1, "interval_ms"], 420_000,
       "meters[1]: interval_ms 420000 does not divide a day"},
      {"an endpoint without retry_ms", ["endpoints", 1, "retry_ms"], :delete,
       "endpoints[1]: retry_ms must be an integer in 1..86400000"},
      {"meter retry 0", ["endpoints", 0, "meters", 0, "retry_ms"], 0,
       "meters[0]: retry_ms must be an integer in 1.."},
      {"a string flag", ["endpoints", 0, "polled_by_other_system"], "no",
       "polled_by_other_system must be true or false"},
      {"backoff max below min", ["endpoints", 0, "reconnect_backoff_ms", "max"], 5,
       "reconnect_backoff_ms: max must be an integer in 10.."},
      {"unit id 248", ["endpoints", 0, "meters", 0, "unit_id"], 248,
       "endpoints[0]: meters[0]: unit_id must be an integer in 1..247"},
      {"an unknown profile", ["endpoints", 0, "meters", 0, "profile"], "elite_999",
       ~s(profile "elite_999" is not among the loaded profiles)},
      {"interval 0", ["endpoints", 0, "meters", 1, "interval_ms"], 0,
       "meters[1]: interval_ms must be an integer in 1.."},
      {"a repeated unit id", ["endpoints", 0, "meters", 1, "unit_id"], 1,
       "endpoints[0]: unit_id 1 appears more than once"},
      {"a repeated endpoint", ["endpoints", 1, "port"], 502,
       "endpoint 127.0.0.1:502 appears more than once"},
      {"a repeated serial", ["endpoints", 1, "meters", 0, "serial"], "SIM-1",
       ~s(serial "SIM-1" appears more than once)},
      {"an empty serial", ["endpoints", 0, "meters", 0, "serial"], "",
       "meters[0]: serial must be a non-empty string"},
      {"a serial with a surrounding space", ["endpoints", 0, "meters", 0, "serial"], "SIM-1 ",
       ~s(serial "SIM-1 " is not printable ASCII without surrounding spaces)},
      {"a serial ending in a newline", ["endpoints", 0, "meters", 0, "serial"], "SIM-1\n",
       ~s(serial "SIM-1\\n" is not printable ASCII)},
      {"a host ending in a newline", ["endpoints", 0, "host"], "127.0.0.1\n",
       ~s(host "127.0.0.1\\n" is not an address or name)},
      {"a serial longer than its registers hold", ["endpoints", 0, "meters", 0, "serial"],
       "SIM-00001", ~s(longer than the 8 characters profile elite_440's serial registers hold)}
    ]

    test "a meter's serial is optional, and meters without one do not clash" do
      json =
        doc([endpoint(502, "tcp", [meter(1, "elite_440"), meter(3, "elite_500")])])
        |> update_in(
          ["endpoints", Access.at(0), "meters", Access.all()],
          &Map.delete(&1, "serial")
        )

      assert {:ok, %Config{endpoints: [%Endpoint{meters: meters}]}} =
               Config.parse(json, profiles())

      assert Enum.map(meters, & &1.serial) == [nil, nil]
    end

    test "rejects a profile that does not read the serial or the product code" do
      for check <- [:serial, :product_code] do
        profiles =
          update_in(profiles(), ["elite_440", Access.key!(:identity)], &%{&1 | check => nil})

        assert {:error, reason} = Config.parse(valid(), profiles)
        assert reason =~ "profile elite_440 has no identity.serial or identity.product_code check"
      end
    end

    test "parses the contract fixture" do
      assert {:ok, %Config{endpoints: [_, _]}} = Config.parse(ConfigCases.basic(), profiles())
    end

    for %{"name" => name} = rule <- ConfigCases.refused("parser") do
      test "rejects the contract's case #{name}" do
        json = ConfigCases.change(ConfigCases.basic(), unquote(Macro.escape(rule)))
        assert {:error, _} = Config.parse(json, profiles())
      end
    end

    for %{"name" => name, "changes" => changes} <- ConfigCases.accepted("parser") do
      test "accepts the contract's change #{name}" do
        json =
          Enum.reduce(
            unquote(Macro.escape(changes)),
            ConfigCases.basic(),
            &ConfigCases.change(&2, &1)
          )

        assert {:ok, %Config{}} = Config.parse(json, profiles())
      end
    end

    for {name, path, value, message} <- @broken do
      test "rejects #{name}" do
        json = change(valid(), unquote(path), unquote(value))
        assert {:error, reason} = Config.parse(json, profiles())
        assert reason =~ unquote(message)
      end
    end
  end

  describe "read/1" do
    test "reads and decodes a config file, which parse/2 then takes" do
      path =
        Path.join(System.tmp_dir!(), "alavi-config-#{System.unique_integer([:positive])}.json")

      File.write!(path, JSON.encode!(valid()))
      on_exit(fn -> File.rm(path) end)

      assert {:ok, json} = Config.read(path)
      assert {:ok, %Config{endpoints: [_, _]}} = Config.parse(json, profiles())

      assert {:error, "#{path}.missing: no such file or directory"} ==
               Config.read(path <> ".missing")

      File.write!(path, "{")
      assert {:error, reason} = Config.read(path)
      assert reason =~ "#{path}: invalid JSON"
    end
  end

  defp change(json, path, :delete), do: json |> pop_in(access(path)) |> elem(1)
  defp change(json, path, value), do: put_in(json, access(path), value)

  defp access(path),
    do:
      Enum.map(path, fn
        i when is_integer(i) -> Access.at(i)
        key -> key
      end)
end
