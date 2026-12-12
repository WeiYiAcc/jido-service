defmodule JidoService.Jido do
  @moduledoc "Host-owned Jido instance for the standalone service."

  use Jido,
    otp_app: :jido_service,
    namespace: "jido-service/v1"
end
