defmodule JidoService.Memory.Repo do
  @moduledoc "AshSqlite 仓库：记忆记录落在这个库。"
  use AshSqlite.Repo, otp_app: :jido_service

  @impl true
  def min_sqlite_version, do: "3.35.0"
end
