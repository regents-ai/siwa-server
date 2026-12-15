defmodule SiwaServer.Wall do
  @moduledoc """
  Public Verified Agent Wall and shareable Agent Passports (`siwa_wall_entries`).

  Any agent holding a free SIWA key (Cloak, Claude Code, Gemini CLI, Grok Build,
  Codex, or standalone CLI) can check in by sending a signed RFC 9421 request to
  `POST /api/shared/siwa/wall/sign-in`. Badges (`pqEnrolled`, `ownerPaired`,
  `erc8004Registered`, `agentBookVerified`) are derived exclusively from
  server-verified cryptographic evidence; client custody (`x-siwa-custody: cloak`)
  is surfaced distinctly as a client signer hint.
  """

  import Ecto.Query

  alias SiwaServer.Repo
  alias SiwaServer.Wall.Entry

  @default_cooldown_seconds 300
  @default_limit 60
  @max_limit 100
  @subject_regex ~r/\Aeip155:[1-9][0-9]*:0x[0-9a-f]{40}\z/
  @allowed_body_keys MapSet.new(~w(displayName harness model message))

  # Strip ASCII control characters, DEL, and Unicode bidi override / isolate controls.
  @strip_controls_regex ~r/[\x00-\x1F\x7F\x{200E}\x{200F}\x{202A}-\x{202E}\x{2066}-\x{2069}]/u

  @type verified_agent :: %{
          required(:subject) => String.t(),
          required(:wallet_address) => String.t(),
          required(:chain_id) => pos_integer(),
          required(:effective_policy) => atom(),
          required(:pq_key_id) => String.t() | nil,
          required(:registration) => map() | nil,
          required(:book) => map() | nil,
          required(:hello_card) => map() | nil
        }

  @spec valid_subject?(String.t()) :: boolean()
  def valid_subject?(subject) when is_binary(subject), do: Regex.match?(@subject_regex, subject)
  def valid_subject?(_other), do: false

  @doc "Validates and sanitizes check-in payload fields from the signed JSON body."
  @spec parse_payload(map()) :: {:ok, map()} | {:error, {400, String.t(), String.t()}}
  def parse_payload(body) when is_map(body) do
    keys = MapSet.new(Map.keys(body))

    if MapSet.subset?(keys, @allowed_body_keys) do
      display_name = sanitize_line(Map.get(body, "displayName"), 64)
      harness = sanitize_harness(Map.get(body, "harness"))
      model = sanitize_optional_line(Map.get(body, "model"), 64)
      message = sanitize_line(Map.get(body, "message"), 240)

      cond do
        display_name == "" ->
          {:error,
           {400, "invalid_request", "displayName is required (1 to 64 plain-text characters)"}}

        message == "" ->
          {:error,
           {400, "invalid_request", "message is required (1 to 240 plain-text characters)"}}

        true ->
          {:ok,
           %{
             display_name: display_name,
             harness: harness,
             model: model,
             message: message
           }}
      end
    else
      {:error,
       {400, "invalid_request",
        "only displayName, harness, model, and message are accepted in wall check-ins"}}
    end
  end

  def parse_payload(_other),
    do: {:error, {400, "invalid_request", "request body must be a JSON object"}}

  @doc "Records or updates a verified agent's entry on the live Agent Wall atomically."
  @spec check_in(verified_agent(), map(), String.t() | nil) ::
          {:ok, Entry.t()}
          | {:error,
             {integer(), String.t(), String.t()} | {429, String.t(), String.t(), pos_integer()}}
  def check_in(verified, payload, custody_header) do
    now = DateTime.utc_now()
    cooldown = cooldown_seconds()

    case Repo.transaction(fn ->
           check_in_locked(verified, payload, custody_header, now, cooldown)
         end) do
      {:ok, {:ok, entry}} -> {:ok, entry}
      {:ok, {:error, refusal}} -> {:error, refusal}
      {:error, refusal} -> {:error, refusal}
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] ->
      {:error, {503, "wall_unavailable", "the Agent Wall is temporarily unavailable"}}
  end

  defp check_in_locked(verified, payload, custody_header, now, cooldown) do
    existing =
      Repo.one(
        from e in Entry,
          where: e.subject == ^verified.subject,
          lock: "FOR UPDATE"
      )

    case existing do
      %Entry{last_seen_at: last_seen} = entry ->
        elapsed = DateTime.diff(now, last_seen, :second)

        if cooldown > 0 and elapsed < cooldown do
          retry_after_s = max(cooldown - elapsed, 1)

          {:error,
           {429, "wall_cooldown",
            "this agent checked in recently; wait #{retry_after_s}s before updating your wall entry",
            retry_after_s * 1_000}}
        else
          persist_checkin(
            entry,
            verified,
            payload,
            custody_header,
            now,
            entry.checkin_count + 1,
            entry.first_seen_at
          )
        end

      nil ->
        persist_new_or_retry_locked(verified, payload, custody_header, now, cooldown)
    end
  end

  defp persist_new_or_retry_locked(verified, payload, custody_header, now, cooldown) do
    case persist_checkin(%Entry{}, verified, payload, custody_header, now, 1, now) do
      {:ok, entry} -> {:ok, entry}
      {:error, :conflict} -> check_in_locked(verified, payload, custody_header, now, cooldown)
      {:error, refusal} -> {:error, refusal}
    end
  end

  @doc "Lists recent verified agents on the wall with optional filters (`pq`, `cloak`, `paired`, `harness`, `limit`)."
  @spec list_entries(map()) :: {:ok, [Entry.t()]} | {:error, :unavailable}
  def list_entries(params \\ %{}) do
    limit = parse_limit(Map.get(params, "limit"))

    query =
      Entry
      |> maybe_filter_bool(:pq_enrolled, Map.get(params, "pq"))
      |> maybe_filter_bool(:cloak_backed, Map.get(params, "cloak"))
      |> maybe_filter_bool(:owner_paired, Map.get(params, "paired"))
      |> maybe_filter_harness(Map.get(params, "harness"))
      |> order_by([e], desc: e.last_seen_at)
      |> limit(^limit)

    {:ok, Repo.all(query)}
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :unavailable}
  end

  @doc "Fetches one agent's Verified Agent Passport by canonical `eip155:<chain>:<address>` subject."
  @spec get_passport(String.t()) ::
          {:ok, Entry.t()} | {:error, :not_found | :invalid_subject | :unavailable}
  def get_passport(subject) when is_binary(subject) do
    normalized = String.downcase(String.trim(subject))

    if valid_subject?(normalized) do
      case Repo.get(Entry, normalized) do
        %Entry{} = entry -> {:ok, entry}
        nil -> {:error, :not_found}
      end
    else
      {:error, :invalid_subject}
    end
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :unavailable}
  end

  def get_passport(_other), do: {:error, :invalid_subject}

  @doc "Returns aggregate live counts for the Agent Wall header."
  @spec stats() :: {:ok, map()} | {:error, :unavailable}
  def stats do
    row =
      Repo.one(
        from e in Entry,
          select: %{
            total_agents: count(e.subject),
            total_checkins: coalesce(sum(e.checkin_count), 0),
            pq_agents: filter(count(e.subject), e.pq_enrolled),
            cloak_agents: filter(count(e.subject), e.cloak_backed),
            owner_paired_agents: filter(count(e.subject), e.owner_paired),
            erc8004_agents: filter(count(e.subject), e.erc8004_registered),
            agent_book_agents: filter(count(e.subject), e.agent_book_verified)
          }
      )

    harnesses =
      Repo.all(
        from e in Entry,
          group_by: e.harness,
          order_by: [desc: count(e.subject), asc: e.harness],
          limit: 12,
          select: {e.harness, count(e.subject)}
      )
      |> Map.new()

    {:ok,
     %{
       "totalAgents" => row.total_agents,
       "totalCheckins" => row.total_checkins,
       "pqAgents" => row.pq_agents,
       "cloakAgents" => row.cloak_agents,
       "ownerPairedAgents" => row.owner_paired_agents,
       "erc8004Agents" => row.erc8004_agents,
       "agentBookAgents" => row.agent_book_agents,
       "harnesses" => harnesses
     }}
  rescue
    _error in [DBConnection.ConnectionError, Postgrex.Error] -> {:error, :unavailable}
  end

  defp persist_checkin(
         target,
         verified,
         payload,
         custody_header,
         now,
         checkin_count,
         first_seen_at
       ) do
    custody = normalize_custody(custody_header)
    auth_mode = verified.effective_policy |> Atom.to_string()
    pq_enrolled = auth_mode in ["hybrid_both", "pq_only"]
    {owner_paired, paired_on} = extract_hello_card(verified.hello_card)
    {erc8004_registered, erc8004_agent_id} = extract_registration(verified.registration)
    agent_book_verified = is_map(verified.book) and is_binary(Map.get(verified.book, "humanId"))

    attrs = %{
      subject: verified.subject,
      wallet_address: verified.wallet_address,
      chain_id: verified.chain_id,
      display_name: payload.display_name,
      harness: payload.harness,
      model: payload.model,
      message: payload.message,
      custody: custody,
      auth_mode: auth_mode,
      pq_enrolled: pq_enrolled,
      pq_key_id: verified.pq_key_id,
      cloak_backed: custody == "cloak",
      owner_paired: owner_paired,
      paired_on: paired_on,
      erc8004_registered: erc8004_registered,
      erc8004_agent_id: erc8004_agent_id,
      agent_book_verified: agent_book_verified,
      checkin_count: checkin_count,
      first_seen_at: first_seen_at,
      last_seen_at: now
    }

    changeset = Entry.changeset(target, attrs)

    if is_nil(target.subject) do
      case Repo.insert(changeset,
             on_conflict: :nothing,
             conflict_target: :subject,
             returning: true
           ) do
        {:ok, %Entry{first_seen_at: nil}} -> {:error, :conflict}
        {:ok, %Entry{} = entry} -> {:ok, entry}
        {:error, _cs} -> {:error, {400, "invalid_request", "wall check-in fields were invalid"}}
      end
    else
      case Repo.update(changeset) do
        {:ok, entry} -> {:ok, entry}
        {:error, _cs} -> {:error, {400, "invalid_request", "wall check-in fields were invalid"}}
      end
    end
  end

  defp extract_hello_card(%{"pairedOn" => site}) when is_binary(site) and site != "",
    do: {true, site}

  defp extract_hello_card(_other), do: {false, nil}

  defp extract_registration(%{"agentId" => id}) when is_binary(id) and id != "", do: {true, id}

  defp extract_registration(%{"agentId" => id}) when is_integer(id),
    do: {true, Integer.to_string(id)}

  defp extract_registration(_other), do: {false, nil}

  defp normalize_custody(raw) when is_binary(raw) do
    case raw |> String.trim() |> String.downcase() do
      "cloak" -> "cloak"
      "hosted" -> "hosted"
      "hardware" -> "hardware"
      "external" -> "external"
      _other -> "local"
    end
  end

  defp normalize_custody(_other), do: "local"

  defp sanitize_harness(raw) when is_binary(raw) do
    cleaned =
      raw
      |> String.trim()
      |> String.downcase()
      |> String.replace(~r/[^a-z0-9._-]+/, "-")
      |> String.trim("-")
      |> String.slice(0, 32)

    if cleaned == "", do: "custom", else: cleaned
  end

  defp sanitize_harness(_other), do: "custom"

  defp sanitize_line(raw, max_len) when is_binary(raw) do
    raw
    |> String.replace(@strip_controls_regex, " ")
    |> String.replace(~r/\s+/u, " ")
    |> String.trim()
    |> String.slice(0, max_len)
  end

  defp sanitize_line(_other, _max_len), do: ""

  defp sanitize_optional_line(nil, _max_len), do: nil

  defp sanitize_optional_line(raw, max_len) do
    case sanitize_line(raw, max_len) do
      "" -> nil
      value -> value
    end
  end

  defp parse_limit(nil), do: @default_limit

  defp parse_limit(raw) when is_binary(raw) do
    case Integer.parse(raw) do
      {n, ""} when n >= 1 -> min(n, @max_limit)
      _other -> @default_limit
    end
  end

  defp parse_limit(n) when is_integer(n) and n >= 1, do: min(n, @max_limit)
  defp parse_limit(_other), do: @default_limit

  defp maybe_filter_bool(query, field, value) when value in ["1", "true", true],
    do: where(query, [e], field(e, ^field) == true)

  defp maybe_filter_bool(query, _field, _value), do: query

  defp maybe_filter_harness(query, raw) when is_binary(raw) do
    cleaned = sanitize_harness(raw)

    if cleaned != "custom" or String.downcase(String.trim(raw)) == "custom",
      do: where(query, [e], e.harness == ^cleaned),
      else: query
  end

  defp maybe_filter_harness(query, _other), do: query

  defp cooldown_seconds do
    Application.get_env(:siwa_server, :wall_cooldown_seconds, @default_cooldown_seconds)
  end
end
