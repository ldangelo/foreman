defmodule ForemanServer.TestSupport.KataE2EGate do
  @moduledoc """
  Decides what `kata_e2e_test.exs` does about its prerequisites: the real `kata` binary on `PATH`
  and a `$HOME` short enough for the scratch `KATA_HOME` (kata's daemon unix socket path).

  Pure: the caller passes what it observed, so every outcome is testable without touching the
  environment. The e2e module calls `decide/1` at compile time (a test file is compiled on every
  `mix test`, so the variable is read per run).

    * `:run` - every prerequisite is met.
    * `{:skip, reason}` - a prerequisite is missing and the run did not demand the e2e. This is the
      default and what a developer machine without `kata`, or the local-ci gate, gets.
    * `{:fail, reason}` - a prerequisite is missing and `FOREMAN_KATA_E2E_REQUIRED` is set. The
      e2e module turns it into a failing `setup_all`, so a CI job that was meant to run the real
      binary goes red instead of passing on a skip.
  """

  @require_env "FOREMAN_KATA_E2E_REQUIRED"

  @type observed :: %{
          required: String.t() | nil,
          kata_path: String.t() | nil,
          kata_home_bytes: non_neg_integer(),
          max_kata_home_bytes: non_neg_integer()
        }

  @doc "The name of the opt-in environment variable."
  @spec require_env() :: String.t()
  def require_env, do: @require_env

  @doc """
  True when `value` (the raw environment value) demands the e2e. Unset, empty, `0` and `false`
  (any case) do not; every other value does, so a typo such as `yes` fails loudly rather than
  silently keeping the skip.
  """
  @spec required?(String.t() | nil) :: boolean()
  def required?(nil), do: false

  def required?(value) when is_binary(value) do
    String.downcase(String.trim(value)) not in ["", "0", "false"]
  end

  @doc "Reads the real environment (the variable and `PATH`) into the shape `decide/1` takes."
  @spec observe(non_neg_integer(), non_neg_integer()) :: observed()
  def observe(kata_home_bytes, max_kata_home_bytes) do
    %{
      required: System.get_env(@require_env),
      kata_path: System.find_executable("kata"),
      kata_home_bytes: kata_home_bytes,
      max_kata_home_bytes: max_kata_home_bytes
    }
  end

  @spec decide(observed()) :: :run | {:skip, String.t()} | {:fail, String.t()}
  def decide(%{} = observed) do
    case missing(observed) do
      nil ->
        :run

      reason ->
        if required?(observed.required),
          do: {:fail, required_message(reason)},
          else: {:skip, reason}
    end
  end

  defp missing(%{kata_path: nil}),
    do: "kata is not on PATH: the Kata end-to-end test needs the real binary"

  defp missing(%{kata_home_bytes: bytes, max_kata_home_bytes: max}) when bytes > max,
    do: "$HOME is too long for kata's daemon socket (#{bytes} > #{max} bytes of KATA_HOME)"

  defp missing(_observed), do: nil

  defp required_message(reason) do
    "#{@require_env} is set, so the real-kata end-to-end test must run, but it cannot: #{reason}. " <>
      "Install kata (CI pins v0.23.0, see .github/workflows/ci.yml) and put it on PATH, or " <>
      "unset #{@require_env} to let the module skip."
  end
end
