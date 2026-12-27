#!/usr/bin/env bash
# Tests sync-and-release.sh against throwaway repositories. Touches nothing else.
set -euo pipefail

SCRIPT="$(cd "$(dirname "$0")" && pwd)/sync-and-release.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

fail() { echo "FAIL: $*"; [[ -f "$TMP/out" ]] && cat "$TMP/out"; exit 1; }
q() { git "$@" >/dev/null 2>&1; }
commit() { # file content message
  mkdir -p "$(dirname "$1")"
  printf '%s\n' "$2" >"$1"
  q add "$1"
  q commit -m "$3"
}
run() { # answers args... ; output in $TMP/out
  local answers="$1"
  shift
  printf "$answers" | BUILD_CMD=true GH="echo gh" bash "$SCRIPT" "$@" >"$TMP/out" 2>&1
}

export GIT_CONFIG_GLOBAL="$TMP/gitconfig" GIT_CONFIG_NOSYSTEM=1
git config --global user.name test
git config --global user.email test@example.invalid
git config --global init.defaultBranch master
git config --global core.autocrlf false

git init -q --bare "$TMP/upstream.git"
git init -q --bare "$TMP/origin.git"
git init -q "$TMP/work"
cd "$TMP/work"
q remote add upstream "$TMP/upstream.git"
q remote add origin "$TMP/origin.git"

commit code.txt base "base"
q tag v1.0.0
q push upstream master --tags

q checkout -b btime-proposal
commit feature.txt v1 "feat: one"
q checkout -b btime-fork
commit scripts/infra.sh infra "chore: fork infra"

# sync: proposal was rewritten since btime-fork was built on it
q checkout btime-proposal
printf 'v2\n' >feature.txt
q commit -a --amend -m "feat: one, reworked"
q checkout btime-fork
run 'n\nn\n' sync || fail "sync exited non-zero"
[[ "$(git log --format=%s btime-proposal..btime-fork)" == "chore: fork infra" ]] \
  || fail "sync replayed old proposal commits: $(git log --oneline btime-proposal..btime-fork)"
echo "ok - sync moves only fork commits"

# release: the tag conflicts with the feature
q checkout -b upstream-work v1.0.0
commit feature.txt other "upstream: same file"
q tag v1.1.0
q push upstream v1.1.0
q checkout btime-fork

run 'n\n' release v1.1.0 && fail "release should stop on a conflict"
[[ -n "$(git diff --name-only --diff-filter=U)" ]] || fail "conflict was not left for the user"
grep -q "cherry-pick --continue" "$TMP/out" || fail "no instructions printed"
echo "ok - release stops on a conflict"

# the user resolves it, then reruns
printf 'merged\n' >feature.txt
q add feature.txt
GIT_EDITOR=true q cherry-pick --continue
q checkout btime-fork
run 'y\n' release v1.1.0 || fail "rerun after resolving failed"
[[ "$(git show v1.1.0-btime:feature.txt)" == "merged" ]] || fail "resolution was not reused"
grep -q "gh workflow run btime-release.yml .*tag_name=v1.1.0-btime" "$TMP/out" || fail "release workflow not started"
[[ "$(git branch --show-current)" == "btime-fork" ]] || fail "not back on btime-fork"
echo "ok - release reuses the resolution, tags and starts the workflow"
