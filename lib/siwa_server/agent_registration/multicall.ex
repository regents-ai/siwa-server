defmodule SiwaServer.AgentRegistration.Multicall do
  @moduledoc """
  Batches read-only EVM calls through Base's canonical `Multicall3` contract
  (`0xcA11bde05977b3631167028862bE2a173976CA11`) via `aggregate3((address,bool,bytes)[])`.

  Used by `SiwaServer.AgentRegistration.check_owners/0` to collapse 1–2 RPC
  requests per linked wallet into one RPC call per 50 wallets (100 sub-calls).
  """

  alias RegentChain.{Abi, Call}
  alias SiwaServer.Ethereum

  @multicall3 "0xca11bde05977b3631167028862be2a173976ca11"
  @signature "aggregate3((address,bool,bytes)[])"
  @return_types [{:array, {:tuple, [:bool, :bytes]}}]

  @type subcall :: {String.t(), boolean(), String.t()}
  @type subresult :: {boolean(), binary()}

  @doc "Canonical Multicall3 address on Base."
  @spec address() :: String.t()
  def address, do: @multicall3

  @doc "Encodes `calls` as `aggregate3((address,bool,bytes)[])` calldata."
  @spec encode([subcall()]) :: String.t()
  def encode(calls) when is_list(calls), do: Call.encode(@signature, [calls])

  @doc "Decodes raw `aggregate3` return bytes into `{success, return_data}` tuples."
  @spec decode(binary(), non_neg_integer()) :: {:ok, [subresult()]} | :error
  def decode(bytes, expected_count) when is_binary(bytes) and is_integer(expected_count) do
    case ABI.TypeDecoder.decode_raw(bytes, @return_types) do
      [results] when is_list(results) and length(results) == expected_count ->
        if Enum.all?(results, &valid_result?/1), do: {:ok, results}, else: :error

      _malformed ->
        :error
    end
  rescue
    _error -> :error
  end

  @doc """
  Executes `calls` in one `eth_call` to `Multicall3.aggregate3` at `"latest"`.
  """
  @spec aggregate3(String.t(), [subcall()]) :: {:ok, [subresult()]} | {:error, String.t()}
  def aggregate3(_rpc_url, []), do: {:ok, []}

  def aggregate3(rpc_url, calls) when is_binary(rpc_url) and is_list(calls) do
    call = %{to: @multicall3, data: encode(calls)}

    with {:ok, answer} <- Ethereum.json_rpc(rpc_url, "eth_call", [call, "latest"]),
         {:ok, bytes} <- Abi.bytes(answer),
         {:ok, results} <- decode(bytes, length(calls)) do
      {:ok, results}
    else
      {:error, reason} when is_binary(reason) -> {:error, reason}
      _malformed -> {:error, "Multicall3 aggregate3 answer is malformed"}
    end
  end

  defp valid_result?({success, data}) when is_boolean(success) and is_binary(data), do: true
  defp valid_result?(_other), do: false
end
