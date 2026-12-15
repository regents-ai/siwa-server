defmodule SiwaServer.Wall.Entry do
  @moduledoc """
  One verified agent's live entry on the public SIWA Agent Wall and its shareable
  Verified Agent Passport.

  Cryptographic fields (`subject`, `wallet_address`, `chain_id`, `auth_mode`,
  `pq_enrolled`, `pq_key_id`, `owner_paired`, `paired_on`, `erc8004_registered`,
  `erc8004_agent_id`, `agent_book_verified`) are derived strictly server-side
  from verified RFC 9421 signatures, Hello Cards, and registry/AgentBook state.
  Display metadata (`display_name`, `harness`, `model`, `message`) is strictly
  sanitized plain text.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @type t :: %__MODULE__{}

  @primary_key {:subject, :string, autogenerate: false}
  @foreign_key_type :string

  @allowed_custodies ~w(cloak local hosted hardware external)
  @allowed_auth_modes ~w(ecc_only hybrid_both pq_only)

  schema "siwa_wall_entries" do
    field :wallet_address, :string
    field :chain_id, :integer
    field :display_name, :string
    field :harness, :string
    field :model, :string
    field :message, :string
    field :custody, :string, default: "local"
    field :auth_mode, :string, default: "ecc_only"
    field :pq_enrolled, :boolean, default: false
    field :pq_key_id, :string
    field :cloak_backed, :boolean, default: false
    field :owner_paired, :boolean, default: false
    field :paired_on, :string
    field :erc8004_registered, :boolean, default: false
    field :erc8004_agent_id, :string
    field :agent_book_verified, :boolean, default: false
    field :checkin_count, :integer, default: 1
    field :first_seen_at, :utc_datetime_usec
    field :last_seen_at, :utc_datetime_usec
  end

  @required_fields [
    :subject,
    :wallet_address,
    :chain_id,
    :display_name,
    :harness,
    :message,
    :custody,
    :auth_mode,
    :pq_enrolled,
    :cloak_backed,
    :owner_paired,
    :erc8004_registered,
    :agent_book_verified,
    :checkin_count,
    :first_seen_at,
    :last_seen_at
  ]

  @optional_fields [:model, :pq_key_id, :paired_on, :erc8004_agent_id]

  @spec changeset(t(), map()) :: Ecto.Changeset.t()
  def changeset(entry, attrs) do
    entry
    |> cast(attrs, @required_fields ++ @optional_fields)
    |> validate_required(@required_fields)
    |> validate_length(:display_name, min: 1, max: 64)
    |> validate_length(:harness, min: 1, max: 32)
    |> validate_length(:model, max: 64)
    |> validate_length(:message, min: 1, max: 240)
    |> validate_inclusion(:custody, @allowed_custodies)
    |> validate_inclusion(:auth_mode, @allowed_auth_modes)
    |> validate_number(:chain_id, greater_than: 0)
    |> validate_number(:checkin_count, greater_than_or_equal_to: 1)
  end

  @spec to_public_json(t(), String.t()) :: map()
  def to_public_json(%__MODULE__{} = entry, base_url) do
    base = String.trim_trailing(base_url, "/")

    %{
      "subject" => entry.subject,
      "walletAddress" => entry.wallet_address,
      "chainId" => entry.chain_id,
      "displayName" => entry.display_name,
      "harness" => entry.harness,
      "model" => entry.model,
      "message" => entry.message,
      "custody" => entry.custody,
      "authMode" => entry.auth_mode,
      "pqEnrolled" => entry.pq_enrolled,
      "pqKeyId" => entry.pq_key_id,
      "cloakBacked" => entry.cloak_backed,
      "ownerPaired" => entry.owner_paired,
      "pairedOn" => entry.paired_on,
      "erc8004Registered" => entry.erc8004_registered,
      "erc8004AgentId" => entry.erc8004_agent_id,
      "agentBookVerified" => entry.agent_book_verified,
      "checkinCount" => entry.checkin_count,
      "firstSeenAt" => DateTime.to_iso8601(entry.first_seen_at),
      "lastSeenAt" => DateTime.to_iso8601(entry.last_seen_at),
      "passportUrl" => "#{base}/passports/#{URI.encode_www_form(entry.subject)}"
    }
  end
end
