# Tool Constraints

Constraints Claude Code must follow when using tools — violations cause stuck state, lost output, or silently wrong data.

## Bash: Use `;` for Independent Fallible Commands

When a single Bash call contains multiple **independent** commands where any one may fail (e.g., `gh api` queries for repos that may return 404, health checks, optional lookups), use `;` instead of `&&` to prevent cascade failures.

- `&&` → stops at first non-zero exit, so the later independent commands silently never run and you lose their output
- `;` → runs all commands regardless of exit codes

Only use `&&` when later commands genuinely depend on earlier success.

## Bash: No Associative Arrays Inside `bash -c`

The Bash tool's own shell is zsh 5.9, where `declare -A` works — plain tool calls are fine.

Inside `bash -c` or a `#!/bin/bash` script it is not. This machine's `/bin/bash` is 3.2.57: `declare -A` errors, then assignment silently degrades to an indexed array, so `n[foo]=1; n[bar]=2` yields `foo=2 bar=2 count=1` — both keys collapse into index 0.

For key-value mappings inside a bash script, use explicit per-item statements or Python.

## Bash: No `timeout` on macOS, and Piping Destroys the Exit Code

Two ways a build/test command reports success without having run. Both hit in one call:

`go build ./... 2>&1 | tail -20; echo "exit=$?"` printed `exit=0` while the build never executed — `timeout 480 go build` had failed with `zsh: command not found: timeout` (macOS ships no `timeout`; coreutils installs it as `gtimeout`), and `$?` belonged to `tail`, not to the pipeline's first command.

Run the command bare, redirect to a file, take `$?` on its own line, then read the file:

```bash
go build ./... > /tmp/build.log 2>&1; echo "exit=$?"; tail -15 /tmp/build.log
```

Never pipe a command whose exit code you are about to test. `PIPESTATUS`/`pipestatus` exist but differ between bash and zsh — the redirect avoids the question.

## Bash: zsh Does Not Word-Split Unquoted Variables

`for p in "repo 104"; do set -- $p; gh pr view "$2" --repo "$1"; done` works in bash and silently breaks in zsh: `$1` becomes the whole `"repo 104"` string and `$2` is **empty**. The failure does not name the empty argument — `gh pr view ""` falls back to resolving the current branch, so it reports `could not determine current branch: fatal: not a git repository`, which reads as a cwd problem in a directory that is genuinely not a repo.

Never pack multiple fields into one loop item. Write one explicit command per item. Two parallel arrays or `read a b <<< "$line"` also avoid the split, but they still expand a variable into the command, so the next paragraph applies. zsh's explicit split is `${=p}` if a split is truly wanted.

