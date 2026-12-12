defmodule JidoService.Memory.TaskPack do
  @moduledoc """
  Jido（长期记忆持有者）与 pi（无状态执行器）之间的两个边界：

  * `write/3` —— 跑前把「任务 + 相关记忆 + 仓库规则 + 回执格式」写成一个文件，pi 只看它；
  * `harvest/2` —— 跑后从 pi 的最终答复里抽出 REPORT 块，把值得记的写回 Jido 的长期记忆。

  内层 pi 不继承任何会话，也不依赖自己的记忆；这样记忆只有一份（Jido 的 Ash store）。
  """

  alias JidoService.ToolSources.Memory

  @dir ".jido"
  @pack_file "taskpack.md"
  @report_header "## REPORT"

  @doc "把任务包写到 cwd/.jido/taskpack.md，返回绝对路径。"
  def write(cwd, task, opts \\ []) do
    File.mkdir_p!(Path.join(cwd, @dir))
    path = Path.join([cwd, @dir, @pack_file])
    memories = Memory.recent(Keyword.get(opts, :memory_limit, 8)) |> Enum.take(8)
    history_block = Keyword.get(opts, :history) || "_（这是该会话的第一轮）_"

    File.write!(path, """
    # 任务包（由 Jido 生成）

    你是无状态执行器：不继承历史会话，所有背景都在这个文件里。

    ## 任务
    #{task}

    ## 对话历史（来自 Jido Thread）
    #{history_block}

    ## 长期记忆（来自 Jido，可能过时；与当前代码冲突时以代码为准）
    #{memory_block(memories)}

    ## 仓库规则
    #{rules_block(cwd)}

    ## 回执要求（必须遵守）
    完成后，在最终答复最后附一个 REPORT 块，严格按这个格式：

    ```
    #{@report_header}
    status: done | blocked
    commit: <末端提交哈希，没有就 none>
    verify: <实际跑过的命令 → 退出码，没跑就 none>
    remember: <一条值得长期记住的事实，没有就 none，可多行>
    blocked: <status=blocked 时写卡在哪里，否则 none>
    ```
    """)

    path
  end

  @doc "从最终答复里抽 REPORT，并把 remember 行写回长期记忆。"
  def harvest(text, task) when is_binary(text) do
    case extract_report(text) do
      nil ->
        %{report: nil, remembered: []}

      report ->
        remembered = report |> remember_lines() |> Enum.map(&remember_one(&1, task)) |> Enum.reject(&is_nil/1)
        %{report: report, remembered: remembered}
    end
  rescue
    e -> %{report: nil, remembered: [], error: Exception.message(e)}
  end

  def harvest(_text, _task), do: %{report: nil, remembered: []}

  defp memory_block([]), do: "_（还没有记忆）_"
  defp memory_block(memories), do: Enum.map_join(memories, "\n", &("- " <> &1))

  defp rules_block(cwd) do
    ["AGENTS.md", "REVIEW.md", "TASKS.md"]
    |> Enum.filter(&File.regular?(Path.join(cwd, &1)))
    |> case do
      [] -> "_（仓库里没有 AGENTS.md / REVIEW.md / TASKS.md）_"
      files -> Enum.map_join(files, "\n", &("- `#{&1}`（先读再动手）"))
    end
  end

  defp extract_report(text) do
    case String.split(text, @report_header, parts: 2) do
      [_, rest] ->
        rest
        |> String.split("```")
        |> Enum.find("", &String.contains?(&1, "status:"))
        |> blank_to_nil()

      _ ->
        nil
    end
  end

  defp remember_lines(nil), do: []

  defp remember_lines(report) do
    report
    |> String.split("\n")
    |> Enum.flat_map(fn line ->
      case String.split(line, "remember:", parts: 2) do
        [_, value] -> [String.trim(value)]
        _ -> []
      end
    end)
    |> Enum.reject(&(&1 in ["", "none", "None", "NONE"]))
  end

  defp remember_one(summary, task) do
    case Memory.remember(summary <> "（来自任务：" <> String.slice(task, 0, 60) <> "）") do
      :ok -> summary
      _other -> nil
    end
  end

  defp blank_to_nil(value) when value in ["", nil], do: nil
  defp blank_to_nil(value), do: String.trim(value)
end
