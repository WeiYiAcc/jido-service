defmodule JidoService.Memory do
  @moduledoc """
  记忆的 Ash 绑定：四个 AshJido 生成的动作用作 `Jido.Memory.Store.Ash` 的 put/get/query/delete。

  `Jido.Memory.Store.Ash` 要求调用方带上 `%{ash: %{actor: ..., tenant: ...}}`，
  存储与授权都交给 Ash（资源 `JidoService.Memory.Record`，数据层 AshSqlite）。
  """

  alias JidoService.Memory.Domain.Jido, as: Actions

  @collection :facts
  @tenant "assembly"

  @doc "Jido.Memory.Store.Ash 的绑定（五个键，store 自己会校验）。"
  def binding do
    %{
      put: Actions.Remember,
      get: Actions.RecallOne,
      query: Actions.RecallMany,
      delete: Actions.Forget,
      filter_fields: [:summary]
    }
  end

  @doc "Ash 作用域：actor 固定为系统身份，tenant 固定为 assembly。"
  def context do
    %{ash: %{actor: %{id: "assembly-system", may_write: true}, tenant: @tenant}}
  end

  def collection, do: @collection
  def tenant, do: @tenant
end
