defmodule ForemanServer.Workflow.ArtifactStructureTest do
  @moduledoc """
  The section lists in `ArtifactStructure` against the bundled prompts they were taken from
  (foreman-oilgv). Editing a prompt's numbered `**Section**` list without the validator fails here.
  """
  use ExUnit.Case, async: true

  alias ForemanServer.Workflow.ArtifactStructure
  alias ForemanServer.Workflow.ArtifactStructure.Requirement

  @prompts_dir Path.expand("../../../priv/defaults/workflows/prompts", __DIR__)

  # The numbered `**Name**` items under a prompt's "## Output" heading.
  defp output_sections(prompt) do
    [_, output] =
      @prompts_dir |> Path.join(prompt) |> File.read!() |> String.split("## Output", parts: 2)

    [output | _] = String.split(output, ~r/\n## /, parts: 2)

    ~r/^\d+\. \*\*(.+?)\*\*/m
    |> Regex.scan(output, capture: :all_but_first)
    |> List.flatten()
  end

  for %Requirement{prompt: prompt} <- ArtifactStructure.requirements() do
    test "#{prompt}: the validator's sections equal the prompt's Output sections" do
      requirement = ArtifactStructure.requirement_for(unquote(prompt))
      assert requirement.sections == output_sections(unquote(prompt))
    end
  end

  test "every bundled prompt that mandates sections has a requirement" do
    mandating =
      @prompts_dir
      |> File.ls!()
      |> Enum.filter(&String.ends_with?(&1, ".md"))
      |> Enum.reject(&String.starts_with?(&1, "review"))
      |> Enum.filter(&(output_sections(&1) != []))
      |> Enum.sort()

    assert mandating == ArtifactStructure.requirements() |> Enum.map(& &1.prompt) |> Enum.sort()
  end

  describe "check/2" do
    setup do: %{req: ArtifactStructure.requirement_for("fix-plan.md")}

    test "matches headings and bold labels case-insensitively, ignoring numbering and articles",
         %{req: req} do
      body = """
      ## 1. VERDICT
      x
      2. **root cause** — y
      ### Failing Check First:
      **Edits:** z
      > **Verification**
      ## Out of the scope
      """

      assert :ok = ArtifactStructure.check(req, body)
    end

    test "accepts a plural or singular form of a section name" do
      req = ArtifactStructure.requirement_for("fix.md")

      body = """
      ## Root causes
      ## Changes
      ## Deviations from plan
      ## Test
      ## Local verifications
      """

      assert {:error, {:missing_sections, ["Follow-ups"]}} = ArtifactStructure.check(req, body)
      assert :ok = ArtifactStructure.check(req, body <> "## Follow-up\n")
    end

    test "ignores section names that are not headings or bold labels", %{req: req} do
      assert {:error, {:missing_sections, missing}} =
               ArtifactStructure.check(req, "Verdict: fine\nroot cause is here\n")

      assert length(missing) == 6
    end

    test "a custom prompt has no requirement" do
      assert ArtifactStructure.requirement_for("my-plan.md") == nil
      assert ArtifactStructure.requirement_for(nil) == nil
    end
  end
end
