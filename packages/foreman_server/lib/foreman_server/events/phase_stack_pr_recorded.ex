defmodule ForemanServer.Events.PhaseStackPrRecorded do
  @moduledoc """
  Typed event emitted when Foreman records a phase-level stack PR outcome.

  `PrAssociated` remains the run-level final PR event. Stack PR metadata is
  scoped to the phase and projected onto `run.stack_prs` / `phase.stack_pr`.
  """

  @enforce_keys [:run_id, :phase_id, :phase_index, :phase_name, :status, :recorded_at]
  @type status :: String.t()
  @type t :: %__MODULE__{
          run_id: String.t(),
          phase_id: String.t(),
          phase_index: pos_integer(),
          phase_name: String.t(),
          status: status(),
          head_branch: String.t() | nil,
          head_sha: String.t() | nil,
          base_branch: String.t() | nil,
          pr_url: String.t() | nil,
          pr_number: non_neg_integer() | nil,
          prior_phase_id: String.t() | nil,
          prior_pr_url: String.t() | nil,
          reason: String.t() | nil,
          recorded_at: non_neg_integer()
        }
  @derive Jason.Encoder
  defstruct [
    :run_id,
    :phase_id,
    :phase_index,
    :phase_name,
    :status,
    :head_branch,
    :head_sha,
    :base_branch,
    :pr_url,
    :pr_number,
    :prior_phase_id,
    :prior_pr_url,
    :reason,
    :recorded_at
  ]
end
