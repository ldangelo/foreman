defmodule ForemanServer.Inbox.SharedSchemaTest do
  use ExUnit.Case, async: true

  alias ForemanServer.Inbox.SharedSchema.{
    InboxItemCorrelationId,
    InboxItemDeduped,
    InboxItemStarted,
    StartInboxItem
  }

  defmodule DummyCorrelationId do
    @behaviour InboxItemCorrelationId

    @impl true
    def correlation_id(%{correlation_id: correlation_id}), do: correlation_id

    def correlation_id(%{"correlation_id" => correlation_id}), do: correlation_id

    def correlation_id(%{event_id: event_id}), do: event_id
  end

  test "StartInboxItem constructs with required fields" do
    timestamp = DateTime.utc_now()

    command = %StartInboxItem{
      correlation_id: "corr-1",
      source: "attach_bridge",
      payload: %{event_id: "evt-1"},
      timestamp: timestamp
    }

    assert command.correlation_id == "corr-1"
    assert command.source == "attach_bridge"
    assert command.payload == %{event_id: "evt-1"}
    assert command.timestamp == timestamp
  end

  test "InboxItemStarted field set matches applied command fields" do
    timestamp = DateTime.utc_now()

    command = %StartInboxItem{
      correlation_id: "corr-2",
      source: "external_trigger",
      payload: %{trigger_id: "trigger-1"},
      timestamp: timestamp
    }

    event = %InboxItemStarted{
      correlation_id: command.correlation_id,
      source: command.source,
      payload: command.payload,
      timestamp: command.timestamp
    }

    assert event.correlation_id == command.correlation_id
    assert event.source == command.source
    assert event.payload == %{trigger_id: "trigger-1"}
    assert event.timestamp == timestamp
  end

  test "InboxItemDeduped captures the deduped correlation pair" do
    event = %InboxItemDeduped{correlation_id: "corr-2", source: "external_trigger"}

    assert event.correlation_id == "corr-2"
    assert event.source == "external_trigger"
  end

  test "InboxItemCorrelationId exposes correlation_id/1 callback" do
    assert InboxItemCorrelationId.behaviour_info(:callbacks) == [correlation_id: 1]
  end

  test "dummy behaviour implementation compiles and exports correlation_id/1" do
    assert function_exported?(DummyCorrelationId, :correlation_id, 1)
    assert DummyCorrelationId.correlation_id(%{correlation_id: "corr-3"}) == "corr-3"
    assert DummyCorrelationId.correlation_id(%{"correlation_id" => "corr-4"}) == "corr-4"
    assert DummyCorrelationId.correlation_id(%{event_id: "evt-5"}) == "evt-5"
  end
end
