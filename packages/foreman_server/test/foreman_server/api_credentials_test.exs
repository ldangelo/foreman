defmodule ForemanServer.ApiCredentialsTest do
  use ExUnit.Case, async: false

  alias ForemanServer.ApiCredentials

  test "a seat token equal to the operator token refuses to boot, naming both variables" do
    error =
      assert_raise ArgumentError, fn -> ApiCredentials.validate!("same-token", "same-token") end

    assert error.message =~ "FOREMAN_API_SEAT_TOKEN"
    assert error.message =~ "FOREMAN_API_OPERATOR_TOKEN"
    refute error.message =~ "same-token"
  end

  test "distinct tokens, an unset seat token, or an unset operator token are accepted" do
    assert ApiCredentials.validate!("operator", "seat") == :ok
    assert ApiCredentials.validate!("operator", nil) == :ok
    assert ApiCredentials.validate!(nil, "seat") == :ok
    assert ApiCredentials.validate!(nil, nil) == :ok
    assert ApiCredentials.validate!("", "") == :ok
  end

  test "a seat token with no operator token is refused only while insecure-local is on" do
    for operator <- [nil, ""] do
      error =
        assert_raise ArgumentError, fn ->
          ApiCredentials.validate!(operator, "s3cr3t-seat-value", true)
        end

      assert error.message =~ "FOREMAN_API_SEAT_TOKEN"
      assert error.message =~ "FOREMAN_API_OPERATOR_TOKEN"
      assert error.message =~ "FOREMAN_API_ALLOW_INSECURE_LOCAL"
      refute error.message =~ "s3cr3t-seat-value"

      assert ApiCredentials.validate!(operator, "s3cr3t-seat-value", false) == :ok
    end

    # An operator token makes the insecure-local flag irrelevant to the seat token; no seat
    # token has nothing to be bypassed.
    assert ApiCredentials.validate!("operator", "seat", true) == :ok
    assert ApiCredentials.validate!(nil, nil, true) == :ok
    assert ApiCredentials.validate!(nil, "", true) == :ok
  end

  test "validate!/0 reads the application environment" do
    previous = {
      Application.get_env(:foreman_server, :api_bearer_token),
      Application.get_env(:foreman_server, :api_seat_token)
    }

    on_exit(fn ->
      {operator, seat} = previous

      for {key, value} <- [api_bearer_token: operator, api_seat_token: seat] do
        if is_nil(value),
          do: Application.delete_env(:foreman_server, key),
          else: Application.put_env(:foreman_server, key, value)
      end
    end)

    Application.put_env(:foreman_server, :api_bearer_token, "same-token")
    Application.put_env(:foreman_server, :api_seat_token, "same-token")
    assert_raise ArgumentError, fn -> ApiCredentials.validate!() end

    Application.put_env(:foreman_server, :api_seat_token, "other-token")
    assert ApiCredentials.validate!() == :ok
  end

  test "validate!/0 refuses a seat token with no operator token when :api allow_insecure_local is true" do
    previous = {
      Application.get_env(:foreman_server, :api_bearer_token),
      Application.get_env(:foreman_server, :api_seat_token),
      Application.get_env(:foreman_server, :api)
    }

    on_exit(fn ->
      {operator, seat, api} = previous

      for {key, value} <- [api_bearer_token: operator, api_seat_token: seat, api: api] do
        if is_nil(value),
          do: Application.delete_env(:foreman_server, key),
          else: Application.put_env(:foreman_server, key, value)
      end
    end)

    Application.delete_env(:foreman_server, :api_bearer_token)
    Application.put_env(:foreman_server, :api_seat_token, "seat-token")

    Application.put_env(:foreman_server, :api, allow_insecure_local: true)
    assert_raise ArgumentError, fn -> ApiCredentials.validate!() end

    # Only the boolean `true` opens it, like `BearerAuth`.
    Application.put_env(:foreman_server, :api, allow_insecure_local: "true")
    assert ApiCredentials.validate!() == :ok

    Application.put_env(:foreman_server, :api, allow_insecure_local: false)
    assert ApiCredentials.validate!() == :ok
  end
end
