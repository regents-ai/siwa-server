defmodule SiwaServer.Customers do
  @moduledoc """
  Backward-compatible facade over the separated verification data plane
  (`SiwaServer.VerifyPlane`), customer control plane (`SiwaServer.ControlPlane`),
  and operator internal provisioning (`SiwaServer.ControlPlane.InternalProvisioning`).

  New hot-path verification callers should target `SiwaServer.VerifyPlane`
  directly, and Console/admin callers should target `SiwaServer.ControlPlane`.
  """

  alias SiwaServer.{ControlPlane, VerifyPlane}
  alias SiwaServer.ControlPlane.InternalProvisioning

  # VerifyPlane (hot-path data plane)
  defdelegate site_for_key(key), to: VerifyPlane
  defdelegate site_audience?(audience), to: VerifyPlane
  defdelegate blocked_agent?(site_id, subject, human_id), to: VerifyPlane
  defdelegate list_blocked_agents_for_site(site_id), to: VerifyPlane
  defdelegate site_policy_version(site, blocked_entries), to: VerifyPlane

  # ControlPlane (Console CRUD, origin proofs, keys, billing actions, telemetry reads)
  defdelegate customer(did), to: ControlPlane
  defdelegate account(did), to: ControlPlane
  defdelegate set_cap(did, params), to: ControlPlane
  defdelegate agents(did, params), to: ControlPlane
  defdelegate checkout(did, params, stripe), to: ControlPlane
  defdelegate portal(did, params, stripe), to: ControlPlane
  defdelegate invoices(did, params), to: ControlPlane
  defdelegate create_customer(did, params), to: ControlPlane
  defdelegate update_customer(did, params), to: ControlPlane
  defdelegate list_sites(did), to: ControlPlane
  defdelegate get_site(did, id), to: ControlPlane
  defdelegate create_site(did, params), to: ControlPlane
  defdelegate update_site(did, id, params), to: ControlPlane
  defdelegate check_site_proof(did, id), to: ControlPlane
  defdelegate list_blocked_agents(did, site_id), to: ControlPlane
  defdelegate block_agent(did, site_id, params), to: ControlPlane
  defdelegate unblock_agent(did, site_id, block_id), to: ControlPlane
  defdelegate list_site_events(did, site_id, params \\ %{}), to: ControlPlane
  defdelegate list_site_agents(did, site_id, params \\ %{}), to: ControlPlane
  defdelegate site_stats(did, site_id, params \\ %{}), to: ControlPlane
  defdelegate archive_site(did, id), to: ControlPlane
  defdelegate list_keys(did, site_id), to: ControlPlane
  defdelegate create_key(did, site_id), to: ControlPlane
  defdelegate revoke_key(did, site_id, key_id), to: ControlPlane

  # Operator-only internal provisioning
  defdelegate provision_internal_sites!(), to: InternalProvisioning
  defdelegate issue_internal_site_key!(audience), to: InternalProvisioning
  defdelegate convert_customer_to_internal!(customer_id), to: InternalProvisioning
end
