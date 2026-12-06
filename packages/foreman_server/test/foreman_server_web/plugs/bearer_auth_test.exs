defmodule ForemanServerWeb.Plugs.BearerAuthTest do
  use ExUnit.Case, async: false

  import Plug.Conn
  import Phoenix.ConnTest, only: [build_conn: 0, get: 2]

  alias ForemanServerWeb.Plugs.BearerAuth

  @endpoint ForemanServerWeb.Endpoint
  @token "bearer-auth-test-token"
  @no_token_detail "no API token is configured on the server " <>
                     "(set FOREMAN_API_OPERATOR_TOKEN, or allow_insecure_local for local development)"

  setup do
    previous_token = Application.get_env(:foreman_server, :api_bearer_token)
    previous_seat = Application.get_env(:foreman_server, :api_seat_token)
    previous_api = Application.get_env(:foreman_server, :api)

    on_exit(fn ->
      restore(:api_bearer_token, previous_token)
      restore(:api_seat_token, previous_seat)
      restore(:api, previous_api)
    end)

    Application.delete_env(:foreman_server, :api_bearer_token)
    Application.delete_env(:foreman_server, :api_seat_token)
    Application.put_env(:foreman_server, :api, allow_insecure_local: false)
    :ok
  end

  describe "token configured" do
    setup do
      Application.put_env(:foreman_server, :api_bearer_token, @token)
      :ok
    end

    test "correct Authorization header passes" do
      conn =
        Plug.Test.conn(:get, "/api/x")
        |> put_req_header("authorization", "Bearer #{@token}")
        |> run()

      refute conn.halted
      assert conn.status == nil
    end

    test "correct ?token= passes" do
      conn = Plug.Test.conn(:get, "/api/x?token=#{@token}") |> run()

      refute conn.halted
      assert conn.status == nil
    end

    test "wrong token is rejected with the plain unauthorized body" do
      conn =
        Plug.Test.conn(:get, "/api/x")
        |> put_req_header("authorization", "Bearer nope")
        |> run()

      assert_unauthorized(conn, %{"error" => "unauthorized"})
    end

    test "missing token is rejected with the plain unauthorized body" do
      assert_unauthorized(run(Plug.Test.conn(:get, "/api/x")), %{"error" => "unauthorized"})
    end

    test "a non-binary ?token[]= value is rejected, not a crash" do
      conn = Plug.Test.conn(:get, "/api/x?token[]=#{@token}") |> run()

      assert_unauthorized(conn, %{"error" => "unauthorized"})
    end

    test "opt-in does not weaken a configured token" do
      Application.put_env(:foreman_server, :api, allow_insecure_local: true)

      conn =
        Plug.Test.conn(:get, "/api/x")
        |> put_req_header("authorization", "Bearer nope")
        |> run()

      assert_unauthorized(conn, %{"error" => "unauthorized"})
      assert_unauthorized(run(Plug.Test.conn(:get, "/api/x")), %{"error" => "unauthorized"})
    end
  end

  describe "token not configured" do
    test "opt-in false is rejected with the no-token detail" do
      assert_unauthorized(run(Plug.Test.conn(:get, "/api/x")), %{
        "error" => "unauthorized",
        "detail" => @no_token_detail
      })
    end

    test "empty-string token counts as not configured" do
      Application.put_env(:foreman_server, :api_bearer_token, "")

      assert_unauthorized(run(Plug.Test.conn(:get, "/api/x")), %{
        "error" => "unauthorized",
        "detail" => @no_token_detail
      })
    end

    test "missing :api config is closed" do
      Application.delete_env(:foreman_server, :api)

      assert_unauthorized(run(Plug.Test.conn(:get, "/api/x")), %{
        "error" => "unauthorized",
        "detail" => @no_token_detail
      })
    end

    test "missing allow_insecure_local key is closed" do
      Application.put_env(:foreman_server, :api, [])

      assert_unauthorized(run(Plug.Test.conn(:get, "/api/x")), %{
        "error" => "unauthorized",
        "detail" => @no_token_detail
      })
    end

    test "non-boolean opt-in values are closed" do
      for value <- ["true", nil, 1, :true_ish] do
        Application.put_env(:foreman_server, :api, allow_insecure_local: value)

        assert_unauthorized(run(Plug.Test.conn(:get, "/api/x")), %{
          "error" => "unauthorized",
          "detail" => @no_token_detail
        })
      end
    end

    test "opt-in true passes" do
      Application.put_env(:foreman_server, :api, allow_insecure_local: true)

      conn = run(Plug.Test.conn(:get, "/api/x"))

      refute conn.halted
      assert conn.status == nil
    end
  end

  describe "real router" do
    test "GET /api/projects is 401 without a token unless opted in" do
      conn = get(build_conn(), "/api/projects")
      assert conn.status == 401
      assert Jason.decode!(conn.resp_body)["detail"] == @no_token_detail

      Application.put_env(:foreman_server, :api, allow_insecure_local: true)
      conn = get(build_conn(), "/api/projects")
      refute conn.status == 401
    end
  end

  describe "roles" do
    @seat_token "bearer-auth-test-seat-token"

    test "the operator token resolves to :operator (header and ?token=)" do
      Application.put_env(:foreman_server, :api_bearer_token, @token)
      Application.put_env(:foreman_server, :api_seat_token, @seat_token)

      by_header =
        Plug.Test.conn(:get, "/api/x")
        |> put_req_header("authorization", "Bearer #{@token}")
        |> run()

      by_query = Plug.Test.conn(:get, "/api/x?token=#{@token}") |> run()

      for conn <- [by_header, by_query] do
        refute conn.halted
        assert conn.assigns.api_role == :operator
      end
    end

    test "the seat token resolves to :seat via the Authorization header" do
      Application.put_env(:foreman_server, :api_bearer_token, @token)
      Application.put_env(:foreman_server, :api_seat_token, @seat_token)

      conn =
        Plug.Test.conn(:get, "/api/x")
        |> put_req_header("authorization", "Bearer #{@seat_token}")
        |> run()

      refute conn.halted
      assert conn.assigns.api_role == :seat
    end

    test "the seat token in ?token= is refused with the plain 401, like any wrong token" do
      for operator <- [@token, nil] do
        if operator,
          do: Application.put_env(:foreman_server, :api_bearer_token, operator),
          else: Application.delete_env(:foreman_server, :api_bearer_token)

        Application.put_env(:foreman_server, :api_seat_token, @seat_token)

        wrong = Plug.Test.conn(:get, "/api/x?token=not-a-token") |> run()
        seat = Plug.Test.conn(:get, "/api/x?token=#{@seat_token}") |> run()

        assert seat.status == 401
        assert seat.resp_body == wrong.resp_body
        refute Map.has_key?(seat.assigns, :api_role)
      end
    end

    test "?token= still takes the operator token" do
      Application.put_env(:foreman_server, :api_bearer_token, @token)
      Application.put_env(:foreman_server, :api_seat_token, @seat_token)

      conn = Plug.Test.conn(:get, "/api/x?token=#{@token}") |> run()

      assert conn.assigns.api_role == :operator
    end

    test "a wrong token is the plain 401 whether or not a seat token is configured" do
      Application.put_env(:foreman_server, :api_bearer_token, @token)
      Application.put_env(:foreman_server, :api_seat_token, @seat_token)

      conn =
        Plug.Test.conn(:get, "/api/x") |> put_req_header("authorization", "Bearer nope") |> run()

      assert_unauthorized(conn, %{"error" => "unauthorized"})
      refute Map.has_key?(conn.assigns, :api_role)
    end

    test "an identical operator/seat pair resolves to :operator, never :seat" do
      Application.put_env(:foreman_server, :api_bearer_token, @token)
      Application.put_env(:foreman_server, :api_seat_token, @token)

      conn =
        Plug.Test.conn(:get, "/api/x")
        |> put_req_header("authorization", "Bearer #{@token}")
        |> run()

      assert conn.assigns.api_role == :operator
    end

    test "no seat token configured: nothing authenticates as :seat" do
      Application.put_env(:foreman_server, :api_bearer_token, @token)

      for candidate <- [@seat_token, "", "nil"] do
        conn =
          Plug.Test.conn(:get, "/api/x")
          |> put_req_header("authorization", "Bearer #{candidate}")
          |> run()

        assert_unauthorized(conn, %{"error" => "unauthorized"})
      end

      # An empty seat token counts as not configured: an empty bearer must not match it.
      Application.put_env(:foreman_server, :api_seat_token, "")

      for conn <- [
            Plug.Test.conn(:get, "/api/x") |> put_req_header("authorization", "Bearer ") |> run(),
            Plug.Test.conn(:get, "/api/x?token=") |> run()
          ] do
        assert_unauthorized(conn, %{"error" => "unauthorized"})
      end
    end

    test "a seat token with no operator token configured is :seat and never :operator" do
      Application.put_env(:foreman_server, :api_seat_token, @seat_token)

      conn =
        Plug.Test.conn(:get, "/api/x")
        |> put_req_header("authorization", "Bearer #{@seat_token}")
        |> run()

      assert conn.assigns.api_role == :seat

      # Without the opt-in the missing operator token still answers with the no-token detail.
      assert_unauthorized(run(Plug.Test.conn(:get, "/api/x")), %{
        "error" => "unauthorized",
        "detail" => @no_token_detail
      })
    end

    test "the insecure-local path assigns :operator" do
      Application.put_env(:foreman_server, :api, allow_insecure_local: true)

      assert run(Plug.Test.conn(:get, "/api/x")).assigns.api_role == :operator
    end

    test "a configured operator token is still required when the seat token is configured and opt-in is on" do
      Application.put_env(:foreman_server, :api, allow_insecure_local: true)
      Application.put_env(:foreman_server, :api_bearer_token, @token)
      Application.put_env(:foreman_server, :api_seat_token, @seat_token)

      assert_unauthorized(run(Plug.Test.conn(:get, "/api/x")), %{"error" => "unauthorized"})
    end
  end

  defp run(conn), do: conn |> fetch_query_params() |> BearerAuth.call(BearerAuth.init([]))

  defp assert_unauthorized(conn, expected_body) do
    assert conn.halted
    assert conn.status == 401
    assert get_resp_header(conn, "content-type") |> hd() =~ "application/json"
    assert Jason.decode!(conn.resp_body) == expected_body
  end

  defp restore(key, nil), do: Application.delete_env(:foreman_server, key)
  defp restore(key, value), do: Application.put_env(:foreman_server, key, value)
end
