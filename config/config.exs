import Config

# Ash 需要知道字符串长度怎么数
config :ash, default_string_length_count: :codepoints

# 记忆库（AshSqlite）
config :jido_service, ecto_repos: [JidoService.Memory.Repo]

config :jido_service, JidoService.Memory.Repo,
  database: "data/jido_service_memory.sqlite3",
  pool_size: 5

config :jido_service, ash_domains: [JidoService.Memory.Domain]

config :ash, :ash_domains, [JidoService.Memory.Domain]

# HTTP
config :jido_service, port: 4801

# 编程工作区与超时
config :jido_service,
  workspace: System.get_env("CODING_WORKSPACE", "/home/weiyiacc/assembly-workspace"),
  runner_timeout_ms: 300_000
