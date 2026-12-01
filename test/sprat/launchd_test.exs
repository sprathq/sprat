defmodule Sprat.LaunchdTest do
  use ExUnit.Case, async: true

  alias Sprat.Launchd

  # No waiting on a label launchd never lets go of.
  @fast [timeout_ms: 0, poll_ms: 0, settle_ms: 0]

  @print_running """
  gui/501/dev.sprat.serve = {
  \tactive count = 1
  \tpath = /Users/me/Library/LaunchAgents/dev.sprat.serve.plist
  \tstate = running

  \tprogram = /Users/me/.local/bin/sprat
  \targuments = {
  \t\t/Users/me/.local/bin/sprat
  \t\tserve
  \t}
  \tpid = 80471
  }
  """

  # A runner that answers each command from `script` (keyed by the command's
  # first two words) and records every call in the test process's mailbox.
  defp runner(script) do
    fn [cmd | args] = call ->
      send(self(), {:ran, call})

      key = Enum.join([cmd | Enum.take(args, 1)], " ")

      case Map.fetch(script, key) do
        {:ok, fun} when is_function(fun, 1) -> fun.(call)
        {:ok, result} -> result
        :error -> {"", 0}
      end
    end
  end

  # A stand-in for launchd itself. `bootout` of a held label returns at
  # once, but the label stays listed for `linger` more `print`s (the process
  # is still exiting); `bootstrap` fails with the real EIO while it is held.
  defp launchd_sim(opts) do
    {:ok, st} =
      Agent.start_link(fn -> %{loaded: Keyword.get(opts, :loaded, false), stopping: nil} end)

    linger = Keyword.get(opts, :linger, 0)

    %{
      "launchctl bootout" => fn _ ->
        if Agent.get(st, & &1.loaded) do
          Agent.update(st, &%{&1 | stopping: linger})
          {"", 0}
        else
          {"Boot-out failed: 3: No such process\n", 3}
        end
      end,
      "launchctl bootstrap" => fn _ ->
        if Agent.get(st, & &1.loaded) do
          {"Bootstrap failed: 5: Input/output error\n", 5}
        else
          Agent.update(st, fn _ -> %{loaded: true, stopping: nil} end)
          {"", 0}
        end
      end,
      "launchctl print" => fn _ ->
        case Agent.get(st, & &1) do
          %{loaded: false} ->
            {"Could not find service", 113}

          %{stopping: nil} ->
            {@print_running, 0}

          %{stopping: 0} ->
            Agent.update(st, fn _ -> %{loaded: false, stopping: nil} end)
            {"Could not find service", 113}

          %{stopping: n} ->
            Agent.update(st, &%{&1 | stopping: n - 1})
            {@print_running, 0}
        end
      end
    }
  end

  defp bootstraps_ran do
    {:messages, msgs} = Process.info(self(), :messages)
    Enum.count(msgs, &match?({:ran, ["launchctl", "bootstrap" | _]}, &1))
  end

  defp ok_env(_ctx) do
    dir = Path.join(System.tmp_dir!(), "sprat-launchd-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    plist = Path.join(dir, "dev.sprat.serve.plist")
    File.write!(plist, "<plist/>")
    bin = Path.join(dir, "sprat")
    File.write!(bin, "#!/bin/sh\n")
    File.chmod!(bin, 0o755)
    on_exit(fn -> File.rm_rf!(dir) end)
    %{plist: plist, bin: bin, dir: dir}
  end

  describe "load/4" do
    setup :ok_env

    test "boots the label out before bootstrapping, then reports what runs", ctx do
      run =
        runner(
          Map.merge(launchd_sim(loaded: false), %{
            "id -u" => {"501\n", 0},
            "plutil -lint" => {"#{ctx.plist}: OK\n", 0}
          })
        )

      assert {:ok, st} = Launchd.load(ctx.plist, ctx.bin, run, @fast)
      assert st == %{state: "running", pid: 80471, program: "/Users/me/.local/bin/sprat"}

      # the "No such process" bootout of a label that was not loaded is ignored
      assert_received {:ran, ["launchctl", "bootout", "gui/501/dev.sprat.serve"]}
      assert_received {:ran, ["launchctl", "bootstrap", "gui/501", plist]}
      assert plist == ctx.plist
      assert_received {:ran, ["launchctl", "print", "gui/501/dev.sprat.serve"]}
    end

    test "the second load (an upgrade) waits for launchd to let go, then replaces the job",
         ctx do
      run = runner(launchd_sim(loaded: true, linger: 2))

      assert {:ok, %{pid: 80471}} =
               Launchd.load(ctx.plist, ctx.bin, run, timeout_ms: 5_000, poll_ms: 1)

      assert {:ok, %{pid: 80471}} =
               Launchd.load(ctx.plist, ctx.bin, run, timeout_ms: 5_000, poll_ms: 1)

      # one bootstrap per load: none was attempted while the label was held
      assert bootstraps_ran() == 2
    end

    test "a label launchd never lets go of is reported with the pid and the way out", ctx do
      run = runner(%{"launchctl print" => {@print_running, 0}})

      assert {:error, msg} = Launchd.load(ctx.plist, ctx.bin, run, @fast)
      assert msg =~ "still holds dev.sprat.serve (pid 80471)"
      assert msg =~ "launchctl bootout gui/"
      assert bootstraps_ran() == 0
    end

    test "a bootstrap that fails while something re-holds the label names the holder", ctx do
      # free while we wait, held again by the time bootstrap fails (another
      # install racing us): the error says who holds it.
      {:ok, n} = Agent.start_link(fn -> 0 end)

      run =
        runner(%{
          "launchctl bootstrap" => {"Bootstrap failed: 5: Input/output error\n", 5},
          "launchctl print" => fn _ ->
            case Agent.get_and_update(n, &{&1, &1 + 1}) do
              0 -> {"Could not find service", 113}
              _ -> {@print_running, 0}
            end
          end
        })

      assert {:error, msg} = Launchd.load(ctx.plist, ctx.bin, run, @fast)
      assert msg =~ "still holds dev.sprat.serve (pid 80471)"
      assert msg =~ "launchctl bootout gui/"
    end

    test "a bootstrap that fails for another reason shows launchctl's words and the lint command",
         ctx do
      run =
        runner(%{
          "launchctl bootstrap" =>
            {"Bootstrap failed: 125: Domain does not support specified action\n", 125},
          "launchctl print" => {"Could not find service", 113}
        })

      assert {:error, msg} = Launchd.load(ctx.plist, ctx.bin, run, @fast)
      assert msg =~ "exit 125"
      assert msg =~ "Domain does not support"
      assert msg =~ "plutil -lint #{ctx.plist}"
    end

    test "a successful bootstrap that launchd then does not list is an error, not a success",
         ctx do
      run = runner(%{"launchctl print" => {"Could not find service", 113}})

      assert {:error, msg} = Launchd.load(ctx.plist, ctx.bin, run, @fast)
      assert msg =~ "does not list dev.sprat.serve"
      assert msg =~ "serve.log"
    end

    test "never touches launchd when the plist is missing", ctx do
      run = runner(%{})
      missing = Path.join(ctx.dir, "nope.plist")

      assert {:error, msg} = Launchd.load(missing, ctx.bin, run, @fast)
      assert msg =~ "does not exist"
      refute_received {:ran, ["launchctl" | _]}
    end

    test "never touches launchd when the program is not executable", ctx do
      File.chmod!(ctx.bin, 0o644)
      run = runner(%{})

      assert {:error, msg} = Launchd.load(ctx.plist, ctx.bin, run, @fast)
      assert msg =~ "not an executable file"
      assert msg =~ "PATH"
      refute_received {:ran, ["launchctl" | _]}
    end

    test "a program that does not exist (a bare `sprat` off PATH) is caught the same way", ctx do
      run = runner(%{})
      assert {:error, msg} = Launchd.load(ctx.plist, "sprat", run, @fast)
      assert msg =~ "sprat is not an executable file"
      refute_received {:ran, ["launchctl" | _]}
    end

    test "an invalid plist is reported with plutil's words before any launchctl call", ctx do
      run =
        runner(%{"plutil -lint" => {"#{ctx.plist}: Encountered unexpected character\n", 1}})

      assert {:error, msg} = Launchd.load(ctx.plist, ctx.bin, run, @fast)
      assert msg =~ "not a valid plist"
      assert msg =~ "unexpected character"
      refute_received {:ran, ["launchctl" | _]}
    end

    test "a machine without plutil skips the lint", ctx do
      run =
        runner(
          Map.put(launchd_sim(loaded: false), "plutil -lint", {"plutil: command not found", 127})
        )

      assert {:ok, _} = Launchd.load(ctx.plist, ctx.bin, run, @fast)
    end
  end

  describe "load/4 right after bootstrap" do
    setup :ok_env

    test "waits past launchd's xpcproxy exec phase before reporting the state", ctx do
      {:ok, n} = Agent.start_link(fn -> 0 end)
      exec_phase = String.replace(@print_running, "state = running", "state = xpcproxy")

      run =
        runner(%{
          "launchctl print" => fn _ ->
            case Agent.get_and_update(n, &{&1, &1 + 1}) do
              0 -> {"Could not find service", 113}
              k when k < 3 -> {exec_phase, 0}
              _ -> {@print_running, 0}
            end
          end
        })

      assert {:ok, %{state: "running", pid: 80471}} =
               Launchd.load(ctx.plist, ctx.bin, run, timeout_ms: 0, poll_ms: 1, settle_ms: 5_000)
    end

    test "reports the exec phase as it is when it never settles", ctx do
      {:ok, n} = Agent.start_link(fn -> 0 end)
      exec_phase = String.replace(@print_running, "state = running", "state = xpcproxy")

      run =
        runner(%{
          "launchctl print" => fn _ ->
            case Agent.get_and_update(n, &{&1, &1 + 1}) do
              0 -> {"Could not find service", 113}
              _ -> {exec_phase, 0}
            end
          end
        })

      assert {:ok, %{state: "xpcproxy"}} = Launchd.load(ctx.plist, ctx.bin, run, @fast)
    end
  end

  describe "unload/1" do
    test "boots the label out and succeeds even when it was not loaded" do
      run = runner(%{"launchctl bootout" => {"Boot-out failed: 3: No such process\n", 3}})
      assert :ok = Launchd.unload(run)
      assert_received {:ran, ["launchctl", "bootout", "gui/" <> _]}
    end
  end

  describe "status/1 and parse_print/1" do
    test "reads state, pid and program from launchctl print" do
      assert Launchd.parse_print(@print_running) ==
               %{state: "running", pid: 80471, program: "/Users/me/.local/bin/sprat"}
    end

    test "a job between runs has no pid" do
      out = String.replace(@print_running, "\tpid = 80471\n", "")
      assert %{state: "running", pid: nil} = Launchd.parse_print(out)
    end

    test "is :not_loaded when launchctl cannot find the service" do
      run =
        runner(%{
          "launchctl print" =>
            {"Could not find service \"dev.sprat.serve\" in domain for port", 113}
        })

      assert :not_loaded = Launchd.status(run)
    end
  end

  describe "program_warning/1" do
    test "flags a program inside a build or versioned release directory" do
      assert Launchd.program_warning("/x/sprat/_build/prod/rel/sprat_rt/bin/sprat") =~
               "upgrade replaces"

      assert Launchd.program_warning("/Users/me/.local/lib/sprat/versions/0.4.4/bin/sprat") =~
               "stable link"
    end

    test "says nothing for the stable link" do
      assert Launchd.program_warning("/Users/me/.local/bin/sprat") == nil
      assert Launchd.program_warning("/opt/homebrew/bin/sprat") == nil
    end
  end

  describe "program/3: which sprat the agent runs" do
    @root "/opt/homebrew/Cellar/sprat/0.4.9/libexec"
    @path "#{@root}/erts-16/bin:#{@root}/bin:/opt/homebrew/bin:/usr/bin"

    test "the first sprat on PATH outside the release root, not the release's own copy" do
      exists = &(&1 in ["#{@root}/bin/sprat", "/opt/homebrew/bin/sprat"])
      assert Launchd.program(@path, @root, exists) == "/opt/homebrew/bin/sprat"
    end

    test "the installer's link wins over Homebrew's when it comes first" do
      path = "/Users/me/.local/bin:" <> @path

      exists =
        &(&1 in ["#{@root}/bin/sprat", "/Users/me/.local/bin/sprat", "/opt/homebrew/bin/sprat"])

      assert Launchd.program(path, @root, exists) == "/Users/me/.local/bin/sprat"
    end

    test "with nothing else on PATH, the release's own bin/sprat (and a warning)" do
      exists = &(&1 == "#{@root}/bin/sprat")
      assert Launchd.program(@path, @root, exists) == "#{@root}/bin/sprat"
      assert Launchd.program_warning("#{@root}/bin/sprat") =~ "versioned release directory"
    end

    test "outside a release: whatever is on PATH, else bare sprat" do
      assert Launchd.program("/usr/local/bin:/usr/bin", nil, &(&1 == "/usr/local/bin/sprat")) ==
               "/usr/local/bin/sprat"

      assert Launchd.program("/usr/bin", nil, fn _ -> false end) == "sprat"
      assert Launchd.program(nil, nil, fn _ -> false end) == "sprat"
    end
  end
end
