defmodule T3.CLITest do
  use ExUnit.Case, async: true
  alias T3.CLI

  setup do
    dir = Path.join(System.tmp_dir!(), "t3-cli-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    exe = Path.join(dir, "fixture")

    File.write!(exe, """
    #!/bin/sh
    case "$1" in
      --help) printf 'SUBCOMMANDS\n  project    Manage projects.\n  service    Manage service.\n';;
      --version) printf 't3 fixture';;
      fail) printf 'failure details' >&2; exit 7;;
      json) printf 'diagnostic' >&2; printf '{}';;
      wait) exec /bin/sleep 10;;
      wait-pid) printf '%s' "$$" > wait.pid; exec /bin/sleep 10;;
      stdin) exec /bin/cat;;
      flood) printf '012345678901234567890123456789';;
      env) printf '%s' "$T3_TEST_VALUE";;
      home) printf '%s' "${HOME+x}";;
      *) printf '%s\n' "$@";;
    esac
    """)

    File.chmod!(exe, 0o700)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, cli: CLI.new(executable: exe, cwd: dir)}
  end

  test "literal argv, version, help and installed command discovery", %{cli: cli} do
    assert {:ok, %{output: "t3 fixture"}} = CLI.version(cli)
    assert {:ok, [%{name: "project"}, %{name: "service"}]} = CLI.commands(cli)
    assert {:ok, %{output: output}} = CLI.run(cli, ["$(touch sentinel)", "a b", "`id`", "--flag"])
    assert output == "$(touch sentinel)\na b\n`id`\n--flag\n"
    refute File.exists?(Path.join(cli.cwd, "sentinel"))
  end

  test "machine-readable stdout is opt-in and diagnostics stay combined by default", %{cli: cli} do
    assert {:ok, %{output: output}} = CLI.run(cli, ["json"])
    assert output =~ "diagnostic"
    assert output =~ "{}"
    assert {:ok, %{output: "{}"}} = CLI.run(cli, ["json"], stderr: :discard)
  end

  test "uses T3CODE_CLI_PATH when the executable option is defaulted", %{cli: cli} do
    previous = System.get_env("T3CODE_CLI_PATH")
    System.put_env("T3CODE_CLI_PATH", cli.executable)

    try do
      assert CLI.new().executable == cli.executable
      assert CLI.new(executable: "t3").executable == "t3"
      assert CLI.new(executable: cli.executable).executable == cli.executable
    after
      if previous,
        do: System.put_env("T3CODE_CLI_PATH", previous),
        else: System.delete_env("T3CODE_CLI_PATH")
    end
  end

  test "CLI telemetry records a run without arguments or output", %{cli: cli} do
    id = {__MODULE__, self(), make_ref()}
    events = [[:t3, :cli, :run, :start], [:t3, :cli, :run, :stop]]
    :ok = :telemetry.attach_many(id, events, &T3.TelemetryTestHandler.handle/4, self())

    try do
      assert {:ok, _} = CLI.run(cli, ["hello-secret"])
      assert_receive {:telemetry_event, [:t3, :cli, :run, :start], _, %{}}
      assert_receive {:telemetry_event, [:t3, :cli, :run, :stop], _, %{outcome: :ok} = metadata}
      refute inspect(metadata) =~ "hello-secret"
    after
      :telemetry.detach(id)
    end
  end

  @tag capture_log: true
  test "fast commands still deliver exit and output after their OS pid disappears" do
    cli = CLI.new(executable: System.find_executable("true"))
    # A rapid exit can precede the optional OS-pid query. Exercise the real
    # executable repeatedly to cover both orders without mocking Exile internals.
    for _ <- 1..300 do
      assert {:ok, %{exit_status: 0, output: ""}} = CLI.run(cli, [])
    end
  end

  test "exit status, merged stderr, environment and redaction", %{cli: cli} do
    assert {:error, %T3.Error{kind: :cli, code: 7, details: %{output: "failure details"}}} =
             CLI.run(cli, ["fail"])

    assert {:ok, result} = CLI.run(%{cli | env: [{"T3_TEST_VALUE", "private-value"}]}, ["env"])
    assert result.output == "private-value"
    assert {:ok, %{output: ""}} = CLI.run(%{cli | env: [{"HOME", nil}]}, ["home"])
    refute inspect(result) =~ "private-value"
    refute inspect(%{cli | env: [{"SECRET", "private-value"}]}) =~ "private-value"
  end

  test "deadline, missing executable and output cap", %{cli: cli} do
    assert {:error, %{code: :timeout}} = CLI.run(%{cli | timeout: 20}, ["wait"])
    assert {:error, %{code: :output_limit}} = CLI.run(%{cli | max_output_bytes: 10}, ["flood"])
    assert {:error, %{code: :not_found}} = CLI.version(CLI.new(executable: "/missing/t3"))
  end

  test "finite stdin input and explicit streaming stdin EOF", %{cli: cli} do
    assert {:ok, %{output: "hello world"}} = CLI.run(cli, ["stdin"], input: ["hello ", "world"])
    assert {:ok, %{output: ""}} = CLI.run(cli, ["stdin"])

    other_owner =
      spawn(fn ->
        receive do
          :stop -> :ok
        end
      end)

    try do
      assert {:ok, %{output: "owned by caller"}} =
               CLI.run(cli, ["stdin"], input: "owned by caller", owner: other_owner)
    after
      send(other_owner, :stop)
    end

    {:ok, runner} = CLI.stream(cli, ["stdin"])
    assert :ok = CLI.write(runner, "interactive")
    assert_receive {:t3_cli, ^runner, {:data, "interactive"}}
    assert :ok = CLI.close_stdin(runner)
    assert_receive {:t3_cli, ^runner, {:exit, %{exit_status: 0, output: "interactive"}}}
  end

  test "timeout and cancellation terminate the actual executable", %{cli: cli} do
    # exec preserves the shell's PID. Record it in the fixture so the test
    # doesn't have to query the runner before its deadline under CI load.
    {:ok, runner} = CLI.stream(%{cli | timeout: 1_000}, ["wait-pid"])
    assert_receive {:t3_cli, ^runner, {:error, %{code: :timeout}}}
    os_pid = Path.join(cli.cwd, "wait.pid") |> File.read!() |> String.to_integer()
    assert_dead(os_pid)

    {:ok, runner} = CLI.stream(cli, ["wait"])
    {:ok, os_pid} = CLI.os_pid(runner)
    :ok = CLI.cancel(runner)
    assert_dead(os_pid)
  end

  @tag capture_log: true
  test "owner death terminates its executable", %{cli: cli} do
    test = self()

    owner =
      spawn(fn ->
        {:ok, runner} = CLI.stream(cli, ["wait"])
        {:ok, os_pid} = CLI.os_pid(runner)
        send(test, {:os_pid, os_pid})

        receive do
          :stop -> :ok
        end
      end)

    assert_receive {:os_pid, os_pid}
    Process.exit(owner, :kill)
    assert_dead(os_pid)
  end

  defp assert_dead(os_pid, attempts \\ 200) do
    {_output, status} =
      System.cmd("/bin/kill", ["-0", Integer.to_string(os_pid)], stderr_to_stdout: true)

    cond do
      status != 0 ->
        :ok

      attempts > 0 ->
        Process.sleep(10)
        assert_dead(os_pid, attempts - 1)

      true ->
        flunk("external process #{os_pid} survived cleanup")
    end
  end

  test "stream events and cancellation", %{cli: cli} do
    assert {:ok, runner} = CLI.stream(cli, ["hello"])
    assert_receive {:t3_cli, ^runner, {:data, "hello\n"}}
    assert_receive {:t3_cli, ^runner, {:exit, %{exit_status: 0}}}
    assert {:ok, runner} = CLI.stream(cli, ["wait"])
    assert :ok = CLI.cancel(runner)
    assert_receive {:t3_cli, ^runner, {:error, %{code: :cancelled}}}
  end
end
