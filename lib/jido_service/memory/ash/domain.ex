defmodule JidoService.Memory.Domain do
  @moduledoc """
  Ash 域 + AshJido：把四个 Ash 动作暴露成 Jido Action，
  供 `Jido.Memory.Store.Ash` 的绑定使用。

  动作名故意不用 put/get/query/delete：Ash 域自己已经生成了同名的 read 接口，
  会和这里冲突（`def get/4 defaults conflicts with get/3`）。
  """

  use Ash.Domain, extensions: [AshJido]

  resources do
    resource JidoService.Memory.Record do
      define :remember, action: :put
      define :recall_one, action: :get, args: [:collection, :key]
      define :recall_many, action: :query, args: [:collection, :where, :limit]
      define :forget, action: :delete, args: [:collection, :key]
    end
  end

  jido do
    expose :remember
    expose :recall_one
    expose :recall_many
    expose :forget
  end
end
