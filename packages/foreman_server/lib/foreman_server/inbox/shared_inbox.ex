defmodule ForemanServer.Inbox.SharedInbox do
  @moduledoc """
  In-memory dedupe gate for normalized inbox ingestion.

  `ingest/2` normalizes commands/structs/plain maps, checks the dedupe
  window keyed by `correlation_id`, and returns the typed
  `InboxItemStarted` or `InboxItemDeduped` event in the success tuple.
  On a dedupe hit the success tuple also carries the original first
  delivery's status (`:persisted`) so callers can surface the existing
  delivery without losing correlation context. The dedupe entry is
  recorded only after the configured `:event_handler` returns
  `{:ok, _}`; a handler failure propagates as `{:error, reason}` and
  leaves `state.entries` untouched so the caller can retry without
  losing the dedupe window.

  ## Persistence responsibility

  The bundled `default_event_handler/1` routes every `InboxItemStarted`
  and `InboxItemDeduped` through `ForemanServer.CommandRouter` using the
  `"shared_inbox.item.start"` / `"shared_inbox.item.dedupe"` command
  types. That keeps the append off `SharedInbox` itself and satisfies
  TRD line 159 ("all mutations route through `CommandRouter` — no
  direct `append_to_stream`"); the future architecture test in
  `event_store_enforcement_test.exs` (TRD line 412) will enforce it.
  Callers that want a different sink (a stub in tests, an alternate
  router, etc.) should inject `:event_handler` instead.
  """

  use GenServer

  alias ForemanServer.CommandRouter
  alias ForemanServer.Inbox.SharedSchema.{InboxItemDeduped, InboxItemStarted, StartInboxItem}

  @default_dedupe_window_seconds 300

  @type dedupe_window_seconds :: non_neg_integer() | :infinity
  @type inbox_event :: InboxItemDeduped.t() | InboxItemStarted.t()
  @type event_handler :: (inbox_event() -> {:ok, term()} | {:error, term()})
  @type ingest_error ::
          :invalid_correlation_id | :missing_correlation_id_behaviour | :missing_source
  @type delivery_status :: :persisted
  @type ingest_result ::
          {:ok, :started, InboxItemStarted.t()}
          | {:ok, :deduped, InboxItemDeduped.t(), delivery_status()}
          | {:error, ingest_error() | term()}
  @type dedupe_entry :: %{
          inserted_at_ms: integer(),
          delivery_status: delivery_status()
        }
  @type state :: %{
          dedupe_window_seconds: dedupe_window_seconds(),
          entries: %{String.t() => dedupe_entry()},
          event_handler: event_handler(),
          prune_timer: reference() | nil
        }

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

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    {name, init_opts} = Keyword.pop(opts, :name, __MODULE__)
    gen_server_opts = if is_nil(name), do: [], else: [name: name]

    GenServer.start_link(__MODULE__, init_opts, gen_server_opts)
  end

  @spec ingest(term(), keyword()) :: ingest_result()
  def ingest(command_or_payload, opts \\ []) do
    server = Keyword.get(opts, :server, __MODULE__)
    now_ms = monotonic_ms(Keyword.get(opts, :now))
    normalize_opts = Keyword.take(opts, [:payload, :source, :timestamp])

    GenServer.call(server, {:ingest, command_or_payload, now_ms, normalize_opts})
  end

  @impl true
  def init(opts) do
    {:ok,
     %{
       dedupe_window_seconds: dedupe_window_seconds(opts),
       entries: %{},
       event_handler: Keyword.get(opts, :event_handler, &default_event_handler/1),
       prune_timer: nil
     }}
  end

  @impl true
  def handle_call({:ingest, command_or_payload, now_ms, opts}, _from, state) do
    state = prune_expired(state, now_ms)

    case normalize_item(command_or_payload, opts) do
      {:ok, %{correlation_id: correlation_id, source: source} = normalized_item} ->
        key = correlation_id

        case Map.fetch(state.entries, key) do
          {:ok, entry} ->
            event = %InboxItemDeduped{correlation_id: correlation_id, source: source}

            case emit_event(state.event_handler, event) do
              {:ok, _} ->
                {:reply, {:ok, :deduped, event, entry.delivery_status}, state}

              {:error, _} = err ->
                {:reply, err, state}
            end

          :error ->
            event = %InboxItemStarted{
              correlation_id: correlation_id,
              source: source,
              payload: normalized_item.payload,
              timestamp: normalized_item.timestamp
            }

            case emit_event(state.event_handler, event) do
              {:ok, _} ->
                next_state =
                  state
                  |> put_entry(key, now_ms)
                  |> schedule_prune(now_ms)

                {:reply, {:ok, :started, event}, next_state}

              {:error, _} = err ->
                {:reply, err, state}
            end
        end

      {:error, reason} ->
        {:reply, {:error, reason}, state}
    end
  end

  @impl true
  def handle_info(:prune_expired, state) do
    now_ms = monotonic_ms(nil)

    next_state =
      state
      |> Map.put(:prune_timer, nil)
      |> prune_expired(now_ms)
      |> schedule_prune(now_ms)

    {:noreply, next_state}
  end

  defp normalize_item(%StartInboxItem{} = command, opts) do
    with {:ok, correlation_id} <- normalize_correlation_id(command.correlation_id),
         {:ok, source} <- normalize_source(Keyword.get(opts, :source, command.source)) do
      {:ok,
       %{
         correlation_id: correlation_id,
         source: source,
         payload: normalize_payload(Keyword.get(opts, :payload, command.payload)),
         timestamp: normalize_timestamp(Keyword.get(opts, :timestamp, command.timestamp))
       }}
    end
  end

  defp normalize_item(%module{} = command_or_payload, opts) do
    if function_exported?(module, :correlation_id, 1) do
      with {:ok, correlation_id} <-
             normalize_correlation_id(module.correlation_id(command_or_payload)),
           {:ok, source} <-
             normalize_source(Keyword.get(opts, :source, Map.get(command_or_payload, :source))) do
        {:ok,
         %{
           correlation_id: correlation_id,
           source: source,
           payload:
             normalize_payload(
               Keyword.get(
                 opts,
                 :payload,
                 Map.get(command_or_payload, :payload, Map.from_struct(command_or_payload))
               )
             ),
           timestamp:
             normalize_timestamp(
               Keyword.get(opts, :timestamp, Map.get(command_or_payload, :timestamp))
             )
         }}
      end
    else
      {:error, :missing_correlation_id_behaviour}
    end
  end

  defp normalize_item(command_or_payload, opts) when is_map(command_or_payload) do
    correlation_id_opt =
      case Keyword.fetch(opts, :correlation_id) do
        {:ok, value} ->
          value

        :error ->
          Map.get(command_or_payload, :correlation_id) ||
            Map.get(command_or_payload, "correlation_id")
      end

    source_opt =
      case Keyword.fetch(opts, :source) do
        {:ok, value} -> value
        :error -> Map.get(command_or_payload, :source) || Map.get(command_or_payload, "source")
      end

    payload_opt =
      case Keyword.fetch(opts, :payload) do
        {:ok, value} -> value
        :error -> Map.get(command_or_payload, :payload, command_or_payload)
      end

    timestamp_opt =
      case Keyword.fetch(opts, :timestamp) do
        {:ok, value} -> value
        :error -> Map.get(command_or_payload, :timestamp)
      end

    with {:ok, correlation_id} <- normalize_correlation_id(correlation_id_opt),
         {:ok, source} <- normalize_source(source_opt) do
      {:ok,
       %{
         correlation_id: correlation_id,
         source: source,
         payload: normalize_payload(payload_opt),
         timestamp: normalize_timestamp(timestamp_opt)
       }}
    end
  end

  defp normalize_item(_command_or_payload, _opts), do: {:error, :missing_correlation_id_behaviour}

  defp normalize_correlation_id(correlation_id)
       when is_binary(correlation_id) and correlation_id != "",
       do: {:ok, correlation_id}

  defp normalize_correlation_id(_correlation_id), do: {:error, :invalid_correlation_id}

  defp normalize_source(source) when is_binary(source) and source != "", do: {:ok, source}
  defp normalize_source(_source), do: {:error, :missing_source}

  defp normalize_payload(payload) when is_map(payload), do: payload
  defp normalize_payload(_payload), do: %{}

  defp normalize_timestamp(%DateTime{} = timestamp), do: timestamp
  defp normalize_timestamp(_timestamp), do: DateTime.utc_now()

  defp put_entry(state, key, now_ms) do
    entry = %{inserted_at_ms: now_ms, delivery_status: :persisted}
    Map.update!(state, :entries, &Map.put(&1, key, entry))
  end

  defp prune_expired(%{dedupe_window_seconds: :infinity} = state, _now_ms), do: state

  defp prune_expired(state, now_ms) do
    window_ms = state.dedupe_window_seconds * 1_000

    entries =
      Map.reject(state.entries, fn {_key, %{inserted_at_ms: inserted_at_ms}} ->
        now_ms - inserted_at_ms > window_ms
      end)

    %{state | entries: entries}
  end

  defp schedule_prune(%{dedupe_window_seconds: :infinity} = state, _now_ms) do
    cancel_prune_timer(state)
  end

  defp schedule_prune(state, now_ms) do
    state = cancel_prune_timer(state)

    case next_prune_delay_ms(state, now_ms) do
      nil -> %{state | prune_timer: nil}
      delay_ms -> %{state | prune_timer: Process.send_after(self(), :prune_expired, delay_ms)}
    end
  end

  defp cancel_prune_timer(%{prune_timer: nil} = state), do: state

  defp cancel_prune_timer(%{prune_timer: prune_timer} = state) do
    Process.cancel_timer(prune_timer)
    %{state | prune_timer: nil}
  end

  defp next_prune_delay_ms(
         %{entries: entries, dedupe_window_seconds: dedupe_window_seconds},
         _now_ms
       )
       when map_size(entries) == 0 or dedupe_window_seconds == :infinity,
       do: nil

  defp next_prune_delay_ms(
         %{entries: entries, dedupe_window_seconds: dedupe_window_seconds},
         now_ms
       ) do
    window_ms = dedupe_window_seconds * 1_000

    earliest_inserted_at_ms =
      entries |> Map.values() |> Enum.map(& &1.inserted_at_ms) |> Enum.min()

    age_ms = now_ms - earliest_inserted_at_ms

    max(window_ms - age_ms + 1, 1)
  end

  defp dedupe_window_seconds(opts) do
    opts
    |> Keyword.get(
      :dedupe_window_seconds,
      Application.get_env(
        :foreman_server,
        :inbox_dedupe_window_seconds,
        @default_dedupe_window_seconds
      )
    )
    |> normalize_dedupe_window_seconds()
  end

  defp normalize_dedupe_window_seconds(:infinity), do: :infinity

  defp normalize_dedupe_window_seconds(value) when is_integer(value) and value >= 0,
    do: value

  defp normalize_dedupe_window_seconds(_value), do: @default_dedupe_window_seconds

  defp emit_event(event_handler, event), do: event_handler.(event)

  defp default_event_handler(%InboxItemStarted{} = event),
    do: dispatch_command("shared_inbox.item.start", event)

  defp default_event_handler(%InboxItemDeduped{} = event),
    do: dispatch_command("shared_inbox.item.dedupe", event)

  defp dispatch_command(command_type, %InboxItemStarted{
         correlation_id: correlation_id,
         source: source,
         payload: payload,
         timestamp: timestamp
       }) do
    event_payload =
      Map.new(
        correlation_id: correlation_id,
        source: source,
        payload: payload,
        timestamp: timestamp
      )

    command_id =
      "shared-inbox-start-" <>
        correlation_id <>
        "-" <>
        Integer.to_string(System.unique_integer([:positive]))

    CommandRouter.handle(
      Map.new(
        command_id: command_id,
        command_type: command_type,
        correlation_id: correlation_id,
        payload: event_payload
      )
    )
    |> translate_command_result()
  end

  defp dispatch_command(command_type, %InboxItemDeduped{
         correlation_id: correlation_id,
         source: source
       }) do
    event_payload =
      Map.new(
        correlation_id: correlation_id,
        source: source
      )

    command_id =
      "shared-inbox-dedupe-" <>
        correlation_id <>
        "-" <>
        Integer.to_string(System.unique_integer([:positive]))

    CommandRouter.handle(
      Map.new(
        command_id: command_id,
        command_type: command_type,
        correlation_id: correlation_id,
        payload: event_payload
      )
    )
    |> translate_command_result()
  end

  defp translate_command_result({:ok, %{event: event}}),
    do: {:ok, event}

  defp translate_command_result({:error, _} = error),
    do: error

  defp monotonic_ms(nil), do: System.monotonic_time(:millisecond)
  defp monotonic_ms(now_ms) when is_integer(now_ms), do: now_ms
end
