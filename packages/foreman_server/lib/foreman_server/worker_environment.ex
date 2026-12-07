defmodule ForemanServer.WorkerEnvironment do
  @moduledoc """
  Builds immutable worker environment snapshots from the registered project.

  Env derivation lives in `ForemanServer.ProjectEnvironment.resolve/2`; this
  module is the stable facade (`build/2`, `build_env_map/1`,
  `refresh_on_relaunch/2`) plus `extract_secrets/1`, the pure key-name matcher
  that resolution and log redaction share, and `scrub_inherited/1`, the one
  place the server's own credentials are unset for an agent launch.
  """

  alias ForemanServer.Aggregates.Project.Environment
  alias ForemanServer.ProjectEnvironment

  @type env_map :: %{optional(String.t()) => String.t()}

  @typedoc """
  The env an agent launch hands the harness: string values, plus `false` as the "unset this
  variable" marker. `false`, not `nil` and not `""`: the harness accepts `false` and `nil` and hands
  erlexec `{name, false}`. A stringifier (`to_string/1`) turns `nil` into `""` and `false` into
  `"false"`, which would SET the variable, so the marker is added only after the last one.
  """
  @type launch_env :: %{optional(String.t()) => String.t() | false}

  # The credentials an agent must never inherit from the server's ambient environment. The
  # server's `:api_bearer_token` (`FOREMAN_API_OPERATOR_TOKEN`; `FOREMAN_API_TOKEN` is the CLI's
  # name for the same value, and a shell that starts the server may still export it), the seat
  # token, and the key every agent credential is signed with (`SECRET_KEY_BASE`).
  @inherited_secret_names ~w(
    FOREMAN_API_OPERATOR_TOKEN
    FOREMAN_API_TOKEN
    FOREMAN_API_SEAT_TOKEN
    SECRET_KEY_BASE
  )

  @doc """
  The variable names `scrub_inherited/1` unsets. Defined once; nothing else lists them.
  """
  @spec inherited_secret_names() :: [String.t()]
  def inherited_secret_names, do: @inherited_secret_names

  @doc """
  Add an unset entry for each inherited secret name to `env`, the env an agent launch hands the
  harness. The unsets are the base layer, so an entry the caller put in `env` for one of those
  names wins (a credential scoped to the agent can be handed over on purpose); every other entry
  is untouched. Idempotent. Unset, not `env_mode: :replace`: `:replace` also clears `PATH`,
  `HOME` and the provider keys the agent needs.

  Apply it at the LAST Foreman hop of each launch path, after any stringification, and never in
  the caller's own map. A non-map is a `FunctionClauseError`, not "nothing to scrub".
  """
  @spec scrub_inherited(map()) :: launch_env()
  def scrub_inherited(env) when is_map(env) do
    @inherited_secret_names |> Map.new(&{&1, false}) |> Map.merge(env)
  end

  @spec build(String.t(), keyword()) :: env_map()
  def build(project_id, opts \\ []) when is_binary(project_id) and is_list(opts) do
    case ProjectEnvironment.resolve(project_id, opts) do
      {:ok, %{env: env}} ->
        env

      {:error, reason} ->
        raise ArgumentError,
              "project #{inspect(project_id)} environment is invalid: #{inspect(reason)}"
    end
  end

  @spec build_env_map(String.t()) :: env_map()
  def build_env_map(project_id) when is_binary(project_id), do: build(project_id, [])

  @spec refresh_on_relaunch(String.t(), env_map()) :: env_map()
  def refresh_on_relaunch(project_id, _current_env) when is_binary(project_id) do
    build_env_map(project_id)
  end

  @doc """
  Extract secret values from an env map for log redaction.

  Values whose keys match the known secret-name pattern
  (`Environment.secret_name?/1`) are returned as a list. An empty list is
  returned when no matching keys are present.
  """
  @spec extract_secrets(env_map()) :: [String.t()]
  def extract_secrets(env) when is_map(env) do
    env
    |> Enum.reject(fn {k, _v} -> is_atom(k) end)
    |> Enum.flat_map(fn
      {k, v} when is_binary(v) and v != "" ->
        if Environment.secret_name?(k), do: [v], else: []

      _ ->
        []
    end)
  end

  def extract_secrets(_), do: []
end
