defmodule JidoService.Application do
  @moduledoc false

  use Application

  @impl true
  def start(_type, _args) do
    # The ETS table of live harness sessions must outlive a request: a table
    # created inside a Bandit request process dies with it, which made every
    # turn build a new session and replay the conversation.
    JidoService.HarnessSession.init_table()

    children = [
      JidoService.Memory.Repo,
      JidoService.Jido,
      {Arbor.MCP.Server.Runtime,
       name: JidoService.MCPRuntime,
       transport: :mounted_http,
       handler: JidoService.MCP.Server,
       handler_args: [],
       request_timeout_ms: 10_000,
       services: [replay_cache: []]},
      {Bandit,
       plug: JidoService.Router,
       scheme: :http,
       port: Application.get_env(:jido_service, :port, 4801),
       ip: {0, 0, 0, 0}}
    ]

    with {:ok, pid} <- Supervisor.start_link(children, strategy: :one_for_one, name: JidoService.Supervisor) do
      migrate()
      {:ok, pid}
    end
  end

  defp migrate do
    path = Path.join(:code.priv_dir(:jido_service), "repo/migrations")

    Ecto.Migrator.with_repo(JidoService.Memory.Repo, fn repo ->
      Ecto.Migrator.run(repo, path, :up, all: true)
    end)
  rescue
    e -> IO.puts("[jido_service] migrations skipped: #{Exception.message(e)}")
  end
end
