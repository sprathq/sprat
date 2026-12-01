defmodule Sprat.CLI.V4 do
  @moduledoc """
  The V4 commands (spec-v4): `sprat` (the Pass board), `sprat serve`,
  `sprat status`, `sprat brief`, `sprat mcp`, `sprat install-agent`.
  The research product (V1/V2) stays reachable as `sprat legacy`.
  """

  alias Sprat.Engine
  alias Sprat.Engine.Runtime
  alias Sprat.Launchd

  @doc "Opens the board: a client of `sprat serve` when it runs, else with its own engine."
  def board do
    opts =
      case Runtime.daemon_pid() do
        nil ->
          {:ok, _} = Runtime.start_engine()
          [snapshot_fun: fn -> Engine.snapshot() end, command_fun: &Engine.command/1]

        _pid ->
          remote_or_files()
      end

    Sprat.Terminal.BoardApp.run(opts)
  end

  # A daemon with a socket pushes every change (spec-v5 §6); one from before
  # the socket is read through its snapshot file and command spool.
  defp remote_or_files do
    case Sprat.Engine.Remote.start(path: Runtime.socket_path()) do
      {:ok, _} ->
        [
          snapshot_fun: fn -> Sprat.Engine.Remote.snapshot() || Runtime.client_snapshot() end,
          command_fun: &Sprat.Engine.Remote.command/1,
          subscribe: &Sprat.Engine.Remote.listen/1
        ]

      {:error, _} ->
        [snapshot_fun: &Runtime.client_snapshot/0, command_fun: &Runtime.client_command/1]
    end
  end

  def serve do
    case Runtime.serve() do
      {:error, :already_running} -> exit({:shutdown, 1})
      other -> other
    end
  end

  def status do
    snap = (Runtime.daemon_pid() && Runtime.client_snapshot()) || Runtime.passive_snapshot()
    Enum.each(Runtime.status_lines(snap), &IO.puts/1)

    case Enum.count(snap.tickets, &(&1.owner == :yours)) do
      0 -> :ok
      n -> IO.puts("\n#{n} need you · run `sprat` to see them")
    end
  end

  def brief do
    snap = (Runtime.daemon_pid() && Runtime.client_snapshot()) || Runtime.passive_snapshot()

    text =
      Sprat.Brief.compose(%{
        now: snap.now,
        projects: snap.projects,
        findings: Enum.map(snap.tickets, & &1.finding) |> Enum.reject(&is_nil/1),
        served: snap.served,
        pm_spend: snap.header.pm_spend
      })

    IO.puts(text)
  end

  def mcp, do: Sprat.PM.MCPServer.main()

  @doc """
  Writes the launchd plist and loads it, replacing any job launchd already
  holds, then reports what launchd runs. Loading used to be left to the
  user as `launchctl load -w`, which fails with an opaque I/O error on
  every second run (an upgrade, a re-install) because the label is already
  loaded; see `Sprat.Launchd`.
  """
  def install_agent(run \\ &Launchd.sh/1) do
    unless Launchd.supported?() do
      IO.puts(
        :stderr,
        "sprat install-agent is macOS only (launchd). On Linux, run `sprat serve` under your user service manager."
      )

      exit({:shutdown, 1})
    end

    # Prefer the stable `sprat` on PATH (~/.local/bin/sprat from the
    # installer, $(brew --prefix)/bin/sprat from Homebrew): the release
    # directory itself changes with every upgrade.
    bin =
      case {System.find_executable("sprat"), System.get_env("RELEASE_ROOT")} do
        {path, _} when is_binary(path) -> path
        {nil, rel} when is_binary(rel) -> Path.join([rel, "bin", "sprat"])
        _ -> "sprat"
      end

    path = Runtime.launchd_path()
    plist = Runtime.launchd_plist(bin)
    IO.puts("Writing #{path}:\n\n#{plist}")
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, plist)

    case Launchd.load(path, bin, run) do
      {:ok, st} ->
        IO.puts("Loaded #{Launchd.label()}: #{describe(st)}")
        if warning = Launchd.program_warning(st.program || bin), do: IO.puts(warning)
        IO.puts("Log: #{Path.join(Runtime.dir(), "serve.log")}")
        IO.puts("Remove it with: sprat uninstall-agent")

      {:error, message} ->
        IO.puts(:stderr, "sprat install-agent: #{message}")
        exit({:shutdown, 1})
    end
  end

  @doc "Unloads the launchd agent (if loaded) and deletes its plist."
  def uninstall_agent(run \\ &Launchd.sh/1) do
    path = Runtime.launchd_path()
    :ok = Launchd.unload(run)

    case File.rm(path) do
      :ok ->
        IO.puts("Removed #{Launchd.label()} and #{path}.")

      {:error, :enoent} ->
        IO.puts("#{Launchd.label()} was not installed (no #{path}).")

      {:error, reason} ->
        IO.puts(:stderr, "could not remove #{path}: #{:file.format_error(reason)}")
    end
  end

  defp describe(%{state: state, pid: pid, program: program}) do
    [state, pid && "pid #{pid}", program]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(", ")
  end
end
