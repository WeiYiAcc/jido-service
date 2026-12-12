defmodule JidoServiceTest do
  use ExUnit.Case
  doctest JidoService

  test "greets the world" do
    assert JidoService.hello() == :world
  end
end
