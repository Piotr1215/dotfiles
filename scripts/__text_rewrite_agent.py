#!/usr/bin/env python3
"""PROJECT: text-rewrite
Starts the text-rewrite agent of the ;; words with what a regular session has. The
agent is defined once for each program, ~/.claude/agents/text-rewrite.md and
~/.codex/agents/text-rewrite.toml. A word only picks the model.

claude: a headless call must not read the settings as a whole, the hooks at the end of
a session start sessions of their own. So this writes, into a private folder:
  agent.json      the agent, as claude --agents takes it
  settings.json   the account's permission rules, auto mode and the hooks that guard a
                  tool call. A guard added later is in by default.
  mcp.json        the account's MCP servers. Some hold keys, so never in an argument.
and prints the effort.

codex: prints its arguments, separated by NUL. Its own config loads as in any session.

Usage: __text_rewrite_agent.py claude <private folder> | codex
Exit: 1 when the agent, the settings or the guards can't be read: without its guards
a word does not run.
"""
import json
import os
import re
import sys
import tomllib

HOME = os.path.expanduser("~")
# Hooks that are there for a session in a pane: context, labels, nudges, memory.
NO_GUARD = re.compile(r"__(memory_enrich|git_context|repo_vector_nudge|claude_pane_label|agent_wait|sqz_hook|capacity_pressure|agent_capacity|"
                      r"agent_router_gate|gordon_|agent_spool_drain|commit_memory|task_ledger|pr_annotation|offload_log|block_background_poll)")


def agent_of(path):
    with open(path, encoding="utf-8") as f:
        _, head, body = f.read().split("---\n", 2)
    fields = dict(line.split(": ", 1) for line in head.strip().splitlines())
    return {"description": fields["description"], "prompt": body.strip(), "model": fields["model"],
            "effort": fields["effort"], "disallowedTools": re.split(r",\s*", fields["disallowedTools"])}


def settings_of(mine):
    hooks = {}
    for event, wanted in (("PreToolUse", ""), ("PostToolUse", ""), ("SessionStart", "__rm_exec_guard_env")):
        for group in mine["hooks"].get(event, []):
            keep = [h for h in group["hooks"] if wanted in h.get("command", "") and not NO_GUARD.search(h.get("command", "").split("/scripts/")[-1])]
            if keep:
                hooks.setdefault(event, []).append({**group, "hooks": keep})
    out = {k: mine[k] for k in ("permissions", "autoMode", "skipAutoPermissionPrompt", "deniedMcpServers") if k in mine}
    if not hooks.get("PreToolUse") or not out.get("permissions"):
        raise ValueError("no guards in the settings")
    return {**out, "hooks": hooks}


def servers_of(config, mine):
    denied = {d.get("serverName") for d in mine.get("deniedMcpServers", [])}
    return {"mcpServers": {k: v for k, v in config.get("mcpServers", {}).items() if k not in denied}}


def claude(folder):
    account = os.environ.get("CLAUDE_CONFIG_DIR")
    agent = agent_of(f"{HOME}/.claude/agents/text-rewrite.md")
    with open(f"{account or HOME + '/.claude'}/settings.json", encoding="utf-8") as f:
        mine = json.load(f)
    with open(f"{account or HOME}/.claude.json", encoding="utf-8") as f:
        config = json.load(f)
    for name, value in (("agent", {"text-rewrite": agent}), ("settings", settings_of(mine)), ("mcp", servers_of(config, mine))):
        with open(os.open(f"{folder}/{name}.json", os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600), "w", encoding="utf-8") as f:
            json.dump(value, f)
    print(agent["effort"])


def codex():
    with open(f"{HOME}/.codex/agents/text-rewrite.toml", "rb") as f:
        agent = tomllib.load(f)
    for key in ("model_reasoning_effort", "developer_instructions"):
        sys.stdout.write(f"-c\0{key}={json.dumps(agent[key])}\0")


if __name__ == "__main__":
    try:
        claude(sys.argv[2]) if sys.argv[1] == "claude" else codex()
    except (OSError, ValueError, KeyError, TypeError, AttributeError) as error:
        sys.exit(f"The text-rewrite agent can't start, its definition or the account's settings can't be read: {error}")
