#!/usr/bin/env python3
"""PROJECT: text-rewrite
What a filter does while it works, a line for each step, for the strip.

Reads the events a model's program streams and adds a line to $TEXT_LOG_FILE for
each: connected, thinking, a tool and what it was asked, writing, the text as it comes,
the tokens, a retry, an error. An event it does not know is logged by its name. A limit shows only when it
is near or reached: the strip is on screen, and how much is used is nobody's business.

Nothing a model writes can steer the terminal: control characters are dropped, and
a line is never wider than the strip.

Usage: __text_rewrite_events.py claude|codex|reply|stderr
  claude   its stream-json; prints the new text, names the model in $TEXT_MODEL_FILE
  codex    its --json; the reply is in the file codex writes itself
  reply    that file; prints the new text
  stderr   what a filter says, each line as it is
Exit: 1 with the reason on stderr when there is no reply.
"""
import json
import os
import sys
import time
import unicodedata

STAMP = 9  # "  12.3s  "
WIDTH = 78 - STAMP
START = time.monotonic()
BLOCKED = "Warning: claude.ai MCP servers blocked by enterprise policy"
NO_REPLY = "Codex ended without a reply"
REPLY_TOOL = "StructuredOutput"


def clean(text):
    return "".join(c for c in text.replace("\t", "    ") if unicodedata.category(c) not in ("Cc", "Cf", "Cs"))


def cells(char):
    if unicodedata.combining(char):
        return 0
    return 2 if unicodedata.east_asian_width(char) in "WF" else 1


def cut(text, room):
    """Where a line of ROOM cells ends in TEXT, at a word where it can."""
    used = 0
    for i, char in enumerate(text):
        used += cells(char)
        if used > room:
            space = text.rfind(" ", 1, i + 1)
            return space if space > room // 2 else max(i, 1)
    return len(text)


class Log:
    def __init__(self, path):
        self.file = open(path, "a", encoding="utf-8", errors="replace") if path else None
        self.text = self.plain = ""
        self.counted, self.said = 0, False

    def put(self, line):
        if self.file:
            self.file.write("%*.1fs  %s\n" % (STAMP - 3, time.monotonic() - START, line.rstrip()))
            self.file.flush()

    def add(self, line):
        self.end()
        line = clean(line)
        while line:
            at = cut(line, WIDTH)
            self.put(line[:at])
            line = line[at:].lstrip(" ")

    def stream(self, piece):
        """Text as it comes: whole lines, and what fills one, right away."""
        self.text += piece
        self.said = self.said or bool(piece.strip())
        while "\n" in self.text:
            line, self.text = self.text.split("\n", 1)
            self.wrap(clean(line), True)
        self.text = self.wrap(clean(self.text), False)

    def wrap(self, line, whole):
        while (at := cut(line, WIDTH - 2)) < len(line):
            self.put("  " + line[:at])
            line = line[at:].lstrip(" ")
        if whole:
            if line.strip():
                self.put("  " + line)
            return ""
        return line

    def end(self):
        text, self.text = self.text, ""
        if text.strip():
            self.wrap(text, True)


def shown(value):
    """What a tool was asked, on one line: the command, the path or the words, else all of it."""
    if not isinstance(value, dict):
        return str(value or "")
    for key in ("command", "file_path", "path", "query", "url", "pattern", "skill", "text"):
        if isinstance(value.get(key), str):
            return value[key]
    return json.dumps(value, ensure_ascii=False)


def first(text, room=WIDTH * 2):
    """The start of a text that can be long, on one line."""
    text = " ".join(str(text or "").split())
    return text if len(text) <= room else text[:room - 3] + "..."


def outcome(content, failed):
    if isinstance(content, list):
        content = "\n".join(str(part.get("text") or part.get("type") or "") for part in content if isinstance(part, dict))
    text = str(content or "").strip()
    return f"ERROR {first(text)}" if failed else f"  {len(text.splitlines())} lines back"


