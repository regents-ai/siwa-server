defmodule SiwaServer.Repo.Migrations.CreateWebhookQuarantine do
  @moduledoc """
  Holds inbound webhooks whose signature check failed so a rotated signing
  secret does not drop real events (`SiwaServer.Billing.WebhookQuarantine`).
  Additive only: nothing existing changes, so a release running beside it is
  unaffected.
  """

  use Ecto.Migration

  def change do
    create table(:webhook_quarantine, primary_key: false) do
      add :id, :binary_id, primary_key: true
      add :source, :text, null: false
      add :body_sha256, :binary, null: false
      add :signature_header, :text, null: false
      add :raw_body, :binary, null: false
      add :reason, :text, null: false
      add :received_at, :timestamptz, null: false, default: fragment("now()")
      add :replayed_at, :timestamptz
    end

    create unique_index(:webhook_quarantine, [:source, :body_sha256])

    create index(:webhook_quarantine, [:source, :received_at],
             where: "replayed_at IS NULL",
             name: :webhook_quarantine_pending_index
           )

    create index(:webhook_quarantine, [:received_at])
  end
end
