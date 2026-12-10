defmodule SiwaServer.Customers.SiteBlockedAgent do
  @moduledoc """
  A per-site denylist entry refusing an agent by canonical CAIP-10 `subject`
  (`eip155:<chain_id>:<0xlowercase>`) or by World AgentBook `human` identifier
  before replay consumption or billing count.
  """

  use Ecto.Schema

  import Ecto.Changeset

  alias SiwaServer.Customers.Site

  @type t :: %__MODULE__{}

  @primary_key {:id, :binary_id, autogenerate: true}
  @foreign_key_type :binary_id

  @subject_regex ~r/\Aeip155:[1-9][0-9]*:0x[0-9a-fA-F]{40}\z/
  @human_regex ~r/\A[A-Za-z0-9:_-]{4,128}\z/

  schema "site_blocked_agents" do
    belongs_to :site, Site
    field :kind, Ecto.Enum, values: [:subject, :human]
    field :value, :string
    field :reason, :string

    timestamps(type: :utc_datetime, updated_at: false)
  end

  @doc "Validates a new per-site denylist entry."
  @spec create_changeset(t(), map()) :: Ecto.Changeset.t()
  def create_changeset(entry \\ %__MODULE__{}, attrs) do
    attrs = normalize_kind_alias(attrs)

    entry
    |> cast(attrs, [:site_id, :kind, :value, :reason])
    |> validate_required([:site_id, :kind, :value])
    |> update_change(:value, &(&1 && String.trim(&1)))
    |> update_change(:reason, &normalize_reason/1)
    |> validate_length(:reason, max: 200, count: :codepoints)
    |> validate_and_normalize_value()
    |> unique_constraint([:site_id, :kind, :value],
      name: :site_blocked_agents_site_kind_value_idx,
      message: "is already blocked on this site"
    )
    |> foreign_key_constraint(:site_id)
  end

  defp normalize_kind_alias(%{"kind" => "human_id"} = attrs), do: Map.put(attrs, "kind", "human")
  defp normalize_kind_alias(%{kind: "human_id"} = attrs), do: Map.put(attrs, :kind, :human)
  defp normalize_kind_alias(attrs), do: attrs

  defp normalize_reason(nil), do: nil

  defp normalize_reason(reason) when is_binary(reason) do
    case String.trim(reason) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp validate_and_normalize_value(changeset) do
    case {get_field(changeset, :kind), get_field(changeset, :value)} do
      {:subject, value} when is_binary(value) -> validate_subject(changeset, value)
      {:human, value} when is_binary(value) -> validate_human(changeset, value)
      _other -> changeset
    end
  end

  defp validate_subject(changeset, value) do
    if Regex.match?(@subject_regex, value) do
      put_change(changeset, :value, String.downcase(value))
    else
      add_error(changeset, :value, "must be a CAIP-10 subject like eip155:8453:0x...")
    end
  end

  defp validate_human(changeset, value) do
    if Regex.match?(@human_regex, value) do
      normalized = if String.starts_with?(value, "0x"), do: String.downcase(value), else: value
      put_change(changeset, :value, normalized)
    else
      add_error(changeset, :value, "must be a valid World AgentBook humanId")
    end
  end
end
