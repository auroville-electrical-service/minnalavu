defmodule Alavi.Copy.RunTest do
  use ExUnit.Case, async: true

  alias Alavi.Copy.{Run, Stores}

  defp visit(meter),
    do: %{
      meter: meter,
      serial: "S",
      product_code: "P",
      progress: %{},
      clock: [0, 0],
      stores: [:snapshot]
    }

  describe "new/1" do
    test "visits the meters in order, and is done after the last" do
      run = Run.new([:m1, :m2])
      assert run.phase == {:visit, :m1}
      run = Run.next_meter(run)
      assert run.phase == {:visit, :m2}
      assert Run.done?(Run.next_meter(run))
      assert Run.done?(Run.new([]))
      assert Run.outcome(Run.next_meter(run)) == :done
    end

    test "stopped, it closes the session open and reads the clock, then starts no visit" do
      scope = %{store: :history}
      run = %{Run.new([:m1, :m2]) | phase: {:copy, visit(:m1), scope}}
      stopped = Run.stop(run, :window)

      assert {:close, %{stores: []}, ^scope} = stopped.phase
      assert Run.stop(stopped, :retiring).stop == :window
      assert Run.done?(Run.next_meter(stopped))
      assert Run.outcome(stopped) == :window
    end

    test "stopped before a visit starts, it is done at once; mid-visit, its clock is read first" do
      assert Run.done?(Run.stop(Run.new([:m1]), :retiring))
      run = %{Run.new([:m1]) | phase: {:open, visit(:m1)}}
      assert {:end_visit, _} = Run.stop(run, :retiring).phase
    end

    test "faulted, it is done, whatever is left" do
      run = Run.faulted(Run.new([:m1, :m2]))
      assert Run.done?(run)
      assert Run.outcome(run) == :fault
    end
  end

  describe "again/2" do
    test "visits only the meters left, and of their nightly stores only those left" do
      run =
        [:m1, :m2, :m3]
        |> Run.new()
        |> Run.leave(:m1, [:snapshot])
        |> Run.leave(:m1, [:load_survey, :snapshot])
        |> Run.next_meter()
        |> Run.next_meter()
        |> Run.leave(:m3, [])

      assert run.left == [m1: [:snapshot, :load_survey], m3: []]

      again = Run.again(run.left, [])
      assert again.phase == {:visit, :m1}
      assert Run.passes(again, :m1, "S") == [snapshot: :nightly, load_survey: :nightly]
      assert Run.passes(again, :m3, "S") == []
      assert Run.next_meter(again).phase == {:visit, :m3}
    end

    test "a run that ends early leaves the meters it did not get to, each with its own stores" do
      left = [m1: [:history], m2: [:load_survey]]
      assert Run.faulted(Run.again(left, [])).left == [m2: [:load_survey]]
      assert Run.unreached(Run.again(left, []), :m1, [:history]).left == left
      assert Run.faulted(Run.new([:m1, :m2])).left == [m2: Stores.all()]
    end

    test "complete once done with nothing left, not when stopped, cut or leaving a store" do
      run = Run.new([:m1])
      assert Run.complete?(Run.next_meter(run))
      refute Run.complete?(Run.stop(run, :window))
      refute Run.complete?(Run.cut(run))
      refute Run.complete?(run |> Run.leave(:m1, [:history]) |> Run.next_meter())
      assert Run.complete?(Run.next_meter(Run.again([m1: [:history]], [])))
    end
  end
end
