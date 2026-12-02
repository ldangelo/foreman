defmodule ForemanServer.MCP.AuthTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias ForemanServer.MCP.Auth

  setup do
    original_token = Application.get_env(:foreman_server, :api_bearer_token)
    original_seat = Application.get_env(:foreman_server, :api_seat_token)
    original_mcp = Application.get_env(:foreman_server, :mcp, [])

    on_exit(fn ->
      if original_token do
        Application.put_env(:foreman_server, :api_bearer_token, original_token)
      else
        Application.delete_env(:foreman_server, :api_bearer_token)
      end

      if original_seat do
        Application.put_env(:foreman_server, :api_seat_token, original_seat)
      else
        Application.delete_env(:foreman_server, :api_seat_token)
      end

      Application.put_env(:foreman_server, :mcp, original_mcp)
    end)

    Application.delete_env(:foreman_server, :api_seat_token)
  end

  describe "verify_token/1" do
    test "absent token is rejected when allow_insecure_local is false" do
      Application.delete_env(:foreman_server, :api_bearer_token)
      Application.put_env(:foreman_server, :mcp, allow_insecure_local: false)

      assert Auth.verify_token(nil) == {:error, :no_token_configured}
    end

    test "malformed token is rejected" do
      Application.put_env(:foreman_server, :api_bearer_token, "secret-token")
      Application.put_env(:foreman_server, :mcp, allow_insecure_local: false)

      assert Auth.verify_token("secret-token-extra") == {:error, :invalid_token}
    end

    test "wrong token is rejected" do
      Application.put_env(:foreman_server, :api_bearer_token, "correct-token")
      Application.put_env(:foreman_server, :mcp, allow_insecure_local: false)

      assert Auth.verify_token("wrong-token") == {:error, :invalid_token}
    end

    test "correct token is accepted" do
      Application.put_env(:foreman_server, :api_bearer_token, "test-secret-token")
      Application.put_env(:foreman_server, :mcp, allow_insecure_local: false)

      assert Auth.verify_token("test-secret-token") == :ok
    end

    test "allow_insecure_local: true permits startup without token" do
      Application.delete_env(:foreman_server, :api_bearer_token)
      Application.put_env(:foreman_server, :mcp, allow_insecure_local: true)

      assert Auth.verify_token(nil) == :ok
      assert Auth.verify_token("") == :ok
    end

    test "a configured token is required even when allow_insecure_local is true" do
      Application.put_env(:foreman_server, :api_bearer_token, "operator-token")
      Application.put_env(:foreman_server, :mcp, allow_insecure_local: true)

      assert Auth.verify_token(nil) == {:error, :invalid_token}
      assert Auth.verify_token("") == {:error, :invalid_token}
      assert Auth.verify_token("wrong") == {:error, :invalid_token}
      assert Auth.verify_token("operator-token") == :ok
    end

    test "an empty configured token counts as not configured" do
      Application.put_env(:foreman_server, :api_bearer_token, "")

      Application.put_env(:foreman_server, :mcp, allow_insecure_local: false)
      assert Auth.verify_token(nil) == {:error, :no_token_configured}

      Application.put_env(:foreman_server, :mcp, allow_insecure_local: true)
      assert Auth.verify_token(nil) == :ok
    end

    test "only the operator token is accepted: the seat token is rejected" do
      Application.put_env(:foreman_server, :api_bearer_token, "operator-token")
      Application.put_env(:foreman_server, :api_seat_token, "seat-token")
      Application.put_env(:foreman_server, :mcp, allow_insecure_local: true)

      assert Auth.verify_token("seat-token") == {:error, :invalid_token}
      assert Auth.verify_request("seat-token", "foreman_run_get", %{}) == {:error, :invalid_token}
      assert Auth.verify_token("operator-token") == :ok
    end

    test "a seat token with no operator token configured does not authenticate on MCP" do
      Application.delete_env(:foreman_server, :api_bearer_token)
      Application.put_env(:foreman_server, :api_seat_token, "seat-token")
      Application.put_env(:foreman_server, :mcp, allow_insecure_local: false)

      assert Auth.verify_token("seat-token") == {:error, :no_token_configured}
    end

    test "token is not emitted to Logger or telemetry metadata" do
      Application.put_env(:foreman_server, :api_bearer_token, "super-secret-token")
      Application.put_env(:foreman_server, :mcp, allow_insecure_local: false)

      parent = self()
      ref = make_ref()

      :telemetry.attach(
        "auth-test-#{inspect(ref)}",
        [:foreman_server, :mcp, :tool, :call],
        fn event, measurements, metadata, _config ->
          send(parent, {:telemetry_event, event, measurements, metadata})
        end,
        nil
      )

      on_exit(fn ->
        :telemetry.detach("auth-test-#{inspect(ref)}")
      end)

      log =
        capture_log(fn ->
          assert Auth.verify_request("wrong-token", "foreman_run_get", %{run_id: "run-123"}) ==
                   {:error, :invalid_token}

          ForemanServer.Telemetry.mcp_tool_call(10, "foreman_run_get", :error)
        end)

      assert log =~ "authentication failed for tool foreman_run_get"
      refute log =~ "wrong-token"
      refute log =~ "super-secret-token"
      refute log =~ "run-123"

      assert_receive {:telemetry_event, [:foreman_server, :mcp, :tool, :call], %{duration_us: 10},
                      %{tool: "foreman_run_get", outcome: :error}}
    end
  end
end
