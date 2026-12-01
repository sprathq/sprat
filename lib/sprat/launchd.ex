defmodule Sprat.Launchd do
  @moduledoc """
  The launchd agent that runs `sprat serve` at login (macOS).

  `launchctl load` refuses a label launchd already holds, and says so only as
  "Load failed: 5: Input/output error": the message every upgrade and every
  second `sprat install-agent` used to hit. Loading here is idempotent: boot
  the label out first (a label that is not loaded is fine), bootstrap the
  plist, then read back what launchd actually runs, so a stale job cannot
  keep an old binary alive behind a freshly written plist.

  Every call to `launchctl` goes through a runner (`[cmd | args] ->
  {output, exit_code}`) so the flow is testable without launchd.
  """

  alias Sprat.Engine.Runtime

  @label "dev.sprat.serve"

  @type runner :: ([String.t()] -> {String.t(), non_neg_integer()})
  @type status :: %{state: String.t() | nil, pid: pos_integer() | nil, program: String.t() | nil}

  def label, do: @label

  @doc "The launchd domain of the current user's login session."
  def domain(run \\ &sh/1), do: "gui/#{uid(run)}"

  @doc "The service target launchctl addresses: `gui/<uid>/dev.sprat.serve`."
  def service(run \\ &sh/1), do: "#{domain(run)}/#{@label}"

  def supported?, do: :os.type() == {:unix, :darwin}

  @doc """
  (Re)loads the agent at `path`, whose ProgramArguments run `program`.

  Returns `{:ok, status}` with what launchd reports after the load, or
  `{:error, message}` where the message names the cause and what to do.

  Options: `:timeout_ms` (default 15s) bounds how long to wait for launchd
  to let go of a label it held; `:settle_ms` (default 2s) how long to wait
  for the new job to leave launchd's exec phase; `:poll_ms` (default 250)
  is the wait between checks.
  """
  @spec load(Path.t(), Path.t(), runner, keyword) :: {:ok, status} | {:error, String.t()}
  def load(path, program, run \\ &sh/1, opts \\ []) do
    with :ok <- preflight(path, program, run),
         :ok <- release(run, opts) do
      case run.(["launchctl", "bootstrap", domain(run), path]) do
        {_, 0} ->
          case settled_status(run, opts) do
            {:ok, st} ->
              {:ok, st}

            :not_loaded ->
              {:error,
               "launchctl bootstrap reported success, but launchd does not list #{@label}. " <>
                 "See the log at #{log_path()} and `launchctl print #{service(run)}`."}
          end

        {out, code} ->
          {:error, bootstrap_failure(String.trim(out), code, path, run)}
      end
    end
  end

  # A label launchd holds (an earlier install, a job surviving an upgrade)
  # must go first, or bootstrap fails with the same opaque EIO as `load`.
  # `bootout` returns as soon as the job is told to stop, not when it is
  # gone (launchd gives the process its exit timeout, 5s here, then kills
  # it), so a bootstrap straight after it still finds the label held.
  # Poll until launchd no longer lists it. "No such process" from bootout
  # just means it was not loaded.
  defp release(run, opts) do
    _ = run.(["launchctl", "bootout", service(run)])
    timeout = Keyword.get(opts, :timeout_ms, 15_000)
    poll = Keyword.get(opts, :poll_ms, 250)
    wait_unloaded(run, System.monotonic_time(:millisecond) + timeout, poll)
  end

  # Right after bootstrap, launchd reports the job as `xpcproxy` (the exec
  # trampoline) with no pid yet. Give it a moment to become `running`, so
  # the line we print names the real state; report whatever it is after.
  defp settled_status(run, opts) do
    poll = Keyword.get(opts, :poll_ms, 250)
    deadline = System.monotonic_time(:millisecond) + Keyword.get(opts, :settle_ms, 2_000)
    settled_status(run, deadline, poll)
  end

  defp settled_status(run, deadline, poll) do
    case status(run) do
      {:ok, %{state: state}} = ok
      when state not in ["running", "spawn scheduled", "waiting"] and state != nil ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(poll)
          settled_status(run, deadline, poll)
        else
          ok
        end

      other ->
        other
    end
  end

  defp wait_unloaded(run, deadline, poll) do
    case status(run) do
      :not_loaded ->
        :ok

      {:ok, %{pid: pid}} ->
        if System.monotonic_time(:millisecond) < deadline do
          Process.sleep(poll)
          wait_unloaded(run, deadline, poll)
        else
          {:error,
           "launchd still holds #{@label}#{if pid, do: " (pid #{pid})"} and did not let go in time. " <>
             "Run `launchctl bootout #{service(run)}`, wait a few seconds, then `sprat install-agent` again."}
        end
    end
  end

  @doc "Unloads the agent if launchd holds it. Never fails on a label that is not loaded."
  @spec unload(runner) :: :ok
  def unload(run \\ &sh/1) do
    _ = run.(["launchctl", "bootout", service(run)])
    :ok
  end

  @doc "What launchd runs for the label right now, or `:not_loaded`."
  @spec status(runner) :: {:ok, status} | :not_loaded
  def status(run \\ &sh/1) do
    case run.(["launchctl", "print", service(run)]) do
      {out, 0} -> {:ok, parse_print(out)}
      _ -> :not_loaded
    end
  end

  @doc false
  def parse_print(out) do
    %{
      state: field(out, "state"),
      pid: field(out, "pid") |> to_int(),
      program: field(out, "program")
    }
  end

  @doc "Everything that can be checked before touching launchd: the plist and the program."
  @spec preflight(Path.t(), Path.t(), runner) :: :ok | {:error, String.t()}
  def preflight(path, program, run \\ &sh/1) do
    cond do
      not File.regular?(path) ->
        {:error, "#{path} does not exist. Run `sprat install-agent` to write it."}

      not executable?(program) ->
        {:error,
         "#{program} is not an executable file, so launchd could not start it. " <>
           "Put `sprat` on your PATH (or run `sprat install-agent` from the release) and try again."}

      true ->
        lint(path, run)
    end
  end

  @doc "A hint when the plist points into a build or release directory that upgrades replace."
  @spec program_warning(Path.t()) :: String.t() | nil
  def program_warning(program) do
    if String.contains?(program, [
         "/_build/",
         "/rel/sprat_rt/",
         "/versions/",
         "/Cellar/",
         "/libexec/"
       ]) do
      "note: #{program} lives in a build or versioned release directory, which the next " <>
        "upgrade replaces. Put `sprat` on your PATH and run `sprat install-agent` again so " <>
        "launchd follows the stable link."
    end
  end

  @doc """
  The `sprat` launchd should run: the first `sprat` on `path_env` that is
  not inside the running release (`release_root`), so the agent follows
  the stable link (`~/.local/bin/sprat` from the installer,
  `$(brew --prefix)/bin/sprat` from Homebrew) rather than the versioned
  directory an upgrade replaces. The release's own start script puts its
  `bin` first on PATH, which is why `System.find_executable/1` alone
  always answered with the versioned copy. With nothing else on PATH, the
  release's own `bin/sprat`; outside a release, bare `"sprat"`.

  `executable?` is injectable for tests.
  """
  @spec program(String.t() | nil, String.t() | nil, (String.t() -> boolean())) :: String.t()
  def program(path_env, release_root, executable? \\ &executable?/1) do
    root = release_root && Path.expand(release_root)

    (path_env || "")
    |> String.split(":", trim: true)
    |> Enum.map(&Path.join(&1, "sprat"))
    |> Enum.reject(&(root && String.starts_with?(Path.expand(&1), root <> "/")))
    |> Enum.find(executable?)
    |> case do
      path when is_binary(path) -> path
      nil when is_binary(root) -> Path.join([root, "bin", "sprat"])
      nil -> "sprat"
    end
  end

  # -- helpers -----------------------------------------------------------------

  defp bootstrap_failure(out, code, path, run) do
    case status(run) do
      {:ok, %{pid: pid}} ->
        "launchd still holds #{@label}#{if pid, do: " (pid #{pid})"} and refused to replace it. " <>
          "Run `launchctl bootout #{service(run)}`, then `sprat install-agent` again."

      :not_loaded ->
        "launchctl bootstrap failed (exit #{code}): #{out}\n" <>
          "Check the plist with `plutil -lint #{path}` and the log at #{log_path()}."
    end
  end

  defp lint(path, run) do
    case run.(["plutil", "-lint", path]) do
      {_, 0} -> :ok
      {_, 127} -> :ok
      {out, _} -> {:error, "#{path} is not a valid plist: #{String.trim(out)}"}
    end
  end

  defp executable?(program) do
    case File.stat(program) do
      {:ok, %File.Stat{type: :regular, mode: mode}} -> Bitwise.band(mode, 0o111) != 0
      _ -> false
    end
  end

  defp field(out, name) do
    case Regex.run(~r/^\s*#{name} = (.+?)\s*$/m, out) do
      [_, value] -> value
      _ -> nil
    end
  end

  defp to_int(nil), do: nil

  defp to_int(s) do
    case Integer.parse(s) do
      {n, _} -> n
      _ -> nil
    end
  end

  defp uid(run) do
    case run.(["id", "-u"]) do
      {out, 0} -> String.trim(out)
      _ -> "501"
    end
  end

  defp log_path, do: Path.join(Runtime.dir(), "serve.log")

  @doc false
  def sh([cmd | args]) do
    case System.find_executable(cmd) do
      nil -> {"#{cmd}: command not found", 127}
      exe -> System.cmd(exe, args, stderr_to_stdout: true)
    end
  end
end
