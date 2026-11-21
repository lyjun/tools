#!/usr/bin/env python3
"""Measure and estimate subagent token usage for one config-change validation run.

Reads Claude Code's per-subagent transcripts:
  ~/.claude/projects/<project-slug>/<session-id>/subagents/agent-*.jsonl (+ .meta.json)

Usage:
  agent-cost.py (--scratchpad <this session's scratchpad dir> | --subagents-dir DIR) [--since ISO8601]
                [--brief FILE --count K]      # estimate a batch of single-shot agents
                [--like REGEX --count K]      # estimate a batch from earlier agents whose description matches

Output (one fact per line; measures, does not decide):
  AGENT <start> model=<m> requests=<n> tools=<n> new=<n> cache_read=<n> desc=<d>
  ACTUAL agents=<n> new=<sum> cache_read=<sum>
  BASE first_request_tokens=<median> from=<n> agents
  ESTIMATE single-shot count=K per_agent=<base>+<brief_bytes>/3=<n> total=<n>
  ESTIMATE like=<re> matched=<n> per_agent new=<avg> cache_read=<avg> total new=<n> cache_read=<n>
  VERDICT: ok | error | unavailable

new = input + cache_creation + output tokens; cache_read is listed separately
(it is re-read every request and billed at a lower rate). Requests are
de-duplicated by message id because one response is split over several records.
"""
import glob
import json
import os
import re
import statistics
import sys


def verdict(v, code, note=None):
    if note:
        print("NOTE:", note)
    print("VERDICT:", v)
    sys.exit(code)


def parse_args(argv):
    opts = {}
    i = 0
    known = {"--subagents-dir", "--scratchpad", "--since", "--brief", "--count", "--like"}
    while i < len(argv):
        a = argv[i]
        if a not in known:
            verdict("error", 2, "unknown argument: " + a)
        if i + 1 >= len(argv) or argv[i + 1] == "" or argv[i + 1].startswith("--"):
            verdict("error", 2, a + " needs a non-empty value")
        opts[a] = argv[i + 1]
        i += 2
    return opts


def read_agent(path):
    meta = {}
    mp = path[: -len(".jsonl")] + ".meta.json"
    if os.path.exists(mp):
        try:
            meta = json.load(open(mp))
        except Exception:
            meta = {}
    start = None
    seen = {}
    first = None
    tools = 0
    for line in open(path, errors="replace"):
        try:
            r = json.loads(line)
        except Exception:
            continue
        if start is None and r.get("timestamp"):
            start = r["timestamp"]
        if r.get("type") != "assistant":
            continue
        m = r.get("message") or {}
        u = m.get("usage") or {}
        mid = m.get("id")
        if u and mid and mid not in seen:
            seen[mid] = u
            if first is None:
                first = (u.get("input_tokens", 0) + u.get("cache_creation_input_tokens", 0)
                         + u.get("cache_read_input_tokens", 0))
        for c in m.get("content") or []:
            if isinstance(c, dict) and c.get("type") == "tool_use":
                tools += 1
    new = sum(u.get("input_tokens", 0) + u.get("cache_creation_input_tokens", 0)
              + u.get("output_tokens", 0) for u in seen.values())
    cr = sum(u.get("cache_read_input_tokens", 0) for u in seen.values())
    return {"start": start or "", "model": meta.get("model", "?"),
            "desc": meta.get("description", "?"), "requests": len(seen),
            "tools": tools, "new": new, "cache_read": cr, "first": first}


