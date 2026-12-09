defmodule ForemanServer.Workflow.ArtifactStructure.Requirement do
  @moduledoc "The sections one bundled prompt mandates for one artifact."
  @enforce_keys [:prompt, :sections]
  defstruct [:prompt, :sections, blocked?: false]

  @type t :: %__MODULE__{
          prompt: String.t(),
          sections: [String.t(), ...],
          blocked?: boolean()
        }
end
