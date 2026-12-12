defmodule JidoService.InferenceClient.CLI do
  @moduledoc """
  把 pi / codex / claude 当成“模型”接进 Jido：实现官方
  `Jido.AI.InferenceClient` 行为，`generate_text/3` 里调 `Jido.Harness.run/3`。

  这样 Jido 的 Session / Thread / Projection / Budget 全部照常工作，
  换后端 = 换 `model` 字符串（"pi" / "codex" / "claude"），对话不丢。
  """

  @behaviour Jido.AI.InferenceClient

  @backends %{"pi" => :pi, "codex" => :codex, "claude" => :claude}

  @impl true
  def generate_text(model, context, _opts) do
    backend = backend(model)
    prompt = render(context)
    timeout = Application.get_env(:jido_service, :runner_timeout_ms, 300_000)

    result =
      Jido.Harness.run(backend, prompt,
        cwd: Application.get_env(:jido_service, :workspace, "/home/weiyiacc/assembly-workspace"),
        runtime_timeout_ms: timeout,
        await_timeout: timeout + 30_000
      )

    case result do
      {:ok, %{status: :completed, text: text}} -> {:ok, response(model, context, clean_text(text))}
      {:ok, %{status: status, text: text}} ->
        {:ok, response(model, context, "(status #{inspect(status)}) #{clean_text(text)}")}
      {:error, reason} -> {:error, reason}
    end
  end

  @impl true
  def evaluation_models, do: []

  for {name, arity} <- Jido.AI.InferenceClient.behaviour_info(:callbacks),
      {name, arity} not in [generate_text: 3, evaluation_models: 0] do
    args = Macro.generate_arguments(arity, __MODULE__)

    @impl true
    def unquote(name)(unquote_splicing(args)), do: {:error, :not_supported}
  end

  # 外部 CLI 会往 stdout 混入升级提示等非模型输出，必须滤掉
  @noise_prefixes [
    "New version available:",
    "Update available:",
    "Run: `npm i -g",
    "Run: `npm install -g",
    "To update:",
    "Warning: Model metadata for",
    "Refusing to create helper binaries"
  ]

  defp clean_text(text) do
    text
    |> String.split("\n")
    |> Enum.reject(fn line ->
      trimmed = String.trim_leading(line)
      Enum.any?(@noise_prefixes, &String.starts_with?(trimmed, &1))
    end)
    |> Enum.join("\n")
    |> String.trim()
  end

  defp backend(model) do
    name = to_string(model || "pi")
    Map.get(@backends, name, :pi)
  end

  defp render(context) do
    messages = ReqLLM.Context.to_list(context)

    transcript =
      Enum.map_join(messages, "\n", fn m ->
        role = Map.get(m, :role)
        "#{role}: #{text_of(m)}"
      end)

    """
    你是被 Jido 调用的后端执行器（外部 CLI）。不要调用你自己的额外工具会话，直接基于下面这段对话给出最终回答。

    #{transcript}
    """
  end

  defp text_of(%{content: content}) when is_list(content) do
    Enum.map_join(content, "", fn
      %{text: t} -> t
      other -> inspect(other, limit: 3)
    end)
  end

  defp text_of(%{content: content}), do: to_string(content)
  defp text_of(_), do: ""

  defp response(model, context, text) do
    %ReqLLM.Response{
      id: "cli-#{System.unique_integer([:positive])}",
      model: to_string(model),
      context: context,
      message: ReqLLM.Context.assistant(text),
      finish_reason: :stop,
      usage: %{input_tokens: 0, output_tokens: 0}
    }
  end
end
