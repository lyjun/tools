#!/usr/bin/env python3
"""UserPromptSubmit hook: warn when the main thread's context passes a fixed size.

Every request re-reads the whole context, so per-turn cost grows with its
absolute size, not with the share of the window it fills. The size is the
last main-thread request's input + cache_creation + cache_read tokens.

Silent below the limit. Never blocks the prompt; errors go to stderr.
"""
import json
import os
import sys

LIMIT = 300_000
TAIL_BYTES = 4 * 1024 * 1024


def last_context_tokens(path):
    with open(path, "rb") as f:
        f.seek(0, os.SEEK_END)
        size = f.tell()
        f.seek(max(0, size - TAIL_BYTES))
        lines = f.read().decode("utf-8", "replace").splitlines()
    for line in reversed(lines):
        try:
            r = json.loads(line)
        except Exception:
            continue
        if r.get("type") != "assistant" or r.get("isSidechain"):
            continue
        u = (r.get("message") or {}).get("usage") or {}
        if u:
            return (u.get("input_tokens", 0) + u.get("cache_creation_input_tokens", 0)
                    + u.get("cache_read_input_tokens", 0))
    return None


def main():
    try:
        data = json.load(sys.stdin)
        path = data.get("transcript_path")
        if not path:
            sid, cwd = data.get("session_id"), data.get("cwd")
            if sid and cwd:
                path = os.path.expanduser("~/.claude/projects/%s/%s.jsonl" % (cwd.replace("/", "-"), sid))
        if not path or not os.path.isfile(path):
            print("context-size-warn: no transcript (%s)" % path, file=sys.stderr)
            return
        n = last_context_tokens(path)
        if n is None or n < LIMIT:
            return
        wan = n // 10000
        print(json.dumps({
            "systemMessage": "context 約 %d 萬 token（上限 %d 萬），每輪都會重讀。要換到不相關的工作，先讓 Claude 寫交接檔再 /clear。" % (wan, LIMIT // 10000),
            "hookSpecificOutput": {
                "hookEventName": "UserPromptSubmit",
                "additionalContext": "Main-thread context is %d tokens, over the %d limit. If this prompt starts work unrelated to the session so far, write the handoff file and ask the user to /clear before starting it (x-user-rules.md, Session hygiene)." % (n, LIMIT),
            },
        }, ensure_ascii=False))
    except Exception as e:  # a broken hook must not block the prompt
        print("context-size-warn: %s" % e, file=sys.stderr)


if __name__ == "__main__":
    main()