def main():
    o = parse_args(sys.argv[1:])
    if ("--subagents-dir" in o) == ("--scratchpad" in o):
        verdict("error", 2, "give exactly one of --subagents-dir / --scratchpad")
    if "--scratchpad" in o:
        # <tmp>/claude-<uid>/<project-slug>/<session-id>/scratchpad
        sp = os.path.normpath(o["--scratchpad"])
        if os.path.basename(sp) != "scratchpad":
            verdict("error", 2, "--scratchpad must end in /scratchpad: " + sp)
        sid = os.path.basename(os.path.dirname(sp))
        slug = os.path.basename(os.path.dirname(os.path.dirname(sp)))
        proj = os.path.expanduser(os.path.join("~/.claude/projects", slug))
        if not os.path.isdir(proj):
            verdict("error", 2, "no project transcript dir: " + proj)
        d = os.path.join(proj, sid, "subagents")
    else:
        d = o["--subagents-dir"]
    print("DIR", d)
    if not os.path.isdir(d):
        print("NOTE: %s does not exist yet - no subagent has run in this session" % d)
    count = None
    if "--count" in o:
        if not o["--count"].isdigit() or int(o["--count"]) < 1:
            verdict("error", 2, "--count must be a positive integer")
        count = int(o["--count"])
    if ("--brief" in o or "--like" in o) and count is None:
        verdict("error", 2, "--brief/--like need --count")
    if count is not None and "--brief" not in o and "--like" not in o:
        verdict("error", 2, "--count needs --brief or --like")
    since = o.get("--since", "")
    if since:
        # Transcript timestamps are UTC; a local time would silently shift the window.
        if not re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d(:\d\d(\.\d+)?)?Z", since):
            verdict("error", 2, "--since must be UTC ISO 8601 ending in Z, e.g. 2026-11-21T01:00Z: " + since)
        print("SINCE (UTC)", since)
        since = since[:-1]

    agents = [read_agent(p) for p in sorted(glob.glob(os.path.join(d, "agent-*.jsonl")))]
    agents.sort(key=lambda a: a["start"])
    mine = [a for a in agents if a["start"] >= since]
    for a in mine:
        print("AGENT %s model=%s requests=%d tools=%d new=%d cache_read=%d desc=%s"
              % (a["start"], a["model"], a["requests"], a["tools"], a["new"], a["cache_read"], a["desc"]))
    print("ACTUAL agents=%d new=%d cache_read=%d"
          % (len(mine), sum(a["new"] for a in mine), sum(a["cache_read"] for a in mine)))

    # History for estimates: every session of this project, not only this one.
    pool_paths = glob.glob(os.path.join(os.path.dirname(os.path.dirname(os.path.abspath(d))), "*", "subagents", "agent-*.jsonl"))
    pool = [read_agent(p) for p in pool_paths] if ("--brief" in o or "--like" in o) else []

    if "--brief" in o:
        bf = o["--brief"]
        if not os.path.isfile(bf):
            verdict("error", 2, "brief file not found: " + bf)
        nbytes = len(open(bf, "rb").read())
        if nbytes == 0:
            verdict("error", 2, "brief file is empty: " + bf)
        # Base = first-request size of earlier agents, taken from every session of this project.
        firsts = [x["first"] for x in pool if x["first"]]
        if not firsts:
            verdict("unavailable", 3, "no earlier subagent transcript in this project to take a base from")
        base = int(statistics.median(firsts))
        per = base + nbytes // 3
        print("BASE first_request_tokens=%d from=%d agents" % (base, len(firsts)))
        print("ESTIMATE single-shot count=%d per_agent=%d+%d/3=%d total=%d (output tokens not included)"
              % (count, base, nbytes, per, per * count))

    if "--like" in o:
        try:
            rx = re.compile(o["--like"])
        except re.error as e:
            verdict("error", 2, "bad --like regex: %s" % e)
        hit = [a for a in pool if rx.search(a["desc"])]
        if not hit:
            verdict("unavailable", 3, "no earlier agent description matches --like " + o["--like"])
        an = sum(a["new"] for a in hit) // len(hit)
        ac = sum(a["cache_read"] for a in hit) // len(hit)
        models = sorted({a["model"] for a in hit})
        print("ESTIMATE like=%s matched=%d models=%s per_agent new=%d cache_read=%d total new=%d cache_read=%d"
              % (o["--like"], len(hit), ",".join(models), an, ac, an * count, ac * count))

    if not agents and "--brief" not in o and "--like" not in o:
        verdict("unavailable", 3, "no agent-*.jsonl in " + d)
    verdict("ok", 0)


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except Exception as e:
        verdict("error", 1, "%s: %s" % (type(e).__name__, e))
