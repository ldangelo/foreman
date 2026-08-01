defmodule ForemanServer.Inbox.Poller do
  @moduledoc "Polls configured integration sources and forwards items to SharedInbox.ingest/2."

  use GenServer
  require Logger

  alias ForemanServer.Inbox.SharedInbox

  defmodule State do
    @moduledoc false

    defstruct poll_interval_ms: 5_000,
              phases: [],
              shared_inbox: SharedInbox,
              tick_ref: nil
  end

  @telemetry_event [:foreman, :inbox, :poller, :tick]

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts) do
    %{
      id: __MODULE__,
      start: {__MODULE__, :start_link, [opts]},
      type: :worker,
      restart: :permanent,
      shutdown: 5_000
    }
  end

  @impl true
  def init(opts) do
    state = %State{
      poll_interval_ms: Keyword.fetch!(opts, :poll_interval_ms),
      phases: Keyword.fetch!(opts, :phases),
      shared_inbox: Keyword.get(opts, :shared_inbox, SharedInbox),
      tick_ref: nil
    }

    {:ok, schedule_tick(state)}
  end

  @impl true
  def handle_info(:tick, state) do
    Enum.each(state.phases, fn source ->
      try do
        poll_source(state, source)
      rescue
        exception ->
          Logger.error(
            "Inbox.Poller failed while polling #{inspect(source)}: #{Exception.format(:error, exception, __STACKTRACE__)}"
          )
      catch
        kind, reason ->
          Logger.error(
            "Inbox.Poller caught #{kind} while polling #{inspect(source)}: #{inspect(reason)}"
          )
      end
    end)

    {:noreply, schedule_tick(state)}
  end

  defp schedule_tick(%State{} = state) do
    if is_reference(state.tick_ref) do
      Process.cancel_timer(state.tick_ref)
    end

    ref = Process.send_after(self(), :tick, state.poll_interval_ms)
    %{state | tick_ref: ref}
  end

  defp poll_source(%State{} = state, source) do
    items = fetch_items(state, source)

    {deduped, _persisted} =
      Enum.reduce(items, {0, 0}, fn item, {deduped, persisted} ->
        try do
          case ingest_item(state.shared_inbox, source, item) do
            {:ok, :persisted} -> {deduped, persisted + 1}
            {:ok, :deduped} -> {deduped + 1, persisted}
            {:error, _reason} -> {deduped, persisted}
          end
        rescue
          exception ->
            Logger.error(
              "Inbox.Poller failed to ingest #{inspect(source)} item #{inspect(item)}: #{Exception.format(:error, exception, __STACKTRACE__)}"
            )

            {deduped, persisted}
        catch
          kind, reason ->
            Logger.error(
              "Inbox.Poller caught #{kind} while ingesting #{inspect(source)} item #{inspect(item)}: #{inspect(reason)}"
            )

            {deduped, persisted}
        end
      end)

    :telemetry.execute(
      @telemetry_event,
      %{fetched: length(items), deduped: deduped},
      %{source: source}
    )

    :ok
  end

  @doc false
  # Concrete per-source fetchers are out of scope for TRD-006. Production
  # SharedInbox has no fetch API, so the default module falls back to [] while
  # injected test/integration doubles may implement fetch to supply pending items.
  defp fetch_items(%State{shared_inbox: shared_inbox}, source) do
    case fetch_from_shared_inbox(shared_inbox, source) do
      nil -> []
      items when is_list(items) -> items
      item -> List.wrap(item)
    end
  end

  defp fetch_from_shared_inbox(shared_inbox, source) when is_pid(shared_inbox) do
    _ = shared_inbox
    _ = source
    []
  end

  defp fetch_from_shared_inbox(shared_inbox, source) when is_atom(shared_inbox) do
    if module_exported?(shared_inbox, :fetch, 1) do
      shared_inbox.fetch(source)
    else
      []
    end
  end

  defp fetch_from_shared_inbox(%module{} = shared_inbox, source) do
    if module_exported?(module, :fetch, 2) do
      module.fetch(shared_inbox, source)
    else
      []
    end
  end

  defp ingest_item(shared_inbox, source, item) when is_pid(shared_inbox) do
    SharedInbox.ingest(item, server: shared_inbox, source: source)
    |> normalize_shared_inbox_result()
  end

  defp ingest_item(shared_inbox, source, item) when is_atom(shared_inbox) do
    cond do
      shared_inbox == SharedInbox ->
        SharedInbox.ingest(item, source: source)
        |> normalize_shared_inbox_result()

      module_exported?(shared_inbox, :ingest, 2) ->
        shared_inbox.ingest(source, item)

      true ->
        raise ArgumentError,
              "#{inspect(shared_inbox)} must implement ingest/2, fetch/1, or be a SharedInbox server pid"
    end
  end

  defp ingest_item(%module{} = shared_inbox, source, item) do
    cond do
      module_exported?(module, :ingest, 3) ->
        module.ingest(shared_inbox, source, item)

      module_exported?(module, :ingest, 2) ->
        module.ingest(source, item)

      true ->
        raise ArgumentError,
              "#{inspect(module)} must implement ingest/3 or ingest/2 for poller test doubles"
    end
  end

  defp normalize_shared_inbox_result({:ok, :started, _event}), do: {:ok, :persisted}
  defp normalize_shared_inbox_result({:ok, :deduped, _event}), do: {:ok, :deduped}
  defp normalize_shared_inbox_result({:error, reason}), do: {:error, reason}

  defp module_exported?(module, function_name, arity) do
    Code.ensure_loaded?(module) and function_exported?(module, function_name, arity)
  end
end
