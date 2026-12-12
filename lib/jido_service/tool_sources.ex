defmodule JidoService.ToolSources do
  @moduledoc """
  控制面的装配点：每个 agent 一轮对话注入哪些 ToolSource。

  默认顺序是：skill → memory → mcp → runner。
  用 `config :jido_service, :tool_sources, %{"agent:coder" => [:runner, :skills], "default" => [...]}`
  可以按 agent 覆盖；没有配置时用 @default_kinds。

  每个 source 只在环境具备时才注入（skill 目录不存在、mcp.json 不存在就不注入），
  避免一个缺失的资源把整轮 agent 调用拖垮。
  """

  alias JidoService.ToolSources.{Mcp, Memory, Runner}

  @default_kinds [:skills, :memory, :mcp, :runner]

  @doc "交给 Jido.AI.ToolSource 的 spec 列表。"
  def specs(agent_id) do
    agent_id
    |> kinds_for()
    |> Enum.flat_map(&spec(&1, agent_id))
  end

  @doc "当前注入的 source 名称，用于日志和 UI 展示。"
  def labels(agent_id) do
    agent_id
    |> kinds_for()
    |> Enum.map(&Atom.to_string/1)
  end

  defp kinds_for(agent_id) do
    case Application.get_env(:jido_service, :tool_sources) do
      %{} = by_agent when map_size(by_agent) > 0 ->
        Map.get(by_agent, agent_key(agent_id), Map.get(by_agent, "default", @default_kinds))

      _other ->
        @default_kinds
    end
  end

  defp spec(:runner, _agent_id), do: [{Runner, %{workspace: workspace(), default_runner: "pi"}}]
  defp spec(:memory, _agent_id), do: [{Memory, %{}}]
  defp spec(:mcp, _agent_id), do: mcp_specs()
  defp spec(:skills, _agent_id), do: skill_specs()
  defp spec(_other, _agent_id), do: []

  # 只把能解析的 skill 用符号链接汇到一个干净 root：
  # 一个坏的 SKILL.md（YAML 写错）不会拖垮整轮 agent 调用。
  defp skill_specs do
    case build_skill_mirror() do
      [] -> []
      _names -> [Jido.AI.Skill.source([mirror_root()])]
    end
  end

  defp build_skill_mirror do
    root = mirror_root()
    File.mkdir_p!(root)
    Enum.each(File.ls!(root) || [], &File.rm_rf(Path.join(root, &1)))

    names =
      for source_root <- skill_roots(), File.dir?(source_root),
          name <- Enum.sort(File.ls!(source_root) || []),
          skill_dir?(Path.join(source_root, name)),
          valid_skill?(Path.join(source_root, name)) do
        target = Path.join(root, name)

        unless File.exists?(target) do
          File.ln_s(Path.join(source_root, name), target)
        end

        name
      end

    Enum.uniq(names)
  rescue
    e ->
      IO.puts("[ToolSources] skill mirror failed: #{Exception.message(e)}")
      []
  end

  defp skill_dir?(path), do: File.dir?(path) and File.regular?(Path.join(path, "SKILL.md"))

  # 逐个 skill 验自己的 frontmatter：同一目录里一个坏文件不影响其它 skill。
  defp valid_skill?(dir) do
    path = Path.join(dir, "SKILL.md")

    with {:ok, body} <- File.read(path),
         [_, front, _] <- String.split(body, "---", parts: 3),
         {:ok, meta} <- YamlElixir.read_from_string(front),
         true <- is_map(meta) do
      true
    else
      _ ->
        IO.puts("[ToolSources] skip invalid skill: #{path}")
        false
    end
  end

  defp mirror_root do
    Path.join([System.user_home!(), ".local", "share", "jido_service", "skills"])
  end

  defp skill_roots do
    [
      Path.join(workspace(), ".agents/skills"),
      Path.join(System.user_home!(), ".agents/skills")
    ]
    |> Enum.uniq()
  end

  defp mcp_specs do
    path = System.get_env("ASSEMBLY_MCP_CONFIG") || Path.join(File.cwd!(), "config/mcp.json")
    if File.regular?(path), do: [{Mcp, %{config_path: path}}], else: []
  end

  defp agent_key(nil), do: "default"
  defp agent_key(id) when is_atom(id), do: Atom.to_string(id)
  defp agent_key(id), do: to_string(id)

  defp workspace, do: System.get_env("CODING_WORKSPACE", "/home/weiyiacc/workspace")

end
