defmodule ForemanServer.Inbox.SharedSchema do
  @moduledoc "Shared command/event schema for normalized inbox ingestion."

  defmodule StartInboxItem do
    @moduledoc "Command struct for starting a normalized inbox item."

    @derive Jason.Encoder
    @enforce_keys [:correlation_id, :source, :payload, :timestamp]
    defstruct [:correlation_id, :source, :payload, :timestamp]

    @type t :: %__MODULE__{
            correlation_id: String.t(),
            source: String.t(),
            payload: map(),
            timestamp: DateTime.t()
          }
  end

  defmodule InboxItemStarted do
    @moduledoc "Event struct emitted when a normalized inbox item enters the shared inbox."

    @derive Jason.Encoder
    @enforce_keys [:correlation_id, :source, :payload, :timestamp]
    defstruct [:correlation_id, :source, :payload, :timestamp]

    @type t :: %__MODULE__{
            correlation_id: String.t(),
            source: String.t(),
            payload: map(),
            timestamp: DateTime.t()
          }
  end

  defmodule InboxItemDeduped do
    @moduledoc "Event struct emitted when a normalized inbox item is deduplicated."

    @derive Jason.Encoder
    @enforce_keys [:correlation_id, :source]
    defstruct [:correlation_id, :source]

    @type t :: %__MODULE__{
            correlation_id: String.t(),
            source: String.t()
          }
  end

  defmodule InboxItemCorrelationId do
    @moduledoc "Behaviour for deriving a stable inbox correlation id from a command or payload."

    @doc "Returns the normalized inbox correlation id for a command struct or source payload."
    @callback correlation_id(command_or_payload :: struct() | map()) :: String.t()
  end
end
