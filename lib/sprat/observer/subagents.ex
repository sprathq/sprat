defmodule Sprat.Observer.Subagents do
  @moduledoc """
  The background agents a session runs (Claude Code's `Agent` tool, spec §7
  rule A1). Their transcripts sit beside the session's:
  `<projects>/<slug>/<session_id>/subagents/agent-<id>.jsonl`, each with an
  `agent-<id>.meta.json` naming it (`description`, `agentType`,
  `requestShape`, `spawnDepth`). Until now the observer never opened that
  folder: everything an agent did rolled up into its parent, which looked
  busy while a stream inside it had stopped.

  `scan/3` follows each recent agent transcript with its own
  `Sprat.Observer.Tail` (read as the main thread: an agent's records are all
  `isSidechain`) and returns one `%Subagent{}` per agent — what it is,
  whether it is still working or has returned, whether it sent agents of its
  own and how many of those still work. An agent's meta names the tool use
  that sent it, so a controller's children are the agents whose
  `toolUseId` it issued. Only transcripts written to in the last
  `:recent_s` (3 h) are followed: an agent quiet longer than that is done or
  forgotten either way, and a session can leave a hundred of them behind.

  Pure over the file system; `tracked` carries the tails between calls.
  """

  alias Sprat.Observer.Tail
  alias Sprat.Observer.Model.{Event, Subagent}

  @recent_s 3 * 60 * 60
  @child_stale_s 60 * 60

  @doc "Where a session's agent transcripts live, given the session's own transcript."
  @spec dir(String.t()) :: String.t()
  def dir(transcript_path), do: Path.join(Path.rootname(transcript_path), "subagents")

  @doc """
  Reads what the session's agents wrote since last time. `tracked` is what
  the previous call returned (agent id => `%{tail, meta}`); start with `%{}`.

  Options: `:session_id` (set on every agent), `:now`, `:recent_s` (the
  recency cut-off; default 3 h) and `:child_stale_s` (how long a child may
  sit waiting on background work before its controller stops waiting on it;
  default 1 h).
  """
  @spec scan(String.t() | nil, map(), keyword()) :: {[Subagent.t()], map()}
  def scan(transcript_path, tracked, opts \\ [])

  def scan(nil, _tracked, _opts), do: {[], %{}}

  def scan(transcript_path, tracked, opts) do
    now = Keyword.get(opts, :now) || DateTime.utc_now()
    cutoff = DateTime.to_unix(now) - Keyword.get(opts, :recent_s, @recent_s)
    sid = Keyword.get(opts, :session_id)

    transcript_path
    |> dir()
    |> Path.join("agent-*.jsonl")
    |> Path.wildcard()
    |> Enum.filter(&(mtime(&1) >= cutoff))
    |> Enum.reduce({[], %{}}, fn file, {agents, acc} ->
      key = Path.basename(file, ".jsonl")
      id = String.replace_prefix(key, "agent-", "")
      prev = Map.get(tracked, key) || %{tail: Tail.new(id, as_main?: true), meta: nil}

      tail =
        case Tail.advance(prev.tail, file) do
          {:changed, t} -> t
          :unchanged -> prev.tail
        end

      meta = prev.meta || read_meta(Path.rootname(file) <> ".meta.json")
      agent = describe(id, sid, file, tail, meta)
      {[agent | agents], Map.put(acc, key, %{tail: tail, meta: meta, sent: sent_ids(tail)})}
    end)
    |> then(fn {agents, acc} ->
      stale = DateTime.add(now, -Keyword.get(opts, :child_stale_s, @child_stale_s))
      {agents |> link(acc, stale) |> Enum.sort_by(& &1.id), acc}
    end)
  end

  # How many of each agent's own agents have yet to return: working, or
  # waiting on a background task of their own and heard from since `stale`.
  # A child quiet longer than that is not coming back (a monitor that
  # expired, a command stopped without a notice) and its controller would
  # otherwise wait on it for good. Children are matched by the tool-use id
  # their meta carries; one sent before the tail's window (or with no meta)
  # cannot be matched and is not waited on.
  defp link(agents, tracked, stale) do
    working =
      for %Subagent{status: status, tool_use_id: id, last_at: at} <- agents,
          status == :working or (status == :waiting and after?(at, stale)),
          is_binary(id),
          into: MapSet.new(),
          do: id

    returned_at =
      for %Subagent{status: :returned, tool_use_id: id, returned_at: %DateTime{} = at} <- agents,
          is_binary(id),
          into: %{},
          do: {id, at}

    Enum.map(agents, fn a ->
      sent = get_in(tracked, ["agent-" <> a.id, :sent]) || []

      %{
        a
        | waiting_on: Enum.count(sent, &MapSet.member?(working, &1)),
          children_returned_at:
            sent |> Enum.map(&Map.get(returned_at, &1)) |> Enum.reject(&is_nil/1) |> latest()
      }
    end)
  end

  defp latest([]), do: nil
  defp latest(dts), do: Enum.max(dts, DateTime)

  defp after?(%DateTime{} = at, %DateTime{} = ref), do: DateTime.compare(at, ref) == :gt
  defp after?(_, _), do: false

  defp sent_ids(%Tail{state: %{agent_tool_ids: ids}}) when is_list(ids), do: ids
  defp sent_ids(_), do: []

  @doc """
  What an agent's followed transcript says about it. Its turn has ended when
  the newest event is its prose and no tool call waits for a result: then it
  is `:waiting` if a background task of its own (a command, an agent, a
  monitor) has yet to report back, else `:returned`. Anything else — a tool
  call, a result, a message or a task notice sent to it — means it is
  working.
  """
  @spec describe(String.t(), String.t() | nil, String.t() | nil, Tail.t(), map() | nil) ::
          Subagent.t()
  def describe(id, sid, path, %Tail{} = tail, meta) do
    meta = meta || %{}
    st = tail.state
    last = List.last(tail.events)

    ended? =
      match?(%Event{kind: :assistant_text}, last) and map_size(st.pending_tool_uses || %{}) == 0

    open = map_size(st.background_tasks || %{})
    returned? = ended? and open == 0

    %Subagent{
      id: id,
      session_id: sid,
      path: path,
      description: blank_to_nil(meta["description"]),
      type: blank_to_nil(meta["agentType"]),
      background?: meta["requestShape"] == "background",
      depth: meta["spawnDepth"],
      tool_use_id: blank_to_nil(meta["toolUseId"]),
      status:
        cond do
          returned? -> :returned
          ended? -> :waiting
          true -> :working
        end,
      open_tasks: open,
      returned_at: if(returned?, do: last.at),
      last_at: st.last_event_at,
      last_line: st.last_assistant_line,
      last_text: st.last_assistant_text,
      agents_sent: st.agents_sent || 0
    }
  end

  defp read_meta(path) do
    with {:ok, bin} <- File.read(path),
         {:ok, %{} = meta} <- JSON.decode(bin) do
      meta
    else
      _ -> %{}
    end
  end

  defp mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %{mtime: t}} when is_integer(t) -> t
      _ -> 0
    end
  end

  defp blank_to_nil(s) when is_binary(s), do: if(String.trim(s) == "", do: nil, else: s)
  defp blank_to_nil(_), do: nil
end
