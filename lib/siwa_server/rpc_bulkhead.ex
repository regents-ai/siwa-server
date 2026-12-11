defmodule SiwaServer.RpcBulkhead do
  @moduledoc """
  Lock-free concurrency bulkhead bounding simultaneous outbound RPC signature
  verification calls so slow or adversarial smart-wallet RPC lookups cannot
  exhaust Finch pools or BEAM schedulers.

  Fails closed with `{:error, :rpc_bulkhead_saturated}` when all slots are in
  use and always releases the slot in an `after` block so counts never leak.
  """

  @default_max_concurrent 32
  @pt_key {__MODULE__, :counter}

  @doc "Initialize the underlying `:atomics` counter (idempotent)."
  @spec init() :: :ok
  def init do
    _ = counter()
    :ok
  end

  @doc "Maximum concurrent outbound RPC verification calls allowed."
  @spec max_concurrent() :: pos_integer()
  def max_concurrent do
    Application.get_env(:siwa_server, :rpc_bulkhead_max_concurrent, @default_max_concurrent)
  end

  @doc "Current number of in-flight outbound RPC verification calls."
  @spec in_flight() :: non_neg_integer()
  def in_flight do
    :atomics.get(counter(), 1)
  end

  @doc """
  Runs `fun.()` inside the concurrency bulkhead if a slot is available.
  Returns `{:error, :rpc_bulkhead_saturated}` when at capacity.
  """
  @spec with_slot((-> result)) :: result | {:error, :rpc_bulkhead_saturated}
        when result: term()
  def with_slot(fun) when is_function(fun, 0) do
    limit = max_concurrent()
    ref = counter()

    if acquire(ref, limit) do
      try do
        fun.()
      after
        release(ref)
      end
    else
      {:error, :rpc_bulkhead_saturated}
    end
  end

  defp acquire(ref, limit) do
    current = :atomics.get(ref, 1)

    if current >= limit do
      false
    else
      case :atomics.compare_exchange(ref, 1, current, current + 1) do
        :ok -> true
        _actual -> acquire(ref, limit)
      end
    end
  end

  defp release(ref) do
    current = :atomics.get(ref, 1)

    if current > 0 do
      case :atomics.compare_exchange(ref, 1, current, current - 1) do
        :ok -> :ok
        _actual -> release(ref)
      end
    else
      :ok
    end
  end

  defp counter do
    case :persistent_term.get(@pt_key, nil) do
      nil ->
        ref = :atomics.new(1, signed: true)
        :persistent_term.put(@pt_key, ref)
        ref

      ref ->
        ref
    end
  end
end
