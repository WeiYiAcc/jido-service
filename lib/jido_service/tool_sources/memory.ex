defmodule JidoService.ToolSources.Memory do
  @moduledoc """
  长期记忆，底层是 jido_memory 2.0 的 **Ash store**：
  资源 `JidoService.Memory.Record`（AshSqlite 数据层）+ AshJido 生成的动作。

  模型侧仍是两个工具：`memory_remember` / `memory_recall`。
  授权、租户与持久化都由 Ash 负责；调用必须带 `JidoService.Memory.context()`。
  """

  @behaviour Jido.AI.ToolSource

  alias JidoService.Memory
  alias Jido.Memory.Store.Ash, as: Store

  @default_limit 5
  @max_limit 50

  @impl true
  def list_tools(_config, _context) do
    {:ok,
     [
       %{
         name: "memory_remember",
         description: "把值得跨会话记住的事实、偏好或结论存进长期记忆。",
         parameter_schema: %{
           "type" => "object",
           "properties" => %{
             "summary" => %{"type" => "string", "description" => "一句自包含的话。"}
           },
           "required" => ["summary"]
         }
       },
       %{
         name: "memory_recall",
         description: "从长期记忆里按关键词找以前的结论；不传 query 时返回最近的几条。",
         parameter_schema: %{
           "type" => "object",
           "properties" => %{
             "query" => %{"type" => "string", "description" => "关键词，子串匹配。"},
             "limit" => %{"type" => "integer", "description" => "条数，默认 5。"}
           }
         }
       }
     ]}
  end

  @impl true
  def run_tool(%{name: "memory_remember", arguments: arguments}, _config, _context) do
    with {:ok, summary} <- fetch_string(arguments, "summary") do
      record = %{
        key: "fact:" <> Integer.to_string(:erlang.phash2({Memory.tenant(), summary})),
        value: %{summary: summary},
        source_signal_id: "assembly:" <> Integer.to_string(System.system_time(:microsecond))
      }

      case Store.put(Memory.binding(), Memory.collection(), record, Memory.context()) do
        {:ok, _entry} -> {:ok, %{stored: true, tenant: Memory.tenant()}}
        {:error, reason} -> {:ok, %{stored: false, error: inspect(reason)}}
      end
    end
  rescue
    e -> {:ok, %{stored: false, error: Exception.message(e) |> String.slice(0, 300)}}
  end

  def run_tool(%{name: "memory_recall", arguments: arguments}, _config, _context) do
    query = fetch_string!(arguments, "query")
    limit = clamp_limit(fetch_integer(arguments, "limit"))

    hits = recall(query, limit)
    {:ok, %{tenant: Memory.tenant(), query: query, count: length(hits), memories: hits}}
  rescue
    e -> {:ok, %{count: 0, memories: [], error: Exception.message(e) |> String.slice(0, 300)}}
  end

  def run_tool(%{name: name}, _config, _context), do: {:error, {:unknown_tool, name}}

  @doc "写入一条记忆（TaskPack 回收 pi 回报时用）。"
  def remember(summary) when is_binary(summary) do
    record = %{
      key: "fact:" <> Integer.to_string(:erlang.phash2({Memory.tenant(), summary})),
      value: %{summary: summary},
      source_signal_id: "taskpack:" <> Integer.to_string(System.system_time(:microsecond))
    }

    case Store.put(Memory.binding(), Memory.collection(), record, Memory.context()) do
      {:ok, _entry} -> :ok
      other -> other
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc "给 prompt 注入用：最近的几条记忆。"
  def recent(limit \\ @default_limit), do: recall(nil, clamp_limit(limit))

  defp recall(nil, limit) do
    case Store.recall(Memory.binding(), Memory.collection(), %{}, limit, Memory.context()) do
      {:ok, entries} -> entries |> summaries() |> Enum.take(limit)
      {:error, reason} -> log_error(reason)
    end
  end

  defp recall(query, limit) do
    case Store.recall(Memory.binding(), Memory.collection(), %{}, @max_limit, Memory.context()) do
      {:ok, entries} ->
        entries |> summaries() |> Enum.filter(&String.contains?(&1, query)) |> Enum.take(limit)

      {:error, reason} ->
        log_error(reason)
    end
  end

  defp log_error(reason) do
    IO.puts("[Memory] recall failed: #{inspect(reason)}")
    []
  end

  defp summaries(entries) do
    entries
    |> Enum.map(fn entry ->
      value = entry.value
      Map.get(value, :summary) || Map.get(value, "summary")
    end)
    |> Enum.filter(&is_binary/1)
  end

  defp clamp_limit(nil), do: @default_limit
  defp clamp_limit(value) when is_integer(value), do: value |> max(1) |> min(@max_limit)

  defp fetch_string(arguments, key) do
    case fetch_string!(arguments, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, {:missing_argument, key}}
    end
  end

  defp fetch_string!(arguments, key) do
    case Map.get(arguments, key) do
      value when is_binary(value) -> value |> String.trim() |> blank_to_nil()
      nil -> nil
      value -> value |> to_string() |> String.trim() |> blank_to_nil()
    end
  end

  defp fetch_integer(arguments, key) do
    case Map.get(arguments, key) do
      value when is_integer(value) -> value
      value when is_binary(value) ->
        case Integer.parse(String.trim(value)) do
          {int, _} -> int
          :error -> nil
        end

      _ -> nil
    end
  end

  defp blank_to_nil(""), do: nil
  defp blank_to_nil(value), do: value
end
