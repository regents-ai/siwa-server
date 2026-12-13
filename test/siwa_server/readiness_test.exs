defmodule SiwaServer.ReadinessTest do
  use ExUnit.Case, async: false

  alias SiwaServer.{HostedRequests, Readiness}

  defp ok_readiness do
    %{
      ready: true,
      degraded: false,
      checks: %{database: true},
      failures: %{},
      degraded_failures: %{}
    }
  end

  test "coalesces concurrent callers into a single in-flight probe and reuses fresh cache" do
    parent = self()
    counter = :counters.new(1, [:atomics])

    check_fun = fn ->
      count = :counters.add(counter, 1, 1) && :counters.get(counter, 1)
      send(parent, {:probe_started, count})

      receive do
        :finish_probe -> ok_readiness()
      after
        2_000 -> ok_readiness()
      end
    end

    pid =
      start_supervised!(
        {Readiness, name: nil, check_fun: check_fun},
        id: :readiness_single_flight
      )

    t1 = Task.async(fn -> Readiness.answer(pid) end)
    assert_receive {:probe_started, 1}, 1_000

    t2 = Task.async(fn -> Readiness.answer(pid) end)
    t3 = Task.async(fn -> Readiness.answer(pid) end)

    # Give concurrent callers time to register as waiters; no second probe starts.
    refute_receive {:probe_started, 2}, 100

    # Release the single in-flight probe by sending to the worker spawned under TaskSupervisor.
    %{in_flight: {_ref, worker_pid, _waiters}} = :sys.get_state(pid)
    send(worker_pid, :finish_probe)

    assert %{ready: true} = Task.await(t1, 2_000)
    assert %{ready: true} = Task.await(t2, 2_000)
    assert %{ready: true} = Task.await(t3, 2_000)
    assert :counters.get(counter, 1) == 1

    # Immediate subsequent call hits the fresh cache without starting a new probe.
    assert %{ready: true} = Readiness.answer(pid)
    assert :counters.get(counter, 1) == 1
  end

  test "recovers cleanly after a probe task exits so subsequent callers succeed" do
    counter = :counters.new(1, [:atomics])

    check_fun = fn ->
      :counters.add(counter, 1, 1)

      if :counters.get(counter, 1) == 1 do
        raise "simulated transient probe crash"
      else
        ok_readiness()
      end
    end

    pid =
      start_supervised!(
        {Readiness, name: nil, check_fun: check_fun},
        id: :readiness_crash_recovery
      )

    # First caller observes task exit without crashing the Readiness GenServer itself.
    assert catch_exit(Readiness.answer(pid)) != nil
    assert Process.alive?(pid)

    # Subsequent probe runs cleanly and returns ready.
    assert %{ready: true} = Readiness.answer(pid)
    assert :counters.get(counter, 1) == 2
  end

  test "HostedRequests.keys_readable rescues DBConnection.ConnectionError instead of raising" do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(SiwaServer.Repo)

    # With a 0ms timeout, DBConnection raises ConnectionError on checkout/query; keys_readable must rescue it.
    result = HostedRequests.keys_readable(timeout: 0)

    assert result in [:ok, {:error, :hosted_key_unreadable}] or
             match?({:error, %DBConnection.ConnectionError{}}, result) or
             match?({:error, %Postgrex.Error{}}, result),
           "unexpected result from HostedRequests.keys_readable(timeout: 0): #{inspect(result)}"
  end
end
