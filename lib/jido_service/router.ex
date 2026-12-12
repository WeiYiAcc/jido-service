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

  alias Jido.Agent.Directive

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

        {agent, persisted_rev} =
          case load_agent(conversation) do
            {:ok, agent, rev} -> {agent, rev}
            _ -> {JidoService.CodingAgent.instantiate!(id: conversation), 0}
          end

        request = JidoService.CodingAgent.request_signal!(%{input: task, model: runner})
        context = %{jido_ai_inference_client: JidoService.InferenceClient.CLI}

        case JidoService.CodingAgent.cmd(agent, request, context: context) do
          {:ok, updated, directives} ->
            saved = save_agent(updated, persisted_rev)
            reply = reply_of(directives)
            data = if reply, do: reply.data, else: %{}

            json(conn, 200, %{
              ok: data[:status] == :completed,
              status: data[:status],
              output: data[:output],
              backend: runner,
              conversation: conversation,
              session_id: data[:session_id] || (agent.state.session && agent.state.session.id),
              thread_rev: data[:thread_rev],
              session_entries: length(data[:session_entries] || []),
              session_before: %{
                rev: entry_rev(agent),
                entries: entry_count(agent)
              },
              session_after: %{
                rev: entry_rev(updated),
                entries: entry_count(updated)
              },
              saved: inspect(saved)
            })

          {:error, reason} ->
            json(conn, 500, %{ok: false, error: inspect(reason)})
        end

      _ ->
        json(conn, 400, %{ok: false, error: "task is required"})
    end
  rescue
    e -> json(conn, 500, %{ok: false, error: Exception.message(e)})
  end

  defp entry_count(%{state: %{session: %{thread: %{entries: entries}}}}) when is_list(entries),
    do: length(entries)

  defp entry_count(%{state: %{session: %{thread: %{entries: entries}}}}) when is_map(entries),
    do: map_size(entries)
  defp entry_count(_), do: 0

  defp entry_rev(%{state: %{session: %{rev: rev}}}), do: rev
  defp entry_rev(_), do: nil

  defp reply_of(directives) do
    Enum.find_value(directives, fn
      %Directive.Reply{signal: signal} -> signal
      _ -> nil
    end)
  end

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
