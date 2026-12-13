defmodule JidoService.HarnessSession do
  @moduledoc """
  Execution channel for one conversation: `Jido.Harness.Session`, not `Jido.AI.InferenceClient`.

  Why the layer changed: `Jido.AI.InferenceClient` is a *single model call* surface
  (its 24 callbacks include image, video, OCR, transcribe and embed). Driving an
  agent runtime such as pi or codex through it forces the caller to flatten the
  whole history into one prompt and to hand back exactly one `ReqLLM.Response`,
  so tool calls, usage and thinking are lost at the boundary.

  The harness session layer is the peer of an agent runtime:

    * `Session.start/3`          opens a provider session, optionally resuming with
                                 a `provider_session_id` (the pi adapter sets
                                 `resume?: true`)
    * `Session.send_message/2`   submits one turn and returns a stable turn id
    * `Session.await/3`          waits for that turn and returns a `TurnResult`
                                 carrying `text`, `usage` and the normalized
                                 `events` (`:tool_call`, `:usage`, ...)
    * `Session.stream/2`, `replay/2` page the journal kept under
                                 `~/.cache/jido_harness/session/<id>`

  Division of labour:

    * the harness session runs the turn and holds provider-side context while
      the turn loop is warm; after a restart the context is rebuilt by seeding
      the Thread transcript, because resuming through `provider_session_id`
      replays the earlier assistant messages into the next answer
    * the Jido Thread is the durable record (`Projection.append` for messages,
      `Projection.observe` for tool/usage observations)
    * this module maps a conversation key to (provider, resume token, session)
  """

  alias Jido.Harness.Session

  @table :jido_service_harness_sessions
  @sidecar_dir "data/harness"
  @providers %{"pi" => :pi, "codex" => :codex, "claude" => :claude}
  @live_states [:starting, :idle, :running, :awaiting_approval]

  @doc "Maps a runner name to a harness provider atom."
  def provider(name), do: Map.get(@providers, to_string(name || "pi"), :pi)

  @doc "Absolute path of the sidecar holding this conversation's resume token."
  def sidecar_path(key), do: Path.join([File.cwd!(), @sidecar_dir, "#{key}.json"])

  @doc "Provider recorded for this conversation, or nil."
  def stored_provider(key), do: read_sidecar(key)["provider"]

  @doc """
  Provider session id of the last turn, for auditing only.

  It is NOT a resume token: a session resumed with it replays the earlier
  assistant text into the next answer.
  """
  def stored_token(key), do: read_sidecar(key)["last_provider_session_id"]

  @doc """
  Runs one turn and returns its `TurnResult`.

  A cached session that died or is busy is dropped and the turn is retried once
  against a fresh session, which resumes through the stored token when the
  provider still matches.
  """
  def turn(key, provider_name, task, opts \\ []) do
    provider = provider(provider_name)

    case do_turn(key, provider, task, opts) do
      {:ok, turn} ->
        {:ok, turn}

      {:error, reason} = error ->
        IO.puts("[HarnessSession] #{key}: #{inspect(reason)}; retrying with a fresh session")
        drop(key)

        case do_turn(key, provider, task, opts) do
          {:ok, turn} -> {:ok, turn}
          _ -> error
        end
    end
  end

  @doc "Closes and forgets the live session of a conversation."
  def drop(key) do
    ensure_table()

    case :ets.lookup(@table, key) do
      [{^key, %{session_id: sid}}] ->
        _ = Session.close(sid)
        :ets.delete(@table, key)
        :ok

      _ ->
        :ok
    end
  end

  defp do_turn(key, provider, task, opts) do
    timeout = Keyword.get(opts, :timeout, 300_000)

    with {:ok, sid, origin} <- ensure_session(key, provider, opts),
         :ok <- seed(sid, origin, opts, timeout),
         {:ok, turn_id} <- Session.send_message(sid, task),
         {:ok, turn} <- Session.await(sid, turn_id, timeout) do
      # Audit only. Never feed provider_session_id back into Session.start as a
      # resume token: pi replays every earlier assistant message into the next
      # turn, so output accumulates (measured: "ok42714271ok4271"). Cold starts
      # seed the transcript instead.
      write_sidecar(key, %{
        "provider" => to_string(provider),
        "last_provider_session_id" => turn.provider_session_id,
        "harness_session_id" => sid,
        "updated_at" => DateTime.utc_now() |> DateTime.to_iso8601()
      })

      {:ok, turn}
    end
  end

  # A fresh session has no context. Rather than resume with provider_session_id
  # (pi replays the earlier assistant text into the next answer, so output
  # accumulated: "ok" -> "ok4271" -> "ok42714271ok4271"), the caller hands us
  # the Thread transcript and we play it as one throwaway turn.
  defp seed(_sid, :reused, _opts, _timeout), do: :ok

  defp seed(sid, :fresh, opts, timeout) do
    case Keyword.get(opts, :seed) do
      text when is_binary(text) and text != "" ->
        with {:ok, turn_id} <- Session.send_message(sid, text),
             {:ok, _turn} <- Session.await(sid, turn_id, timeout) do
          :ok
        end

      _ ->
        :ok
    end
  end

  defp ensure_session(key, provider, opts) do
    ensure_table()

    case :ets.lookup(@table, key) do
      [{^key, %{session_id: sid, provider: ^provider}}] ->
        info = Session.info(sid)
        state = case info do
          {:ok, %{state: s}} -> s
          other -> {:info, other}
        end
        IO.puts("[HarnessSession] #{key}: cached #{sid} state=#{inspect(state)}")

        case info do
          {:ok, %{state: state}} when state in @live_states -> {:ok, sid, :reused}
          _ -> start_session(key, provider, opts)
        end

      other ->
        IO.puts("[HarnessSession] #{key}: no cached session (#{inspect(other)})")
        start_session(key, provider, opts)
    end
  end

  defp start_session(key, provider, opts) do
    timeout = Keyword.get(opts, :timeout, 300_000)
    stored = read_sidecar(key)

    _ = stored

    request =
      %{
        cwd: Keyword.fetch!(opts, :cwd),
        turn_runtime_timeout_ms: timeout,
        turn_idle_timeout_ms: timeout
      }
      |> put_unless_nil(:model, Keyword.get(opts, :model))
      |> put_unless_nil(:system_prompt, Keyword.get(opts, :system_prompt))

    case Session.start(provider, request) do
      {:ok, sid} ->
        :ets.insert(@table, {key, %{session_id: sid, provider: provider}})
        {:ok, sid, :fresh}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp read_sidecar(key) do
    with {:ok, body} <- File.read(sidecar_path(key)),
         {:ok, map} when is_map(map) <- Jason.decode(body) do
      map
    else
      _ -> %{}
    end
  end

  defp write_sidecar(key, map) do
    path = sidecar_path(key)
    File.mkdir_p!(Path.dirname(path))
    File.write(path, Jason.encode!(map, pretty: true))
  end

  @doc "Creates the live-session table; owned by the caller, so call it from Application.start/2."
  def init_table, do: do_ensure_table()

  defp ensure_table, do: do_ensure_table()

  defp do_ensure_table do
    case :ets.whereis(@table) do
      :undefined -> :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
      _ -> @table
    end
  rescue
    ArgumentError -> @table
  end

  defp put_unless_nil(map, _key, nil), do: map
  defp put_unless_nil(map, key, value), do: Map.put(map, key, value)
end
