defmodule JidoService.MixProject do
  use Mix.Project

  def project do
    [
      app: :jido_service,
      version: "0.1.0",
      elixir: "~> 1.19",
      start_permanent: Mix.env() == :prod,
      deps: deps()
    ]
  end

  def application do
    [
      extra_applications: [:logger],
      mod: {JidoService.Application, []}
    ]
  end

  defp deps do
    [
      # Jido runtime (v3 beta: Action / Flow / AgentServer / AI in one repo)
      {:jido, github: "agentjido/jido", tag: "v3.0.0-beta.3", override: true},

      # Memory: jido_memory release/v3 (2.0.0) + Ash storage
      {:jido_memory, github: "agentjido/jido_memory",
       ref: "83927cdd0f34b3569843e99848fa40b20dab498b", override: true},

      {:ash, "~> 3.41"},
      {:ash_sqlite, "~> 0.3"},
      {:ash_jido, github: "agentjido/ash_jido",
       ref: "0de39b0c4560caea7647e785c753af39065bb082", override: true},

      # MCP over HTTP (client + server + transports)
      {:arbor_mcp, "== 2.0.0-rc.10"},

      # Drives pi / codex / claude CLIs
      # Pinned to the public repo: a local path dependency cannot be built on any
      # other machine, which made this service un-buildable from a clean clone.
      {:jido_harness, github: "agentjido/jido_harness",
       ref: "0126ee50a57431ea07a6459efa4968c09518a2f9", override: true},

      # HTTP
      {:bandit, "~> 1.5"},
      {:plug, "~> 1.16"},

      {:jason, "~> 1.4"},
      {:exqlite, "~> 0.43"},
      {:zoi, "~> 0.19.0", override: true}
    ]
  end
end
