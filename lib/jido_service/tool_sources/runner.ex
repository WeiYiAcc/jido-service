defmodule JidoService.ToolSources.Runner do
  @moduledoc """
  把「编程 runner」抽象成一个工具：pi / codex / claude 走同一套调用。

  控制面（Jido）只认识 `run_coding_task`，由 `Jido.Harness` 决定真正拉起哪个 CLI。
  新增 runner 只需在 @runners 里加一行。
  """

  @behaviour Jido.AI.ToolSource

  @default_workspace "/home/weiyiacc/workspace"
  @default_runner "pi"
  @default_timeout 300_000

  @runners %{"pi" => :pi, "codex" => :codex, "claude" => :claude}

  @impl true
  def list_tools(_config, _context) do
    {:ok,
     [
       %{
         name: "run_coding_task",
         description:
           "把一段编程任务交给本地 coding agent CLI 执行（默认 pi）。" <>
             "该 CLI 能读写文件、跑 shell、搜索代码，最后返回结论。",
         parameter_schema: %{
           "type" => "object",
           "properties" => %{
             "task" => %{
               "type" => "string",
               "description" => "自包含的任务描述：要做什么、验收标准是什么。"
             },
             "runner" => %{
               "type" => "string",
               "enum" => Map.keys(@runners),
               "description" => "用哪个 CLI，默认 #{@default_runner}。"
             },
             "cwd" => %{
               "type" => "string",
               "description" => "工作目录，默认用配置里的 workspace。"
             }
           },
           "required" => ["task"]
         }
       }
     ]}
  end

  @impl true
  def run_tool(%{name: "run_coding_task", arguments: arguments}, config, _context) do
    config = normalize_config(config)

    with {:ok, task} <- fetch_string(arguments, "task"),
         {:ok, runner} <- fetch_runner(arguments, config) do
      cwd = fetch_string!(arguments, "cwd") || config.workspace
      timeout = config.timeout_ms

      File.mkdir_p!(cwd)

      IO.puts(
        "[Runner] #{runner} in #{cwd} (#{timeout}ms): #{String.slice(task, 0, 120)}"
      )

      execute(runner, task, cwd, timeout)
    end
  end

  def run_tool(%{name: name}, _config, _context), do: {:error, {:unknown_tool, name}}

  defp execute(runner, task, cwd, timeout) do
    pack = JidoService.Memory.TaskPack.write(cwd, task)

    prompt = """
    你是执行器，不继承任何历史会话。先完整读取 #{pack}，按其中的「任务」「仓库规则」「回执要求」执行。
    记忆只是参考，与当前代码冲突时以代码为准。
    """

    result =
      Jido.Harness.run(runner, prompt,
        cwd: cwd,
        runtime_timeout_ms: timeout,
        await_timeout: timeout + 30_000
      )

    case result do
      {:ok, %{status: :completed, text: text}} ->
        harvest = JidoService.Memory.TaskPack.harvest(text, task)

        {:ok,
         %{
           output: blank_to(text, "runner completed with no text."),
           report: harvest.report,
           remembered: harvest.remembered
         }}

      {:ok, %{status: status, text: text}} ->
        harvest = JidoService.Memory.TaskPack.harvest(text, task)

        {:ok,
         %{
           output: "runner finished with status #{inspect(status)}. #{blank_to(text, "")}",
           report: harvest.report,
           remembered: harvest.remembered
         }}

      {:error, reason} ->
        {:ok, %{output: "runner failed: #{reason_string(reason)}"}}
    end
  rescue
    e -> {:ok, %{output: "runner error: #{Exception.message(e) |> String.slice(0, 400)}"}}
  end

  defp normalize_config(config) when is_map(config) do
    %{
      workspace: Map.get(config, :workspace) || @default_workspace,
      timeout_ms: Map.get(config, :timeout_ms) || @default_timeout,
      default_runner: to_string(Map.get(config, :default_runner) || @default_runner),
      enabled: Map.get(config, :enabled) || Map.keys(@runners)
    }
  end

  defp normalize_config(_config), do: normalize_config(%{})

  defp fetch_runner(arguments, config) do
    runner = to_string(fetch_string!(arguments, "runner") || config.default_runner)

    cond do
      not Map.has_key?(@runners, runner) ->
        {:error, {:unknown_runner, runner, Map.keys(@runners)}}

      runner in config.enabled ->
        {:ok, Map.fetch!(@runners, runner)}

      true ->
        {:error, {:runner_disabled, runner}}
    end
  end

  defp fetch_string(arguments, key) do
    case fetch_string!(arguments, key) do
      value when is_binary(value) and value != "" -> {:ok, value}
      _ -> {:error, {:missing_argument, key}}
    end
  end

  defp fetch_string!(arguments, key) do
    case Map.get(arguments, key) do
      v when is_binary(v) -> String.trim(v)
      nil -> nil
      v -> v |> to_string() |> String.trim()
    end
  end

  defp reason_string(reason) do
    inspect(reason, limit: 20, printable_limit: 600) |> String.slice(0, 600)
  end

  defp blank_to(nil, default), do: default
  defp blank_to("", default), do: default
  defp blank_to(text, _default) when is_binary(text), do: text
  defp blank_to(other, _default), do: inspect(other, limit: 10)
end
