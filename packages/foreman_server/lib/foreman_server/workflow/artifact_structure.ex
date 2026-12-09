defmodule ForemanServer.Workflow.ArtifactStructure do
  @moduledoc """
  The structural check on an agent phase's declared artifact (foreman-oilgv).

  The presence gate (`phase_artifact_missing | empty | unreadable`) cannot see a degenerate turn that
  leaves a short or long JUNK file: a `fix` plan phase once finished `completed` with a PLAN.md that
  held only `{"path":"...","line_start":100,"line_end":250}`, and the fix phase then implemented it
  literally. A size threshold is the wrong check (junk can be long), so this mirrors the review gate
  and looks at structure: the sections the phase's own prompt mandates.

  ## Keying

  The requirement is keyed on the phase's `prompt:` file name (`fix-plan.md`, `fix.md`, `assess.md`,
  `discover.md`, `implement.md`, `verify.md`, `release.md`), because the prompt is what mandates the
  sections. A custom workflow that merely names its artifact `PLAN.md` but uses its own prompt gets
  the presence check only.

  ## Matching

  ALL mandated sections must be present: a truncated report (3 of 6) is the degenerate shape. The
  tolerance is in the matching, not the count. A section is present when a line is a markdown heading
  (`## 2. Root cause`) or opens with a bold label (`1. **Root cause** — ...`); names compare
  case-insensitively, ignoring numbering, punctuation and the articles a/an/the (`Deviations from
  plan` matches `Deviations from the plan`). A section whose body is `Unknown` is present.

  ## Blocked

  `fix-plan.md` and `fix.md` sanction a sole-content `Blocked: <reason>` artifact (no issue
  description / no plan found). A trimmed single-line artifact starting `Blocked:` is valid for those
  two prompts.

  ## Drift

  `requirements/0` is the source for the lists. A test parses each bundled prompt's numbered
  `**Name**` list and asserts equality with it, so editing a prompt without this module fails the build.
  """

  alias ForemanServer.Workflow.ArtifactStructure.Requirement

  @typedoc "Why the artifact is malformed: the mandated sections that were not found."
  @type reason :: {:missing_sections, [String.t(), ...]}

  @requirements [
    %Requirement{
      prompt: "fix-plan.md",
      blocked?: true,
      sections: [
        "Verdict",
        "Root cause",
        "Failing check first",
        "Edits",
        "Verification",
        "Out of scope"
      ]
    },
    %Requirement{
      prompt: "fix.md",
      blocked?: true,
      sections: [
        "Root cause",
        "Change",
        "Deviations from the plan",
        "Tests",
        "Local verification",
        "Follow-ups"
      ]
    },
    %Requirement{
      prompt: "assess.md",
      sections: ["Scope", "Impact", "Risks", "Test plan", "Rollback"]
    },
    %Requirement{
      prompt: "discover.md",
      sections: [
        "Request summary",
        "Relevant files",
        "Existing patterns",
        "Risks",
        "Open questions"
      ]
    },
    %Requirement{
      prompt: "implement.md",
      sections: ["Files changed", "Behaviour", "Tests", "Follow-ups", "Local verification"]
    },
    %Requirement{
      prompt: "verify.md",
      sections: [
        "Checks run",
        "Pass / fail summary",
        "Failures",
        "Coverage",
        "Recommendation"
      ]
    },
    %Requirement{
      prompt: "release.md",
      sections: [
        "Final state",
        "Operator actions",
        "Follow-ups",
        "Verification evidence",
        "Rollback note"
      ]
    }
  ]

  @doc "Every bundled requirement (the drift test reads this)."
  @spec requirements() :: [Requirement.t()]
  def requirements, do: @requirements

  @doc """
  The requirement for a phase's `prompt:` value, or `nil` when it is not a bundled prompt (a custom
  workflow's own prompt).
  """
  @spec requirement_for(term()) :: Requirement.t() | nil
  def requirement_for(prompt) when is_binary(prompt),
    do: Enum.find(@requirements, &(&1.prompt == Path.basename(prompt)))

  def requirement_for(_prompt), do: nil

  @doc "Checks `contents` against a requirement: `:ok`, or the missing section names."
  @spec check(Requirement.t(), String.t()) :: :ok | {:error, reason()}
  def check(%Requirement{} = requirement, contents) when is_binary(contents) do
    if requirement.blocked? and blocked?(contents) do
      :ok
    else
      labels = contents |> String.split(~r/\R/) |> Enum.flat_map(&label/1)

      missing =
        Enum.reject(requirement.sections, fn name ->
          stem = name |> normalize() |> String.replace_suffix("s", "")
          Enum.any?(labels, &label_matches?(&1, stem))
        end)

      if missing == [], do: :ok, else: {:error, {:missing_sections, missing}}
    end
  end

  # A label matches a section when it is the name (singular or plural, `Change` / `Changes`) or starts
  # with it as whole words (`Root cause — where`).
  defp label_matches?(label, stem),
    do: label in [stem, stem <> "s"] or String.starts_with?(label, [stem <> " ", stem <> "s "])

  # The prompt-sanctioned sole-content `Blocked: <reason>` artifact: ONE non-empty line, matched as
  # tolerantly as a section label (blockquote, heading and list markers and emphasis stripped,
  # case-insensitive), so `**Blocked**: ...` and `> Blocked: ...` count. A multi-line report that
  # merely opens with `Blocked:` is not the sanctioned artifact.
  defp blocked?(contents) do
    trimmed = String.trim(contents)

    trimmed != "" and not String.contains?(trimmed, "\n") and
      trimmed
      |> String.replace(~r/^(?:[>#]+\s*|[-*+]\s+|\d+[.)]\s+)+/u, "")
      |> String.replace(~r/[*_`]/u, "")
      |> String.downcase()
      |> String.starts_with?("blocked:")
  end

  # The normalized label of a heading or bold-label line, or [] for any other line.
  defp label(line) do
    line = line |> String.trim_leading() |> String.replace(~r/^>\s*/, "")

    cond do
      match?([_, _], Regex.run(~r/^\#{1,6}\s+(.*)$/u, line)) ->
        [_, rest] = Regex.run(~r/^\#{1,6}\s+(.*)$/u, line)
        [normalize(rest)]

      true ->
        stripped = String.replace(line, ~r/^(?:[-*+]|\d+[.)])\s+/, "")

        case Regex.run(~r/^(?:\*\*|__)(.+?)(?:\*\*|__)/u, stripped) do
          [_, bold] -> [normalize(bold)]
          nil -> []
        end
    end
  end

  # Lowercase, drop emphasis/punctuation, numbering and articles, collapse whitespace.
  defp normalize(text) do
    text
    |> String.downcase()
    |> String.replace(~r/^\s*\d+[.)]\s*/, "")
    |> String.replace(~r/[^\p{L}\p{N}]+/u, " ")
    |> String.split(" ", trim: true)
    |> Enum.reject(&(&1 in ["a", "an", "the"]))
    |> Enum.join(" ")
  end
end
