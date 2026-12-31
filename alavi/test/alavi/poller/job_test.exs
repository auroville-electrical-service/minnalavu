defmodule Alavi.Poller.JobTest do
  use ExUnit.Case, async: true

  import Alavi.PollerCase

  alias Alavi.Copy.Run
  alias Alavi.Live.{Maps, Watch}
  alias Alavi.Poller.Job

  defp meters do
    config = config!([endpoint(502, "tcp", [meter(1, "elite_440"), meter(2, "elite_440")])])
    hd(config.endpoints).meters
  end

  defp seen(unit), do: %{serial: "SIM-#{unit}", product_code: "ELITE440-445"}

  describe "probe/2" do
    test "touches no meter and records nothing: a step per unit, in order, then done" do
      job = Job.probe([4, 9], 0)

      assert %Job{kind: :probe, meters: [], events: [], not_before: nil} = job
      assert Job.ready?(job, 0)
      assert Job.next(job) == {:probe, 4}
      assert job |> Job.probed() |> Job.next() == {:probe, 9}
      assert job |> Job.probed() |> Job.probed() |> Job.next() == :done
    end
  end

  describe "watch/2" do
    test "steps its watch from its time on, until the watch has ended" do
      {:ok, live} = Maps.fetch("elite_440")
      limits = %{every_ms: 1_000, keep_ms: 5_000, limit_ms: 60_000}
      watch = Watch.new(self(), hd(meters()), live, limits, 0)
      job = Job.watch(watch, 50)

      assert %Job{kind: :watch, meters: [], events: [], down: nil} = job
      refute Job.ready?(job, 49)
      assert Job.ready?(job, 50)
      assert Job.next(job) == {:watch, watch}
      assert Job.next(Job.watch(%{watch | phase: {:ended, :stopped}}, 50)) == :done
    end
  end

  describe "clock/2" do
    test "a step per meter; one put off goes behind those ready, and is held until its time" do
      [m1, m2] = meters()
      job = Job.clock([m1, m2], 10)

      assert %Job{kind: :clock, meters: [], events: [], not_before: 10} = job
      assert Job.next(job) == {:clock, m1}

      job = Job.clock_later(job, 500)
      assert Job.next(job) == {:clock, m2}
      assert Job.ready?(job, 10)

      job = Job.clocked(job)
      assert Job.next(job) == {:clock, m1}
      refute Job.ready?(job, 499)
      assert Job.ready?(job, 500)
      assert job |> Job.clocked() |> Job.next() == :done
    end

    test "put off whole, no meter comes before the time, nor one held longer before its own" do
      [m1, m2] = meters()
      job = [m1, m2] |> Job.clock(10) |> Job.clock_later(500) |> Job.clocks_later(300)

      assert {Job.next(job), job.not_before} == {{:clock, m2}, 300}
      job = Job.clocked(job)
      assert {Job.next(job), job.not_before} == {{:clock, m1}, 500}
    end

    test "an endpoint found down is down for the meters ready now, and tried again after a wait" do
      job = meters() |> Job.clock(10) |> Job.down(:timeout)
      assert Job.clocked(job).down == :timeout
      assert Job.clocks_later(job, 300).down == nil
    end
  end

  describe "restore/2" do
    test "touches no meter, records nothing, and is ready only from its time" do
      job = Job.restore(50, :backoff)

      assert %Job{kind: :restore, meters: [], events: [], request_id: nil, not_before: 50} = job
      refute Job.ready?(job, 49)
      assert Job.ready?(job, 50)
      assert Job.ready?(Job.poll_round(meters(), 99), 0)
    end
  end

  describe "outcome/2" do
    test "a meter whose reads were not ended for want of an answer has answered" do
      job = meters() |> Job.poll_round(0) |> Job.answered(1) |> Job.unreached(2, :timeout)
      assert Job.outcome(job, 1) == :answered
    end

    test "one that stopped answering is cut short, whatever stopped it" do
      job = meters() |> Job.poll_round(0) |> Job.answered(1)

      for reason <- [:timeout, {:exception, 0x0B}, {:unreachable, :timeout}],
          do: assert(job |> Job.unreached(1, reason) |> Job.outcome(1) == :cut_short)
    end

    test "one that never answered is silent, or unreachable when the connection failed" do
      job = Job.poll_round(meters(), 0)
      outcome = fn reason -> job |> Job.unreached(1, reason) |> Job.outcome(1) end

      for reason <- [:timeout, {:exception, 0x0B}, {:exception, 0x06}, :malformed_response],
          do: assert(outcome.(reason) == :silent)

      for reason <- [{:unreachable, :timeout}, {:socket, :econnreset}, :closed],
          do: assert(outcome.(reason) == :unreachable)
    end
  end

  describe "poll_round/2" do
    test "steps through each meter, then the names of each identified meter, in order" do
      [m1, m2] = meters()
      job = Job.poll_round([m1, m2], 7)

      assert %Job{kind: :poll_round, meters: [^m1, ^m2], started: 7, down: nil} = job
      assert Job.next(job) == {:meter, m1}

      job = Job.polled(job, [:a, :b], {m1, seen(1), nil})
      assert Job.next(job) == {:meter, m2}

      job = Job.polled(job, [:c], {m2, seen(2), :timeout})
      assert Job.next(job) == {:names, {m1, seen(1), nil}}

      job = Job.named(job)
      assert Job.next(job) == {:names, {m2, seen(2), :timeout}}
      assert Job.next(Job.named(job)) == :done
      assert Job.events(job) == [:a, :b, :c]
    end

    test "a meter not identified has no names step" do
      [m1, m2] = meters()

      job =
        [m1, m2]
        |> Job.poll_round(0)
        |> Job.polled([:missed], nil)
        |> Job.polled([:read], {m2, seen(2), nil})

      assert Job.next(job) == {:names, {m2, seen(2), nil}}
      assert Job.next(Job.named(job)) == :done
    end

    test "a round over no meters is done at once, with no events" do
      job = Job.poll_round([], 0)
      assert Job.next(job) == :done
      assert Job.events(job) == []
    end

    test "the endpoint going down is held for the rest of the round" do
      [m1, m2] = meters()
      job = [m1, m2] |> Job.poll_round(0) |> Job.down(:econnrefused) |> Job.polled([], nil)
      assert %Job{down: :econnrefused} = job
      assert Job.next(job) == {:meter, m2}
    end
  end

  describe "read_on_demand/4" do
    test "steps through the meters named, in chain order, with no names steps" do
      [m1, m2] = meters()
      requester = {self(), make_ref()}

      assert {:ok, job} = Job.read_on_demand([m1, m2], [2, 1, 2], 7, requester)
      assert %Job{kind: :read_on_demand, meters: [^m1, ^m2], started: 7} = job
      assert job.requester == requester
      assert Job.next(job) == {:meter, m1}

      job = job |> Job.polled([:a], {m1, seen(1), nil}) |> Job.polled([:b], {m2, seen(2), nil})
      assert Job.next(job) == :done
      assert Job.events(job) == [:a, :b]
    end

    test "no units, or units not on the endpoint, are refused" do
      requester = {self(), make_ref()}
      assert Job.read_on_demand(meters(), [], 0, requester) == {:error, :no_units}

      assert Job.read_on_demand(meters(), [2, 5, 5, 0], 0, requester) ==
               {:error, {:unknown_units, [5, 0]}}
    end
  end

  describe "copy/2" do
    test "steps its run until the run is done" do
      [m1, _m2] = ms = meters()
      job = Job.copy(ms, [], 5)
      assert %Job{kind: :copy, started: 5} = job
      assert {:copy, %Run{phase: {:visit, ^m1}} = run} = Job.next(job)
      assert Job.next(Job.copied(job, Run.faulted(run))) == :done
    end
  end
end