def new_text(reply):
    """The text of a reply in the form of FILTER_SCHEMA, None when it has another form."""
    if isinstance(reply, str):
        try:
            reply = json.loads(reply)
        except ValueError:
            return None
    text = reply.get("text") if isinstance(reply, dict) else None
    return text if isinstance(text, str) else None


def events(log):
    for raw in sys.stdin.buffer:
        line = raw.decode("utf-8", "replace").rstrip("\r\n")
        try:
            event = json.loads(line)
        except ValueError:
            event = None
        if isinstance(event, dict):
            yield event
        elif line.strip():
            log.plain = line.strip()
            log.add("! " + line)


def claude_stream(log, event):
    kind, part = event.get("type"), event.get("content_block") or {}
    delta, usage = event.get("delta") or {}, event.get("usage") or {}
    if kind == "message_start":
        usage = (event.get("message") or {}).get("usage") or {}
        read = sum(usage.get(k) or 0 for k in ("input_tokens", "cache_creation_input_tokens", "cache_read_input_tokens"))
        log.add(f"the model reads {read} tokens")
    elif kind == "content_block_start":
        log.said, log.counted = False, 0
        # A tool is logged with what it was asked, once that is known.
        if not str(part.get("type")).endswith("tool_use"):
            log.add({"text": "writing"}.get(part.get("type"), str(part.get("type"))))
    elif kind == "content_block_delta":
        log.stream(delta.get("text") or delta.get("thinking") or "")
    elif kind == "content_block_stop":
        log.end()
    elif kind == "message_delta":
        thought = (usage.get("output_tokens_details") or {}).get("thinking_tokens") or 0
        log.add(f"{delta.get('stop_reason')}, {usage.get('output_tokens', 0)} tokens written, {thought} of them thinking")


def claude(log):
    replies = set()
    for event in events(log):
        kind, sub = event.get("type"), event.get("subtype")
        if kind == "stream_event":
            claude_stream(log, event.get("event") or {})
        elif kind == "system" and sub == "init":
            log.add(f"connected, {event.get('model')}")
            if os.environ.get("TEXT_MODEL_FILE"):
                with open(os.environ["TEXT_MODEL_FILE"], "w", encoding="utf-8") as f:
                    f.write(str(event.get("model", "")) + "\n")
        elif kind == "system" and sub == "status":
            if event.get("status") == "requesting":
                log.add("request sent")
        elif kind == "system" and sub == "thinking_tokens":
            # It comes with every few words. The words themselves show that it thinks, so
            # a count is a line of its own only when there are none.
            count = event.get("estimated_tokens") or 0
            if not log.said and count >= log.counted + 250:
                log.add(f"thinking, about {count} tokens")
                log.counted = count
        elif kind == "system" and sub == "api_retry":
            log.add(f"ERROR retry {event.get('attempt')} of {event.get('max_retries')} in "
                    f"{(event.get('retry_delay_ms') or 0) / 1000:g}s: {event.get('error_status')} {event.get('error')}")
        elif kind == "rate_limit_event":
            limit = event.get("rate_limit_info") or {}
            if limit.get("status") != "allowed":
                log.add(f"{'ERROR ' if limit.get('status') == 'rejected' else ''}limit {limit.get('status')}: {limit.get('rateLimitType')}")
        elif kind == "result":
            reply, text = str(event.get("result", "")), new_text(event.get("structured_output"))
            if event.get("is_error") or (sub or "success") != "success":
                reason = reply or f"Claude stopped: {sub}"
                log.add("ERROR " + reason)
                return reason
            if text is None:
                log.add("ERROR Claude gave no text")
                return "Claude gave no text"
            log.add("done")
            # An empty text is an answer, and no output at all is none.
            sys.stdout.buffer.write((text or "\n").encode("utf-8", "replace"))
            return None
        elif kind == "system":
            log.add(f"system {sub}")
        elif kind in ("assistant", "user"):
            parts = (event.get("message") or {}).get("content")
            for part in parts if isinstance(parts, list) else []:
                if part.get("type") == "tool_use" and part.get("name") == REPLY_TOOL:
                    # How the reply arrives, not a step the model chose.
                    replies.add(part.get("id"))
                    log.add("writing")
                    log.stream(new_text(part.get("input")) or "")
                    log.end()
                elif part.get("type") == "tool_result" and part.get("tool_use_id") in replies and not part.get("is_error"):
                    pass
                elif part.get("type") == "tool_use":
                    log.add(first(f"{str(part.get('name')).removeprefix('mcp__').replace('__', ' ')} {shown(part.get('input'))}"))
                elif part.get("type") == "tool_result":
                    log.add(outcome(part.get("content"), part.get("is_error")))
        else:
            log.add(f"event {kind}")
    return "Claude ended without a reply"


