defmodule JidoService.CodingAgent do
  @moduledoc """
  标准 Jido AI Agent：对话、Session、Thread 全部由 Jido 管；
  “模型”由 `JidoService.InferenceClient.CLI` 提供（pi / codex / claude 可换）。
  """

  use Jido.AI.Agent, name: "coding_agent"

  ai do
    reasoning Jido.AI.Reasoning.ReAct do
      instructions """
      你是一个可替换后端驱动的编码助手。
      不需要调用工具：后端 CLI 会自己完成文件与命令操作，只需给出最终回答。
      """
    end
  end
end
