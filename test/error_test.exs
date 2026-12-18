defmodule T3.ErrorTest do
  use ExUnit.Case, async: true
  alias T3.Error

  test "outcome requires structured delivery evidence" do
    failure = fn tag -> %{"_tag" => "Fail", "error" => %{"_tag" => tag}} end
    declared = failure.("OrchestrationV2ThreadLaunchError")
    denied = failure.("EnvironmentAuthorizationError")
    assert Error.outcome(%Error{kind: :rpc, details: [declared]}) == :rejected
    assert Error.outcome(%Error{kind: :rpc, details: [denied]}) == :unknown
    assert Error.outcome(%Error{kind: :rpc, details: [denied]}, :command) == :rejected

    assert Error.outcome(%Error{kind: :rpc, code: :outcome_unknown, details: [declared]}) ==
             :outcome_unknown

    for code <- [:not_sent, :setup_failed, :invalid_command] do
      assert Error.outcome(%Error{kind: :transport, code: code}) == :not_sent
    end

    for err <- [
          %Error{kind: :rpc, details: [declared, denied]},
          %Error{kind: :timeout},
          %Error{kind: :closed},
          %Error{kind: :rpc, details: [%{"_tag" => "Die"}]}
        ] do
      assert Error.outcome(err) == :unknown
    end
  end

  test "safe summaries preserve SDK kinds and apply command context consistently" do
    for kind <- [:cli, :stream] do
      error = %Error{kind: kind, message: "private", details: %{token: "secret"}}
      assert Error.safe_summary(error) == %{kind: kind, tags: [kind], outcome: :unknown}
    end

    denied = %Error{
      kind: :rpc,
      details: [%{"_tag" => "Fail", "error" => %{"_tag" => "EnvironmentAuthorizationError"}}]
    }

    assert Error.safe_summary(denied).outcome == :unknown
    assert Error.safe_summary(denied, :command).outcome == :rejected

    for code <- [nil, :outcome_unknown, :not_sent, :setup_failed, :invalid_command] do
      assert_raise ArgumentError, fn -> Error.outcome(%{denied | code: code}, :other) end
      assert_raise ArgumentError, fn -> Error.safe_summary(%{denied | code: code}, :other) end
    end
  end

  test "safe labels ignore arbitrary messages and untrusted structured values" do
    secret = String.duplicate("private-token", 100_000)

    for kind <- [:untrusted_private, :rpc, :http],
        code <- [secret, 404],
        details <- [
          %{"not_found" => false},
          [%{"_tag" => "Fail", "error" => %{"_tag" => secret}}]
        ] do
      summary =
        Error.safe_summary(%Error{kind: kind, code: code, message: secret, details: details})

      refute :thread_not_found in summary.tags
      assert :erlang.external_size(summary) < 128
      refute inspect(summary) =~ "private"
    end
  end
end
