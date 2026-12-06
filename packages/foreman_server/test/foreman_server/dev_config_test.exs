defmodule ForemanServer.DevConfigTest do
  @moduledoc """
  `config/dev.exs` must not allow credential-less `/api` or `/mcp`: dev requires
  FOREMAN_API_OPERATOR_TOKEN (the server's operator token). `Config.Reader.read!/2`
  evaluates the real file for `:dev`, so a re-added `allow_insecure_local: true` fails here.
  """
  use ExUnit.Case, async: false

  @config_dir Path.expand("../../config", __DIR__)

  test "dev.exs keeps /api and /mcp closed without a token" do
    config = Config.Reader.read!(Path.join(@config_dir, "dev.exs"), env: :dev)
    server = Keyword.fetch!(config, :foreman_server)

    assert Keyword.fetch!(server, :api)[:allow_insecure_local] === false
    assert Keyword.fetch!(server, :mcp)[:allow_insecure_local] === false
    # The MCP write gate dev relies on is untouched.
    assert Keyword.fetch!(server, :mcp)[:allow_workflow_writes] === true
  end

  describe "runtime.exs" do
    setup do
      previous = System.get_env("FOREMAN_API_SEAT_TOKEN")
      previous_cli = System.get_env("FOREMAN_API_TOKEN")
      previous_operator = System.get_env("FOREMAN_API_OPERATOR_TOKEN")

      on_exit(fn ->
        if previous,
          do: System.put_env("FOREMAN_API_SEAT_TOKEN", previous),
          else: System.delete_env("FOREMAN_API_SEAT_TOKEN")

        if previous_operator,
          do: System.put_env("FOREMAN_API_OPERATOR_TOKEN", previous_operator),
          else: System.delete_env("FOREMAN_API_OPERATOR_TOKEN")

        if previous_cli,
          do: System.put_env("FOREMAN_API_TOKEN", previous_cli),
          else: System.delete_env("FOREMAN_API_TOKEN")
      end)
    end

    defp runtime_server_config do
      @config_dir
      |> Path.join("runtime.exs")
      |> Config.Reader.read!(env: :dev)
      |> Keyword.fetch!(:foreman_server)
    end

    test "FOREMAN_API_SEAT_TOKEN configures :api_seat_token" do
      System.put_env("FOREMAN_API_SEAT_TOKEN", "seat-from-env")

      assert runtime_server_config()[:api_seat_token] == "seat-from-env"
    end

    test "an unset or empty FOREMAN_API_SEAT_TOKEN leaves :api_seat_token unset" do
      System.delete_env("FOREMAN_API_SEAT_TOKEN")
      refute Keyword.has_key?(runtime_server_config(), :api_seat_token)

      System.put_env("FOREMAN_API_SEAT_TOKEN", "")
      refute Keyword.has_key?(runtime_server_config(), :api_seat_token)
    end

    test "FOREMAN_API_OPERATOR_TOKEN configures :api_bearer_token" do
      System.put_env("FOREMAN_API_OPERATOR_TOKEN", "operator-from-env")
      System.delete_env("FOREMAN_API_TOKEN")

      assert runtime_server_config()[:api_bearer_token] == "operator-from-env"
    end

    test "an unset or empty FOREMAN_API_OPERATOR_TOKEN leaves :api_bearer_token unset" do
      System.delete_env("FOREMAN_API_OPERATOR_TOKEN")
      System.delete_env("FOREMAN_API_TOKEN")
      refute Keyword.has_key?(runtime_server_config(), :api_bearer_token)

      System.put_env("FOREMAN_API_OPERATOR_TOKEN", "")
      refute Keyword.has_key?(runtime_server_config(), :api_bearer_token)
    end
  end
end
