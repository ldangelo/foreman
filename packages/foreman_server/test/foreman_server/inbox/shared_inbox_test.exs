defmodule ForemanServer.Inbox.SharedInboxTest do
  use ExUnit.Case, async: false

  alias ForemanServer.Inbox.SharedInbox

  alias ForemanServer.Inbox.SharedSchema.{
    InboxItemCorrelationId,
    InboxItemDeduped,
    InboxItemStarted,
    StartInboxItem
  }

  defmodule CorrelatedPayload do
    @behaviour InboxItemCorrelationId

    defstruct [:event_id, :source, :payload, :timestamp]

    @impl true
    def correlation_id(%__MODULE__{event_id: event_id}), do: event_id
  end

  setup do
    original_dedupe_window = Application.get_env(:foreman_server, :inbox_dedupe_window_seconds)

    on_exit(fn ->
      if is_nil(original_dedupe_window) do
        Application.delete_env(:foreman_server, :inbox_dedupe_window_seconds)
      else
        Application.put_env(:foreman_server, :inbox_dedupe_window_seconds, original_dedupe_window)
      end
    end)

    :ok
  end

  test "ingest/2 starts a fresh StartInboxItem, emits InboxItemStarted, and records the dedupe key" do
    server = start_inbox()
    command = start_command("corr-1", "attach_bridge")

    assert {:ok, :started,
            %InboxItemStarted{
              correlation_id: "corr-1",
              source: "attach_bridge",
              payload: %{"attach_bridge" => "corr-1"},
              timestamp: ~U[2026-08-01 12:00:00Z]
            }} = SharedInbox.ingest(command, server: server, now: 0)

    assert_receive {:shared_inbox_event,
                    %InboxItemStarted{
                      correlation_id: "corr-1",
                      source: "attach_bridge",
                      payload: %{"attach_bridge" => "corr-1"},
                      timestamp: ~U[2026-08-01 12:00:00Z]
                    }}

    state = :sys.get_state(server)

    assert state.entries["corr-1"] == %{inserted_at_ms: 0, delivery_status: :persisted}
  end

  test "ingest/2 dedupes a repeated StartInboxItem inside the configured window and emits InboxItemDeduped" do
    server = start_inbox()
    command = start_command("corr-2", "external_trigger")

    assert {:ok, :started, %InboxItemStarted{correlation_id: "corr-2"}} =
             SharedInbox.ingest(command, server: server, now: 0)

    assert_receive {:shared_inbox_event, %InboxItemStarted{correlation_id: "corr-2"}}

    assert {:ok, :deduped,
            %InboxItemDeduped{correlation_id: "corr-2", source: "external_trigger"},
            :persisted} =
             SharedInbox.ingest(command, server: server, now: 60_000)

    assert_receive {:shared_inbox_event,
                    %InboxItemDeduped{correlation_id: "corr-2", source: "external_trigger"}}
  end

  test "ingest/2 starts again after the dedupe window expires" do
    server = start_inbox(dedupe_window_seconds: 1)
    command = start_command("corr-3", "attach_bridge")

    assert {:ok, :started, %InboxItemStarted{}} =
             SharedInbox.ingest(command, server: server, now: 0)

    assert {:ok, :started, %InboxItemStarted{}} =
             SharedInbox.ingest(command, server: server, now: 1_001)
  end

  test "ingest/2 accepts structs exporting correlation_id/1 and derives the source from the struct" do
    server = start_inbox()

    payload = %CorrelatedPayload{
      event_id: "evt-1",
      source: "external_trigger",
      payload: %{trigger_id: "trigger-1"},
      timestamp: ~U[2026-08-01 12:00:00Z]
    }

    assert {:ok, :started,
            %InboxItemStarted{
              correlation_id: "evt-1",
              source: "external_trigger",
              payload: %{trigger_id: "trigger-1"},
              timestamp: ~U[2026-08-01 12:00:00Z]
            }} = SharedInbox.ingest(payload, server: server, now: 0)

    assert_receive {:shared_inbox_event,
                    %InboxItemStarted{
                      correlation_id: "evt-1",
                      source: "external_trigger",
                      payload: %{trigger_id: "trigger-1"},
                      timestamp: ~U[2026-08-01 12:00:00Z]
                    }}

    assert {:ok, :deduped, %InboxItemDeduped{}, :persisted} =
             SharedInbox.ingest(payload, server: server, now: 10)
  end

  test "ingest/2 accepts plain maps carrying correlation_id and source keys" do
    server = start_inbox()

    assert {:ok, :started,
            %InboxItemStarted{
              correlation_id: "corr-4",
              source: "attach_bridge",
              payload: %{correlation_id: "corr-4", source: "attach_bridge"}
            }} =
             SharedInbox.ingest(%{correlation_id: "corr-4", source: "attach_bridge"},
               server: server
             )
  end

  test "Application.put_env overrides the default dedupe window for newly started servers" do
    Application.put_env(:foreman_server, :inbox_dedupe_window_seconds, :infinity)

    server = start_inbox()
    command = start_command("corr-5", "external_trigger")

    assert {:ok, :started, %InboxItemStarted{}} =
             SharedInbox.ingest(command, server: server, now: 0)

    assert {:ok, :deduped, %InboxItemDeduped{correlation_id: "corr-5"}, :persisted} =
             SharedInbox.ingest(command, server: server, now: 9_999_999)
  end

  test "concurrent ingests of the same correlation pair produce one started result and dedupe the rest" do
    server = start_inbox()
    command = start_command("corr-6", "attach_bridge")

    results =
      1..8
      |> Task.async_stream(
        fn _ -> SharedInbox.ingest(command, server: server) end,
        max_concurrency: 8,
        ordered: false,
        timeout: 5_000
      )
      |> Enum.map(fn {:ok, result} -> result end)

    assert Enum.count(results, &match?({:ok, :started, %InboxItemStarted{}}, &1)) == 1
    assert Enum.count(results, &match?({:ok, :deduped, %InboxItemDeduped{}, :persisted}, &1)) == 7
  end

  test "ingest/2 dedupes the same correlation id arriving via a different source within the window" do
    server = start_inbox()

    first =
      start_command("corr-7", "attach_bridge")

    second = %StartInboxItem{
      correlation_id: "corr-7",
      source: "external_trigger",
      payload: %{external_trigger: "corr-7"},
      timestamp: ~U[2026-08-01 12:00:00Z]
    }

    assert {:ok, :started, %InboxItemStarted{correlation_id: "corr-7", source: "attach_bridge"}} =
             SharedInbox.ingest(first, server: server, now: 0)

    assert {:ok, :deduped,
            %InboxItemDeduped{
              correlation_id: "corr-7",
              source: "external_trigger"
            }, :persisted} = SharedInbox.ingest(second, server: server, now: 10)
  end

  test "ingest/2 rejects plain maps missing correlation_id" do
    server = start_inbox()

    assert SharedInbox.ingest(%{source: "attach_bridge"}, server: server) ==
             {:error, :invalid_correlation_id}
  end

  test "ingest/2 rejects plain maps missing source" do
    server = start_inbox()

    assert SharedInbox.ingest(%{correlation_id: "corr-8"}, server: server) ==
             {:error, :missing_source}
  end

  test "ingest/2 returns the typed event and persists through the default EventStore sink" do
    corr = "corr-default-#{System.unique_integer([:positive])}"
    command = start_command(corr, "attach_bridge")
    second = start_command(corr, "external_trigger")

    on_exit(fn ->
      :sys.replace_state(SharedInbox, fn state ->
        %{state | entries: Map.delete(state.entries, corr)}
      end)
    end)

    assert {:ok, :started,
            %InboxItemStarted{
              correlation_id: ^corr,
              source: "attach_bridge"
            }} = SharedInbox.ingest(command)

    assert {:ok, :deduped,
            %InboxItemDeduped{
              correlation_id: ^corr,
              source: "external_trigger"
            }, :persisted} = SharedInbox.ingest(second)

    stream_id = "inbox:#{corr}"
    events = ForemanServer.EventStore.stream(stream_id)

    assert [
             %ForemanServer.Event{
               event_type: "InboxItemStarted",
               stream_id: ^stream_id,
               correlation_id: ^corr,
               payload: started_payload
             } = started_event,
             %ForemanServer.Event{
               event_type: "InboxItemDeduped",
               stream_id: ^stream_id,
               correlation_id: ^corr,
               payload: deduped_payload
             } = deduped_event
           ] = events

    assert started_payload.correlation_id == corr
    assert started_payload.source == "attach_bridge"
    assert started_payload.timestamp == ~U[2026-08-01 12:00:00Z]
    assert is_binary(started_payload.command_id)

    assert deduped_payload.correlation_id == corr
    assert deduped_payload.source == "external_trigger"
    assert is_binary(deduped_payload.command_id)
    refute Map.has_key?(deduped_payload, :timestamp)

    assert started_payload.command_id != deduped_payload.command_id

    assert started_event.stream_version == 1
    assert deduped_event.stream_version == 2
  end

  test "ingest/2 propagates sink failure, leaves the dedupe key unrecorded, and accepts a retry through the same inbox" do
    counter = :atomics.new(1, [])
    corr = "corr-sink-#{System.unique_integer([:positive])}"

    inbox =
      start_inbox(
        event_handler: fn _event ->
          count = :atomics.add_get(counter, 1, 1)

          if count == 1 do
            {:error, :sink_down}
          else
            {:ok, :sent}
          end
        end
      )

    command = start_command(corr, "attach_bridge")

    assert SharedInbox.ingest(command, server: inbox, now: 0) == {:error, :sink_down}

    state_after_failure = :sys.get_state(inbox)
    refute Map.has_key?(state_after_failure.entries, corr)

    assert {:ok, :started,
            %InboxItemStarted{
              correlation_id: ^corr,
              source: "attach_bridge"
            }} = SharedInbox.ingest(command, server: inbox, now: 10)

    state_after_retry = :sys.get_state(inbox)
    assert Map.has_key?(state_after_retry.entries, corr)
  end

  defp start_inbox(opts \\ []) do
    test_pid = self()

    default_opts = [
      name: nil,
      event_handler: fn event ->
        send(test_pid, {:shared_inbox_event, event})
        {:ok, :sent}
      end
    ]

    start_supervised!({SharedInbox, Keyword.merge(default_opts, opts)}, id: make_ref())
  end

  defp start_command(correlation_id, source) do
    %StartInboxItem{
      correlation_id: correlation_id,
      source: source,
      payload: %{source => correlation_id},
      timestamp: ~U[2026-08-01 12:00:00Z]
    }
  end
end
