defmodule JidoService.Memory.Record do
  @moduledoc """
  Ash 资源：一条记忆记录（collection + key 唯一）。

  jido_memory 的 `Jido.Memory.Store.Ash` 要求四个 AshJido 生成的动作
  （put / get / query / delete），它们由 Domain 里的 expose 生成。
  """

  use Ash.Resource,
    domain: JidoService.Memory.Domain,
    data_layer: AshSqlite.DataLayer

  sqlite do
    table "memory_records"
    repo JidoService.Memory.Repo
  end

  attributes do
    uuid_primary_key :id
    attribute :collection, :string, allow_nil?: false, public?: true
    attribute :key, :string, allow_nil?: false, public?: true
    attribute :value, :map, allow_nil?: false, public?: true
    attribute :source_signal_id, :string, allow_nil?: false, public?: true
    create_timestamp :inserted_at
    update_timestamp :updated_at
  end

  identities do
    identity :unique_entry, [:collection, :key]
  end

  actions do
    create :put do
      accept [:collection, :key, :value, :source_signal_id]
      upsert? true
      upsert_identity :unique_entry
    end

    read :get do
      argument :collection, :string, allow_nil?: false
      argument :key, :string, allow_nil?: false
      filter expr(collection == ^arg(:collection) and key == ^arg(:key))
      get? true
    end

    read :query do
      argument :collection, :string, allow_nil?: false
      argument :where, :map, default: %{}
      argument :limit, :integer, default: 20
      filter expr(collection == ^arg(:collection))

      prepare fn query, _context ->
        where = Ash.Query.get_argument(query, :where) || %{}
        limit = Ash.Query.get_argument(query, :limit) || 20

        query
        |> Ash.Query.sort(updated_at: :desc)
        |> Ash.Query.limit(500)
        |> Ash.Query.after_action(fn _query, rows ->
          kept =
            rows
            |> Enum.filter(fn row ->
              value = row.value || %{}
              Enum.all?(where, fn {field, expected} -> Map.get(value, field) == expected end)
            end)
            |> Enum.take(limit)

          {:ok, kept}
        end)
      end
    end

    destroy :delete do
      argument :collection, :string, allow_nil?: false
      argument :key, :string, allow_nil?: false
      change filter(expr(collection == ^arg(:collection) and key == ^arg(:key)))
    end
  end
end
