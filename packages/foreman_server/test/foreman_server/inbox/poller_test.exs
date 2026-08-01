defmodule ForemanServer.Inbox.PollerTest do
  use ExUnit.Case, async: false

  alias ForemanServer.Inbox.Poller

  defmodule NoopSharedInbox do
    def fetch(_source), do: []
    def ingest(_source, _item), do: {:ok, :persisted}
  end

  defmodule TestPollerFake do
    defstruct owner: nil, items_by_source: %{}, results_by_item: %{}

    def fetch(%__MODULE__{items_by_source: items_by_source}, source) do
      Map.get(items_by_source, source, [])
    end

    def ingest(%__MODULE__{owner: owner, results_by_item: results_by_item}, source, item) do
      send(owner, {:fake_ingest, source, item})

      case Map.get(results_by_item, {source, item}, {:ok, :persisted}) do
        {:raise, exception} -> raise exception
        result -> result
      end
    end
  end

  test "starts with default name when no :name given" do
    pid =
      start_supervised!(
        {Poller, poll_interval_ms: 60_000, phases: [], shared_inbox: NoopSharedInbox},
        id: make_ref()
      )

    assert Process.whereis(Poller) == pid
  end

  test "starts with custom name when :name given" do
    pid =
      start_supervised!(
        {
          Poller,
          [
            name: :custom_poller,
            poll_interval_ms: 60_000,
            phases: [],
            shared_inbox: NoopSharedInbox
          ]
        },
        id: make_ref()
      )

    assert Process.whereis(:custom_poller) == pid
  end

  test ":tick forwards items to shared_inbox.ingest/2 and emits telemetry" do
    handler_id = attach_telemetry_handler!()

    fake = %TestPollerFake{
      owner: self(),
      items_by_source: %{
        "github-prs" => [%{id: 1}, %{id: 2}],
        "linear-webhooks" => [%{id: 3}]
      }
    }

    pid =
      start_supervised!(
        {
          Poller,
          [
            poll_interval_ms: 60_000,
            phases: ["github-prs", "linear-webhooks"],
            shared_inbox: fake
          ]
        },
        id: make_ref()
      )

    send(pid, :tick)

    assert_receive {:fake_ingest, "github-prs", %{id: 1}}
    assert_receive {:fake_ingest, "github-prs", %{id: 2}}
    assert_receive {:fake_ingest, "linear-webhooks", %{id: 3}}

    assert_receive {:poller_telemetry, [:foreman, :inbox, :poller, :tick],
                    %{fetched: 2, deduped: 0}, %{source: "github-prs"}}

    assert_receive {:poller_telemetry, [:foreman, :inbox, :poller, :tick],
                    %{fetched: 1, deduped: 0}, %{source: "linear-webhooks"}}

    detach_telemetry_handler!(handler_id)
  end

  test ":tick counts deduped returns separately from persisted" do
    handler_id = attach_telemetry_handler!()

    fake = %TestPollerFake{
      owner: self(),
      items_by_source: %{"github-prs" => [%{id: 1}, %{id: 2}, %{id: 3}]},
      results_by_item: %{
        {"github-prs", %{id: 1}} => {:ok, :persisted},
        {"github-prs", %{id: 2}} => {:ok, :deduped},
        {"github-prs", %{id: 3}} => {:ok, :persisted}
      }
    }

    pid =
      start_supervised!(
        {Poller, poll_interval_ms: 60_000, phases: ["github-prs"], shared_inbox: fake},
        id: make_ref()
      )

    send(pid, :tick)

    assert_receive {:fake_ingest, "github-prs", %{id: 1}}
    assert_receive {:fake_ingest, "github-prs", %{id: 2}}
    assert_receive {:fake_ingest, "github-prs", %{id: 3}}

    assert_receive {:poller_telemetry, [:foreman, :inbox, :poller, :tick],
                    %{fetched: 3, deduped: 1}, %{source: "github-prs"}}

    detach_telemetry_handler!(handler_id)
  end

  test ":tick ignores error returns in counters" do
    handler_id = attach_telemetry_handler!()

    fake = %TestPollerFake{
      owner: self(),
      items_by_source: %{"github-prs" => [%{id: 1}, %{id: 2}, %{id: 3}]},
      results_by_item: %{
        {"github-prs", %{id: 1}} => {:ok, :persisted},
        {"github-prs", %{id: 2}} => {:error, :rate_limited},
        {"github-prs", %{id: 3}} => {:ok, :deduped}
      }
    }

    pid =
      start_supervised!(
        {Poller, poll_interval_ms: 60_000, phases: ["github-prs"], shared_inbox: fake},
        id: make_ref()
      )

    send(pid, :tick)

    assert_receive {:fake_ingest, "github-prs", %{id: 1}}
    assert_receive {:fake_ingest, "github-prs", %{id: 2}}
    assert_receive {:fake_ingest, "github-prs", %{id: 3}}

    assert_receive {:poller_telemetry, [:foreman, :inbox, :poller, :tick],
                    %{fetched: 3, deduped: 1}, %{source: "github-prs"}}

    detach_telemetry_handler!(handler_id)
  end

  test ":tick swallows ingest errors and continues to later sources" do
    handler_id = attach_telemetry_handler!()

    fake = %TestPollerFake{
      owner: self(),
      items_by_source: %{
        "broken-source" => [%{id: "boom"}],
        "healthy-source" => [%{id: "ok"}]
      },
      results_by_item: %{
        {"broken-source", %{id: "boom"}} => {:raise, RuntimeError.exception("boom")},
        {"healthy-source", %{id: "ok"}} => {:ok, :persisted}
      }
    }

    pid =
      start_supervised!(
        {
          Poller,
          [
            poll_interval_ms: 60_000,
            phases: ["broken-source", "healthy-source"],
            shared_inbox: fake
          ]
        },
        id: make_ref()
      )

    send(pid, :tick)

    assert_receive {:fake_ingest, "broken-source", %{id: "boom"}}
    assert_receive {:fake_ingest, "healthy-source", %{id: "ok"}}

    assert_receive {:poller_telemetry, [:foreman, :inbox, :poller, :tick],
                    %{fetched: 1, deduped: 0}, %{source: "broken-source"}}

    assert_receive {:poller_telemetry, [:foreman, :inbox, :poller, :tick],
                    %{fetched: 1, deduped: 0}, %{source: "healthy-source"}}

    assert Process.alive?(pid)

    detach_telemetry_handler!(handler_id)
  end

  test ":tick surfaces the existing delivery status from a SharedInbox 4-tuple dedupe" do
    handler_id = attach_telemetry_handler!()

    alias ForemanServer.Inbox.SharedSchema.InboxItemDeduped

    dedupe_event = %InboxItemDeduped{correlation_id: "abc", source: "github-prs"}

    fake = %TestPollerFake{
      owner: self(),
      items_by_source: %{"github-prs" => [%{id: 1}]},
      results_by_item: %{
        {"github-prs", %{id: 1}} => {:ok, :deduped, dedupe_event, :persisted}
      }
    }

    pid =
      start_supervised!(
        {Poller, [poll_interval_ms: 60_000, phases: ["github-prs"], shared_inbox: fake]},
        id: make_ref()
      )

    send(pid, :tick)

    assert_receive {:fake_ingest, "github-prs", %{id: 1}}

    assert_receive {:poller_telemetry, [:foreman, :inbox, :poller, :tick],
                    %{fetched: 1, deduped: 1},
                    %{
                      source: "github-prs",
                      existing_delivery_statuses: [:persisted]
                    }}

    detach_telemetry_handler!(handler_id)
  end

  defp attach_telemetry_handler! do
    handler_id = {__MODULE__, self(), make_ref()}

    :ok =
      :telemetry.attach(
        handler_id,
        [:foreman, :inbox, :poller, :tick],
        &__MODULE__.handle_telemetry_event/4,
        self()
      )

    on_exit(fn ->
      :telemetry.detach(handler_id)
    end)

    handler_id
  end

  def handle_telemetry_event(event, measurements, metadata, test_pid) do
    send(test_pid, {:poller_telemetry, event, measurements, metadata})
  end

  defp detach_telemetry_handler!(handler_id) do
    :telemetry.detach(handler_id)
    :ok
  end
end
