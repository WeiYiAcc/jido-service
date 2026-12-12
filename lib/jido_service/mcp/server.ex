defmodule JidoService.MCP.Server do
  @moduledoc """
  Jido 的 MCP server，用 ArborMCP 官方 DSL 声明（不是裸 handler）。

  每个 tool 的 run 直接调对应的 Jido.Action，所以只要 AshJido 生成了动作，
  这里就不需要写业务逻辑。

    pi 接入：~/.pi/agent/mcp.json 里加
      {"jido": {"command": "mix", "args": ["jido.mcp"]}}
  """

  use Arbor.MCP.Server.Handler
  use Arbor.MCP.Server.DSL, name: "jido-service", version: "0.1.0"

  alias JidoService.Memory
  alias JidoService.Memory.Domain.Jido, as: Actions

  tool "memory_remember", "Write one fact into long-term memory (Ash resource memory_records)." do
    param :collection, :string, required: true
    param :key, :string, required: true
    param :value, :map, required: true

    run fn args, state ->
      args =
        Map.put_new(
          args,
          :source_signal_id,
          "mcp:" <> Integer.to_string(System.system_time(:microsecond))
        )

      call(Actions.Remember, args, state)
    end
  end

  tool "memory_recall", "Recall recent memories of one collection." do
    param :collection, :string, required: true
    param :limit, :integer

    run fn args, state -> call(Actions.RecallMany, args, state) end
  end

  tool "memory_recall_one", "Recall one memory by collection and key." do
    param :collection, :string, required: true
    param :key, :string, required: true

    run fn args, state -> call(Actions.RecallOne, args, state) end
  end

  tool "memory_forget", "Delete one memory by collection and key." do
    param :collection, :string, required: true
    param :key, :string, required: true

    run fn args, state -> call(Actions.Forget, args, state) end
  end

  @allowed [:collection, :key, :value, :source_signal_id, :where, :limit]

  # MCP 传进来的是字符串键，并附带 _meta / _request_id；Jido.Action 要求原子键且拒绝未知键。
  defp normalise(args) do
    args
    |> Map.drop(["_meta", "_request_id", :_meta, :_request_id])
    |> Map.new(fn {k, v} ->
      atom = Enum.find(@allowed, &(Atom.to_string(&1) == to_string(k)))
      if atom, do: {atom, v}, else: {k, v}
    end)
  end

  defp call(action, args, state) do
    case Jido.Exec.run(action, normalise(args), Memory.context()) do
      {:ok, %{result: result}} ->
        {:ok, %{content: [%{type: "text", text: inspect(result, pretty: true, limit: 50)}]}, state}

      {:ok, other} ->
        {:ok, %{content: [%{type: "text", text: inspect(other, limit: 20)}]}, state}

      {:error, reason} ->
        {:ok, %{content: [%{type: "text", text: inspect(reason)}], isError: true}, state}
    end
  end
end
