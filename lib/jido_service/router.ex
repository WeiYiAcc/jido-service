defmodule JidoService.Router do
  @moduledoc """
  HTTP surface，全部走 Jido 官方姿势：

    GET  /api/health
    POST /api/memory/remember  {summary}
    POST /api/memory/recall    {query?, limit?}
    POST /api/runner/run       {conversation, task, runner?}   # Jido Agent + Session
    GET  /api/conversation/:key                                # 会话审计
    ALL  /mcp                                                  # MCP streamable HTTP
  """

  use Plug.Router


  @namespace "coding"

  plug Plug.Parsers, parsers: [:json], pass: ["*/*"], json_decoder: Jason
  plug :match
  plug :dispatch

  get "/api/health" do
    json(conn, 200, %{ok: true, backend: "jido", version: "0.1.0"})
  end

  post "/api/memory/remember" do
    case conn.body_params do
      %{"summary" => summary} when is_binary(summary) and summary != "" ->
        case JidoService.ToolSources.Memory.remember(summary) do
          :ok -> json(conn, 200, %{ok: true, stored: true})
          other -> json(conn, 500, %{ok: false, error: inspect(other)})
        end

      _ -> json(conn, 400, %{ok: false, error: "summary is required"})
    end
  end

  post "/api/memory/recall" do
    params = conn.body_params
    limit = clamp_limit(params["limit"])

    memories =
      case params["query"] do
        q when is_binary(q) and q != "" ->
          JidoService.ToolSources.Memory.recent(50) |> Enum.filter(&String.contains?(&1, q)) |> Enum.take(limit)

        _ ->
          JidoService.ToolSources.Memory.recent(limit)
      end

    json(conn, 200, %{ok: true, count: length(memories), memories: memories})
  end

  post "/api/runner/run" do
    handle_run(conn)
  end

  get "/api/conversation/:key" do
    case load_agent(key) do
      {:ok, agent, _rev} ->
        messages =
          case agent.state.session do
            nil -> []
            session -> case Jido.AI.Thread.Projection.messages(session) do
              {:ok, m} -> m
              _ -> []
            end
          end

        json(conn, 200, %{
          ok: true, key: key,
          rev: entry_rev(agent), entries: entry_count(agent),
          count: length(messages), messages: messages
        })

      _ ->
        json(conn, 404, %{ok: false, error: "conversation not found"})
    end
  end

  defp handle_run(conn) do
    case conn.body_params do
      %{"task" => task} when is_binary(task) and task != "" ->
        conversation = conn.body_params["conversation"] || "default"
        runner = conn.body_params["runner"] || "pi"

        case locked(conversation, fn -> run_one_turn(conversation, runner, task) end) do
          {:ok, body} ->
            json(conn, 200, body)

          :busy ->
            json(conn, 409, %{ok: false, error: "conversation busy: another turn is running"})

          {:error, reason} ->
            json(conn, 500, %{ok: false, error: inspect(reason)})
        end

      _ ->
        json(conn, 400, %{ok: false, error: "task is required"})
    end
  rescue
    e -> json(conn, 500, %{ok: false, error: Exception.message(e)})
  end

  # One turn at a time per conversation. Two overlapping turns would read the
  # same revision (the second save loses) and both write to one harness session
  # (which answers :busy and would force a rebuild). Zero retries answers 409
  # instead of queueing: the caller learns immediately that the key is busy.
  defp locked(conversation, fun) do
    case :global.trans({{__MODULE__, conversation}, self()}, fun, [node()], 0) do
      :aborted -> :busy
      result -> result
    end
  end

  defp run_one_turn(conversation, runner, task) do
    {agent, persisted_rev} =
      case load_agent(conversation) do
        {:ok, agent, rev} -> {agent, rev}
        _ -> {JidoService.CodingAgent.instantiate!(id: conversation), 0}
      end

    session = agent.state.session || Jido.Session.new()

    case run_turn(conversation, runner, task, session) do
      {:ok, turn, session_after} ->
        updated = put_session(agent, session_after)
        saved = save_agent(updated, persisted_rev)

        {:ok,
         %{
           ok: turn.status == :completed,
           status: turn.status,
           output: turn.text,
           backend: runner,
           conversation: conversation,
           session_id: turn.session_id,
           provider_session_id: turn.provider_session_id,
           turn_id: turn.turn_id,
           usage: turn.usage,
           tool_calls: count_events(turn.events, :tool_call),
           events: length(turn.events),
           thread_rev: entry_rev(updated),
           session_entries: entry_count(updated),
           session_before: %{rev: entry_rev(agent), entries: entry_count(agent)},
           session_after: %{rev: entry_rev(updated), entries: entry_count(updated)},
           saved: inspect(saved)
         }}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # One turn = harness session runs it, Jido Thread records it.
  # History is NOT flattened into the prompt while the provider stays the same:
  # the session keeps its own context, and `provider_session_id` resumes it
  # after a restart. Only a backend switch seeds the transcript.
  defp run_turn(conversation, runner, task, session) do
    provider = JidoService.HarnessSession.provider(runner)
    stored = JidoService.HarnessSession.stored_provider(conversation)
    switching? = is_binary(stored) and stored != to_string(provider)

    # No :model here. The provider atom already picks pi/codex; :model is a
    # provider-side model id, and passing the runner name ("pi") made pi-acp
    # reject the configuration and exit at startup.
    opts = [
      cwd: Application.get_env(:jido_service, :workspace, "/home/weiyiacc/assembly-workspace"),
      timeout: Application.get_env(:jido_service, :runner_timeout_ms, 300_000)
    ]

    opts = Keyword.put(opts, :seed, seed_prompt(session, switching?))

    with {:ok, session} <-
           Jido.AI.Thread.Projection.append(session, ReqLLM.Context.user(task), refs(conversation)),
         {:ok, turn} <- JidoService.HarnessSession.turn(conversation, provider, task, opts),
         {:ok, session} <-
           Jido.AI.Thread.Projection.append(
             session,
             ReqLLM.Context.assistant(turn.text || ""),
             refs(conversation, turn)
           ) do
      {:ok, turn, observe_events(session, turn.events, refs(conversation, turn))}
    end
  end

  # Tool calls, results and usage stay in the Thread but outside prompts:
  # the projection feeds only :ai_message entries to the model.
  defp observe_events(session, events, refs) do
    kept = [:tool_call, :tool_result, :usage, :file_change, :plan_updated]

    Enum.reduce(events, session, fn event, acc ->
      if event.type in kept do
        Jido.AI.Thread.Projection.observe(
          acc,
          :harness_event,
          %{
            "type" => Atom.to_string(event.type),
            "sequence" => event.sequence,
            "payload" => event.payload
          },
          refs
        )
      else
        acc
      end
    end)
  end

  defp refs(conversation, turn \\ nil) do
    base = %{"conversation" => conversation, "channel" => "harness_session"}

    case turn do
      nil ->
        base

      turn ->
        Map.merge(base, %{
          "turn_id" => turn.turn_id,
          "provider_session_id" => turn.provider_session_id,
          "usage" => turn.usage,
          "tool_calls" => count_events(turn.events, :tool_call)
        })
    end
  end

  # Seeding text for a session that has no provider-side context yet: after a
  # restart, or when the backend changed. Empty when there is no history.
  defp seed_prompt(session, switching?) do
    case transcript(session) do
      "" ->
        ""

      text ->
        why = if switching?, do: "the backend changed", else: "the service restarted"
        """
        The conversation so far (reconstructed because #{why}). Read it as         history, then reply with exactly: ok. Do not run any tool or edit files.

        #{text}
        """
    end
  end

  defp transcript(session) do
    case Jido.AI.Thread.Projection.messages(session) do
      {:ok, messages} ->
        Enum.map_join(messages, "\n", fn message ->
          role = Map.get(message, :role) || Map.get(message, "role")
          content = Map.get(message, :content) || Map.get(message, "content")
          "#{role}: #{content_text(content)}"
        end)

      _ ->
        ""
    end
  end

  defp content_text(text) when is_binary(text), do: text

  defp content_text(parts) when is_list(parts) do
    Enum.map_join(parts, "", fn
      %{text: text} -> text
      %{"text" => text} -> text
      _ -> ""
    end)
  end

  defp content_text(_), do: ""

  defp count_events(events, type), do: Enum.count(events, &(&1.type == type))

  defp put_session(agent, session), do: %{agent | state: Map.put(agent.state, :session, session)}

  defp entry_count(%{state: %{session: %{thread: %{entries: entries}}}}) when is_list(entries),
    do: length(entries)

  defp entry_count(%{state: %{session: %{thread: %{entries: entries}}}}) when is_map(entries),
    do: map_size(entries)
  defp entry_count(_), do: 0

  defp entry_rev(%{state: %{session: %{rev: rev}}}), do: rev
  defp entry_rev(_), do: nil

  defp load_agent(key) do
    Jido.Persistence.load_agent_with_revision(store(), JidoService.CodingAgent, key, namespace: @namespace)
  rescue
    _ -> {:error, :load_failed}
  end

  defp save_agent(agent, revision) do
    case Jido.Persistence.save_agent(store(), agent,
           namespace: @namespace,
           revision: revision + 1,
           expected_revision: revision
         ) do
      :ok -> :ok
      {:ok, _} -> :ok
      other ->
        IO.puts("[Router] save_agent -> #{inspect(other)}")
        other
    end
  rescue
    e ->
      IO.puts("[Router] save_agent raised: #{Exception.message(e)}")
      {:error, Exception.message(e)}
  end

  defp store, do: {Jido.Persistence.File, path: Path.join(File.cwd!(), "data/jido_agents")}

  forward "/mcp", to: Arbor.MCP.HttpPlug, runtime: JidoService.MCPRuntime, path: "/mcp"

  match _ do
    send_resp(conn, 404, "not found")
  end

  defp clamp_limit(value) when is_integer(value), do: value |> max(1) |> min(50)

  defp clamp_limit(value) when is_binary(value) do
    case Integer.parse(value) do
      {int, _} -> int |> max(1) |> min(50)
      :error -> 5
    end
  end

  defp clamp_limit(_value), do: 5

  defp json(conn, status, body) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(body))
  end
end
