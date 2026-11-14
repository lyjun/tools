#!/usr/bin/env bash
# diff-range.sh — resolve the review range for x-code-improvement Step 1 and list changed files.
#
# Replaces the inline Step 1 script. That form needed a `cd <repo> &&` first line and a
# `RANGE="A...B"` first line, and its body assigned shell variables; each of the three stopped
# the call on a permission dialog. Here the caller passes literal values as flags and the cd
# happens inside this file, where the permission check does not see it.
#
# Usage:
#   diff-range.sh [--repo PATH] [--range A..B]
#     --repo PATH   the repo under review (default: cwd, which must be inside a repo)
#     --range A..B  explicit range, two or three dots; the right side must resolve to HEAD.
#                   Default: <base>...HEAD with <base> auto-detected
#   diff-range.sh -h | --help
#
# Prints: Current branch, PROJECT=, Base:, Diff range:, DIFF_BASE=, the committed and the
#         uncommitted file lists, then one VERDICT line.
# Exit:   0 ok · 1 error (usage, not a repo, bad range, right side not HEAD, git failed)
#         · 2 unavailable (no base branch found for the default range)

set -u

usage_and_exit() {
  awk 'NR==1{next} /^#/{sub(/^# ?/,""); print; next} {exit}' "$0"
  exit 0
}

# bash 3.2 (what /usr/bin/env bash is on macOS) returns 1 from `shift 2` with one argument
# left and does not shift, so a flag given without a value would spin the loop forever.
# An empty value is guarded too: an ignored `--repo ""` would measure cwd and report ok.
need() {
  [ "$1" -ge 2 ] || { echo "ERROR: $2 needs a value"; echo "VERDICT: error"; exit 1; }
  [ -n "$3" ] || { echo "ERROR: $2 was given an empty value"; echo "VERDICT: error"; exit 1; }
}

fail() { echo "ERROR: $1"; echo "VERDICT: error"; exit 1; }

REPO=""
RANGE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --repo)  need $# --repo "${2:-}"; REPO="$2"; shift 2 ;;
    --range) need $# --range "${2:-}"; RANGE="$2"; shift 2 ;;
    -h|--help) usage_and_exit ;;
    *) fail "unknown argument '$1'" ;;
  esac
done

if [ -n "$REPO" ]; then
  cd "$REPO" 2>/dev/null || fail "cannot cd into '$REPO'"
fi
git rev-parse --git-dir >/dev/null 2>&1 || fail "'$(pwd)' is not inside a git repo — pass --repo with the repo's absolute path"
PROJECT="$(git rev-parse --show-toplevel)"

CURRENT_BRANCH="$(git branch --show-current)"
echo "Current branch: ${CURRENT_BRANCH:-(detached)}"

# Base: origin/ first — the main clone's local develop is often unpulled, and a stale base
# pulls teammates' merged commits into the range.
BASE=""
for b in origin/develop develop origin/main main; do
  if git rev-parse --verify -q "${b}^{commit}" >/dev/null; then BASE="$b"; break; fi
done
[ -n "$BASE" ] || BASE="$(git remote show origin 2>/dev/null | grep 'HEAD branch' | awk '{print $NF}')"

if [ -z "$RANGE" ]; then
  # An empty BASE would make the range "...HEAD"; git reads the empty side as HEAD and
  # `git diff --name-only "...HEAD"` exits 0 with no output — a clean-looking empty list.
  if [ -z "$BASE" ]; then
    echo "ERROR: no base branch found (origin/develop, develop, origin/main, main, origin's HEAD branch) — pass --range"
    echo "VERDICT: unavailable"
    exit 2
  fi
  RANGE="$BASE...HEAD"
fi

# Two dots compare endpoints and turn base-side commits into inverted diffs.
case "$RANGE" in
  *...*) ;;
  *..*) RANGE="${RANGE%%..*}...${RANGE#*..}" ;;
  *) fail "'$RANGE' is not an A..B range" ;;
esac
L="${RANGE%%...*}"
R="${RANGE#*...}"
[ -n "$L" ] && [ -n "$R" ] || fail "range '$RANGE' has an empty side"
git rev-parse --verify -q "${L}^{commit}" >/dev/null || fail "cannot resolve '$L' to a commit — fetch it first"
# The agents read and the fixer edits the working tree, so the range must end at HEAD.
[ "$(git rev-parse "${R}^{commit}" 2>/dev/null)" = "$(git rev-parse HEAD)" ] || fail "right side '$R' is not HEAD — check out that branch first"

DIFF_BASE="$(git merge-base "$L" HEAD)" || fail "no merge-base between '$L' and HEAD"

echo "PROJECT=$PROJECT"
echo "Base: ${BASE:-(none found)}"
echo "Diff range: $RANGE"
# Agents diff from here to the WORKING TREE, so uncommitted edits are reviewed too.
echo "DIFF_BASE=$DIFF_BASE"

COMMITTED="$(git diff --name-only "$RANGE")" || fail "git diff --name-only $RANGE failed"
UNCOMMITTED="$(git diff --name-only HEAD)" || fail "git diff --name-only HEAD failed"

echo ""
echo "=== Committed changes ==="
[ -n "$COMMITTED" ] && printf '%s\n' "$COMMITTED"
echo ""
echo "=== Uncommitted changes ==="
[ -n "$UNCOMMITTED" ] && printf '%s\n' "$UNCOMMITTED"
echo ""

NC=0; [ -n "$COMMITTED" ] && NC="$(printf '%s\n' "$COMMITTED" | grep -c .)"
NU=0; [ -n "$UNCOMMITTED" ] && NU="$(printf '%s\n' "$UNCOMMITTED" | grep -c .)"
echo "VERDICT: ok — $NC committed, $NU uncommitted file(s)"
