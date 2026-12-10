defmodule SiwaServerWeb.PqCredentialsController do
  use SiwaServerWeb, :controller

  alias SiwaServer.PostQuantum.{Credentials, Lifecycle}

  action_fallback SiwaServerWeb.FallbackController

  def status(conn, _params) do
    with {:ok, payload} <- Lifecycle.status(conn.query_params) do
      json(conn, payload)
    end
  end

  def enroll_challenge(conn, params) do
    with {:ok, payload} <- Credentials.issue_enrollment_challenge(params) do
      json(conn, payload)
    end
  end

  def enroll(conn, params) do
    with {:ok, payload} <- Credentials.enroll(params) do
      json(conn, payload)
    end
  end

  def rotate_challenge(conn, params) do
    with {:ok, payload} <- Lifecycle.issue_rotate_challenge(params) do
      json(conn, payload)
    end
  end

  def rotate(conn, params) do
    with {:ok, payload} <- Lifecycle.rotate(params) do
      json(conn, payload)
    end
  end

  def revoke_challenge(conn, params) do
    with {:ok, payload} <- Lifecycle.issue_revoke_challenge(params) do
      json(conn, payload)
    end
  end

  def revoke(conn, params) do
    with {:ok, payload} <- Lifecycle.revoke(params) do
      json(conn, payload)
    end
  end

  def policy_challenge(conn, params) do
    with {:ok, payload} <- Lifecycle.issue_policy_challenge(params) do
      json(conn, payload)
    end
  end

  def upgrade_policy(conn, params) do
    with {:ok, payload} <- Lifecycle.upgrade_policy(params) do
      json(conn, payload)
    end
  end
end
