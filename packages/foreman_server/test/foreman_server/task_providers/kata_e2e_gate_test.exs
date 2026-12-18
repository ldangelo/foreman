defmodule ForemanServer.TaskProviders.KataE2EGateTest do
  use ExUnit.Case, async: true

  alias ForemanServer.TestSupport.KataE2EGate

  @ok %{
    required: nil,
    kata_path: "/usr/local/bin/kata",
    kata_home_bytes: 38,
    max_kata_home_bytes: 55
  }

  test "every prerequisite met: run, whether or not the run demands it" do
    assert KataE2EGate.decide(@ok) == :run
    assert KataE2EGate.decide(%{@ok | required: "1"}) == :run
  end

  describe "the variable is unset: today's behaviour, a skip" do
    test "kata missing from PATH skips" do
      assert {:skip, reason} = KataE2EGate.decide(%{@ok | kata_path: nil})
      assert reason =~ "kata is not on PATH"
    end

    test "a $HOME that is too long skips" do
      assert {:skip, reason} = KataE2EGate.decide(%{@ok | kata_home_bytes: 80})
      assert reason =~ "$HOME is too long"
      assert reason =~ "80 > 55"
    end

    test "empty, 0 and false do not demand the e2e" do
      for value <- ["", "0", "false", "FALSE", " 0 "] do
        assert {:skip, _} = KataE2EGate.decide(%{@ok | kata_path: nil, required: value}),
               "#{inspect(value)} must not require the e2e"
      end
    end
  end

  describe "the variable is set: a missing prerequisite fails and says what is missing" do
    test "kata missing from PATH fails" do
      assert {:fail, message} = KataE2EGate.decide(%{@ok | kata_path: nil, required: "1"})
      assert message =~ "FOREMAN_KATA_E2E_REQUIRED is set"
      assert message =~ "kata is not on PATH"
    end

    test "a $HOME that is too long fails" do
      assert {:fail, message} = KataE2EGate.decide(%{@ok | kata_home_bytes: 71, required: "1"})
      assert message =~ "$HOME is too long"
      assert message =~ "71 > 55"
    end

    test "any other non-empty value demands it, so a typo cannot keep the skip" do
      for value <- ["1", "true", "yes", "on"] do
        assert {:fail, _} = KataE2EGate.decide(%{@ok | kata_path: nil, required: value})
      end
    end
  end

  test "the variable name is the one CI sets" do
    assert KataE2EGate.require_env() == "FOREMAN_KATA_E2E_REQUIRED"
  end
end
