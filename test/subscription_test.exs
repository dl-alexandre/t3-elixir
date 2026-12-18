defmodule T3.SubscriptionTest do
  use ExUnit.Case, async: true
  alias T3.RPC.Subscription, as: Sub
  @marker %{"kind" => "synchronized"}
  @snapshot %{"kind" => "snapshot", "snapshot" => %{"threads" => [], "snapshotSequence" => 10}}
  @enrichment Map.put(@snapshot, "resolvedRepositoryIdentityRoots", [])
  @required %{"kind" => "snapshot-required"}

  defp step(s, event), do: Sub.step(s, {s.generation, event})

  defp apply_chunk(s, values) do
    {s, [{:apply, t}]} = step(s, {:admitted, values})
    step(s, {:applied, t})
  end

  test "fresh inventory, replay, enrichment and refusal have distinct effects" do
    {s, []} = step(Sub.new(stream: :shell), {:status, :connected})
    {s, []} = apply_chunk(s, [@enrichment, @marker])
    assert s.synchronized? and not s.snapshot_received? and not Sub.ready?(s)
    assert s.applied_sequence == nil
    {s, []} = apply_chunk(s, [@snapshot, @marker])
    assert Sub.ready?(s) and s.applied_sequence == 10
    {s, []} = step(s, {:status, :disconnected})
    {s, []} = Sub.step(s, {:begin, 1})
    {s, []} = step(s, {:status, :connected})
    {s, []} = apply_chunk(s, [@enrichment, @marker])
    assert Sub.ready?(s) and not s.snapshot_received?
    {s, [:request_snapshot]} = apply_chunk(s, [@required, @marker, %{"sequence" => 90}])
    refute s.synchronized? or s.baseline? or Sub.ready?(s)
    assert s.applied_sequence == nil
    {s, []} = apply_chunk(s, [@marker, @snapshot])
    refute Sub.ready?(s)
    {s, []} = apply_chunk(s, [@marker])
    assert Sub.ready?(s)
  end

  test "replacement snapshots reset earlier progress and need a subsequent marker" do
    for {stream, snapshot} <- [
          shell: @snapshot,
          thread: %{
            "kind" => "snapshot",
            "projection" => %{"thread" => %{"id" => "t"}},
            "snapshotSequence" => 10
          }
        ] do
      {s, []} = step(Sub.new(stream: stream, baseline: true), {:status, :connected})
      {s, []} = apply_chunk(s, [%{"sequence" => 80}, @marker])
      assert Sub.ready?(s) and s.applied_sequence == 80
      {s, []} = apply_chunk(s, [@marker, snapshot])
      refute Sub.ready?(s)
      assert s.applied_sequence == 10

      {s, []} =
        apply_chunk(s, [%{"sequence" => 90}, @required, snapshot, %{"sequence" => 12}, @marker])

      assert Sub.ready?(s) and s.applied_sequence == 12
    end
  end

  test "invalidate every poll result at supersession, admission, removal, reconnect and stop" do
    s = Sub.new(stream: :thread)
    {s, [{:poll, first}]} = step(s, :poll)
    {s, [{:poll, second}]} = step(s, :poll)
    assert {^s, [:ignore]} = step(s, {:poll_result, first})
    {s, [:accept_poll]} = step(s, {:poll_result, second})
    assert {^s, [:ignore]} = step(s, {:poll_result, second})

    for event <- [
          :invalidate,
          {:admitted, [@marker]},
          {:status, :disconnected},
          {:status, {:stopped, %{stage: :ack}}}
        ] do
      {s, [{:poll, token}]} = step(s, :poll)
      {s, _} = step(s, event)
      assert {^s, [:ignore]} = step(s, {:poll_result, token})
    end

    {s, [{:poll, t}]} = step(s, :poll)
    {s, []} = Sub.step(s, {:begin, 3})
    assert {^s, [:ignore]} = Sub.step(s, {0, {:poll_result, t}})
  end

  test "a missed generation boundary is observable before acknowledging any work" do
    current = Sub.new(stream: :shell)
    {active, []} = step(current, {:status, :connected})
    {disconnected, []} = step(active, {:status, :disconnected})
    {stopped, []} = step(disconnected, {:status, {:stopped, %{stage: :credentials}}})
    assert stopped.connection == :stopped

    for s <- [current, active, disconnected, stopped] do
      assert_raise ArgumentError, fn -> step(s, {:status, :unknown}) end
      assert_raise ArgumentError, fn -> step(s, :typo) end
      assert {^s, [:begin_required]} = Sub.step(s, {1, {:admitted, @snapshot}})
    end

    for s <- [disconnected, stopped] do
      assert {^s, [:begin_required]} = step(s, {:status, :connected})
      assert {^s, [:begin_required]} = step(s, {:admitted, @snapshot})
      {next, []} = Sub.step(s, {:begin, 1})
      assert {^next, [:ignore]} = Sub.step(next, {0, {:admitted, @snapshot}})
      assert {_, [{:apply, _}]} = step(next, {:admitted, @snapshot})
    end
  end

  test "ordered drains, rejected work and interrupted generations do not invent progress" do
    s = Sub.new(stream: :thread)
    snap = %{"thread" => %{"id" => "t"}}
    {s, [{:apply, a}]} = step(s, {:admitted, snap})
    {s, []} = step(s, {:status, :connected})
    {s, [{:apply, b}]} = step(s, {:admitted, [@marker]})
    assert {^s, [:drain]} = step(s, {:applied, b})
    assert {^s, [:drain]} = step(s, :full)
    assert {^s, [:drain]} = step(s, :too_large)
    assert {^s, [:drain]} = step(s, :poll)
    {s, []} = step(s, {:applied, a})
    refute Sub.ready?(s)
    {s, []} = step(s, {:applied, b})
    assert Sub.ready?(s)
    assert {^s, [:ignore]} = step(s, {:applied, b})
    {s, [:reconcile]} = step(s, :too_large)
    refute Sub.ready?(s)
    {s, [{:apply, c}]} = step(s, {:admitted, [snap, @marker]})
    {s, [:reconcile]} = step(s, {:status, :disconnected})
    {s, []} = Sub.step(s, {:begin, 1})
    assert {^s, [:ignore]} = step(s, {:applied, c})
    {s, []} = apply_chunk(s, [@marker])
    refute s.synchronized?
    {s, []} = apply_chunk(s, [snap, @marker])
    {s, []} = step(s, {:status, :connected})
    assert Sub.ready?(s)
  end
end
