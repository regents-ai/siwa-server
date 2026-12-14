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

  test "format_database_check/1 guards struct access and sanitizes non-struct errors without crashing" do
    assert Readiness.format_database_check(:ok) == :ok

    assert Readiness.format_database_check(
             {:error,
              %DBConnection.ConnectionError{
                message: "postgres://user:supersecret@db.internal:5432/siwa"
              }}
           ) == {:error, "database query failed (DBConnection.ConnectionError)"}

    assert Readiness.format_database_check(
             {:error, %URI{host: "db.internal", userinfo: "user:supersecret"}}
           ) == {:error, "database query failed (URI)"}

    assert Readiness.format_database_check({:error, :timeout}) ==
             {:error, "database query failed (timeout)"}

    assert {:error, tuple_message} =
             Readiness.format_database_check(
               {:error, {:tcp_error, "postgres://user:supersecret@db.internal:5432/siwa"}}
             )

    assert tuple_message == "database query failed (tcp_error)"
    refute String.contains?(tuple_message, "supersecret")

    for unexpected <- [
          {:error, "postgres://user:supersecret@db.internal:5432/siwa"},
          {:error, %{password: "supersecret"}},
          {:error, nil},
          :unexpected
        ] do
      assert {:error, message} = Readiness.format_database_check(unexpected)
      assert message == "database query failed"
      refute String.contains?(message, "supersecret")
    end
  end

  test "format_hosted_keys_check/1 handles unexpected keystore errors without crashing or leaking secrets" do
    assert Readiness.format_hosted_keys_check(:ok) == :ok

    assert Readiness.format_hosted_keys_check({:error, :hosted_key_unreadable}) ==
             {:error, "KEYSTORE_PASSWORD does not open the stored hosted keys"}

    assert Readiness.format_hosted_keys_check(
             {:error, %DBConnection.ConnectionError{message: "supersecret"}}
           ) == {:error, "database connection failed"}

    assert Readiness.format_hosted_keys_check({:error, %Postgrex.Error{message: "supersecret"}}) ==
             {:error, "database query failed"}

    assert Readiness.format_hosted_keys_check({:error, :corrupt_keystore}) ==
             {:error, "hosted keys check failed (corrupt_keystore)"}

    assert {:error, tuple_message} =
             Readiness.format_hosted_keys_check(
               {:error, {:malformed_keystore, "0xdeadbeef_private_key_material"}}
             )

    assert tuple_message == "hosted keys check failed (malformed_keystore)"
    refute String.contains?(tuple_message, "0xdeadbeef")

    assert {:error, struct_message} =
             Readiness.format_hosted_keys_check(
               {:error, %Jason.DecodeError{data: "0xdeadbeef_private_key_material"}}
             )

    assert struct_message == "hosted keys check failed (Jason.DecodeError)"
    refute String.contains?(struct_message, "0xdeadbeef")

    for unexpected <- [
          {:error, "0xdeadbeef_private_key_material"},
          {:error, %{private_key: "0xdeadbeef_private_key_material"}},
          {:error, nil},
          :unexpected
        ] do
      assert {:error, message} = Readiness.format_hosted_keys_check(unexpected)
      assert message == "hosted keys check failed"
      refute String.contains?(message, "0xdeadbeef")
    end
  end

  test "check/0 marks keystore_password unready when blank whitespace string is configured" do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(SiwaServer.Repo)
    Ecto.Adapters.SQL.Sandbox.mode(SiwaServer.Repo, {:shared, self()})

    orig_siwa = Application.fetch_env!(:siwa_server, :siwa)
    Application.put_env(:siwa_server, :siwa, Keyword.put(orig_siwa, :keystore_password, "   "))

    on_exit(fn ->
      Application.put_env(:siwa_server, :siwa, orig_siwa)
    end)

    result = Readiness.check()
    assert result.checks.keystore_password == false
    assert result.ready == false
    assert result.failures.keystore_password == "keystore password is not configured"
  end
end
