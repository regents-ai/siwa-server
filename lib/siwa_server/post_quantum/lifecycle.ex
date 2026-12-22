defmodule SiwaServer.PostQuantum.Lifecycle do
  @moduledoc """
  SIWA v3 post-quantum credential lifecycle operations beyond initial enrollment:
  status lookup, zero-downtime ML-DSA-65 key rotation, downgrade-safe key
  revocation, and monotonic policy upgrades (`hybrid_both` -> `pq_only`).

  Security invariants:
    * Policy is strictly monotonic (`ecc_only` < `hybrid_both` < `pq_only`).
    * Rotating, revoking, or upgrading ALWAYS requires a live ML-DSA-65
      signature from an existing active PQ key so a classical-only key compromise
      can never hijack or downgrade a PQ-protected agent.
    * Revoking the last active PQ credential is refused (`409
      pq_last_credential_cannot_revoke`); agents must rotate in a replacement
      key before revoking the old one.
  """

  import Ecto.Query

  alias SiwaServer.{Ethereum, Repo}
  alias SiwaServer.PostQuantum.{Credential, Credentials, EnrollmentChallenge, SubjectPolicy}
  alias SiwaServer.Siwa.Challenge

  @algorithm "mldsa65"
  @public_key_bytes 1_952
  @signature_bytes 3_309
  @challenge_ttl_seconds 300
  @rotate_new_prefix "siwa-v3-rotate-new\n"
  @rotate_current_prefix "siwa-v3-rotate-current\n"
  @revoke_prefix "siwa-v3-revoke\n"
  @policy_prefix "siwa-v3-policy\n"
  @policy_ranks %{"ecc_only" => 0, "hybrid_both" => 1, "pq_only" => 2}

  @type refusal :: Credentials.refusal()

  @doc "Public PQ enrollment status and monotonic policy for `(wallet_address, chain_id)`."
  @spec status(map()) :: {:ok, map()} | refusal()
  def status(params) when is_map(params) do
    with {:ok, req} <- cast_status_query(params) do
      active = Credentials.active_for_subject(req.subject)
      subject_policy = Credentials.subject_high_water_policy(req.subject)

      revoked_count =
        Repo.aggregate(
          from(c in Credential, where: c.subject == ^req.subject and not is_nil(c.revoked_at)),
          :count
        )

      {:ok,
       %{
         "code" => "pq_status",
         "data" => %{
           "subject" => req.subject,
           "walletAddress" => req.wallet_address,
           "chainId" => req.chain_id,
           "effectivePolicy" => effective_high_water_policy(active, subject_policy),
           "activeCredentials" => Enum.map(active, &serialize_credential/1),
           "revokedCount" => revoked_count
         }
       }}
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] -> unavailable()
  end

  def status(_other),
    do: {:error, {400, "invalid_request", "provide wallet_address and chain_id"}}

  @doc "Issue a single-use rotation challenge binding a new ML-DSA-65 key to an enrolled agent."
  @spec issue_rotate_challenge(map()) :: {:ok, map()} | refusal()
  def issue_rotate_challenge(params) when is_map(params) do
    with :ok <- ensure_runtime_ready(),
         {:ok, req} <- cast_rotate_challenge(params),
         {:ok, active} <- require_active_creds(req.subject),
         {:ok, current} <- find_active_cred(active, req.current_pq_key_id),
         :ok <- ensure_key_not_enrolled(req.new_pq_key_id) do
      issued_at = DateTime.utc_now() |> DateTime.truncate(:second)
      expires_at = DateTime.add(issued_at, @challenge_ttl_seconds)
      nonce = :crypto.strong_rand_bytes(16) |> Base.encode16(case: :lower)
      message = build_rotate_message(req, current, nonce, issued_at, expires_at)
      subject_policy = Credentials.subject_high_water_policy(req.subject)

      challenge =
        Repo.insert!(
          %EnrollmentChallenge{
            subject: req.subject,
            wallet_address: req.wallet_address,
            chain_id: req.chain_id,
            pq_key_id: req.new_pq_key_id,
            algorithm: @algorithm,
            kind: "rotate",
            public_key: req.new_public_key,
            nonce: nonce,
            canonical_message: message,
            issued_at: issued_at,
            expiration_time: expires_at
          },
          log: false
        )

      {:ok,
       %{
         "code" => "pq_rotate_challenge_issued",
         "data" => %{
           "subject" => challenge.subject,
           "walletAddress" => challenge.wallet_address,
           "chainId" => challenge.chain_id,
           "currentPqKeyId" => current.pq_key_id,
           "newPqKeyId" => challenge.pq_key_id,
           "revokePrevious" => req.revoke_previous,
           "nonce" => challenge.nonce,
           "message" => challenge.canonical_message,
           "newPqSigningPrefix" => @rotate_new_prefix,
           "currentPqSigningPrefix" => @rotate_current_prefix,
           "eccRequired" => effective_high_water_policy(active, subject_policy) != "pq_only",
           "issuedAt" => DateTime.to_iso8601(challenge.issued_at),
           "expiresAt" => DateTime.to_iso8601(challenge.expiration_time)
         }
       }}
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] -> unavailable()
  end

  def issue_rotate_challenge(_other),
    do:
      {:error,
       {400, "invalid_request", "request body does not match the PQ rotate challenge contract"}}

  @doc "Complete zero-downtime ML-DSA-65 rotation with dual PQ PoP (+ ECC in hybrid mode)."
  @spec rotate(map()) :: {:ok, map()} | refusal()
  def rotate(params) when is_map(params) do
    with :ok <- ensure_runtime_ready(),
         {:ok, req} <- cast_rotate(params),
         {:ok, challenge} <- fetch_rotate_challenge(req),
         :ok <- ensure_challenge_current(challenge, req.message),
         {:ok, active} <- require_active_creds(req.subject),
         {:ok, current} <- find_active_cred(active, req.current_pq_key_id),
         :ok <- ensure_rotate_message_matches(req, challenge),
         :ok <-
           verify_pq_sig(
             @rotate_new_prefix,
             req.message,
             req.new_pq_signature,
             challenge.public_key
           ),
         :ok <-
           verify_pq_sig(
             @rotate_current_prefix,
             req.message,
             req.current_pq_signature,
             current.public_key
           ),
         :ok <-
           verify_required_ecc(
             challenge,
             effective_policy_for(req.subject, active),
             req.message,
             req.ecc_signature
           ),
         {:ok, {created, revoked_previous?}} <-
           commit_rotate(challenge, current, active, req.revoke_previous) do
      {:ok,
       %{
         "code" => "pq_credential_rotated",
         "data" => %{
           "subject" => created.subject,
           "newPqKeyId" => created.pq_key_id,
           "previousPqKeyId" => current.pq_key_id,
           "previousRevoked" => revoked_previous?,
           "policy" => created.policy,
           "algVersion" => created.alg_version,
           "enrolledAt" => DateTime.to_iso8601(created.enrolled_at)
         }
       }}
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] -> unavailable()
  end

  def rotate(_other),
    do: {:error, {400, "invalid_request", "request body does not match the PQ rotate contract"}}

  @doc "Issue a single-use revocation challenge authorizing removal of a non-last PQ key."
  @spec issue_revoke_challenge(map()) :: {:ok, map()} | refusal()
  def issue_revoke_challenge(params) when is_map(params) do
    with :ok <- ensure_runtime_ready(),
         {:ok, req} <- cast_revoke_challenge(params),
         {:ok, active} <- require_active_creds(req.subject),
         :ok <- ensure_multiple_active_creds(active),
         {:ok, target} <- find_active_cred(active, req.revoke_pq_key_id),
         {:ok, authorizer} <-
           find_authorizing_cred(active, req.authorizing_pq_key_id, target.pq_key_id) do
      scope =
        revoke_scope(req.chain_id, req.wallet_address, target.pq_key_id, authorizer.pq_key_id)

      challenge =
        Challenge.issue(
          scope,
          %{address: req.wallet_address, chain_id: req.chain_id, audience: "pq-revoke"},
          &build_revoke_message(req.subject, target.pq_key_id, authorizer.pq_key_id, &1)
        )

      {:ok,
       %{
         "code" => "pq_revoke_challenge_issued",
         "data" => %{
           "subject" => req.subject,
           "revokePqKeyId" => target.pq_key_id,
           "authorizingPqKeyId" => authorizer.pq_key_id,
           "nonce" => challenge.nonce,
           "message" => challenge.canonical_message,
           "pqSigningPrefix" => @revoke_prefix,
           "eccRequired" => effective_policy_for(req.subject, active) != "pq_only",
           "issuedAt" => DateTime.to_iso8601(challenge.issued_at),
           "expiresAt" => DateTime.to_iso8601(challenge.expiration_time)
         }
       }}
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] -> unavailable()
  end

  def issue_revoke_challenge(_other),
    do:
      {:error,
       {400, "invalid_request", "request body does not match the PQ revoke challenge contract"}}

  @doc "Revoke a non-last PQ credential using a surviving active PQ credential."
  @spec revoke(map()) :: {:ok, map()} | refusal()
  def revoke(params) when is_map(params) do
    with :ok <- ensure_runtime_ready(),
         {:ok, req} <- cast_revoke(params),
         scope =
           revoke_scope(
             req.chain_id,
             req.wallet_address,
             req.revoke_pq_key_id,
             req.authorizing_pq_key_id
           ),
         {:ok, challenge} <- Challenge.fetch(scope, req.nonce),
         :ok <- Challenge.current(challenge, req.message),
         {:ok, active} <- require_active_creds(req.subject),
         :ok <- ensure_multiple_active_creds(active),
         {:ok, target} <- find_active_cred(active, req.revoke_pq_key_id),
         {:ok, authorizer} <-
           find_authorizing_cred(active, req.authorizing_pq_key_id, target.pq_key_id),
         :ok <-
           verify_pq_sig(@revoke_prefix, req.message, req.pq_signature, authorizer.public_key),
         :ok <-
           verify_required_ecc(
             challenge,
             effective_policy_for(req.subject, active),
             req.message,
             req.ecc_signature
           ),
         {:ok, revoked_at} <- commit_revoke(challenge, req.subject, target.id, authorizer.id) do
      {:ok,
       %{
         "code" => "pq_credential_revoked",
         "data" => %{
           "subject" => req.subject,
           "revokedPqKeyId" => target.pq_key_id,
           "authorizingPqKeyId" => authorizer.pq_key_id,
           "revokedAt" => DateTime.to_iso8601(revoked_at)
         }
       }}
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] -> unavailable()
  end

  def revoke(_other),
    do: {:error, {400, "invalid_request", "request body does not match the PQ revoke contract"}}

  @doc "Issue a single-use challenge to ratchet an enrolled agent monotonically to `pq_only`."
  @spec issue_policy_challenge(map()) :: {:ok, map()} | refusal()
  def issue_policy_challenge(params) when is_map(params) do
    with :ok <- ensure_runtime_ready(),
         {:ok, req} <- cast_policy_challenge(params),
         {:ok, active} <- require_active_creds(req.subject),
         {:ok, cred} <- find_active_cred(active, req.pq_key_id),
         current_policy = effective_policy_for(req.subject, active),
         :ok <- ensure_monotonic_upgrade(current_policy, req.target_policy) do
      scope = policy_scope(req.chain_id, req.wallet_address, cred.pq_key_id, req.target_policy)

      challenge =
        Challenge.issue(
          scope,
          %{address: req.wallet_address, chain_id: req.chain_id, audience: "pq-policy"},
          &build_policy_message(req.subject, cred.pq_key_id, req.target_policy, &1)
        )

      {:ok,
       %{
         "code" => "pq_policy_challenge_issued",
         "data" => %{
           "subject" => req.subject,
           "pqKeyId" => cred.pq_key_id,
           "currentPolicy" => current_policy,
           "targetPolicy" => req.target_policy,
           "nonce" => challenge.nonce,
           "message" => challenge.canonical_message,
           "pqSigningPrefix" => @policy_prefix,
           "eccRequired" => true,
           "issuedAt" => DateTime.to_iso8601(challenge.issued_at),
           "expiresAt" => DateTime.to_iso8601(challenge.expiration_time)
         }
       }}
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] -> unavailable()
  end

  def issue_policy_challenge(_other),
    do:
      {:error,
       {400, "invalid_request", "request body does not match the PQ policy challenge contract"}}

  @doc "Complete monotonic policy upgrade (`hybrid_both` -> `pq_only`) across all active keys."
  @spec upgrade_policy(map()) :: {:ok, map()} | refusal()
  def upgrade_policy(params) when is_map(params) do
    with :ok <- ensure_runtime_ready(),
         {:ok, req} <- cast_policy_upgrade(params),
         scope = policy_scope(req.chain_id, req.wallet_address, req.pq_key_id, req.target_policy),
         {:ok, challenge} <- Challenge.fetch(scope, req.nonce),
         :ok <- Challenge.current(challenge, req.message),
         {:ok, active} <- require_active_creds(req.subject),
         {:ok, cred} <- find_active_cred(active, req.pq_key_id),
         current_policy = effective_policy_for(req.subject, active),
         :ok <- ensure_monotonic_upgrade(current_policy, req.target_policy),
         :ok <- verify_pq_sig(@policy_prefix, req.message, req.pq_signature, cred.public_key),
         :ok <- verify_required_ecc(challenge, current_policy, req.message, req.ecc_signature),
         {:ok, updated_count} <-
           commit_policy_upgrade(challenge, req.subject, cred.id, req.target_policy) do
      {:ok,
       %{
         "code" => "pq_policy_updated",
         "data" => %{
           "subject" => req.subject,
           "policy" => req.target_policy,
           "updatedCredentials" => updated_count
         }
       }}
    end
  rescue
    _error in [Postgrex.Error, DBConnection.ConnectionError] -> unavailable()
  end

  def upgrade_policy(_other),
    do: {:error, {400, "invalid_request", "request body does not match the PQ policy contract"}}

  # --- Transactions ---

  defp commit_rotate(challenge, current, active, revoke_previous?) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Repo.transact(fn ->
      locked_policy = lock_subject_policy(challenge.subject, active)
      current_active = Credentials.active_for_subject(challenge.subject)
      policy = effective_high_water_policy(current_active, locked_policy.high_water_policy)
      alg_version = current_active |> Enum.map(& &1.alg_version) |> Enum.max(fn -> 1 end)

      with :ok <- ensure_current_still_active(current_active, current.id),
           :ok <- consume_enrollment_challenge(challenge),
           {:ok, created} <- insert_rotated_credential(challenge, policy, alg_version, now) do
        {:ok, {created, maybe_revoke_previous(current.id, revoke_previous?, now)}}
      end
    end)
  end

  defp ensure_current_still_active(active, current_id) do
    if Enum.any?(active, &(&1.id == current_id)),
      do: :ok,
      else: {:error, {404, "pq_credential_not_found", "active PQ credential not found"}}
  end

  defp maybe_revoke_previous(_current_id, false, _now), do: false

  defp maybe_revoke_previous(current_id, true, now) do
    {count, _} =
      Repo.update_all(
        from(c in Credential, where: c.id == ^current_id and is_nil(c.revoked_at)),
        set: [revoked_at: now, updated_at: now]
      )

    count == 1
  end

  defp insert_rotated_credential(challenge, policy, alg_version, now) do
    attrs = %{
      subject: challenge.subject,
      wallet_address: challenge.wallet_address,
      chain_id: challenge.chain_id,
      pq_key_id: challenge.pq_key_id,
      algorithm: challenge.algorithm,
      alg_version: alg_version,
      public_key: challenge.public_key,
      policy: policy,
      enrolled_at: now
    }

    case Credential.create_changeset(attrs) |> Repo.insert(log: false) do
      {:ok, cred} ->
        {:ok, cred}

      {:error, %Ecto.Changeset{}} ->
        {:error, {409, "pq_key_already_enrolled", "this ML-DSA-65 key is already enrolled"}}
    end
  end

  defp commit_revoke(challenge, subject, target_id, authorizer_id) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Repo.transact(fn ->
      _locked_policy = lock_subject_policy(subject, Credentials.active_for_subject(subject))

      # Lock all active credentials for this subject to guarantee both that the
      # authorizing key is still active and that another active key survives.
      active_ids =
        Repo.all(
          from(c in Credential,
            where: c.subject == ^subject and is_nil(c.revoked_at),
            select: c.id,
            lock: "FOR UPDATE"
          )
        )

      apply_revoke(active_ids, challenge, target_id, authorizer_id, now)
    end)
  end

  defp apply_revoke(active_ids, challenge, target_id, authorizer_id, now) do
    cond do
      authorizer_id not in active_ids or target_id not in active_ids ->
        {:error, {404, "pq_credential_not_found", "active PQ credential not found"}}

      length(active_ids) < 2 ->
        {:error, last_credential_error()}

      true ->
        consume_and_mark_revoked(challenge, target_id, now)
    end
  end

  defp consume_and_mark_revoked(challenge, target_id, now) do
    with :ok <- consume_siwa_challenge(challenge) do
      {1, _} =
        Repo.update_all(
          from(c in Credential, where: c.id == ^target_id and is_nil(c.revoked_at)),
          set: [revoked_at: now, updated_at: now]
        )

      {:ok, now}
    end
  end

  defp commit_policy_upgrade(challenge, subject, authorizing_id, target_policy) do
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    Repo.transact(fn ->
      locked_policy = lock_subject_policy(subject, Credentials.active_for_subject(subject))

      active_ids =
        Repo.all(
          from(c in Credential,
            where: c.subject == ^subject and is_nil(c.revoked_at),
            select: c.id,
            lock: "FOR UPDATE"
          )
        )

      with :ok <- ensure_authorizer_active(active_ids, authorizing_id),
           :ok <- ensure_monotonic_upgrade(locked_policy.high_water_policy, target_policy),
           :ok <- consume_siwa_challenge(challenge) do
        Repo.update_all(
          from(p in SubjectPolicy, where: p.subject == ^subject),
          set: [high_water_policy: target_policy, updated_at: now]
        )

        {count, _} =
          Repo.update_all(
            from(c in Credential, where: c.subject == ^subject and is_nil(c.revoked_at)),
            set: [policy: target_policy, updated_at: now]
          )

        {:ok, count}
      end
    end)
  end

  defp ensure_authorizer_active(active_ids, authorizing_id) do
    if authorizing_id in active_ids,
      do: :ok,
      else: {:error, {404, "pq_credential_not_found", "active PQ credential not found"}}
  end

  defp lock_subject_policy(subject, active) do
    case Repo.one(
           from(p in SubjectPolicy, where: p.subject == ^subject, lock: "FOR UPDATE"),
           log: false
         ) do
      %SubjectPolicy{} = policy ->
        policy

      nil ->
        seed =
          case high_water_policy(active) do
            "pq_only" -> "pq_only"
            _other -> "hybrid_both"
          end

        now = DateTime.utc_now() |> DateTime.truncate(:second)

        Repo.insert_all(
          SubjectPolicy,
          [%{subject: subject, high_water_policy: seed, inserted_at: now, updated_at: now}],
          on_conflict: :nothing,
          conflict_target: [:subject],
          log: false
        )

        Repo.one!(
          from(p in SubjectPolicy, where: p.subject == ^subject, lock: "FOR UPDATE"),
          log: false
        )
    end
  end

  # Fixed SQL with bound parameters, matching Credentials.consume_challenge/1.
  # sobelow_skip ["SQL.Query"]
  defp consume_enrollment_challenge(challenge) do
    query = """
    WITH consumed AS (
      DELETE FROM pq_enrollment_challenges
      WHERE id = $1 AND nonce = $2 AND subject = $3 AND pq_key_id = $4 AND kind = 'rotate'
        AND expiration_time > (clock_timestamp() AT TIME ZONE 'UTC')
      RETURNING expiration_time
    )
    SELECT expiration_time > (clock_timestamp() AT TIME ZONE 'UTC') FROM consumed
    """

    case Repo.query(
           query,
           [
             Ecto.UUID.dump!(challenge.id),
             challenge.nonce,
             challenge.subject,
             challenge.pq_key_id
           ],
           log: false
         ) do
      {:ok, %{rows: [[true]]}} ->
        :ok

      {:ok, %{rows: _}} ->
        {:error, {401, "pq_challenge_expired", "rotation challenge expired or already consumed"}}

      {:error, _} ->
        unavailable()
    end
  end

  defp consume_siwa_challenge(challenge) do
    case Challenge.consume(challenge) do
      :ok -> :ok
      {:error, {_status, _code, _msg}} = err -> err
      {:error, _db_err} -> unavailable()
    end
  end

  # --- Verification & guards ---

  defp verify_pq_sig(prefix, message, signature, public_key) do
    cond do
      not Credentials.runtime_supported?() ->
        {:error, {503, "pq_algorithm_unsupported", "ML-DSA-65 verification unavailable"}}

      byte_size(signature) != @signature_bytes ->
        {:error, {401, "pq_signature_invalid", "ML-DSA-65 signature is invalid"}}

      :crypto.verify(:mldsa65, :none, prefix <> message, signature, public_key) ->
        :ok

      true ->
        {:error, {401, "pq_signature_invalid", "ML-DSA-65 signature did not verify"}}
    end
  rescue
    _ -> {:error, {401, "pq_signature_invalid", "ML-DSA-65 signature did not verify"}}
  end

  defp verify_required_ecc(_challenge, effective_policy, _message, nil) do
    if effective_policy == "pq_only",
      do: :ok,
      else:
        {:error,
         {400, "invalid_request", "ecc_signature is required while policy is hybrid_both"}}
  end

  defp verify_required_ecc(challenge, _effective_policy, message, ecc_sig) do
    case Ethereum.verify_signature(challenge.address, message, ecc_sig, challenge.chain_id) do
      {:ok, _method} ->
        :ok

      {:error, :signature_invalid} ->
        {:error, {401, "signature_invalid", "classical wallet signature does not match wallet"}}

      {:error, :rpc_bulkhead_saturated} ->
        {:error,
         {503, "rpc_verification_saturated",
          "wallet signature verification capacity temporarily saturated; retry shortly"}}

      {:error, {:lookup_failed, reason}} ->
        {:error,
         {502, "signature_lookup_failed",
          "could not check wallet signature on #{Ethereum.chain_name(challenge.chain_id)}: #{reason}"}}
    end
  end

  defp ensure_runtime_ready do
    if Credentials.runtime_supported?(),
      do: :ok,
      else:
        {:error,
         {503, "pq_algorithm_unsupported", "ML-DSA-65 requires OTP 28.1+ with OpenSSL 3.5+"}}
  end

  defp require_active_creds(subject) do
    case Credentials.active_for_subject(subject) do
      [] -> {:error, {404, "pq_not_enrolled", "this agent has no active post-quantum credential"}}
      creds -> {:ok, creds}
    end
  end

  defp ensure_multiple_active_creds(active) do
    if length(active) >= 2, do: :ok, else: {:error, last_credential_error()}
  end

  defp last_credential_error do
    {409, "pq_last_credential_cannot_revoke",
     "cannot revoke the last active post-quantum credential; rotate in a replacement ML-DSA-65 key first"}
  end

  defp find_active_cred(active, pq_key_id) do
    case Enum.find(active, &(&1.pq_key_id == pq_key_id)) do
      nil ->
        {:error, {404, "pq_credential_not_found", "active PQ credential #{pq_key_id} not found"}}

      cred ->
        {:ok, cred}
    end
  end

  defp find_authorizing_cred(active, auth_key_id, target_key_id) do
    if auth_key_id == target_key_id do
      {:error,
       {400, "invalid_request",
        "authorizing_pq_key_id must name a different surviving active PQ credential"}}
    else
      find_active_cred(active, auth_key_id)
    end
  end

  defp ensure_key_not_enrolled(pq_key_id) do
    case Repo.get_by(Credential, [pq_key_id: pq_key_id], log: false) do
      nil ->
        :ok

      _existing ->
        {:error, {409, "pq_key_already_enrolled", "this ML-DSA-65 key is already enrolled"}}
    end
  end

  defp ensure_monotonic_upgrade(current_policy, target_policy) do
    cond do
      target_policy == current_policy ->
        {:error, {409, "pq_policy_already_set", "policy is already #{current_policy}"}}

      Map.fetch!(@policy_ranks, target_policy) <= Map.fetch!(@policy_ranks, current_policy) ->
        {:error,
         {409, "algorithm_downgrade_refused",
          "SIWA v3 policy is strictly monotonic and cannot downgrade from #{current_policy} to #{target_policy}"}}

      true ->
        :ok
    end
  end

  defp ensure_challenge_current(challenge, message) do
    cond do
      DateTime.compare(challenge.expiration_time, DateTime.utc_now()) != :gt ->
        {:error, {401, "pq_challenge_expired", "rotation challenge expired"}}

      message != challenge.canonical_message ->
        {:error, {401, "message_invalid", "sign the exact current server-issued message"}}

      true ->
        :ok
    end
  end

  defp ensure_rotate_message_matches(req, challenge) do
    expected_current = "Current PQ Key ID: #{req.current_pq_key_id}"
    expected_revoke = "Revoke Previous: #{req.revoke_previous}"

    if String.contains?(challenge.canonical_message, expected_current) and
         String.contains?(challenge.canonical_message, expected_revoke) do
      :ok
    else
      {:error, {400, "invalid_request", "rotate parameters do not match the issued challenge"}}
    end
  end

  defp fetch_rotate_challenge(req) do
    case Repo.get_by(
           EnrollmentChallenge,
           [subject: req.subject, pq_key_id: req.new_pq_key_id, nonce: req.nonce, kind: "rotate"],
           log: false
         ) do
      nil ->
        {:error, {404, "pq_challenge_not_found", "rotation challenge not found or already used"}}

      ch ->
        {:ok, Map.put(ch, :address, ch.wallet_address)}
    end
  end

  defp effective_policy_for(subject, active) do
    effective_high_water_policy(active, Credentials.subject_high_water_policy(subject))
  end

  defp effective_high_water_policy(active, subject_policy) do
    policies =
      Enum.map(active, & &1.policy) ++
        if(is_binary(subject_policy), do: [subject_policy], else: [])

    case policies do
      [] -> "ecc_only"
      list -> Enum.max_by(list, &Map.fetch!(@policy_ranks, &1))
    end
  end

  defp high_water_policy([]), do: "ecc_only"

  defp high_water_policy(creds) do
    creds
    |> Enum.map(& &1.policy)
    |> Enum.max_by(&Map.fetch!(@policy_ranks, &1))
  end

  defp serialize_credential(c) do
    %{
      "pqKeyId" => c.pq_key_id,
      "algorithm" => c.algorithm,
      "algVersion" => c.alg_version,
      "policy" => c.policy,
      "enrolledAt" => DateTime.to_iso8601(c.enrolled_at),
      "deprecatedAfter" => c.deprecated_after && DateTime.to_iso8601(c.deprecated_after),
      "retiredAfter" => c.retired_after && DateTime.to_iso8601(c.retired_after)
    }
  end

  # --- Request parsers ---

  defp cast_status_query(params) do
    allowed = ~w(wallet_address chain_id)

    with [] <- Map.keys(params) -- allowed,
         {:ok, wallet} <- parse_address(params["wallet_address"]),
         {:ok, chain_id} <- parse_chain_id(params["chain_id"]) do
      {:ok,
       %{
         wallet_address: wallet,
         chain_id: chain_id,
         subject: Credentials.subject_for(chain_id, wallet)
       }}
    else
      {:error, _} = err -> err
      _ -> {:error, {400, "invalid_request", "provide wallet_address and chain_id"}}
    end
  end

  defp cast_rotate_challenge(params) do
    allowed =
      ~w(wallet_address chain_id current_pq_key_id algorithm new_public_key revoke_previous)

    with [] <- Map.keys(params) -- allowed,
         {:ok, wallet} <- parse_address(params["wallet_address"]),
         {:ok, chain_id} <- parse_chain_id(params["chain_id"]),
         {:ok, current_id} <- parse_pq_key_id(params["current_pq_key_id"]),
         :ok <- parse_algorithm(params["algorithm"]),
         {:ok, new_pub} <- decode_exact_b64(params["new_public_key"], @public_key_bytes),
         {:ok, revoke_prev} <- parse_optional_bool(params["revoke_previous"], false) do
      {:ok,
       %{
         wallet_address: wallet,
         chain_id: chain_id,
         subject: Credentials.subject_for(chain_id, wallet),
         current_pq_key_id: current_id,
         new_public_key: new_pub,
         new_pq_key_id: Credentials.pq_key_id(new_pub),
         revoke_previous: revoke_prev
       }}
    else
      {:error, _} = err -> err
      _ -> {:error, {400, "invalid_request", "invalid PQ rotate challenge parameters"}}
    end
  end

  defp cast_rotate(params) do
    allowed =
      ~w(wallet_address chain_id current_pq_key_id new_pq_key_id revoke_previous nonce message current_pq_signature new_pq_signature ecc_signature)

    with [] <- Map.keys(params) -- allowed,
         {:ok, wallet} <- parse_address(params["wallet_address"]),
         {:ok, chain_id} <- parse_chain_id(params["chain_id"]),
         {:ok, current_id} <- parse_pq_key_id(params["current_pq_key_id"]),
         {:ok, new_id} <- parse_pq_key_id(params["new_pq_key_id"]),
         {:ok, revoke_prev} <- parse_optional_bool(params["revoke_previous"], false),
         {:ok, nonce} <- parse_nonce(params["nonce"]),
         {:ok, message} <- parse_message(params["message"]),
         {:ok, current_sig} <- decode_exact_b64(params["current_pq_signature"], @signature_bytes),
         {:ok, new_sig} <- decode_exact_b64(params["new_pq_signature"], @signature_bytes),
         {:ok, ecc_sig} <- parse_optional_ecc_sig(params["ecc_signature"]) do
      {:ok,
       %{
         wallet_address: wallet,
         chain_id: chain_id,
         subject: Credentials.subject_for(chain_id, wallet),
         current_pq_key_id: current_id,
         new_pq_key_id: new_id,
         revoke_previous: revoke_prev,
         nonce: nonce,
         message: message,
         current_pq_signature: current_sig,
         new_pq_signature: new_sig,
         ecc_signature: ecc_sig
       }}
    else
      {:error, _} = err -> err
      _ -> {:error, {400, "invalid_request", "invalid PQ rotate parameters"}}
    end
  end

  defp cast_revoke_challenge(params) do
    allowed = ~w(wallet_address chain_id revoke_pq_key_id authorizing_pq_key_id)

    with [] <- Map.keys(params) -- allowed,
         {:ok, wallet} <- parse_address(params["wallet_address"]),
         {:ok, chain_id} <- parse_chain_id(params["chain_id"]),
         {:ok, revoke_id} <- parse_pq_key_id(params["revoke_pq_key_id"]),
         {:ok, auth_id} <- parse_pq_key_id(params["authorizing_pq_key_id"]) do
      {:ok,
       %{
         wallet_address: wallet,
         chain_id: chain_id,
         subject: Credentials.subject_for(chain_id, wallet),
         revoke_pq_key_id: revoke_id,
         authorizing_pq_key_id: auth_id
       }}
    else
      {:error, _} = err -> err
      _ -> {:error, {400, "invalid_request", "invalid PQ revoke challenge parameters"}}
    end
  end

  defp cast_revoke(params) do
    allowed =
      ~w(wallet_address chain_id revoke_pq_key_id authorizing_pq_key_id nonce message pq_signature ecc_signature)

    with [] <- Map.keys(params) -- allowed,
         {:ok, wallet} <- parse_address(params["wallet_address"]),
         {:ok, chain_id} <- parse_chain_id(params["chain_id"]),
         {:ok, revoke_id} <- parse_pq_key_id(params["revoke_pq_key_id"]),
         {:ok, auth_id} <- parse_pq_key_id(params["authorizing_pq_key_id"]),
         {:ok, nonce} <- parse_nonce(params["nonce"]),
         {:ok, message} <- parse_message(params["message"]),
         {:ok, pq_sig} <- decode_exact_b64(params["pq_signature"], @signature_bytes),
         {:ok, ecc_sig} <- parse_optional_ecc_sig(params["ecc_signature"]) do
      {:ok,
       %{
         wallet_address: wallet,
         chain_id: chain_id,
         subject: Credentials.subject_for(chain_id, wallet),
         revoke_pq_key_id: revoke_id,
         authorizing_pq_key_id: auth_id,
         nonce: nonce,
         message: message,
         pq_signature: pq_sig,
         ecc_signature: ecc_sig
       }}
    else
      {:error, _} = err -> err
      _ -> {:error, {400, "invalid_request", "invalid PQ revoke parameters"}}
    end
  end

  defp cast_policy_challenge(params) do
    allowed = ~w(wallet_address chain_id pq_key_id target_policy)

    with [] <- Map.keys(params) -- allowed,
         {:ok, wallet} <- parse_address(params["wallet_address"]),
         {:ok, chain_id} <- parse_chain_id(params["chain_id"]),
         {:ok, pq_key_id} <- parse_pq_key_id(params["pq_key_id"]),
         {:ok, target} <- parse_policy(params["target_policy"]) do
      {:ok,
       %{
         wallet_address: wallet,
         chain_id: chain_id,
         subject: Credentials.subject_for(chain_id, wallet),
         pq_key_id: pq_key_id,
         target_policy: target
       }}
    else
      {:error, _} = err -> err
      _ -> {:error, {400, "invalid_request", "invalid PQ policy challenge parameters"}}
    end
  end

  defp cast_policy_upgrade(params) do
    allowed =
      ~w(wallet_address chain_id pq_key_id target_policy nonce message pq_signature ecc_signature)

    with [] <- Map.keys(params) -- allowed,
         {:ok, wallet} <- parse_address(params["wallet_address"]),
         {:ok, chain_id} <- parse_chain_id(params["chain_id"]),
         {:ok, pq_key_id} <- parse_pq_key_id(params["pq_key_id"]),
         {:ok, target} <- parse_policy(params["target_policy"]),
         {:ok, nonce} <- parse_nonce(params["nonce"]),
         {:ok, message} <- parse_message(params["message"]),
         {:ok, pq_sig} <- decode_exact_b64(params["pq_signature"], @signature_bytes),
         {:ok, ecc_sig} <- parse_optional_ecc_sig(params["ecc_signature"]) do
      {:ok,
       %{
         wallet_address: wallet,
         chain_id: chain_id,
         subject: Credentials.subject_for(chain_id, wallet),
         pq_key_id: pq_key_id,
         target_policy: target,
         nonce: nonce,
         message: message,
         pq_signature: pq_sig,
         ecc_signature: ecc_sig
       }}
    else
      {:error, _} = err -> err
      _ -> {:error, {400, "invalid_request", "invalid PQ policy upgrade parameters"}}
    end
  end

  defp parse_address(addr) when is_binary(addr) do
    if Regex.match?(~r/\A0x[0-9a-fA-F]{40}\z/, addr),
      do: {:ok, String.downcase(addr)},
      else:
        {:error,
         {400, "invalid_request", "wallet_address must be a 0x-prefixed 20-byte hex address"}}
  end

  defp parse_address(_), do: :error

  defp parse_chain_id(chain_id) when is_integer(chain_id) do
    if chain_id in Ethereum.wallet_chain_ids(),
      do: {:ok, chain_id},
      else: {:error, {400, "invalid_request", "unsupported chain_id"}}
  end

  defp parse_chain_id(chain_id) when is_binary(chain_id) do
    case Integer.parse(chain_id) do
      {n, ""} -> parse_chain_id(n)
      _ -> :error
    end
  end

  defp parse_chain_id(_), do: :error

  defp parse_algorithm("mldsa65"), do: :ok
  defp parse_algorithm(nil), do: :ok

  defp parse_algorithm(_),
    do: {:error, {400, "pq_algorithm_unsupported", "only algorithm mldsa65 is supported"}}

  defp parse_pq_key_id("mldsa65:" <> hex = full) when byte_size(hex) == 64 do
    if Regex.match?(~r/\A[0-9a-f]{64}\z/, hex), do: {:ok, full}, else: :error
  end

  defp parse_pq_key_id(_), do: :error

  defp parse_policy(p) when p in ~w(ecc_only hybrid_both pq_only), do: {:ok, p}

  defp parse_policy(_),
    do: {:error, {400, "invalid_request", "target_policy must be hybrid_both or pq_only"}}

  defp parse_optional_bool(nil, default), do: {:ok, default}
  defp parse_optional_bool(val, _default) when is_boolean(val), do: {:ok, val}
  defp parse_optional_bool(_, _), do: :error

  defp parse_nonce(nonce) when is_binary(nonce) do
    if Regex.match?(~r/\A[a-f0-9]{32}\z/, nonce), do: {:ok, nonce}, else: :error
  end

  defp parse_nonce(_), do: :error

  defp parse_message(msg) when is_binary(msg) and byte_size(msg) in 1..2_048, do: {:ok, msg}
  defp parse_message(_), do: :error

  defp parse_optional_ecc_sig(nil), do: {:ok, nil}

  defp parse_optional_ecc_sig(sig) when is_binary(sig) do
    max_len = 2 + 2 * Siwa.WalletSignature.max_bytes()

    if byte_size(sig) <= max_len and Regex.match?(~r/\A0x(?:[0-9a-fA-F]{2})+\z/, sig),
      do: {:ok, sig},
      else: :error
  end

  defp parse_optional_ecc_sig(_), do: :error

  defp decode_exact_b64(encoded, expected_bytes) when is_binary(encoded) do
    case Base.decode64(encoded) do
      {:ok, raw} when byte_size(raw) == expected_bytes -> {:ok, raw}
      _ -> :error
    end
  end

  defp decode_exact_b64(_, _), do: :error

  defp revoke_scope(chain_id, wallet, target_id, auth_id),
    do: ["pq_revoke", chain_id, wallet, target_id, auth_id]

  defp policy_scope(chain_id, wallet, pq_key_id, target_policy),
    do: ["pq_policy", chain_id, wallet, pq_key_id, target_policy]

  defp build_rotate_message(req, current, nonce, issued_at, expires_at) do
    Enum.join(
      [
        "SIWA v3 Post-Quantum Credential Rotation",
        "",
        "Rotate FIPS 204 ML-DSA-65 credential:",
        "Subject: #{req.subject}",
        "Current PQ Key ID: #{current.pq_key_id}",
        "New PQ Key ID: #{req.new_pq_key_id}",
        "Revoke Previous: #{req.revoke_previous}",
        "Nonce: #{nonce}",
        "Issued At: #{DateTime.to_iso8601(issued_at)}",
        "Expiration Time: #{DateTime.to_iso8601(expires_at)}"
      ],
      "\n"
    )
  end

  defp build_revoke_message(subject, target_id, auth_id, challenge) do
    Enum.join(
      [
        "SIWA v3 Post-Quantum Credential Revocation",
        "",
        "Revoke FIPS 204 ML-DSA-65 credential:",
        "Subject: #{subject}",
        "Revoke PQ Key ID: #{target_id}",
        "Authorizing PQ Key ID: #{auth_id}",
        "Nonce: #{challenge.nonce}",
        "Issued At: #{DateTime.to_iso8601(challenge.issued_at)}",
        "Expiration Time: #{DateTime.to_iso8601(challenge.expiration_time)}"
      ],
      "\n"
    )
  end

  defp build_policy_message(subject, pq_key_id, target_policy, challenge) do
    Enum.join(
      [
        "SIWA v3 Post-Quantum Policy Upgrade",
        "",
        "Monotonically upgrade SIWA v3 signature policy:",
        "Subject: #{subject}",
        "PQ Key ID: #{pq_key_id}",
        "Target Policy: #{target_policy}",
        "Nonce: #{challenge.nonce}",
        "Issued At: #{DateTime.to_iso8601(challenge.issued_at)}",
        "Expiration Time: #{DateTime.to_iso8601(challenge.expiration_time)}"
      ],
      "\n"
    )
  end

  defp unavailable,
    do:
      {:error,
       {503, "pq_lifecycle_unavailable", "post-quantum credential service is unavailable"}}
end