def codex(log):
    reason, finished = NO_REPLY, False
    for event in events(log):
        kind, item = event.get("type"), event.get("item") or {}
        if kind == "thread.started":
            log.add("connected")
        elif kind == "turn.started":
            log.add("request sent")
        elif kind == "item.completed" and item.get("type") in ("reasoning", "agent_message"):
            if item["type"] == "reasoning":
                log.add("thinking")
            elif item.get("phase") in ("commentary", "partial_answer"):
                log.add("progress")
            else:
                log.add("writing")
            said = str(item.get("text") or "")
            log.stream(new_text(said) or said)
        elif item.get("type") == "collab_tool_call" and item.get("tool") == "spawn_agent":
            # Exec emits a start and completion pair for the same spawn.
            if kind == "item.completed":
                log.add("ERROR subagent did not start" if item.get("status") == "failed" else "subagent started")
        elif item.get("type") in ("command_execution", "mcp_tool_call", "web_search", "file_change"):
            if item["type"] != "web_search" and kind == "item.started":
                log.add(first(str(item.get("command") or "") or f"{item.get('server', item['type'])} {item.get('tool', '')} {shown(item.get('arguments') or item.get('changes'))}"))
            elif item["type"] == "web_search" and kind == "item.completed":
                log.add(first(f"web search {item.get('query')}"))
            elif kind == "item.completed":
                failed = item.get("exit_code") not in (None, 0) or item.get("error") or item.get("status") in ("failed", "declined")
                back = item.get("result") if isinstance(item.get("result"), dict) else {}
                error = item.get("error")
                log.add(outcome((error.get("message") if isinstance(error, dict) else error) or item.get("aggregated_output") or back.get("content"), failed))
        elif kind == "item.completed" and item.get("type") == "error":
            label = "WARNING" if item.get("severity") == "warning" else "ERROR"
            log.add(f"{label} {item.get('message')}")
        elif kind in ("error", "turn.failed"):
            said = str(event.get("message") or (event.get("error") or {}).get("message"))
            if said != reason:
                log.add("ERROR " + said)
            reason = said
        elif kind == "turn.completed":
            finished, used = True, event.get("usage") or {}
            log.add(f"done, {used.get('input_tokens', 0)} tokens read, {used.get('output_tokens', 0)} written, "
                    f"{used.get('reasoning_output_tokens', 0)} of them thinking")
        else:
            log.add(f"{kind} {item.get('type', '')}")
    log.end()
    if finished:
        return None
    return reason if reason != NO_REPLY or not log.plain else log.plain


def reply(log):
    text = new_text(sys.stdin.buffer.read().decode("utf-8", "replace"))
    if text is None:
        log.add("ERROR Codex gave no text")
        return "Codex gave no text"
    # An empty text is an answer, and no output at all is none.
    sys.stdout.buffer.write((text or "\n").encode("utf-8", "replace"))
    return None


def stderr(log):
    for raw in sys.stdin.buffer:
        line = raw.decode("utf-8", "replace").rstrip("\r\n")
        # The person's own deny list at work, as ai_raw says in .zsh_aliases.
        if line.strip() and not line.startswith(BLOCKED):
            log.add("! " + line)


if __name__ == "__main__":
    log = Log(os.environ.get("TEXT_LOG_FILE"))
    sys.exit({"claude": claude, "codex": codex, "reply": reply, "stderr": stderr}[sys.argv[1]](log))
