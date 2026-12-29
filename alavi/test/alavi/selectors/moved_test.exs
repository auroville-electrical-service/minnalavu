defmodule Alavi.Selectors.MovedTest do
  use ExUnit.Case, async: true

  alias Alavi.Selectors.Moved

  @history {3, "elite_500", :history}
  @snapshot {3, "elite_500", :snapshot}
  @other {4, "elite_500", :history}
  @now ~U[2026-11-16 12:00:00Z]
  @before ~U[2026-11-16 01:00:00Z]

  describe "observed/4" do
    test "a selector found elsewhere than left is moved since now; one never left is not" do
      assert Moved.observed(%{}, %{@history => 1}, %{@history => 2, @snapshot => 9}, @now) ==
               %{@history => {2, @now}}
    end

    test "one still at the value it was found at keeps its start; at another, starts again" do
      moved = %{@history => {2, @before}}
      left = %{@history => 1}
      assert Moved.observed(moved, left, %{@history => 2}, @now) == moved
      assert Moved.observed(moved, left, %{@history => 3}, @now) == %{@history => {3, @now}}
    end

    test "one found where it was left is dropped; one not looked at stays" do
      moved = %{@history => {2, @before}, @other => {5, @before}}
      left = %{@history => 1, @other => 0}
      assert Moved.observed(moved, left, %{@history => 1}, @now) == %{@other => {5, @before}}
    end

    test "a start later than now, from a clock since set back, starts again" do
      moved = %{@history => {2, DateTime.add(@now, 30, :day)}}

      assert Moved.observed(moved, %{@history => 1}, %{@history => 2}, @now) ==
               %{@history => {2, @now}}
    end
  end

  describe "held?/2" do
    test "from 24 hours on" do
      refute Moved.held?({2, @now}, DateTime.add(@now, 86_399))
      assert Moved.held?({2, @now}, DateTime.add(@now, 86_400))
    end
  end
end
