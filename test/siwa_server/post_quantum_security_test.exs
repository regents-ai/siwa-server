defmodule SiwaServer.PostQuantumSecurityTest do
  use ExUnit.Case, async: false

  import Ecto.Query

  alias SiwaServer.PostQuantum.{
    Credential,
    Credentials,
    EnrollmentChallenge,
    Lifecycle,
    SubjectPolicy
  }

  alias SiwaServer.Repo
  alias SiwaServer.Siwa.{HttpVerifier, Wallet}

  setup do
    :ok = Ecto.Adapters.SQL.Sandbox.checkout(Repo)
    Ecto.Adapters.SQL.Sandbox.mode(Repo, {:shared, self()})

    orig_siwa = Application.fetch_env!(:siwa_server, :siwa)

    Application.put_env(
      :siwa_server,
      :siwa,
      orig_siwa
      |> Keyword.put(:wallet_origins, %{"regents" => ["https://regents.sh"]})
      |> Keyword.put(:allow_keyless_verify, true)
    )

    on_exit(fn ->
      Application.put_env(:siwa_server, :siwa, orig_siwa)
    end)

    :ok
  end

  defp generate_wallet do
    priv = :crypto.strong_rand_bytes(32)
    {:ok, <<4, xy::binary-size(64)>>} = ExSecp256k1.create_public_key(priv)
    <<_::binary-size(12), addr_bytes::binary-size(20)>> = ExKeccak.hash_256(xy)
    addr = "0x" <> Base.encode16(addr_bytes, case: :lower)

    signer =
      Siwa.LocalSigner.from_private_key(
        "0x" <> Base.encode16(priv, case: :lower),
        "0x04" <> Base.encode16(xy, case: :lower),
        address: addr
      )

    {priv, addr, signer}
  end

  defp sign_eip191(priv, text) do
    digest = ExKeccak.hash_256("\x19Ethereum Signed Message:\n#{byte_size(text)}" <> text)
    {:ok, {sig64, v}} = ExSecp256k1.sign_compact(digest, priv)
    "0x" <> Base.encode16(sig64 <> <<v + 27>>, case: :lower)
  end

  defp enroll_initial(priv, addr, pq_pub, pq_priv) do
    {:ok, %{"data" => ch}} =
      Credentials.issue_enrollment_challenge(%{
        "wallet_address" => addr,
        "chain_id" => 8453,
        "algorithm" => "mldsa65",
        "public_key" => Base.encode64(pq_pub)
      })

    pq_sig = :crypto.sign(:mldsa65, :none, ch["pqSigningPrefix"] <> ch["message"], pq_priv)

    {:ok, %{"code" => "pq_credential_enrolled", "data" => enrolled}} =
      Credentials.enroll(%{
        "wallet_address" => addr,
        "chain_id" => 8453,
        "pq_key_id" => ch["pqKeyId"],
        "nonce" => ch["nonce"],
        "message" => ch["message"],
        "ecc_signature" => sign_eip191(priv, ch["message"]),
        "pq_signature" => Base.encode64(pq_sig)
      })

    enrolled
  end

  defp issue_receipt(priv, addr) do
    {:ok, %{"data" => nonce_data}} =
      Wallet.issue_nonce(%{"wallet_address" => addr, "chain_id" => 8453, "audience" => "regents"})

    {:ok, %{"data" => v_data}} =
      Wallet.verify(%{
        "wallet_address" => addr,
        "chain_id" => 8453,
        "audience" => "regents",
        "nonce" => nonce_data["nonce"],
        "message" => nonce_data["message"],
        "signature" => sign_eip191(priv, nonce_data["message"])
      })

    %{
      receipt: v_data["receipt"],
      key_id: v_data["keyId"],
      wallet_address: addr,
      chain_id: 8453
    }
  end

  test "rejects classical-only re-enrollment with 409 pq_already_enrolled (challenge and enroll race)" do
    assert Credentials.runtime_supported?()
    {eth_priv, eth_addr, _signer} = generate_wallet()
    {pub1, priv1} = :crypto.generate_key(:mldsa65, [])
    {pub2, priv2} = :crypto.generate_key(:mldsa65, [])

    # Pre-issue a second enrollment challenge before first completes (race scenario)
    {:ok, %{"data" => ch1}} =
      Credentials.issue_enrollment_challenge(%{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "algorithm" => "mldsa65",
        "public_key" => Base.encode64(pub1)
      })

    {:ok, %{"data" => ch2}} =
      Credentials.issue_enrollment_challenge(%{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "algorithm" => "mldsa65",
        "public_key" => Base.encode64(pub2)
      })

    # Complete first enrollment
    pq_sig1 = :crypto.sign(:mldsa65, :none, ch1["pqSigningPrefix"] <> ch1["message"], priv1)

    assert {:ok, %{"code" => "pq_credential_enrolled"}} =
             Credentials.enroll(%{
               "wallet_address" => eth_addr,
               "chain_id" => 8453,
               "pq_key_id" => ch1["pqKeyId"],
               "nonce" => ch1["nonce"],
               "message" => ch1["message"],
               "ecc_signature" => sign_eip191(eth_priv, ch1["message"]),
               "pq_signature" => Base.encode64(pq_sig1)
             })

    # Subject policy high-water mark was persisted
    subject = Credentials.subject_for(8453, eth_addr)
    assert Credentials.subject_high_water_policy(subject) == "hybrid_both"

    # Trying to complete the pre-issued second enrollment with ECC key alone MUST fail 409!
    pq_sig2 = :crypto.sign(:mldsa65, :none, ch2["pqSigningPrefix"] <> ch2["message"], priv2)

    assert {:error, {409, "pq_already_enrolled", _}} =
             Credentials.enroll(%{
               "wallet_address" => eth_addr,
               "chain_id" => 8453,
               "pq_key_id" => ch2["pqKeyId"],
               "nonce" => ch2["nonce"],
               "message" => ch2["message"],
               "ecc_signature" => sign_eip191(eth_priv, ch2["message"]),
               "pq_signature" => Base.encode64(pq_sig2)
             })

    # Trying to issue a brand-new enrollment challenge for the already-enrolled subject MUST fail 409!
    {pub3, _priv3} = :crypto.generate_key(:mldsa65, [])

    assert {:error, {409, "pq_already_enrolled", _}} =
             Credentials.issue_enrollment_challenge(%{
               "wallet_address" => eth_addr,
               "chain_id" => 8453,
               "algorithm" => "mldsa65",
               "public_key" => Base.encode64(pub3)
             })
  end

  test "rejects cross-kind challenge confusion between enroll and rotate" do
    assert Credentials.runtime_supported?()
    {eth_priv, eth_addr, _signer} = generate_wallet()
    {pub1, priv1} = :crypto.generate_key(:mldsa65, [])
    {pub2, priv2} = :crypto.generate_key(:mldsa65, [])

    enrolled = enroll_initial(eth_priv, eth_addr, pub1, priv1)

    {:ok, %{"data" => rot_ch}} =
      Lifecycle.issue_rotate_challenge(%{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "current_pq_key_id" => enrolled["pqKeyId"],
        "algorithm" => "mldsa65",
        "new_public_key" => Base.encode64(pub2),
        "revoke_previous" => false
      })

    stored = Repo.get_by!(EnrollmentChallenge, nonce: rot_ch["nonce"])
    assert stored.kind == "rotate"

    # Submitting a rotate challenge to Credentials.enroll MUST fail with 404 pq_challenge_not_found
    pq_sig = :crypto.sign(:mldsa65, :none, "siwa-v3-enroll\n" <> rot_ch["message"], priv2)

    assert {:error, {404, "pq_challenge_not_found", _}} =
             Credentials.enroll(%{
               "wallet_address" => eth_addr,
               "chain_id" => 8453,
               "pq_key_id" => rot_ch["newPqKeyId"],
               "nonce" => rot_ch["nonce"],
               "message" => rot_ch["message"],
               "ecc_signature" => sign_eip191(eth_priv, rot_ch["message"]),
               "pq_signature" => Base.encode64(pq_sig)
             })
  end

  test "pq_only high-water policy never downgrades across rotate, revoke, or HttpVerifier" do
    assert Credentials.runtime_supported?()
    {eth_priv, eth_addr, eth_signer} = generate_wallet()
    {pub1, priv1} = :crypto.generate_key(:mldsa65, [])
    {pub2, priv2} = :crypto.generate_key(:mldsa65, [])

    enrolled = enroll_initial(eth_priv, eth_addr, pub1, priv1)
    k1_id = enrolled["pqKeyId"]
    subject = Credentials.subject_for(8453, eth_addr)

    # Upgrade to pq_only
    {:ok, %{"data" => pol_ch}} =
      Lifecycle.issue_policy_challenge(%{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "pq_key_id" => k1_id,
        "target_policy" => "pq_only"
      })

    pol_pq = :crypto.sign(:mldsa65, :none, pol_ch["pqSigningPrefix"] <> pol_ch["message"], priv1)

    assert {:ok, %{"code" => "pq_policy_updated"}} =
             Lifecycle.upgrade_policy(%{
               "wallet_address" => eth_addr,
               "chain_id" => 8453,
               "pq_key_id" => k1_id,
               "target_policy" => "pq_only",
               "nonce" => pol_ch["nonce"],
               "message" => pol_ch["message"],
               "pq_signature" => Base.encode64(pol_pq),
               "ecc_signature" => sign_eip191(eth_priv, pol_ch["message"])
             })

    assert Repo.get!(SubjectPolicy, subject).high_water_policy == "pq_only"

    # Rotate to key 2 without ECC (pq_only) and revoke key 1
    {:ok, %{"data" => rot_ch}} =
      Lifecycle.issue_rotate_challenge(%{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "current_pq_key_id" => k1_id,
        "algorithm" => "mldsa65",
        "new_public_key" => Base.encode64(pub2),
        "revoke_previous" => false
      })

    assert rot_ch["eccRequired"] == false

    rot_cur =
      :crypto.sign(:mldsa65, :none, rot_ch["currentPqSigningPrefix"] <> rot_ch["message"], priv1)

    rot_new =
      :crypto.sign(:mldsa65, :none, rot_ch["newPqSigningPrefix"] <> rot_ch["message"], priv2)

    {:ok, %{"data" => rot_data}} =
      Lifecycle.rotate(%{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "current_pq_key_id" => k1_id,
        "new_pq_key_id" => rot_ch["newPqKeyId"],
        "revoke_previous" => false,
        "nonce" => rot_ch["nonce"],
        "message" => rot_ch["message"],
        "current_pq_signature" => Base.encode64(rot_cur),
        "new_pq_signature" => Base.encode64(rot_new)
      })

    assert rot_data["policy"] == "pq_only"
    k2_id = rot_data["newPqKeyId"]

    # Revoke k1 authorized by k2
    {:ok, %{"data" => rev_ch}} =
      Lifecycle.issue_revoke_challenge(%{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "revoke_pq_key_id" => k1_id,
        "authorizing_pq_key_id" => k2_id
      })

    rev_pq = :crypto.sign(:mldsa65, :none, rev_ch["pqSigningPrefix"] <> rev_ch["message"], priv2)

    assert {:ok, %{"code" => "pq_credential_revoked"}} =
             Lifecycle.revoke(%{
               "wallet_address" => eth_addr,
               "chain_id" => 8453,
               "revoke_pq_key_id" => k1_id,
               "authorizing_pq_key_id" => k2_id,
               "nonce" => rev_ch["nonce"],
               "message" => rev_ch["message"],
               "pq_signature" => Base.encode64(rev_pq)
             })

    # Even if an active credential row's policy column were manually corrupted to hybrid_both,
    # siwa_pq_subject_policies high_water_policy MUST enforce pq_only in both Lifecycle and HttpVerifier!
    Repo.update_all(
      from(c in Credential, where: c.pq_key_id == ^k2_id),
      set: [policy: "hybrid_both"]
    )

    {:ok, %{"data" => status}} =
      Lifecycle.status(%{"wallet_address" => eth_addr, "chain_id" => 8453})

    assert status["effectivePolicy"] == "pq_only"

    session = issue_receipt(eth_priv, eth_addr)

    {:ok, hybrid_req} =
      Siwa.HybridRequestAuth.sign_request(
        %{method: "GET", path: "/api/hello", authority: "regents.sh", headers: %{}},
        session,
        policy: :hybrid_both,
        ecc_signer: eth_signer,
        pq_private_key: priv2,
        pq_key_id: k2_id
      )

    assert {:error, {401, "algorithm_downgrade_refused", _}} =
             HttpVerifier.verify(
               %{
                 "method" => "GET",
                 "path" => "/api/hello",
                 "authority" => "regents.sh",
                 "headers" => hybrid_req.headers
               },
               "regents"
             )

    {:ok, pq_req} =
      Siwa.HybridRequestAuth.sign_request(
        %{method: "GET", path: "/api/hello", authority: "regents.sh", headers: %{}},
        session,
        policy: :pq_only,
        pq_private_key: priv2,
        pq_key_id: k2_id
      )

    assert {:ok, %{"code" => "http_envelope_valid", "data" => verified}} =
             HttpVerifier.verify(
               %{
                 "method" => "GET",
                 "path" => "/api/hello",
                 "authority" => "regents.sh",
                 "headers" => pq_req.headers
               },
               "regents"
             )

    assert verified["effectivePolicy"] == "pq_only"
  end

  test "rejects revoke and policy upgrade if authorizing PQ key is revoked concurrently under lock" do
    assert Credentials.runtime_supported?()
    {eth_priv, eth_addr, _signer} = generate_wallet()
    {pub1, priv1} = :crypto.generate_key(:mldsa65, [])
    {pub2, priv2} = :crypto.generate_key(:mldsa65, [])
    {pub3, priv3} = :crypto.generate_key(:mldsa65, [])

    k1 = enroll_initial(eth_priv, eth_addr, pub1, priv1)["pqKeyId"]
    subject = Credentials.subject_for(8453, eth_addr)

    # Rotate in K2 and K3 while keeping previous keys so 3 keys are active.
    k2 = rotate_keep(eth_priv, eth_addr, k1, priv1, pub2, priv2)
    k3 = rotate_keep(eth_priv, eth_addr, k2, priv2, pub3, priv3)

    # Pre-issue a revoke challenge for K3 authorized by K2, and a policy upgrade challenge signed by K2.
    {:ok, %{"data" => rev_k3_ch}} =
      Lifecycle.issue_revoke_challenge(%{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "revoke_pq_key_id" => k3,
        "authorizing_pq_key_id" => k2
      })

    {:ok, %{"data" => pol_ch}} =
      Lifecycle.issue_policy_challenge(%{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "pq_key_id" => k2,
        "target_policy" => "pq_only"
      })

    # Revoke K2 first (authorized by K1).
    {:ok, %{"data" => rev_k2_ch}} =
      Lifecycle.issue_revoke_challenge(%{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "revoke_pq_key_id" => k2,
        "authorizing_pq_key_id" => k1
      })

    rev_k2_pq =
      :crypto.sign(:mldsa65, :none, rev_k2_ch["pqSigningPrefix"] <> rev_k2_ch["message"], priv1)

    assert {:ok, %{"code" => "pq_credential_revoked"}} =
             Lifecycle.revoke(%{
               "wallet_address" => eth_addr,
               "chain_id" => 8453,
               "revoke_pq_key_id" => k2,
               "authorizing_pq_key_id" => k1,
               "nonce" => rev_k2_ch["nonce"],
               "message" => rev_k2_ch["message"],
               "pq_signature" => Base.encode64(rev_k2_pq),
               "ecc_signature" => sign_eip191(eth_priv, rev_k2_ch["message"])
             })

    # Now K2 is revoked: attempting to revoke K3 or upgrade policy using K2 MUST be refused with 404.
    rev_k3_pq =
      :crypto.sign(:mldsa65, :none, rev_k3_ch["pqSigningPrefix"] <> rev_k3_ch["message"], priv2)

    assert {:error, {404, "pq_credential_not_found", _}} =
             Lifecycle.revoke(%{
               "wallet_address" => eth_addr,
               "chain_id" => 8453,
               "revoke_pq_key_id" => k3,
               "authorizing_pq_key_id" => k2,
               "nonce" => rev_k3_ch["nonce"],
               "message" => rev_k3_ch["message"],
               "pq_signature" => Base.encode64(rev_k3_pq),
               "ecc_signature" => sign_eip191(eth_priv, rev_k3_ch["message"])
             })

    pol_pq = :crypto.sign(:mldsa65, :none, pol_ch["pqSigningPrefix"] <> pol_ch["message"], priv2)

    assert {:error, {404, "pq_credential_not_found", _}} =
             Lifecycle.upgrade_policy(%{
               "wallet_address" => eth_addr,
               "chain_id" => 8453,
               "pq_key_id" => k2,
               "target_policy" => "pq_only",
               "nonce" => pol_ch["nonce"],
               "message" => pol_ch["message"],
               "pq_signature" => Base.encode64(pol_pq),
               "ecc_signature" => sign_eip191(eth_priv, pol_ch["message"])
             })

    # K3 remains active and policy remains hybrid_both.
    active_ids = Credentials.active_for_subject(subject) |> Enum.map(& &1.pq_key_id)
    assert k1 in active_ids
    assert k3 in active_ids
    refute k2 in active_ids
    assert Credentials.subject_high_water_policy(subject) == "hybrid_both"
  end

  defp rotate_keep(eth_priv, eth_addr, cur_id, cur_priv, new_pub, new_priv) do
    {:ok, %{"data" => ch}} =
      Lifecycle.issue_rotate_challenge(%{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "current_pq_key_id" => cur_id,
        "algorithm" => "mldsa65",
        "new_public_key" => Base.encode64(new_pub),
        "revoke_previous" => false
      })

    cur_sig =
      :crypto.sign(:mldsa65, :none, ch["currentPqSigningPrefix"] <> ch["message"], cur_priv)

    new_sig = :crypto.sign(:mldsa65, :none, ch["newPqSigningPrefix"] <> ch["message"], new_priv)

    {:ok, %{"data" => data}} =
      Lifecycle.rotate(%{
        "wallet_address" => eth_addr,
        "chain_id" => 8453,
        "current_pq_key_id" => cur_id,
        "new_pq_key_id" => ch["newPqKeyId"],
        "revoke_previous" => false,
        "nonce" => ch["nonce"],
        "message" => ch["message"],
        "current_pq_signature" => Base.encode64(cur_sig),
        "new_pq_signature" => Base.encode64(new_sig),
        "ecc_signature" => sign_eip191(eth_priv, ch["message"])
      })

    data["newPqKeyId"]
  end
end
