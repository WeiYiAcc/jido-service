defmodule JidoService.ToolSources.Mcp do
  @moduledoc """
  把外部 MCP server 的工具接成 Jido 的 ToolSource。

  协议层用 **arbor_mcp 2.0**（jido_connect v3 自己用的就是它），不再手写 stdio JSON-RPC。
  工具名统一为 `<server>__<tool>`，避免多个 server 重名；工具列表缓存 120s。

  配置默认读 `config/mcp.json`（也可用 ASSEMBLY_MCP_CONFIG 指路径）：

      {"mcpServers": {"echo": {"command": "node", "args": ["priv/mcp/echo_server.js"]}}}
  """

  @behaviour Jido.AI.ToolSource

  alias Arbor.MCP.Client

  @request_timeout 20_000
  @cache_ms 120_000

  @impl true
  def list_tools(config, _context) do
    config = normalize_config(config)

    tools =
      config.servers
      |> Enum.flat_map(fn {name, server} -> tools_for(name, server, config) end)

    {:ok, tools}
  end

  @impl true
  def run_tool(%{name: name, arguments: arguments}, config, _context) do
    config = normalize_config(config)

    with {:ok, {server_name, tool_name}} <- split_tool_name(name),
         {:ok, server} <- fetch_server(config, server_name) do
      call_tool(server_name, server, tool_name, arguments || %{}, config)
    end
  rescue
    e -> {:ok, %{error: "mcp error: #{Exception.message(e) |> String.slice(0, 300)}"}}
  end

  defp tools_for(server_name, server, config) do
    case cached_tools(server_name) do
      {:ok, tools} ->
        tools

      :miss ->
        case list_server_tools(server_name, server, config) do
          {:ok, tools} ->
            put_cache(server_name, tools)
            tools

          {:error, reason} ->
            IO.puts("[Mcp] #{server_name}: #{inspect(reason)}")
            []
        end
    end
  end

  defp list_server_tools(server_name, server, config) do
    with {:ok, client} <- connect(server, config) do
      try do
        with {:ok, result} <- Client.list_tools(client, format: :map, timeout: config.timeout_ms) do
          {:ok, Enum.map(tools_from(result), &definition(server_name, &1))}
        end
      after
        stop(client)
      end
    end
  end

  defp call_tool(server_name, server, tool_name, arguments, config) do
    with {:ok, client} <- connect(server, config) do
      try do
        with {:ok, result} <-
               Client.call_tool(client, tool_name, stringify_keys(arguments),
                 format: :map,
                 timeout: config.timeout_ms
               ) do
          {:ok, %{server: server_name, output: blank_to(text_of(result), inspect(result, limit: 20))}}
        end
      after
        stop(client)
      end
    end
  end

  defp connect(server, config) do
    Client.connect({:stdio, command: command_argv(server)}, timeout: config.timeout_ms)
  rescue
    e -> {:error, {:connect_failed, Exception.message(e)}}
  end

  defp stop(client) do
    Client.stop(client)
  rescue
    _ -> :ok
  catch
    _, _ -> :ok
  end

  defp command_argv(%{command: command, args: args}) when is_list(command) do
    command ++ List.wrap(args)
  end

  defp command_argv(%{command: command, args: args}) do
    [command | List.wrap(args)]
  end

  defp tools_from(%{tools: tools}) when is_list(tools), do: tools
  defp tools_from(%{"tools" => tools}) when is_list(tools), do: tools
  defp tools_from(list) when is_list(list), do: list
  defp tools_from(_other), do: []

  defp definition(server_name, tool) do
    name = Map.get(tool, :name) || Map.get(tool, "name") || "tool"
    description = Map.get(tool, :description) || Map.get(tool, "description") || ""
    schema = Map.get(tool, :inputSchema) || Map.get(tool, "inputSchema") || Map.get(tool, :input_schema)

    %{
      name: "#{server_name}__#{sanitize(name)}",
      description: "[MCP #{server_name}] " <> to_string(description),
      parameter_schema: parameter_schema(schema)
    }
  end

  defp text_of(%{content: content}), do: content_text(content)
  defp text_of(%{"content" => content}), do: content_text(content)
  defp text_of(other), do: inspect(other, limit: 20)

  defp content_text(content) when is_list(content) do
    content
    |> Enum.map(fn
      %{text: text} -> text
      %{"text" => text} -> text
      %{type: type} -> "<#{type} content>"
      %{"type" => type} -> "<#{type} content>"
      other -> inspect(other, limit: 5)
    end)
    |> Enum.join("\n")
  end

  defp content_text(other), do: inspect(other, limit: 20)

  defp split_tool_name(name) do
    case String.split(name, "__", parts: 2) do
      [server, tool] when server != "" and tool != "" -> {:ok, {server, tool}}
      _ -> {:error, {:bad_tool_name, name}}
    end
  end

  defp fetch_server(config, server_name) do
    case Map.fetch(config.servers, server_name) do
      {:ok, server} -> {:ok, server}
      :error -> {:error, {:unknown_server, server_name}}
    end
  end

  defp cached_tools(server_name) do
    case :persistent_term.get({__MODULE__, server_name}, nil) do
      %{expires_at: expires_at, tools: tools} ->
        if System.monotonic_time(:millisecond) < expires_at, do: {:ok, tools}, else: :miss

      _ ->
        :miss
    end
  end

  defp put_cache(server_name, tools) do
    expires_at = System.monotonic_time(:millisecond) + @cache_ms
    :persistent_term.put({__MODULE__, server_name}, %{expires_at: expires_at, tools: tools})
  end

  defp normalize_config(config) when is_map(config) do
    %{
      servers: Map.get(config, :servers) || load_servers(Map.get(config, :config_path)),
      timeout_ms: Map.get(config, :timeout_ms) || @request_timeout
    }
  end

  defp normalize_config(_config), do: normalize_config(%{})

  defp load_servers(path) do
    path = path || default_config_path()

    with true <- is_binary(path) and File.regular?(path),
         {:ok, body} <- File.read(path),
         {:ok, decoded} <- Jason.decode(body) do
      raw = Map.get(decoded, "mcpServers") || Map.get(decoded, "servers") || %{}

      raw
      |> Enum.reject(fn {_name, spec} -> Map.get(spec, "disabled", false) == true end)
      |> Enum.map(fn {name, spec} ->
        {name,
         %{command: Map.get(spec, "command"), args: Map.get(spec, "args", []), env: Map.get(spec, "env", %{})}}
      end)
      |> Enum.reject(fn {_name, server} -> is_nil(server.command) end)
      |> Map.new()
    else
      _ -> %{}
    end
  end

  defp default_config_path do
    System.get_env("ASSEMBLY_MCP_CONFIG") || Path.join(File.cwd!(), "config/mcp.json")
  end

  defp parameter_schema(schema) when is_map(schema) and map_size(schema) > 0, do: schema

  defp parameter_schema(_schema),
    do: %{"type" => "object", "properties" => %{}, "additionalProperties" => true}

  defp sanitize(name) do
    name |> to_string() |> String.replace(~r/[^A-Za-z0-9_]/, "_")
  end

  defp stringify_keys(value) when is_map(value) do
    Map.new(value, fn {key, val} -> {to_string(key), stringify_keys(val)} end)
  end

  defp stringify_keys(value) when is_list(value), do: Enum.map(value, &stringify_keys/1)
  defp stringify_keys(value), do: value

  defp blank_to("", default), do: default
  defp blank_to(nil, default), do: default
  defp blank_to(value, _default), do: value
end
