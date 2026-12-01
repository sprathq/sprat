defmodule Sprat.Observer.SubagentsTest do
  use ExUnit.Case, async: true

  alias Sprat.Observer.Subagents
  alias Sprat.Observer.Model.Subagent

  @t0 ~U[2026-12-01 20:00:00Z]
  @sid "24131407-1892-429f-a10e-b732e176dbe2"

  setup do
    tmp = Path.join(System.tmp_dir!(), "sprat-subagents-#{System.unique_integer([:positive])}")
    dir = Path.join(tmp, "projects/-Users-alex-Projects-my-healthcosts-net")
    File.mkdir_p!(Path.join([dir, @sid, "subagents"]))
    on_exit(fn -> File.rm_rf!(tmp) end)
    transcript = Path.join(dir, @sid <> ".jsonl")
    File.write!(transcript, "")
    {:ok, transcript: transcript, agents_dir: Path.join([dir, @sid, "subagents"])}
  end

  # -- Claude Code's record shapes for an agent transcript (all isSidechain) --------

  defp rec(type, at, agent_id, extra) do
    Map.merge(
      %{
        "type" => type,
        "timestamp" => DateTime.to_iso8601(at),
        "isSidechain" => true,
        "agentId" => agent_id,
        "sessionId" => @sid,
        "uuid" => "u-" <> Integer.to_string(System.unique_integer([:positive]))
      },
      extra
    )
  end

  defp user(at, id, text),
    do: rec("user", at, id, %{"message" => %{"role" => "user", "content" => text}})

  defp say(at, id, text),
    do:
      rec("assistant", at, id, %{
        "message" => %{"role" => "assistant", "content" => [%{"type" => "text", "text" => text}]}
      })

  defp tool(at, id, tool_id, name, input),
    do:
      rec("assistant", at, id, %{
        "message" => %{
          "role" => "assistant",
          "content" => [
            %{"type" => "tool_use", "id" => tool_id, "name" => name, "input" => input}
          ]
        }
      })

  defp result(at, id, tool_id, text),
    do:
      rec("user", at, id, %{
        "message" => %{
          "role" => "user",
          "content" => [%{"type" => "tool_result", "tool_use_id" => tool_id, "content" => text}]
        }
      })

  defp write(ctx, id, records, meta \\ %{}) do
    path = Path.join(ctx.agents_dir, "agent-#{id}.jsonl")
    File.write!(path, Enum.map_join(records, "", &(JSON.encode!(&1) <> "\n")), [:append])

    unless meta == :none do
      File.write!(
        Path.join(ctx.agents_dir, "agent-#{id}.meta.json"),
        JSON.encode!(
          Map.merge(
            %{
              "agentType" => "general-purpose",
              "description" => "treatwell-t1-t2: build the plan",
              "requestShape" => "background",
              "spawnDepth" => 1
            },
            meta
          )
        )
      )
    end

    path
  end

  defp at(min), do: DateTime.add(@t0, min * 60)

  # A controller: told its job, sends an implementer, hears it finished, reports.
  defp controller_records(id) do
    [
      user(at(0), id, "You are the controller for implementing one plan in a git worktree."),
      tool(at(1), id, "tu1", "Agent", %{"description" => "Implement Task 1", "prompt" => "..."}),
      result(at(1), id, "tu1", "Async agent launched successfully. agentId: af889b215564734c9"),
      say(at(1), id, "Dispatched task 1."),
      notice(at(20), id, "tu1", "af889b215564734c9"),
      tool(at(21), id, "tu2", "Bash", %{"command" => "git -C wt log --oneline -1"}),
      result(at(21), id, "tu2", "abc123 Task 1"),
      say(at(22), id, "Task 1 is reviewed and committed.\nNext I will dispatch task 2.")
    ]
  end

  test "a controller whose turn ended is :returned, with its words, line and agents counted",
       ctx do
    path = write(ctx, "a4fd", controller_records("a4fd"))

    {[agent], tracked} = Subagents.scan(ctx.transcript, %{}, session_id: @sid, now: at(40))

    assert %Subagent{
             id: "a4fd",
             session_id: @sid,
             path: ^path,
             description: "treatwell-t1-t2: build the plan",
             type: "general-purpose",
             background?: true,
             depth: 1,
             status: :returned,
             returned_at: returned_at,
             last_line: 8,
             agents_sent: 1
           } = agent

    assert returned_at == at(22)
    assert agent.last_at == at(22)
    assert agent.last_text =~ "Next I will dispatch task 2."
    assert Map.keys(tracked) == ["agent-a4fd"]
  end

  test "a controller whose implementer still works is waiting on it, not stopped", ctx do
    write(ctx, "a4fd", controller_records("a4fd"))
    # Its implementer, sent as tool use tu1, is mid-turn.
    write(
      ctx,
      "impl",
      [
        user(at(2), "impl", "Implement task 1"),
        tool(at(3), "impl", "x1", "Bash", %{"command" => "mix test"})
      ],
      %{
        "description" => "Implement Task 1",
        "spawnDepth" => 2,
        "toolUseId" => "tu1"
      }
    )

    {agents, tracked} = Subagents.scan(ctx.transcript, %{}, now: at(40))
    assert %{id: "a4fd", waiting_on: 1, agents_sent: 1} = Enum.find(agents, &(&1.id == "a4fd"))

    assert %{id: "impl", tool_use_id: "tu1", status: :working, waiting_on: 0} =
             Enum.find(agents, &(&1.id == "impl"))

    # The implementer ends its turn waiting on a background command: still unfinished…
    write(
      ctx,
      "impl",
      [
        result(at(4), "impl", "x1", "ok"),
        tool(at(5), "impl", "bg", "Bash", %{
          "command" => "mix precommit",
          "run_in_background" => true
        }),
        result(
          at(5),
          "impl",
          "bg",
          "Command running in background with ID: q1. Output is being written to: /tmp/o"
        ),
        say(at(6), "impl", "Precommit runs in the background.")
      ],
      :none
    )

    {agents, tracked} = Subagents.scan(ctx.transcript, tracked, now: at(41))
    assert %{status: :waiting} = Enum.find(agents, &(&1.id == "impl"))
    assert %{waiting_on: 1, children_returned_at: nil} = Enum.find(agents, &(&1.id == "a4fd"))

    # …until it has sat like that for an hour: then it is not coming back.
    {agents, _} = Subagents.scan(ctx.transcript, tracked, now: at(6 + 61))
    assert %{waiting_on: 0} = Enum.find(agents, &(&1.id == "a4fd"))

    {agents, _} =
      Subagents.scan(ctx.transcript, tracked, now: at(6 + 61), child_stale_s: 2 * 3600)

    assert %{waiting_on: 1} = Enum.find(agents, &(&1.id == "a4fd"))

    # Returned for real: the controller's quiet starts from that return.
    write(
      ctx,
      "impl",
      [notice(at(20), "impl", "bg", "q1"), say(at(21), "impl", "Task 1 done.")],
      :none
    )

    {agents, _} = Subagents.scan(ctx.transcript, tracked, now: at(41))
    assert %{waiting_on: 0, children_returned_at: t} = Enum.find(agents, &(&1.id == "a4fd"))
    assert t == at(21)
  end

  test "sent on, it is :working again; a second scan reuses the tail", ctx do
    write(ctx, "a4fd", controller_records("a4fd"))
    {[%{status: :returned}], tracked} = Subagents.scan(ctx.transcript, %{}, now: at(40))

    write(
      ctx,
      "a4fd",
      [user(at(41), "a4fd", "The coordinator sent a message: dispatch task 2.")],
      :none
    )

    {[agent], tracked2} = Subagents.scan(ctx.transcript, tracked, now: at(42))

    assert agent.status == :working
    assert agent.returned_at == nil
    assert agent.last_at == at(41)
    assert agent.agents_sent == 1
    # The tail carried on from where it was rather than re-reading the file.
    assert tracked2["agent-a4fd"].tail.offset > tracked["agent-a4fd"].tail.offset
    assert tracked2["agent-a4fd"].tail.line == 10
  end

  # Claude Code hands a notice over as a meta user record.
  defp notice(at, id, tool_use_id, task_id) do
    text =
      "[SYSTEM NOTIFICATION - NOT USER INPUT]\n\n<task-notification>\n<task-id>#{task_id}</task-id>\n" <>
        "<tool-use-id>#{tool_use_id}</tool-use-id>\n<status>completed</status>\n" <>
        "<summary>Background command finished</summary>\n</task-notification>"

    rec("user", at, id, %{"isMeta" => true, "message" => %{"role" => "user", "content" => text}})
  end

  test "a turn that ended with a background command still running is :waiting, not :returned",
       ctx do
    id = "w9"

    write(ctx, id, [
      user(at(0), id, "implement task 2"),
      tool(at(1), id, "bg1", "Bash", %{"command" => "mix precommit", "run_in_background" => true}),
      result(
        at(1),
        id,
        "bg1",
        "Command running in background with ID: biwztqis1. Output is being written to: /tmp/o"
      ),
      say(at(2), id, "Precommit is running in the background; I will report when it finishes.")
    ])

    {[agent], tracked} = Subagents.scan(ctx.transcript, %{}, now: at(30))
    assert %{status: :waiting, open_tasks: 1, returned_at: nil, last_at: last} = agent
    assert last == at(2)

    write(ctx, id, [notice(at(25), id, "bg1", "biwztqis1")], :none)

    {[%{status: :working, open_tasks: 0}], tracked} =
      Subagents.scan(ctx.transcript, tracked, now: at(30))

    write(ctx, id, [say(at(26), id, "Precommit passed. Task 2 is done.")], :none)

    {[%{status: :returned, open_tasks: 0, returned_at: returned_at}], _} =
      Subagents.scan(ctx.transcript, tracked, now: at(30))

    assert returned_at == at(26)
  end

  test "a controller that dispatched an async agent and ended its turn is :waiting until the agent reports",
       ctx do
    id = "c9"

    write(ctx, id, [
      user(at(0), id, "You are the controller."),
      tool(at(1), id, "tu1", "Agent", %{"description" => "Implement Task 1", "prompt" => "..."}),
      result(at(1), id, "tu1", "Async agent launched successfully. agentId: af889b215564734c9"),
      say(at(1), id, "Dispatched task 1.")
    ])

    {[%{status: :waiting, open_tasks: 1, agents_sent: 1}], tracked} =
      Subagents.scan(ctx.transcript, %{}, now: at(5))

    write(
      ctx,
      id,
      [
        notice(at(20), id, "tu1", "af889b215564734c9"),
        say(at(22), id, "Task 1 landed. Next I will dispatch task 2.")
      ],
      :none
    )

    {[%{status: :returned, open_tasks: 0}], _} =
      Subagents.scan(ctx.transcript, tracked, now: at(30))
  end

  test "mid-turn is :working: a tool call awaiting its result, or a tool result", ctx do
    id = "b1"

    write(ctx, id, [
      user(at(0), id, "go"),
      tool(at(1), id, "t1", "Bash", %{"command" => "mix test"})
    ])

    {[%{status: :working, returned_at: nil}], tracked} =
      Subagents.scan(ctx.transcript, %{}, now: at(5))

    write(ctx, id, [result(at(2), id, "t1", "ok")], :none)
    {[%{status: :working}], _} = Subagents.scan(ctx.transcript, tracked, now: at(5))
  end

  test "a worker that sent no agents says so; a foreground agent and a missing meta are read as such",
       ctx do
    write(ctx, "w1", [user(at(0), "w1", "review it"), say(at(3), "w1", "Looks fine.")], %{
      "description" => "Review Task 1",
      "requestShape" => "foreground",
      "agentType" => "Explore",
      "spawnDepth" => 2
    })

    write(ctx, "w2", [user(at(0), "w2", "x"), say(at(1), "w2", "done")], :none)

    {agents, _} = Subagents.scan(ctx.transcript, %{}, now: at(10))
    assert [%{id: "w1"} = w1, %{id: "w2"} = w2] = agents

    assert %{agents_sent: 0, background?: false, type: "Explore", depth: 2, status: :returned} =
             w1

    assert %{description: nil, type: nil, background?: false, depth: nil} = w2
  end

  test "agents quiet longer than :recent_s are not followed", ctx do
    old = write(ctx, "old1", controller_records("old1"))
    write(ctx, "new1", controller_records("new1"))
    File.touch!(old, DateTime.to_unix(DateTime.add(@t0, -4 * 3600)))

    {agents, tracked} = Subagents.scan(ctx.transcript, %{}, now: @t0)
    assert Enum.map(agents, & &1.id) == ["new1"]
    assert Map.keys(tracked) == ["agent-new1"]

    {agents, _} = Subagents.scan(ctx.transcript, %{}, now: @t0, recent_s: 24 * 3600)
    assert Enum.map(agents, & &1.id) == ["new1", "old1"]
  end

  test "no transcript, or no agents folder, means no agents", ctx do
    assert Subagents.scan(nil, %{}, now: @t0) == {[], %{}}

    assert Subagents.scan(Path.join(ctx.agents_dir, "../../nothing.jsonl"), %{}, now: @t0) ==
             {[], %{}}

    assert Subagents.scan(ctx.transcript, %{}, now: @t0) == {[], %{}}
  end

  test "dir/1 sits beside the session's transcript" do
    assert Subagents.dir("/c/projects/-p/#{@sid}.jsonl") == "/c/projects/-p/#{@sid}/subagents"
  end
end
