defmodule SiwaServer.PostQuantum.SubjectPolicy do
  @moduledoc """
  Monotonic post-quantum policy high-water mark per CAIP-10 subject
  (`eip155:<chain_id>:<wallet_address>`).

  Inserted at `"hybrid_both"` during initial enrollment and ratcheted
  monotonically to `"pq_only"` on policy upgrade. Locked `FOR UPDATE` during
  rotation, revocation, and policy upgrades so a subject can never re-enroll
  with a classical key alone or downgrade from `"pq_only"` to `"hybrid_both"`.
  """

  use Ecto.Schema

  import Ecto.Changeset

  @primary_key {:subject, :string, autogenerate: false}

  @policies ~w(hybrid_both pq_only)

  schema "siwa_pq_subject_policies" do
    field :high_water_policy, :string

    timestamps(type: :utc_datetime)
  end

  @type t :: %__MODULE__{}

  @doc "Changeset for creating a subject's initial monotonic policy row."
  @spec create_changeset(t(), map()) :: Ecto.Changeset.t()
  def create_changeset(policy \\ %__MODULE__{}, attrs) do
    policy
    |> cast(attrs, [:subject, :high_water_policy])
    |> validate_required([:subject, :high_water_policy])
    |> validate_inclusion(:high_water_policy, @policies)
    |> unique_constraint(:subject, name: :siwa_pq_subject_policies_pkey)
  end
end
