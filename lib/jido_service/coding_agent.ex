defmodule JidoService.CodingAgent do
  @moduledoc """
  对话容器：Session / Thread 归 Jido 管，是对话的权威记录。

  执行不走本模块的 ReAct 循环，而走 `JidoService.HarnessSession`
  （`Jido.Harness.Session` 的 start/send_message/await），因为 pi/codex 是带工具
  循环的 agent 运行时，不是一次模型调用。详见该模块的 moduledoc。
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
