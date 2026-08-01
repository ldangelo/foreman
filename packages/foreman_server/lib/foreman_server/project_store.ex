defmodule ForemanServer.ProjectStore do
  @moduledoc """
  Event-sourced project persistence. Routes writes through CommandRouter →
  AggregateRouter → Project aggregate → EventStore; reads through ProjectionStore.

  Maintains a migration window in which the legacy term-file is consulted as
  fallback for `load_projects/0` and `list/0` when the projection is not yet
  populated.
  """

  alias ForemanServer.{CommandRouter, Project, ProjectionStore}

  @type project_source :: :file | :application_env

  @supported_commands ~w(project.register project.update project.archive)

  @spec dispatch(map()) :: {:ok, map()} | {:error, term()}
  def dispatch(command) when is_map(command) do
    command_type = Map.get(command, :command_type) || Map.get(command, "command_type")

    with {:ok, command_type} <- require_supported(command_type),
         :ok <- require_project_id_for(command_type, command) do
      CommandRouter.handle(command)
    end
  end

  @spec list() :: {:ok, [Project.t()]} | {:error, term()}
  def list do
    projected =
      ProjectionStore.project_list()
      |> Enum.map(&normalize_projection/1)

    with {:ok, configured_projects, _source, _path} <- load_configured_projects() do
      {:ok, merge_projects(projected, configured_projects)}
    end
  end

  @spec get(String.t()) :: {:ok, Project.t()} | {:error, :not_found}
  def get(project_id) when is_binary(project_id) do
    case ProjectionStore.project(project_id) do
      nil -> {:error, :not_found}
      projection -> {:ok, normalize_projection(projection)}
    end
  end

  @spec load_projects() :: {:ok, [Project.t()], project_source()} | {:error, term()}
  def load_projects do
    with {:ok, projects, source, path} <- load_configured_projects(),
         :ok <- maybe_seed_projects(source, projects),
         :ok <- maybe_archive_seed_file(source, path) do
      {:ok, projects, source}
    end
  end

  @spec save(String.t(), map()) :: {:ok, map()} | {:error, :invalid_project_id | term()}
  def save(project_id, attrs) when is_binary(project_id) and project_id != "" and is_map(attrs) do
    save(project_id, attrs, command_id: runtime_command_id(project_id))
  end

  def save(project_id, _attrs) when not is_binary(project_id) or project_id == "" do
    {:error, :invalid_project_id}
  end

  @spec save_projects([Project.t()]) :: :ok | {:error, term()}
  def save_projects(projects) when is_list(projects) do
    Enum.reduce_while(projects, :ok, fn project, :ok ->
      case project_id(project) do
        project_id when is_binary(project_id) ->
          case save(project_id, project) do
            {:ok, _result} -> {:cont, :ok}
            {:error, {:already_exists, :project, ^project_id}} -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, reason}}
          end

        _missing_id ->
          {:halt, {:error, :invalid_project}}
      end
    end)
  end

  defp save(project_id, attrs, opts) do
    command_type =
      if ProjectionStore.project(project_id), do: "project.update", else: "project.register"

    command = %{
      command_id: Keyword.fetch!(opts, :command_id),
      command_type: command_type,
      payload: project_payload(project_id, attrs, command_type)
    }

    dispatch(command)
  end

  defp require_supported(command_type) when command_type in @supported_commands,
    do: {:ok, command_type}

  defp require_supported(command_type),
    do: {:error, {:unsupported_command, command_type}}

  defp require_project_id_for("project.register", _command), do: :ok

  defp require_project_id_for(_command_type, command) do
    payload = Map.get(command, :payload) || Map.get(command, "payload") || command

    project_id =
      Map.get(payload, :project_id) ||
        Map.get(payload, :id) ||
        Map.get(payload, "project_id") ||
        Map.get(payload, "id")

    if is_binary(project_id) and project_id != "", do: :ok, else: {:error, :missing_project_id}
  end

  defp normalize_projection(%Project{} = project), do: project

  defp normalize_projection(projection) when is_map(projection) do
    {:ok, project} =
      Project.new(%{
        id: project_id(projection),
        path: value(projection, :path),
        status: normalize_projection_status(value(projection, :status, "active")),
        default_branch: value(projection, :default_branch, "main"),
        config: value(projection, :config, %{}),
        health: value(projection, :health, %{ok: true})
      })

    project
  end

  defp normalize_projection_status(:inactive), do: :inactive
  defp normalize_projection_status("inactive"), do: :inactive
  defp normalize_projection_status("archived"), do: :inactive
  defp normalize_projection_status(_status), do: :active

  defp load_configured_projects do
    path = store_path()

    cond do
      is_binary(path) and File.exists?(path) ->
        with {:ok, projects} <- load_file(path) do
          {:ok, projects, :file, path}
        end

      true ->
        with {:ok, projects} <- load_application_env() do
          {:ok, projects, :application_env, path}
        end
    end
  end

  defp maybe_seed_projects(_source, projects) do
    Enum.reduce_while(projects, :ok, fn project, :ok ->
      project_id = project.id

      case ProjectionStore.project(project_id) do
        nil ->
          case save(project_id, project, command_id: migration_command_id(project_id)) do
            {:ok, _result} -> {:cont, :ok}
            {:error, reason} -> {:halt, {:error, reason}}
          end

        _projection ->
          {:cont, :ok}
      end
    end)
  end

  defp maybe_archive_seed_file(:application_env, _path), do: :ok

  defp maybe_archive_seed_file(:file, path) when is_binary(path) do
    archive_path = seeded_store_path(path)

    with :ok <- maybe_remove_file(archive_path),
         :ok <- File.rename(path, archive_path) do
      :ok
    end
  end

  defp merge_projects(projected, configured_projects) do
    configured_projects
    |> Map.new(&{&1.id, &1})
    |> Map.merge(Map.new(projected, &{&1.id, &1}))
    |> Map.values()
    |> Enum.sort_by(& &1.id)
  end

  defp project_payload(project_id, attrs, "project.register") do
    %{
      project_id: project_id,
      path: value(attrs, :path),
      status: normalize_command_status(value(attrs, :status, "active")),
      default_branch: value(attrs, :default_branch, "main"),
      config: value(attrs, :config, %{}),
      health: value(attrs, :health, %{ok: true})
    }
  end

  defp project_payload(project_id, attrs, "project.update") do
    %{project_id: project_id}
    |> put_if_present(attrs, :path)
    |> put_if_present(attrs, :status, normalize_status?: true)
    |> put_if_present(attrs, :default_branch)
    |> put_if_present(attrs, :config)
    |> put_if_present(attrs, :health)
  end

  defp normalize_command_status(:active), do: "active"
  defp normalize_command_status(:inactive), do: "archived"
  defp normalize_command_status("inactive"), do: "archived"
  defp normalize_command_status(status) when is_binary(status), do: status

  defp normalize_command_status(status), do: status

  defp project_id(projection) do
    value(projection, :project_id) || value(projection, :id)
  end

  defp value(map, key, default \\ nil) when is_map(map) do
    Map.get(map, key, Map.get(map, Atom.to_string(key), default))
  end

  defp key?(map, key) when is_map(map) do
    Map.has_key?(map, key) || Map.has_key?(map, Atom.to_string(key))
  end

  defp put_if_present(payload, attrs, key, opts \\ []) do
    if key?(attrs, key) do
      value =
        value(attrs, key)
        |> maybe_normalize_status(Keyword.get(opts, :normalize_status?, false))

      Map.put(payload, key, value)
    else
      payload
    end
  end

  defp maybe_normalize_status(status, true), do: normalize_command_status(status)
  defp maybe_normalize_status(status, false), do: status

  defp load_file(path) do
    with {:ok, binary} <- File.read(path),
         {:ok, projects} <- decode_projects(binary),
         {:ok, normalized} <- normalize_projects(projects) do
      {:ok, normalized}
    end
  end

  defp decode_projects(binary) do
    try do
      case :erlang.binary_to_term(binary) do
        projects when is_list(projects) -> {:ok, projects}
        other -> {:error, {:invalid_project_store, other}}
      end
    rescue
      error -> {:error, {:invalid_project_store, error}}
    end
  end

  defp load_application_env do
    projects = Application.get_env(:foreman_server, :projects, [])

    with {:ok, normalized} <- normalize_projects(projects) do
      {:ok, normalized}
    end
  end

  defp normalize_projects(projects) do
    projects
    |> Enum.reduce_while({:ok, []}, fn project, {:ok, acc} ->
      case Project.new(project) do
        {:ok, normalized} -> {:cont, {:ok, [normalized | acc]}}
        {:error, reason} -> {:halt, {:error, reason}}
      end
    end)
    |> case do
      {:ok, normalized} -> {:ok, Enum.reverse(normalized)}
      {:error, reason} -> {:error, reason}
    end
  end

  defp runtime_command_id(project_id) do
    "save-#{project_id}-#{System.unique_integer([:positive])}"
  end

  defp migration_command_id(project_id), do: "migration-seed:#{project_id}"

  defp seeded_store_path(path), do: "#{path}.seeded"

  defp maybe_remove_file(path) do
    case File.rm(path) do
      :ok -> :ok
      {:error, :enoent} -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  defp store_path(opts \\ []) do
    ForemanServer.RuntimeInfo.project_store_path(opts)
  end
end
