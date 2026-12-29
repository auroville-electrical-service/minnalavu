defmodule Alavi.CopyTest do
  use ExUnit.Case, async: true

  import Alavi.PollerCase
  import ExUnit.CaptureLog

  alias Alavi.{Config, FillResult, MeterClockRead, Pollers, StoredEntry}
  alias Alavi.Copy.{Fill, Progress}
  alias Alavi.Selectors.Store
  alias Simulator.Meter

  @moduletag :tmp_dir
  @moduletag :capture_log

  # The collector's clock, which the tests move; the copy window is around it.
  @night ~U[2026-11-16 12:00:00Z]

  @e445 ~w(active_energy_import active_energy_export
           reactive_energy_import_while_active_import reactive_energy_export_while_active_import
           reactive_energy_import_while_active_export reactive_energy_export_while_active_export
           apparent_energy_import apparent_energy_export)

  # The 445's load-survey parameters the simulator supports (0, 1, 8, 9, 19, 23, 27).
  @survey_445 ~w(active_energy_import active_energy_export apparent_energy_import
                 apparent_energy_export voltage_average current_average frequency)

  # The 500's parameters 0-16 the profile names: all but 6 (net) and 11-16.
  @survey_500 ~w(active_energy_forwarded apparent_energy_forwarded reactive_energy_lag
                 reactive_energy_lead active_energy_import active_energy_export
                 reactive_energy_import reactive_energy_export apparent_energy_import
                 apparent_energy_export)

  defp clock! do
    agent = start_supervised!({Agent, fn -> @night end}, id: make_ref())
    {agent, fn -> Agent.get(agent, & &1) end}
  end

  defp move!(agent, at), do: Agent.update(agent, fn _ -> at end)

  defp local(utc) do
    utc
    |> DateTime.to_naive()
    |> NaiveDateTime.to_erl()
    |> :calendar.universal_time_to_local_time()
    |> NaiveDateTime.from_erl!()
  end

  # Open from ten minutes before the clock's local time to fifty after.
  defp window do
    at = local(@night)
    %{"start" => hhmm(NaiveDateTime.add(at, -600)), "end" => hhmm(NaiveDateTime.add(at, 3000))}
  end

  defp hhmm(at), do: at |> NaiveDateTime.to_time() |> Time.to_string() |> binary_part(0, 5)

  defp start!(ctx, meters, units, clock, opts \\ []) do
    {sim, port} = start_chain!(:tcp, meters)
    if Keyword.get(opts, :offline, false), do: Simulator.offline(sim)
    {sim, start_at!(ctx, port, units, clock, opts)}
  end

  defp start_at!(ctx, port, units, clock, opts) do
    changes =
      Map.merge(%{"copy" => true, "interval_ms" => 60_000}, Keyword.get(opts, :endpoint, %{}))

    document = Map.put(document([endpoint(port, "tcp", units, changes)]), "copy_window", window())
    {:ok, config} = Config.parse(document, Keyword.get(opts, :profiles, profiles()))

    pollers =
      start_supervised!(
        {Alavi.Pollers,
         [
           config: config,
           sink: Keyword.get(opts, :sink, {Alavi.TestSink, self()}),
           clock: clock,
           raw_log: raw_log(),
           status: self(),
           selectors_dir: ctx.tmp_dir,
           recheck_ms: Keyword.get(opts, :recheck_ms, 60_000)
         ]}
      )

    send(self(), {:pollers, pollers})
    %{host: "127.0.0.1", port: port}
  end

  defp meter_440(changes \\ []) do
    1
    |> Meter.new(Simulator.Profile.load!("elite_440"), %{
      "active_energy_import" => Decimal.new("123456.000")
    })
    |> Meter.stores(changes)
  end

  # What was copied until a copy ends, in order: `{:stored, entries}`,
  # `{:clock, read}` and, with `rounds`, `:round` for each meter a round read.
  # `wait_ms`: the longest silence between two events, as long as a scan takes.
  defp night!(opts \\ []) do
    opts = Keyword.validate!(opts, rounds: false, stop_after: nil, wait_ms: 30_000)
    collect([], Map.new(opts))
  end

  defp collect(acc, %{stop_after: stop_after} = opts) do
    if stop_after && Enum.count(acc, &entry?/1) >= stop_after do
      {:partial, Enum.reverse(acc)}
    else
      receive do
        {:stored, entries} -> collect([{:stored, entries} | acc], opts)
        {:fill_result, result} -> collect([{:fill_result, result} | acc], opts)
        {:meter_clock, read} -> collect([{:clock, read} | acc], opts)
        {:recorded, _events} when opts.rounds -> collect([:round | acc], opts)
        {:"$gen_cast", {:copy, _endpoint, {:finished, outcome}}} -> {outcome, Enum.reverse(acc)}
      after
        opts.wait_ms -> flunk("no copy finished")
      end
    end
  end

  # A stored entry's events, not the maximum demands a visit reads first.
  defp entry?({:stored, [%StoredEntry{store: store} | _]}), do: store != :max_demand
  defp entry?(_event), do: false

  defp stored(events, store),
    do: for({:stored, entries} <- events, %StoredEntry{store: ^store} = e <- entries, do: e)

  defp stamps(entries), do: entries |> Enum.map(& &1.meter_time) |> Enum.dedup()

  defp keys(entries), do: entries |> Enum.map(& &1.register_key) |> Enum.uniq() |> Enum.sort()

  defp days(entries),
    do: Enum.group_by(entries, &{NaiveDateTime.to_date(&1.meter_time), &1.register_key})

  defp today, do: Date.utc_today()

  defp midnight(date), do: NaiveDateTime.new!(date, ~T[00:00:00])

  defp copied(ctx, serial), do: Progress.load(Path.join(ctx.tmp_dir, "copied"), serial)

  describe "a watch" do
    test "is refused while a copy runs", ctx do
      {_agent, clock} = clock!()

      {_sim, %{host: host, port: port}} =
        start!(ctx, [meter_440()], [meter(1, "elite_440")], clock)

      assert_receive {:pollers, pollers}
      {:partial, _events} = night!(stop_after: 1)
      assert Pollers.watch(pollers, {host, port}, 1, self()) == {:error, :copying}
    end

    test "ends when the night's copy begins, which then runs whole", ctx do
      {agent, clock} = clock!()
      move!(agent, DateTime.add(@night, -3600))

      {_sim, %{host: host, port: port}} =
        start!(ctx, [meter_440(days: 1)], [meter(1, "elite_440")], clock, recheck_ms: 20)

      assert_receive {:pollers, pollers}
      assert {:ok, ref} = Pollers.watch(pollers, {host, port}, 1, self())
      assert_receive {:alavi_watch, ^ref, {:sample, _}}, 2_000
      move!(agent, @night)
      assert_receive {:alavi_watch, ^ref, {:ended, :copying}}, 5_000
      assert {:done, events} = night!()
      assert stored(events, :history) != []
      refute_received {:alavi_watch, ^ref, _}
    end
  end

  describe "copy" do
    test "an Elite 440: every history and its snapshot, oldest first, then every load-survey day; " <>
           "its clock beside ours, and its selectors put back",
         ctx do
      {_agent, clock} = clock!()
      {_sim, endpoint} = start!(ctx, [meter_440()], [meter(1, "elite_440")], clock)

      {:done, events} = night!()

      history = stored(events, :history)
      assert history |> Enum.map(& &1.slot) |> Enum.dedup() == [6, 5, 4, 3, 2, 1]
      assert stamps(history) == Enum.sort(stamps(history), NaiveDateTime)
      assert Enum.all?(stamps(history), &(&1.day == 1 and &1.hour == 0 and &1.minute == 0))
      # The 445's mask: its two reactive totals are unsupported, so not sent.
      assert keys(history) == Enum.sort(@e445)
      assert length(history) == 6 * 8

      assert Enum.all?(
               history,
               &match?(
                 %StoredEntry{interval_s: nil, meter_serial: "SIM-1", profile_version: 3},
                 &1
               )
             )

      imports = for %{register_key: "active_energy_import", value: v} <- history, do: v
      assert imports == Enum.sort(imports, Decimal)

      # Read first, with no selector: each at its own time; the last has none recorded.
      assert [{:stored, demand} | _] = Enum.filter(events, &match?({:stored, _}, &1))

      assert Enum.map(demand, &{&1.store, &1.register_key, &1.value, &1.slot, &1.interval_s}) ==
               [
                 {:max_demand, "active_demand_import", Decimal.new("1.25"), nil, nil},
                 {:max_demand, "active_demand_export", Decimal.new("2.5"), nil, nil},
                 {:max_demand, "apparent_demand_import", Decimal.new("3.75"), nil, nil}
               ]

      assert demand |> Enum.map(& &1.meter_time) |> Enum.uniq() |> length() == 3

      snapshot = stored(events, :snapshot)
      assert stamps(snapshot) == [midnight(today())]
      assert keys(snapshot) == Enum.sort(@e445)

      survey = stored(events, :load_survey)
      assert keys(survey) == Enum.sort(@survey_445)
      assert Enum.all?(survey, &(&1.interval_s == 1800))
      by_day = days(survey)

      for back <- 1..6,
          key <- @survey_445,
          do: assert(length(by_day[{Date.add(today(), -back), key}]) == 48)

      # Today: only the intervals the meter's clock had ended.
      ended = div(NaiveDateTime.utc_now().hour * 60 + NaiveDateTime.utc_now().minute, 30)
      assert length(Map.get(by_day, {today(), "voltage_average"}, [])) in (ended - 1)..ended

      assert Enum.all?(
               survey,
               &(&1.register_key != "voltage_average" or Decimal.equal?(&1.value, 240))
             )

      # Once with the first round's names, then at the visit's start and end.
      assert [_daily, _start, _end] = clocks = for({:clock, read} <- events, do: read)
      assert Enum.all?(clocks, &match?(%MeterClockRead{unit_id: 1, meter_serial: "SIM-1"}, &1))

      assert copied(ctx, "SIM-1") ==
               {:ok,
                %{
                  history: List.last(stamps(history)),
                  snapshot: midnight(today()),
                  load_survey: midnight(Date.add(today(), -1))
                }}

      assert Store.owed(ctx.tmp_dir, endpoint) == :none

      # A 440's history shows 0 until written, and cannot be written back to 0.
      assert {:ok,
              %{{1, "elite_440", :history} => 1, {1, "elite_440", :load_survey_day} => 0} = left} =
               Store.left(ctx.tmp_dir, endpoint)

      assert left[{1, "elite_440", :snapshot}] == 0
      assert left[{1, "elite_440", :load_survey_parameter}] == 0
      assert_received {:"$gen_cast", {:copy, ^endpoint, {:at, 1, :load_survey, :copying, 49, 49}}}
    end

    test "an Elite 500: histories, snapshots and each load-survey parameter after its settle",
         ctx do
      {_agent, clock} = clock!()
      base = Map.new(@survey_500, &{&1, Decimal.new(100_000)})

      meter =
        3
        |> Meter.new(Simulator.Profile.load!("elite_500"), %{
          "active_energy_import" => Decimal.new("1234.5")
        })
        |> Meter.stores(days: 2, snapshots: 3, base: base)

      {_sim, endpoint} = start!(ctx, [meter], [meter(3, "elite_500")], clock)

      {:done, events} = night!()

      history = stored(events, :history)
      assert length(stamps(history)) == 6
      assert length(history) == 6 * 16

      snapshot = stored(events, :snapshot)
      assert stamps(snapshot) == Enum.map(-2..0, &midnight(Date.add(today(), &1)))
      assert length(snapshot) == 3 * 16

      survey = stored(events, :load_survey)
      assert keys(survey) == Enum.sort(@survey_500)
      by_day = days(survey)
      yesterday = Date.add(today(), -1)

      # Each parameter rises at its own rate, the same every interval: a value
      # read before the meter showed the new parameter would be another's.
      per_key =
        for key <- @survey_500 do
          intervals = by_day[{yesterday, key}]
          assert length(intervals) == 96

          assert [value] =
                   intervals |> Enum.map(&Decimal.to_string(&1.value, :normal)) |> Enum.uniq()

          value
        end

      assert length(Enum.uniq(per_key)) == length(@survey_500)

      # Today: only the intervals the meter's clock had ended, as a 500 refuses
      # a read past the interval in progress.
      ended = div(NaiveDateTime.utc_now().hour * 60 + NaiveDateTime.utc_now().minute, 15)

      for key <- @survey_500,
          do: assert(length(Map.get(by_day, {today(), key}, [])) in (ended - 1)..ended)

      assert [_daily, _start, _end] =
               for({:clock, %MeterClockRead{unit_id: 3}} <- events, do: :read)

      assert Store.owed(ctx.tmp_dir, endpoint) == :none
      assert {:ok, %{load_survey: _, history: _, snapshot: _}} = copied(ctx, "SIM-3")
    end

    test "an Elite 500 counting more load-survey days than its day register reaches copies " <>
           "from the oldest it reaches, day 255",
         ctx do
      {_agent, clock} = clock!()

      meter =
        3
        |> Meter.new(Simulator.Profile.load!("elite_500"), %{})
        |> Meter.stores(days: 300, snapshots: 1)

      start!(ctx, [meter], [meter(3, "elite_500")], clock)

      assert {:partial, events} = night!(stop_after: 8, wait_ms: 60_000)
      assert [first | _] = stored(events, :load_survey)
      assert NaiveDateTime.to_date(first.meter_time) == Date.add(today(), -255)
    end

    test "a window that closes mid-copy stops it at an entry boundary, session closed, " <>
           "and the next night resumes where it stopped, polls going on between entries",
         ctx do
      {agent, clock} = clock!()

      {sim, endpoint} =
        start!(ctx, [meter_440()], [meter(1, "elite_440")], clock,
          endpoint: %{"interval_ms" => 50}
        )

      Simulator.faults(sim, delay_ms: 5)

      {:partial, first} = night!(rounds: true, stop_after: 12)
      move!(agent, DateTime.add(@night, 3600))
      {:window, rest} = night!(rounds: true)
      first = first ++ rest

      assert Store.owed(ctx.tmp_dir, endpoint) == :none
      assert {:ok, progress} = copied(ctx, "SIM-1")
      refute progress[:load_survey] == midnight(Date.add(today(), -1))

      copies = Enum.filter(first, &match?({:stored, _}, &1))
      between = first |> Enum.drop_while(&(&1 == :round)) |> Enum.take(length(first) - 1)
      assert :round in Enum.drop(between, -1), "no poll round ran between the copy's entries"
      assert length(copies) < 6 + 1 + 49

      move!(agent, DateTime.add(@night, 86_400))
      {:done, second} = night!()

      assert stored(second, :history) == []
      assert stored(second, :snapshot) == []

      # Each history once over both nights; a load-survey interval twice only
      # in the day the window closed on, or today, copied again each night.
      all_history = stored(first, :history) ++ stored(second, :history)
      assert length(all_history) == 6 * 8
      assert length(Enum.uniq_by(all_history, &{&1.meter_time, &1.register_key})) == 6 * 8

      survey = stored(first, :load_survey) ++ stored(second, :load_survey)

      twice =
        survey
        |> Enum.frequencies_by(&{&1.meter_time, &1.register_key})
        |> Enum.filter(&(elem(&1, 1) > 1))

      again =
        twice |> Enum.map(fn {{at, _key}, _n} -> NaiveDateTime.to_date(at) end) |> Enum.uniq()

      assert length(again) <= 2

      first_days = Enum.map(stored(first, :load_survey), &NaiveDateTime.to_date(&1.meter_time))
      assert Enum.all?(again, &(&1 == today() or &1 in first_days))

      for back <- 1..6, key <- @survey_445 do
        intervals =
          survey
          |> Enum.filter(
            &(&1.register_key == key and
                NaiveDateTime.to_date(&1.meter_time) == Date.add(today(), -back))
          )

        assert length(Enum.uniq_by(intervals, & &1.meter_time)) == 48
      end

      assert {:ok, %{load_survey: last}} = copied(ctx, "SIM-1")
      assert last == midnight(Date.add(today(), -1))
    end

    test "a store whose selector is found moved is refused, and copied once it has held for a day",
         ctx do
      {agent, clock} = clock!()

      {sim, endpoint} =
        start!(ctx, [meter_440(days: 1)], [meter(1, "elite_440")], clock, recheck_ms: 20)

      {:done, _first} = night!()
      {:ok, left} = Store.left(ctx.tmp_dir, endpoint)
      key = {1, "elite_440", :history}
      assert left[key] == 1

      :ok = Simulator.select(sim, 1, 520, 2)
      move!(agent, DateTime.add(@night, 1, :day))
      {:done, _refused} = night!()
      assert Store.left(ctx.tmp_dir, endpoint) == {:ok, left}
      assert %{^key => {2, _since}} = Store.moved(ctx.tmp_dir, endpoint)

      # A minute more: the next night's session may open sooner in its night.
      move!(agent, @night |> DateTime.add(2, :day) |> DateTime.add(60))
      {:done, _taken} = night!()
      assert Store.left(ctx.tmp_dir, endpoint) == {:ok, %{left | key => 2}}
      assert Store.owed(ctx.tmp_dir, endpoint) == :none
    end

    test "Pollers.stop/2 mid-copy stops it at an entry boundary, session closed, " <>
           "nothing owed, and every poller stopped",
         ctx do
      {_agent, clock} = clock!()

      {sim, endpoint} =
        start!(ctx, [meter_440()], [meter(1, "elite_440")], clock,
          endpoint: %{"interval_ms" => 50}
        )

      assert_received {:pollers, pollers}
      Simulator.faults(sim, delay_ms: 5)
      {:partial, _first} = night!(stop_after: 12)

      log =
        capture_log(fn ->
          assert Pollers.stop(pollers, 5_000) == :ok
          assert {:retiring, _rest} = night!()
        end)

      assert Store.owed(ctx.tmp_dir, endpoint) == :none
      assert {:ok, %{load_survey_day: 0, load_survey_parameter: 0}} = left(ctx, endpoint)
      assert Pollers.pollers(pollers) |> Enum.all?(fn {_id, child} -> not is_pid(child) end)
      assert log =~ "not polled while the collector stops"
    end

    test "a connection dropped mid-copy leaves the restore owed, done on reconnect; " <>
           "what was copied stays copied, and the next night copies the rest",
         ctx do
      {agent, clock} = clock!()

      {sim, endpoint} =
        start!(ctx, [meter_440()], [meter(1, "elite_440")], clock,
          endpoint: %{"interval_ms" => 200}
        )

      # The first read of a load-survey day's values.
      Simulator.faults(sim, dropped_requests: [{1, 807}])

      log =
        capture_log(fn ->
          {:fault, first} = night!()
          assert length(stored(first, :history)) == 6 * 8
          assert stored(first, :load_survey) == []

          assert_receive {:"$gen_cast", {:selectors, ^endpoint, {:owed, "left by a copy", 0}}},
                         2_000

          assert_receive {:"$gen_cast", {:selectors, ^endpoint, :restored}}, 5_000
        end)

      assert log =~ "connection_lost" or log =~ ":closed"
      assert Store.owed(ctx.tmp_dir, endpoint) == :none
      assert {:ok, %{load_survey_day: 0, load_survey_parameter: 0}} = left(ctx, endpoint)
      assert {:ok, progress} = copied(ctx, "SIM-1")
      assert Map.keys(progress) |> Enum.sort() == [:history, :snapshot]

      Simulator.clear_faults(sim)
      move!(agent, DateTime.add(@night, 86_400))
      {:done, second} = night!()
      assert stored(second, :history) == []
      assert stored(second, :snapshot) == []
      assert keys(stored(second, :load_survey)) == Enum.sort(@survey_445)
    end

    test "a connection dropped mid-copy cuts that meter's visit only: the restore is done, " <>
           "and the next meter is copied the same night",
         ctx do
      {_agent, clock} = clock!()

      meters = [
        meter_440(),
        2 |> Meter.new(Simulator.Profile.load!("elite_440")) |> Meter.stores([])
      ]

      {sim, endpoint} =
        start!(ctx, meters, [meter(1, "elite_440"), meter(2, "elite_440")], clock,
          endpoint: %{"interval_ms" => 200}
        )

      Simulator.faults(sim, dropped_requests: [{1, 807}])

      capture_log(fn ->
        {:fault, events} = night!()
        survey = stored(events, :load_survey)
        assert Enum.all?(survey, &(&1.unit_id == 2))
        assert keys(survey) == Enum.sort(@survey_445)
        assert_received {:"$gen_cast", {:selectors, ^endpoint, :restored}}
      end)

      assert Store.owed(ctx.tmp_dir, endpoint) == :none
      assert {:ok, %{load_survey: _}} = copied(ctx, "SIM-2")
      assert {:ok, progress} = copied(ctx, "SIM-1")
      refute Map.has_key?(progress, :load_survey)
    end

    test "an endpoint not reached when its copy starts is copied the same night, " <>
           "once its retry is due and it answers; the status is told, the log only that it is down",
         ctx do
      {_agent, clock} = clock!()

      {sim, %{port: port} = endpoint} =
        start!(ctx, [meter_440()], [meter(1, "elite_440")], clock,
          offline: true,
          recheck_ms: 50,
          endpoint: %{"retry_ms" => 500}
        )

      log =
        capture_log(fn ->
          {:unreachable, first} = night!()
          assert stored(first, :history) == []
          assert_received {:"$gen_cast", {:copy, ^endpoint, {:error, 1, "{:unreachable, " <> _}}}
          Simulator.online(sim)

          {:done, second} = night!()
          assert length(stored(second, :history)) == 6 * 8
          assert keys(stored(second, :load_survey)) == Enum.sort(@survey_445)
        end)

      log = log_of(log, port)
      assert [_, _] = String.split(log, "cannot connect")
      refute log =~ "endpoint not reached"
      refute log =~ "copy ended: unreachable"
      refute log =~ "not copied:"
      assert log =~ "again after"
    end

    test "an endpoint that takes the connection and closes it is not down: its copy not reached is logged",
         ctx do
      {_agent, clock} = clock!()
      port = Alavi.ScriptedEndpoint.start!(List.duplicate(:closed, 10))

      log =
        capture_log(fn ->
          start_at!(ctx, port, [meter(1, "elite_440")], clock, [])
          {:unreachable, _events} = night!()
          # The poller logs after it tells the status: once it answers, it has.
          assert_received {:pollers, pollers}
          [{_id, pid}] = Pollers.pollers(pollers)
          Alavi.Poller.serials(pid)
        end)

      log = log_of(log, port)
      assert log =~ "unit 1: endpoint not reached, copied again in 60000 ms: {:unreachable, "
      assert log =~ "tonight's copy ended: unreachable"
      refute log =~ "cannot connect"
    end

    for {key, read} <- [{"logger_type", 3}, {"energy_storage_type", 1}] do
      test "an Elite 500 whose #{key} reads #{read}, not its profile's value, " <>
             "has no load survey copied; its histories and snapshots are",
           ctx do
        {_agent, clock} = clock!()

        meter =
          3
          |> Meter.new(Simulator.Profile.load!("elite_500"), %{
            "active_energy_import" => Decimal.new("1234.5")
          })
          |> Meter.stores(days: 2, snapshots: 3, settings: %{unquote(key) => unquote(read)})

        {_sim, endpoint} = start!(ctx, [meter], [meter(3, "elite_500")], clock)

        {:done, events} = night!()
        assert stored(events, :load_survey) == []
        assert length(stamps(stored(events, :history))) == 6
        assert length(stamps(stored(events, :snapshot))) == 3

        assert_received {:"$gen_cast", {:copy, ^endpoint, {:error, 3, detail}}}
        assert detail =~ "load_survey" and detail =~ unquote(key)
        assert Store.owed(ctx.tmp_dir, endpoint) == :none
        assert {:ok, progress} = copied(ctx, "SIM-3")
        refute Map.has_key?(progress, :load_survey)
      end
    end

    test "a reply with bytes past its data mid-copy is read again on the same connection, " <>
           "and the copy goes on with no restore owed",
         ctx do
      {_agent, clock} = clock!()
      {sim, endpoint} = start!(ctx, [meter_440()], [meter(1, "elite_440")], clock)
      # The first read of a load-survey day's values, padded once.
      Simulator.faults(sim, padded_replies: [{{1, 807}, 1}])

      capture_log(fn ->
        {:done, events} = night!()
        assert length(stored(events, :history)) == 6 * 8
        assert keys(stored(events, :load_survey)) == Enum.sort(@survey_445)
      end)

      refute_received {:"$gen_cast", {:selectors, ^endpoint, {:owed, _, _}}}
      assert Store.owed(ctx.tmp_dir, endpoint) == :none
      assert {:ok, %{load_survey: _}} = copied(ctx, "SIM-1")
    end

    test "replies with bytes past their data beyond the endpoint's retries skip that store, " <>
           "its session closed on the same connection; the rest is copied",
         ctx do
      {_agent, clock} = clock!()
      {sim, endpoint} = start!(ctx, [meter_440()], [meter(1, "elite_440")], clock)
      Simulator.faults(sim, padded_replies: [{{1, 807}, 1_000}])

      capture_log(fn ->
        {:done, events} = night!()
        assert length(stored(events, :history)) == 6 * 8
        assert stored(events, :load_survey) == []
      end)

      assert_received {:"$gen_cast", {:copy, ^endpoint, {:error, 1, detail}}}
      assert detail =~ "load_survey" and detail =~ "malformed_response"
      refute_received {:"$gen_cast", {:selectors, ^endpoint, {:owed, _, _}}}
      assert Store.owed(ctx.tmp_dir, endpoint) == :none
      assert {:ok, progress} = copied(ctx, "SIM-1")
      refute Map.has_key?(progress, :load_survey)
    end

    test "on an endpoint marked trailing_crc, every load-survey reply padded with its RTU CRC, " <>
           "selector echoes and reads, is taken without it and the store is copied",
         ctx do
      {_agent, clock} = clock!()

      {sim, endpoint} =
        start!(ctx, [meter_440()], [meter(1, "elite_440")], clock,
          endpoint: %{"trailing_crc" => true}
        )

      Simulator.faults(sim,
        padded_replies: [{{1, 800}, 1_000}, {{1, 801}, 1_000}, {{1, 807}, 1_000}]
      )

      {:done, events} = night!()
      assert keys(stored(events, :load_survey)) == Enum.sort(@survey_445)
      refute_received {:"$gen_cast", {:copy, ^endpoint, {:error, _, _}}}
      refute_received {:"$gen_cast", {:selectors, ^endpoint, {:owed, _, _}}}
      assert Store.owed(ctx.tmp_dir, endpoint) == :none
      assert {:ok, %{load_survey: _}} = copied(ctx, "SIM-1")
    end

    test "a copy's selector write and read that the gateway answers with 0B are sent again, " <>
           "up to the endpoint's retries, and the store is copied",
         ctx do
      {_agent, clock} = clock!()
      {sim, endpoint} = start!(ctx, [meter_440()], [meter(1, "elite_440")], clock)
      Simulator.faults(sim, gateway_misses: [{{1, 801}, 2}, {{1, 807}, 2}])

      {:done, events} = night!()
      assert keys(stored(events, :load_survey)) == Enum.sort(@survey_445)
      refute_received {:"$gen_cast", {:copy, ^endpoint, {:error, _, _}}}
      assert Store.owed(ctx.tmp_dir, endpoint) == :none
      assert {:ok, %{load_survey: _}} = copied(ctx, "SIM-1")
    end

    test "a gateway miss past the endpoint's retries skips that store, its session closed; the rest is copied",
         ctx do
      {_agent, clock} = clock!()
      {sim, endpoint} = start!(ctx, [meter_440()], [meter(1, "elite_440")], clock)
      Simulator.faults(sim, gateway_misses: [{{1, 807}, 1_000}])

      capture_log(fn ->
        {:done, events} = night!()
        assert length(stored(events, :history)) == 6 * 8
        assert stored(events, :load_survey) == []
      end)

      assert_received {:"$gen_cast", {:copy, ^endpoint, {:error, 1, detail}}}
      assert detail =~ "load_survey" and detail =~ "exception, 11"

      day = NaiveDateTime.new!(Date.add(today(), -6), ~T[00:00:00])

      assert detail =~
               ~s([slot: 6, day: #{inspect(day)}, parameter: "active_energy_import"])

      assert Store.owed(ctx.tmp_dir, endpoint) == :none
    end

    test "selector reads not answered, at a session's opening and after a write, are sent again " <>
           "on the same connection, and the store is copied in the one run",
         ctx do
      {_agent, clock} = clock!()
      {sim, endpoint} = start!(ctx, [meter_440()], [meter(1, "elite_440")], clock)
      Simulator.faults(sim, unanswered: [{{1, 800}, 1}, {{1, 801}, 2}])

      {:done, events} = night!()
      assert keys(stored(events, :load_survey)) == Enum.sort(@survey_445)
      refute_received {:"$gen_cast", {:copy, ^endpoint, {:error, _, _}}}
      refute_received {:"$gen_cast", {:selectors, ^endpoint, {:owed, _, _}}}
      assert {:ok, %{load_survey: _}} = copied(ctx, "SIM-1")
    end

    test "a store whose reads time out until the connection closes costs the meter no other: " <>
           "the rest is copied on a new one, and that store again the same night, alone",
         ctx do
      {_agent, clock} = clock!()

      {sim, endpoint} =
        start!(ctx, [meter_440()], [meter(1, "elite_440")], clock,
          recheck_ms: 50,
          endpoint: %{"retry_ms" => 500}
        )

      # The count of histories: before any session, and three timeouts close the connection.
      Simulator.faults(sim, unanswered: [{{1, 519}, 3}])

      log =
        capture_log(fn ->
          {:done, first} = night!()
          assert stored(first, :history) == []
          assert length(stored(first, :snapshot)) == 8
          assert keys(stored(first, :load_survey)) == Enum.sort(@survey_445)
          refute_received {:"$gen_cast", {:selectors, ^endpoint, {:owed, _, _}}}

          {:done, second} = night!()
          assert length(stored(second, :history)) == 6 * 8
          assert stored(second, :snapshot) == []
          assert stored(second, :load_survey) == []
        end)

      assert log =~ "units 1 copied again in 500 ms"
    end

    test "a meter that does not say who it is is copied again the same night if a poll has read it",
         ctx do
      {agent, clock} = clock!()
      # Before the window opens, so that the poll comes first.
      move!(agent, DateTime.add(@night, -3_600))

      {sim, _endpoint} =
        start!(ctx, [meter_440()], [meter(1, "elite_440")], clock,
          recheck_ms: 50,
          endpoint: %{"interval_ms" => 86_400_000, "retry_ms" => 500}
        )

      assert_receive {:recorded, [%Alavi.Reading{} | _]}, 5_000
      Simulator.faults(sim, silent_units: [1])
      move!(agent, @night)

      log =
        capture_log(fn ->
          {:done, first} = night!()
          assert stored(first, :history) == []
          Simulator.clear_faults(sim)
          {:done, second} = night!()
          assert length(stored(second, :history)) == 6 * 8
        end)

      assert log =~ "units 1 copied again in 500 ms"
    end

    test "a meter no poll has read is tried once a night, and the others are copied", ctx do
      {_agent, clock} = clock!()
      # Nothing answers at unit 2.
      units = [meter(1, "elite_440"), meter(2, "elite_440")]
      {_sim, endpoint} = start!(ctx, [meter_440()], units, clock)

      log =
        capture_log(fn ->
          {:done, events} = night!()
          assert length(stored(events, :history)) == 6 * 8
          assert_received {:"$gen_cast", {:copy, ^endpoint, {:error, 2, "{:identity, :timeout}"}}}
        end)

      refute log =~ "copied again"
    end

    test "a store cut off mid-copy is copied again the same night, after twice as long each time",
         ctx do
      {_agent, clock} = clock!()

      {sim, endpoint} =
        start!(ctx, [meter_440()], [meter(1, "elite_440")], clock,
          recheck_ms: 50,
          endpoint: %{"retry_ms" => 300}
        )

      Simulator.faults(sim, dropped_requests: [{1, 807}])

      log =
        capture_log(fn ->
          {:fault, first} = night!()
          assert stored(first, :load_survey) == []
          {:fault, second} = night!()
          assert stored(second, :history) == []
          Simulator.clear_faults(sim)
          {:done, third} = night!()
          assert keys(stored(third, :load_survey)) == Enum.sort(@survey_445)
        end)

      assert log =~ "copied again in 300 ms"
      assert log =~ "copied again in 600 ms"
      assert Store.owed(ctx.tmp_dir, endpoint) == :none
    end

    test "a selector write the meter refuses skips that store, its session closed; the rest is copied",
         ctx do
      {_agent, clock} = clock!()
      {sim, endpoint} = start!(ctx, [meter_440()], [meter(1, "elite_440")], clock)
      Simulator.faults(sim, refused_writes: %{{1, 520} => 4})

      capture_log(fn ->
        {:done, events} = night!()
        assert stored(events, :history) == []
        assert length(stored(events, :snapshot)) == 8
        assert keys(stored(events, :load_survey)) == Enum.sort(@survey_445)
      end)

      assert_received {:"$gen_cast", {:copy, ^endpoint, {:error, 1, detail}}}
      assert detail =~ "history" and detail =~ "exception, 4"
      assert Store.owed(ctx.tmp_dir, endpoint) == :none
      assert {:ok, progress} = copied(ctx, "SIM-1")
      refute Map.has_key?(progress, :history)
    end

    test "maximum demands the meter refuses are logged and the visit's stores are still copied",
         ctx do
      {_agent, clock} = clock!()
      {sim, endpoint} = start!(ctx, [meter_440()], [meter(1, "elite_440")], clock)
      Simulator.faults(sim, refused_spans: %{{1, 239, 8} => 2})

      log =
        capture_log(fn ->
          {:done, events} = night!()
          assert stored(events, :max_demand) == []
          assert keys(stored(events, :history)) == Enum.sort(@e445)
          assert keys(stored(events, :load_survey)) == Enum.sort(@survey_445)
        end)

      assert log =~ "max_demand not read"
      refute_received {:"$gen_cast", {:copy, ^endpoint, {:error, 1, _detail}}}
      assert {:ok, %{history: _, snapshot: _, load_survey: _}} = copied(ctx, "SIM-1")
    end

    test "a crash after an entry is kept and before its progress is saved copies that entry again, " <>
           "once, and nothing else twice",
         ctx do
      {_agent, clock} = clock!()
      counter = :counters.new(1, [])
      sink = {Alavi.CrashingSink, {self(), counter, 3}}

      {_sim, endpoint} = start!(ctx, [meter_440()], [meter(1, "elite_440")], clock, sink: sink)

      {:done, events} =
        capture_log(fn -> send(self(), {:night, night!()}) end)
        |> then(fn log ->
          assert log =~ "crashed after entry 3 was kept"
          assert_received {:night, night}
          night
        end)

      history = stored(events, :history)

      twice =
        history
        |> Enum.frequencies_by(&{&1.meter_time, &1.register_key})
        |> Enum.filter(&(elem(&1, 1) > 1))

      # The third history copied, slot 4, is the one copied again.
      [{third, _} | _] =
        for {:stored, [%StoredEntry{store: :history, slot: 4} = e | _]} <- events,
            do: {e.meter_time, e}

      assert Enum.map(twice, fn {{at, _key}, 2} -> at end) |> Enum.uniq() == [third]
      assert length(twice) == 8

      for {{at, key}, 2} <- twice do
        [a, b] = Enum.filter(history, &(&1.meter_time == at and &1.register_key == key))
        assert Decimal.equal?(a.value, b.value)
      end

      assert length(Enum.uniq_by(history, &{&1.meter_time, &1.register_key})) == 6 * 8
      assert Store.owed(ctx.tmp_dir, endpoint) == :none
    end
  end

  describe "a restart in the window" do
    # A stopped collector's pollers, then a new one's, on the same files.
    defp restart!(ctx, %{port: port}, units, clock, opts \\ []) do
      :ok = stop_supervised(Alavi.Pollers)
      flush()
      start_at!(ctx, port, units, clock, opts)
      assert_received {:pollers, pollers}
      pollers
    end

    defp flush do
      receive do
        _any -> flush()
      after
        0 -> :ok
      end
    end

    # A poller queues the copy due before it answers any call, and refuses a
    # watch while one is queued.
    defp copying?(pollers, %{host: host, port: port}) do
      case Pollers.watch(pollers, {host, port}, 1, self()) do
        {:error, :copying} -> true
        {:ok, _ref} -> false
      end
    end

    defp pass_path(ctx, %{port: port}),
      do: Path.join([ctx.tmp_dir, "copied", "127.0.0.1_#{port}.pass"])

    # The fills finished once the window next opens, of one kept now; none is copied before.
    defp filled_next_night(agent, pollers, endpoint, id) do
      now = Agent.get(agent, & &1)
      from = midnight(Date.add(today(), -400))
      expires = DateTime.add(now, 2, :day)
      fill = Fill.new(id, ["SIM-1"], [:history], from, midnight(today()), expires)

      refute copying?(pollers, endpoint)
      assert Pollers.fill(pollers, {endpoint.host, endpoint.port}, fill) == :ok
      flush()
      move!(agent, DateTime.add(now, 60))
      refute_receive {:"$gen_cast", {:copy, _endpoint, _event}}, 200

      move!(agent, DateTime.add(now, 1, :day))
      {:done, events} = night!()
      for {:fill_result, result} <- events, do: result.request_id
    end

    test "after a finished pass starts none until the window next opens; a fill that comes " <>
           "after it rides that one, as with no restart",
         ctx do
      {agent, clock} = clock!()
      units = [meter(1, "elite_440")]
      {_sim, endpoint} = start!(ctx, [meter_440(days: 1)], units, clock)
      {:done, _events} = night!()

      pollers = restart!(ctx, endpoint, units, clock, recheck_ms: 20)
      assert filled_next_night(agent, pollers, endpoint, "restarted") == ["restarted"]
      assert filled_next_night(agent, pollers, endpoint, "not") == ["not"]
    end

    test "after a pass stopped, cut or that left a store copies again", ctx do
      {_agent, clock} = clock!()
      units = [meter(1, "elite_440")]
      {sim, endpoint} = start!(ctx, [meter_440(days: 1)], units, clock)
      assert_received {:pollers, pollers}

      {:partial, _events} = night!(stop_after: 1)
      :ok = Pollers.stop(pollers, 5_000)
      {:retiring, _events} = night!()
      Simulator.faults(sim, dropped_requests: [{1, 807}])
      pollers = restart!(ctx, endpoint, units, clock)
      assert copying?(pollers, endpoint)
      {:fault, _events} = night!()

      Simulator.clear_faults(sim)
      Simulator.faults(sim, unanswered: [{{1, 519}, 3}])
      # Its copy waits for the restore the cut one left.
      restart!(ctx, endpoint, units, clock)
      {:done, _events} = night!()

      pollers = restart!(ctx, endpoint, units, clock)
      assert copying?(pollers, endpoint)
      {:done, _events} = night!()
      refute endpoint |> then(&restart!(ctx, &1, units, clock)) |> copying?(endpoint)
    end

    test "after the retry of what a pass left finishes starts none, the retry being of one " <>
           "meter of two",
         ctx do
      {_agent, clock} = clock!()
      second = 2 |> Meter.new(Simulator.Profile.load!("elite_440")) |> Meter.stores(days: 1)
      units = [meter(1, "elite_440"), meter(2, "elite_440")]
      opts = [recheck_ms: 50, endpoint: %{"retry_ms" => 500}]
      {sim, endpoint} = start!(ctx, [meter_440(days: 1), second], units, clock, offline: true)
      Simulator.faults(sim, unanswered: [{{1, 519}, 3}])
      Simulator.online(sim)
      restart!(ctx, endpoint, units, clock, opts)

      {:done, _first} = night!()
      refute File.exists?(pass_path(ctx, endpoint))
      {:done, retried} = night!()
      assert retried |> stored(:history) |> Enum.map(& &1.unit_id) |> Enum.uniq() == [1]

      refute endpoint |> then(&restart!(ctx, &1, units, clock)) |> copying?(endpoint)
    end

    test "with a unit added, or a profile's version changed, copies again", ctx do
      {_agent, clock} = clock!()
      second = 2 |> Meter.new(Simulator.Profile.load!("elite_440")) |> Meter.stores(days: 1)
      one = [meter(1, "elite_440")]
      two = one ++ [meter(2, "elite_440")]
      {_sim, endpoint} = start!(ctx, [meter_440(days: 1), second], one, clock)
      {:done, _events} = night!()

      pollers = restart!(ctx, endpoint, two, clock)
      assert copying?(pollers, endpoint)
      {:done, events} = night!()
      assert events |> stored(:history) |> Enum.map(& &1.unit_id) |> Enum.uniq() == [2]

      newer = Map.update!(profiles(), "elite_440", &%{&1 | version: &1.version + 1})
      pollers = restart!(ctx, endpoint, two, clock, profiles: newer)
      assert copying?(pollers, endpoint)
    end

    test "copies again when the pass kept is later than now, or does not read, which is logged",
         ctx do
      {agent, clock} = clock!()
      units = [meter(1, "elite_440")]
      move!(agent, DateTime.add(@night, 1_800))
      {_sim, endpoint} = start!(ctx, [meter_440(days: 1)], units, clock)
      {:done, _events} = night!()

      move!(agent, @night)
      assert endpoint |> then(&restart!(ctx, &1, units, clock)) |> copying?(endpoint)
      {:done, _events} = night!()

      File.write!(pass_path(ctx, endpoint), "{\"format\"")

      log =
        capture_log(fn ->
          assert endpoint |> then(&restart!(ctx, &1, units, clock)) |> copying?(endpoint)
        end)

      assert log =~ "#{Path.basename(pass_path(ctx, endpoint))} does not read (not JSON)"
    end

    test "copies again when the pass's end could not be kept, which is logged and stops nothing",
         ctx do
      {agent, clock} = clock!()
      units = [meter(1, "elite_440")]
      {_sim, endpoint} = start!(ctx, [meter_440(days: 1)], units, clock, recheck_ms: 20)
      # A directory where the file is to be written.
      File.mkdir_p!(pass_path(ctx, endpoint) <> ".new")

      log =
        capture_log(fn ->
          {:done, _events} = night!()
          move!(agent, DateTime.add(@night, 1, :day))
          {:done, _events} = night!()
        end)

      assert log_of(log, endpoint.port) =~ "the copy's end not kept"
      assert endpoint |> then(&restart!(ctx, &1, units, clock)) |> copying?(endpoint)
    end
  end

  describe "fill" do
    @a "7d2c1f0e-4b3a-4c5d-8e6f-1a2b3c4d5e6f"
    @b "0b6f8d2e-5c1a-4e7b-9a3d-2f4c6e8a0b1c"

    test "a fill copies its range of each store it names with its request id, outside the nightly " <>
           "mark, which it leaves where it was, and says what of the range the meter no longer held",
         ctx do
      {agent, clock} = clock!()

      {_sim, endpoint} =
        start!(ctx, [meter_440()], [meter(1, "elite_440")], clock, recheck_ms: 50)

      assert_received {:pollers, pollers}

      {:done, first} = night!()

      [newest, second_newest | _] =
        histories = first |> stored(:history) |> stamps() |> Enum.reverse()

      oldest = List.last(histories)
      {:ok, progress} = copied(ctx, "SIM-1")

      # The next night, before its window opens.
      move!(agent, DateTime.add(@night, 86_400 - 7200))
      expires = DateTime.add(@night, 3 * 86_400)
      from_a = NaiveDateTime.add(oldest, -1, :day)
      a = Fill.new(@a, ["SIM-1", "SIM-9"], [:history], from_a, second_newest, expires)
      from_b = midnight(Date.add(today(), -3))
      to_b = midnight(Date.add(today(), -1))
      b = Fill.new(@b, ["SIM-1"], [:snapshot, :load_survey], from_b, to_b, expires)
      assert Pollers.fill(pollers, {endpoint.host, endpoint.port}, a) == :ok
      assert Pollers.fill(pollers, {endpoint.host, endpoint.port}, b) == :ok
      move!(agent, DateTime.add(@night, 86_400))

      {:done, second} = night!()
      results = Enum.sort_by(for({:fill_result, r} <- second, do: r), & &1.store)

      # Fill A: every history but the two newest; the meter holds none older than its oldest.
      a_history = for %StoredEntry{request_id: @a} = e <- stored(second, :history), do: e
      assert stamps(a_history) == histories |> Enum.drop(2) |> Enum.reverse()
      refute newest in stamps(a_history)
      assert keys(a_history) == Enum.sort(@e445)
      assert stored(second, :history) == a_history

      # Fill B: the two days before yesterday, whole; the snapshot holds only today's.
      b_survey = for %StoredEntry{request_id: @b} = e <- stored(second, :load_survey), do: e
      by_day = days(b_survey)

      assert by_day |> Map.keys() |> Enum.map(&elem(&1, 0)) |> Enum.uniq() |> Enum.sort(Date) ==
               [Date.add(today(), -3), Date.add(today(), -2)]

      assert Enum.all?(by_day, fn {_day, intervals} -> length(intervals) == 48 end)
      assert keys(b_survey) == Enum.sort(@survey_445)
      assert for(%StoredEntry{request_id: @b} = e <- stored(second, :snapshot), do: e) == []

      # Tonight's own copy of today's survey is nightly, untagged.
      assert second
             |> stored(:load_survey)
             |> Enum.reject(&(&1.request_id == @b))
             |> days()
             |> Map.keys()
             |> Enum.map(&elem(&1, 0))
             |> Enum.uniq() == [today()]

      assert [
               %FillResult{
                 request_id: @a,
                 store: :history,
                 meter_serial: "SIM-1",
                 unit_id: 1,
                 gone_before: ^oldest
               },
               %FillResult{request_id: @b, store: :load_survey, gone_before: nil},
               %FillResult{request_id: @b, store: :snapshot, gone_before: ^to_b}
             ] = results

      assert copied(ctx, "SIM-1") == {:ok, progress}
      assert Store.owed(ctx.tmp_dir, endpoint) == :none

      # A third night: what the fills finished is not copied again.
      move!(agent, DateTime.add(@night, 2 * 86_400))
      {:done, third} = night!()
      assert for({:fill_result, r} <- third, do: r) == []

      assert Enum.all?(
               for({:stored, entries} <- third, e <- entries, do: e.request_id),
               &is_nil/1
             )
    end

    test "only an endpoint that copies keeps a fill", ctx do
      {_agent, clock} = clock!()

      {_sim, endpoint} =
        start!(ctx, [meter_440()], [meter(1, "elite_440")], clock, endpoint: %{"copy" => false})

      assert_received {:pollers, pollers}

      fill =
        Fill.new(
          @a,
          ["SIM-1"],
          [:history],
          ~N[2026-01-01 00:00:00],
          ~N[2026-02-01 00:00:00],
          @night
        )

      assert Pollers.fill(pollers, {endpoint.host, endpoint.port}, fill) == {:error, :not_copied}
      assert Pollers.fill(pollers, {endpoint.host, 1}, fill) == {:error, :unknown_endpoint}
    end
  end

  defp left(ctx, endpoint) do
    {:ok, left} = Store.left(ctx.tmp_dir, endpoint)
    {:ok, Map.new(left, fn {{_unit, _model, name}, value} -> {name, value} end)}
  end
end
