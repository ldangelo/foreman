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
    case ProjectionStore.project_list() do
      [] ->
        case load_projects() do
          {:ok, projects, _source} -> {:ok, projects}
          {:error, reason} -> {:error, reason}
        end

      projected ->
        {:ok, Enum.map(projected, &normalize_projection/1)}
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
    path = store_path()

    cond do
      is_binary(path) and File.exists?(path) -> load_file(path)
      true -> load_application_env()
    end
  end

  @spec save_projects([Project.t()]) :: :ok | {:error, term()}
  def save_projects(projects) when is_list(projects) do
    path = store_path(required?: true)
    File.mkdir_p!(Path.dirname(path))
    binary = :erlang.term_to_binary(projects)
    File.write(path, binary)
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

  defp project_id(projection) do
    value(projection, :project_id) || value(projection, :id)
  end

  defp value(map, key, default \\ nil) when is_map(map) do
    Map.get(map, key, Map.get(map, Atom.to_string(key), default))
  end

  defp load_file(path) do
    with {:ok, binary} <- File.read(path),
         projects when is_list(projects) <- :erlang.binary_to_term(binary),
         {:ok, normalized} <- normalize_projects(projects) do
      {:ok, normalized, :file}
    else
      error -> {:error, {:invalid_project_store, error}}
    end
  end

  defp load_application_env do
    projects = Application.get_env(:foreman_server, :projects, [])

    with {:ok, normalized} <- normalize_projects(projects) do
      {:ok, normalized, :application_env}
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

  defp store_path(opts \\ []) do
    ForemanServer.RuntimeInfo.project_store_path(opts)
  end
end
