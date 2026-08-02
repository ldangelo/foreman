defmodule ForemanServer.WorkerEnvironment do
  @moduledoc "Prepares scoped worker environment variables without leaking forbidden host secrets."

  alias ForemanServer.ProjectionStore

  @forbidden_exact MapSet.new(~w(
    AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY AWS_SESSION_TOKEN
    DATABASE_URL FOREMAN_SERVER_AUTH_TOKEN GITHUB_TOKEN GIT_ASKPASS
    NPM_TOKEN SSH_AGENT_PID SSH_AUTH_SOCK
  ))

  @forbidden_prefixes ["AWS_", "GITHUB_", "NPM_", "SSH_", "DATABASE_"]

  @spec prepare(map()) :: {:ok, map()} | {:error, term()}
  def prepare(input) when is_map(input) do
    with {:ok, project_id} <- required_binary(get(input, :project_id), :project_id),
         {:ok, run_id} <- required_binary(get(input, :run_id), :run_id),
         {:ok, env} <- string_map(get(input, :env, %{}), :env),
         {:ok, project_secrets} <-
           string_map(get(input, :project_secrets, %{}), :project_secrets),
         {:ok, run_secrets} <- string_map(get(input, :run_secrets, %{}), :run_secrets) do
      prepared =
        env
        |> strip_forbidden()
        |> Map.merge(strip_forbidden(project_secrets))
        |> Map.merge(strip_forbidden(run_secrets))
        |> Map.put("FOREMAN_PROJECT_ID", project_id)
        |> Map.put("FOREMAN_RUN_ID", run_id)

      {:ok,
       %{
         env: prepared,
         stripped: stripped_keys(env, project_secrets, run_secrets),
         scoped_secret_keys: %{
           project: scoped_keys(project_secrets),
           run: scoped_keys(run_secrets)
         }
       }}
    end
  end

  def prepare(_input), do: {:error, {:missing_or_invalid, :environment}}

  @spec forbidden_key?(String.t()) :: boolean()
  def forbidden_key?(key) when is_binary(key) do
    MapSet.member?(@forbidden_exact, key) or
      Enum.any?(@forbidden_prefixes, &String.starts_with?(key, &1))
  end

  def forbidden_key?(_key), do: true

  defp get(map, key, default \\ nil) do
    Map.get(map, key, Map.get(map, Atom.to_string(key), default))
  end

  defp strip_forbidden(env) do
    Map.reject(env, fn {key, _value} -> forbidden_key?(key) end)
  end

  defp scoped_keys(secrets) do
    secrets
    |> strip_forbidden()
    |> Map.keys()
    |> Enum.sort()
  end

  defp stripped_keys(collections) do
    collections
    |> Enum.flat_map(fn env ->
      env
      |> Map.keys()
      |> Enum.filter(&forbidden_key?/1)
    end)
    |> Enum.uniq()
    |> Enum.sort()
  end

  defp stripped_keys(env, project_secrets, run_secrets),
    do: stripped_keys([env, project_secrets, run_secrets])

  defp string_map(nil, _key), do: {:ok, %{}}

  defp string_map(map, _key) when is_map(map) do
    valid? = Enum.all?(map, fn {key, value} -> is_binary(key) and is_binary(value) end)
    if valid?, do: {:ok, map}, else: {:error, {:missing_or_invalid, :env}}
  end

  defp string_map(_value, key), do: {:error, {:missing_or_invalid, key}}

  defp required_binary(value, _key) when is_binary(value) and value != "", do: {:ok, value}
  defp required_binary(_value, key), do: {:error, {:missing_or_invalid, key}}

  @doc """
  Returns a complete, project-sourced environment map for a registered project.

  Reads the project's `config` from `ProjectionStore.project/1` and returns a
  flat `String.t() => String.t()` map suitable for spawning a worker.

  This map MUST be passed to `Overwatch.LaunchWorker.spawn/3` (TRD-011) as the
  `:env` startup option. The worker reads it once at startup; no mid-run
  injection is supported — config changes take effect on the next worker launch.

  Returns an empty map when the project is not registered (the spawner can
  decide how to react). Forbidden keys (AWS_*, GITHUB_*, NPM_*, SSH_*,
  DATABASE_*) are stripped to prevent host-secret leakage.
  """
  @spec build_env_map(String.t()) :: %{required(String.t()) => String.t()}
  def build_env_map(project_id) when is_binary(project_id) do
    case ProjectionStore.project(project_id) do
      %{config: config} when is_map(config) -> config_to_env(config)
      _ -> %{}
    end
  end

  # Convert a project config map to a flat String.t() => String.t() env map.
  # Stringifies atom keys, includes only string-compatible scalar values
  # (binary/atom/number/boolean), and strips forbidden keys. Non-scalar
  # values (maps/lists/tuples) are dropped deterministically rather than
  # serialized — keeping the contract predictable and the env flat.
  defp config_to_env(config) when is_map(config) do
    config
    |> Enum.reduce(%{}, fn {key, value}, acc ->
      case stringify_value(value) do
        nil -> acc
        string_value -> Map.put(acc, to_string(key), string_value)
      end
    end)
    |> Map.reject(fn {key, _value} -> forbidden_key?(key) end)
  end

  defp stringify_value(nil), do: nil
  defp stringify_value(value) when is_binary(value), do: value
  defp stringify_value(value) when is_atom(value), do: to_string(value)
  defp stringify_value(value) when is_number(value), do: to_string(value)
  defp stringify_value(value) when is_boolean(value), do: to_string(value)
  defp stringify_value(_value), do: nil
end