A loop variable expanded into a command's path argument (`for r in a b; do git -C $r ...; done`) stops the call with `A variable in this command can't be checked before it runs` and waits for the user; treat an assigned one (`R=/x; git -C $R`, `B=feature/x; ... origin/$B`) the same whenever it holds a path or a name written out literally — a repo, a directory, a scratchpad, a branch. Write the values out literally, every repo as its absolute path, all in the same Bash call joined with `;` (`git -C /abs/repo-a log -1; git -C /abs/repo-b log -1`) — separate calls each cost a tool turn (`file-operations.md`〈Tracing → read once〉). This covers iterating over repos or paths. A PreToolUse hook (`~/.claude/hooks/bash-shape-gate.py`) lets the call through when every command in it is read-only, and otherwise blocks the assigned form and names the literal to substitute. The variables other sections of this file write on purpose — `$H` and `"${H}:path"`, `$?` — are a different case and stay as written.

## Bash: `cd` and `git` in One Call Stop for the User

`cd /abs/repo; git log -1` stops with `This command changes directory before running a version-control command, which can pick up untrusted hooks or repository configuration from the target directory` and waits for the user, even with `Bash(cd *)` and `Bash(git *)` on the allow list. It is a built-in check (Claude Code 2.1.322, `bashMissKind: "cd-git-compound"`), so no allow rule lifts it, and `bash-shape-gate.py` passes the call through because `cd` is not on its read-only list. Measured 2026-11-12 outside auto mode: `cd <repo outside cwd>; git log -1 --oneline` stopped twice, `git -C <repo outside cwd> log -1 --oneline` ran without a dialog. Two `cd`s in one call trip a second built-in ask, `Multiple directory changes in one command require approval for clarity`. Over the 14 days to 2026-11-12 this shape was 2,594 of 13,392 Bash calls.

Never put `cd` and `git` in the same call. Write `git -C /abs/repo <subcommand>`, and give every other command in that call an absolute path as well: `ls sprint` after the `cd` becomes `ls /abs/repo/sprint`, and a second `cd ../other; git …` becomes `git -C /abs/other …`. A relative `-C` (`cd ardge; git -C arx-os-installer …`) is the same shape and gets the same rewrite.

## Bash: Inline Python With a Brace Next to a Quote Stops the Call

`python3 - <<'EOF' … json.dumps({'tool_name': 'Bash'}) … EOF` and `python3 -c "d={'a':1}"` stop the call with `Contains brace with quote character (expansion obfuscation)` and wait for the user (2026-11-08, a test harness and a dict literal). Any Python beyond a brace-free one-liner — parsing, a test harness, anything — is written to a scratchpad file with Write and run as `python3 /abs/scratchpad/<name>.py <args>`. Never feed Python through `python3 -` with a heredoc, and never put `{'`, `'}`, `{"` or `"}` inside `python3 -c`. `~/.claude/hooks/bash-shape-gate.py` blocks either form once it carries a brace next to a quote.

## Bash: zsh Aborts on Unquoted `?` and `*` — gh api URLs Are the Common Case

`gh api repos/o/r/contents/x/action.yml?ref=v1` never runs: zsh treats `?` as a single-character glob, finds no matching file, and with its default `NOMATCH` **aborts the command** rather than passing the literal — `(eval):4: no matches found: repos/...?ref=v1`. The tool reports a shell error, so it reads as a malformed path rather than a quoting bug.

Quote every `gh api` path that carries a query string: `gh api "repos/o/r/contents/x/action.yml?ref=v1"`. Same for any argument containing `?`, `*`, `[`, or `{`.

Two arguments are quoted unconditionally, whatever they contain: the value of `--include=` (`grep -rn x --include='*.go'`) and the argument to `--jq` (`--jq '.headRefOid[0:8]'`). Both routinely carry a glob or a bracket, and in one session (2026-10-16) each was written bare and aborted the command.

## Bash: zsh Aborts the Rest of the Call on a Word Starting With `=`

`echo a; echo ====; echo b` prints `a`, then `(eval):1: === not found`, and stops — `b` never prints and the call exits 1. zsh reads a leading `=` as `=cmd` (expand to the command's path), finds no command `===`, and aborts **everything after it in the call** — later `;`-joined commands and later lines alike; only a `( … )` subshell contains it. Used as a section separator between reads, it silently drops every read after it, and the error reads as one of those reads failing.

The same trap fires on `[ "$a" == "$b" ]`: `==` is a word starting with `=`, so it dies with `= not found`.

Write separators as `echo '---'`, use `=` (not `==`) inside `[ ]`, and quote any other argument that starts with `=`.

## Bash: zsh Eats the First Letter After `$VAR:`

The Bash tool's shell is zsh, which parses the letter right after `$VAR:` as a history modifier and consumes it. `git show $H:rootfs/x` expands to `...xootfs/x` — the `r` is gone, so the failure reads as a typo in the path rather than a quoting bug; `$H:src/x` dies with `bad substitution` instead (`r h t e` confirmed eaten, `s` errors). `$H:docs/x` and `$H:main` are untouched, which is what makes this look intermittent.

Write `"${H}:rootfs/x"`. The braces are the fix — quoting alone does not help.

## Git: An Empty Range Side Is Substituted With HEAD, at Exit 0

`git diff --name-only "...HEAD"` returns **exit 0, empty stdout, and empty stderr** — measured. git substitutes HEAD for the missing left side, so the range compares HEAD against itself. Every signal says success and the empty output reads as "nothing changed", which is why testing `$?` does not catch it: this one is not a failure, it is a different question answered.

The same substitution silently re-injects the local checkout into a range meant to compare two remote refs, so a review running on `"$BASE...HEAD"` with `BASE` unset reports a clean branch that has unreviewed commits.

Validate the range's shape before handing it to git: it must contain `...`, and neither side may be empty. A bad ref is the easy half (`git diff` exits 128 with empty stdout there, so `$?` finds it); an empty side has to be rejected before the call.

## gh: `reviewRequests` Empties Itself Once a Review Lands

`gh pr view <n> --json reviewRequests` lists only the **pending** requests. GitHub deletes the request the moment that person submits a review, so a PR that already carries a review returns `reviewRequests: []` while its GitHub sidebar still lists that reviewer. Measured: a PR with two submitted reviews from one account reported `reviewRequests: []` and `reviews` of length 2.

Nothing errors and the empty array is well-formed, so `[]` reads as "no reviewer assigned" — wrong on exactly the PRs furthest along, and on a re-review round that is every PR in front of you. The REST field `requested_reviewers` behaves identically.

Never ask for `reviewRequests` alone: write `--json reviewRequests,reviews` and treat a non-empty `reviews` as assigned. Both fields are valid on `gh pr list --json` too.

## gh: `--match-head-commit` Takes the Fetched `headRefOid`, Checked Against the Reviewed SHA

Three merges failed on this flag, each with a SHA written by hand from a prefix seen earlier. `dbfb23c3ade1` passed as-is was rejected with `Could not coerce value "dbfb23c3ade1" to GitObjectID` (2026-10-16). `165671d1fbd8b2d0000000000000000000000000` (2026-10-07, zero-padded) and `6ca41cc85064ef4de5d3e0d47d8b4d2b34b5db4f` (2026-10-16, right 12-character prefix, the other 28 made up) both came back as `Head branch was modified. Review and try the merge again.` — which reads as someone having pushed, while the head had not moved.

Never type the 40 characters. Fetch them, but fetching alone is not the fix: a value read right before the merge always matches the current head, so the flag stops guarding the commit that was reviewed. Compare the fetched value with the reviewed SHA first, and pass the fetched value:

```bash
H=$(gh pr view 123 -R o/r --json headRefOid --jq '.headRefOid')
if [ -n "$REVIEWED" ] && [ "${H#"$REVIEWED"}" != "$H" ]; then gh pr merge 123 -R o/r --merge --delete-branch --match-head-commit "$H"; else echo "stop: head $H, reviewed '$REVIEWED'"; fi
```

`REVIEWED` is the SHA the review was done on, copied from a record made in the turn the review was done — the SHA that turn printed or cited, the posted review comment, `PLAN.md`, or a ref the review step wrote (`git rev-parse <ref>`) — but not a ref every fetch overwrites, such as a `+pull/<num>/head:pr-<num>` copy, which by merge time points at the current head. A status check run later does not count, even in an earlier turn. Never fetch it in the same call as the merge: a prefix read a moment ago always matches `H`, which is the failure above with one more step. No such record → stop and ask. The `-n` test is load-bearing: an empty `REVIEWED` is a prefix of every string and would let any head through.

## Agent: A `fork` Subagent Ignores the `model` Parameter

`Agent(subagent_type: "fork", model: "haiku")` does not run on haiku. A fork inherits the parent's conversation **and** the parent's model; the `model` argument is dropped with no error and no notice, so the spawn that was meant to be cheap bills at the parent's rate — Opus here.

This is the Agent tool's `model` **parameter** only. A skill's frontmatter `model:` under `context: fork` is a different mechanism and is honored: it sets the forked subagent's model. Conflating the two is what makes the drop look impossible.

Never pass `model` to a fork expecting a downgrade. When the point of delegating is a cheaper model, spawn a fresh agent (`general-purpose`, `Explore`, …) with an explicit `model` and brief it, and accept paying to re-establish the context a fork would have inherited free.

## Bash: `>/dev/null` on a State-Changing Command Deletes the Only Post-Mortem

A script ran `netplan generate >/dev/null 2>&1` then `netplan apply >/dev/null 2>&1` — the motive was clean output, keeping only the few lines being looked for. The machine went offline during `apply` and the failure point is still unknown: whether `generate` complained about the YAML, what `apply` returned, none of it exists anywhere. The incident degraded from "next time avoid X" to "never run that command", because there is no X.

The stop condition is: **when this step fails, a record of why survives on the machine and can be read afterwards.** The default way to get there is to redirect to a file and take `$?` on its own line, but the recipe is not the rule. Never reuse a fixed path: a root-owned stale `/tmp/<step>.log` from an earlier run makes the redirect fail to open, and when `>` cannot open the file **the command never runs at all**, so the record and the action are lost together. Locally, write the session scratchpad path out literally — `<cmd> >/abs/scratchpad/<step>.log 2>&1; echo "exit=$?"; tail -20 /abs/scratchpad/<step>.log`; the scratchpad is per-session, so nothing stale sits there, and a literal path is one the permission check can read. Never put `$$` or a `$VAR` in a local redirect target. On a remote host, inside the ssh string, use `/tmp/<step>.$$.log`: `$$` expands on the remote side, whose `/tmp` is where stale files live.

Noisy output is a formatting problem — solve it with `tail`, not by discarding. Pure queries (`ip -br addr`, `cat /sys/...`) are exempt: re-running them costs nothing.

This compounds with the pipeline trap above — `<cmd> 2>&1 | tail; echo $?` both discards the log and reports `tail`'s exit code.

## Git: Restore a Deliberately Broken File on the Host, Not Inside the Container

Why the container half is the wrong place: a restore that fails there fails *quietly enough to miss* — the broken file simply stays broken in the working tree while the session moves on. In a worktree the container half does not merely risk failing, it cannot work at all: the worktree's `.git` points outside every devcontainer mount, so each git command that needs the repo dies there — the main repo's own tracked files included, not just the submodule ones. Mechanism and the measurements live in `~/.claude/skills/x-environments/references/devcontainer.md`, 〈Worktree 的 container 內不能跑 git〉. The host is the only place the restore can happen.

Break and restore both on the **host** with git (`git stash`, `git checkout -- <path>`), never by editing the change back out. Break with a whole-file replacement or `git apply`; a `sed` pattern that matches in more than one place restores incompletely and leaves residue nobody notices, because the file still looks plausible.

Two checks, both required, and both **scoped to the broken path** — an unscoped check never comes back clean, because the branch's own uncommitted work is sitting in the same tree: `git status --porcelain -- <path>` empty **and** `git diff <pre-break ref> -- <path>` empty. A restore that satisfies only the first has re-introduced content under a different shape.
