#!/usr/bin/env bash
# sync-and-release.sh - manage btime fork branches and releases.
#
# Subcommands:
#   sync    - fetch upstream, rebase btime branches, offer to push
#   release - create a btime release from the latest (or specified) upstream tag
#
# Usage:
#   ./scripts/sync-and-release.sh sync
#   ./scripts/sync-and-release.sh release             # auto-detects target tag
#   ./scripts/sync-and-release.sh release v0.22.4     # explicit upstream tag
#
# Branch model:
#   btime-proposal - pure btime feature commits, rebased on upstream/master (open PR)
#   btime-fork     - btime-proposal + fork infra (sync script, README, CI)
#
# Release branch release-btime-vX.Y.Z:
#   btime-proposal commits cherry-picked onto the exact upstream tag.
#   Persists locally so re-runs skip the cherry-pick when nothing changed.
set -euo pipefail

PR_BRANCH="btime-proposal"
FORK_BRANCH="btime-fork"
UPSTREAM_REMOTE="upstream"
ORIGIN_REMOTE="origin"
UPSTREAM_TAG=""   # set by do_release, referenced in error messages

# ── helpers ───────────────────────────────────────────────────────────────────

confirm() {
  local reply
  read -r -p "$1 [y/N] " reply
  [[ "${reply,,}" == "y" ]]
}

# btime-specific commits = commits in btime-proposal not in upstream/master
btime_commits_in_order() {
  git log --reverse --format="%H" "$UPSTREAM_REMOTE/master".."$PR_BRANCH"
}

# Resolve one conflicted file by taking THEIRS (cherry-picked commit version).
# Uses python3 to parse conflict markers reliably.
resolve_take_theirs() {
  local file="$1"
  python3 -c "
import sys
path = sys.argv[1]
LT, EQ, GT, BAR = '<'*7, '='*7, '>'*7, '|'*7
with open(path) as f:
    lines = f.read().split('\n')
result, i = [], 0
while i < len(lines):
    if lines[i].startswith(LT):
        i += 1
        while i < len(lines) and not lines[i].startswith(BAR) and not lines[i].startswith(EQ):
            i += 1
        while i < len(lines) and not lines[i].startswith(EQ):
            i += 1
        i += 1
        while i < len(lines) and not lines[i].startswith(GT):
            result.append(lines[i])
            i += 1
        i += 1
    else:
        result.append(lines[i])
        i += 1
with open(path, 'w') as f:
    f.write('\n'.join(result))
" "$file"
}

# Post-resolution fixup for old upstream tags (before ospath module existed).
fixup_for_old_tag() {
  local file="$1"
  case "$file" in
    snapshot/restore/local_fs_output_windows.go)
      python3 -c "
import sys, re
path = sys.argv[1]
with open(path) as f:
    src = f.read()
src = src.replace(
    'ospath.SafeLongFilename(',
    'atomicfile.MaybePrefixLongFilenameOnWindows(')
src = re.sub(
    r'"github\\.com/kopia/kopia/internal/ospath"',
    '"github.com/kopia/kopia/internal/atomicfile"',
    src)
with open(path, 'w') as f:
    f.write(src)
" "$file"
      ;;
  esac
}

# Cherry-pick commits with automatic conflict resolution.
# Exits non-zero with instructions if a conflict cannot be auto-resolved.
cherry_pick_with_auto_resolve() {
  local -a commits=("$@")

  while true; do
    local rc=0
    if [[ "${#commits[@]}" -gt 0 ]]; then
      git cherry-pick --no-edit "${commits[@]}" 2>/dev/null && return 0 || rc=$?
      commits=()
    else
      git cherry-pick --continue --no-edit 2>/dev/null && return 0 || rc=$?
    fi

    [[ $rc -eq 0 ]] && return 0

    local conflicted
    conflicted=$(git diff --name-only --diff-filter=U 2>/dev/null || true)

    if [[ -z "$conflicted" ]]; then
      git cherry-pick --skip 2>/dev/null && return 0 || continue
    fi

    local resolved_all=true
    while IFS= read -r f; do
      [[ -z "$f" ]] && continue
      printf '  Conflict: %s\n' "$f"
      if resolve_take_theirs "$f" 2>/dev/null; then
        fixup_for_old_tag "$f"
        git add "$f"
        echo "    -> auto-resolved"
      else
        echo "    -> cannot auto-resolve"
        resolved_all=false
      fi
    done <<< "$conflicted"

    if [[ "$resolved_all" == false ]]; then
      echo ""
      echo "=== Unresolved conflict. Fix manually then rerun: ==="
      echo "    git add <files>"
      echo "    bash scripts/sync-and-release.sh release ${UPSTREAM_TAG}"
      exit 1
    fi
  done
}

# ── sync subcommand ───────────────────────────────────────────────────────────

do_sync() {
  echo "Fetching $UPSTREAM_REMOTE..."
  git fetch "$UPSTREAM_REMOTE" --tags --quiet

  local count
  count=$(git log --oneline "$UPSTREAM_REMOTE/master".."$PR_BRANCH" | wc -l)
  echo ""
  echo "btime commits to replay on updated upstream/master ($count):"
  git log --oneline "$UPSTREAM_REMOTE/master".."$PR_BRANCH" || true
  echo ""

  local old_proposal old_fork
  old_proposal=$(git rev-parse "$PR_BRANCH")          # full SHA, before rebase
  old_fork=$(git rev-parse --short "$FORK_BRANCH")

  echo "Rebasing $PR_BRANCH onto $UPSTREAM_REMOTE/master..."
  git checkout "$PR_BRANCH"
  git rebase "$UPSTREAM_REMOTE/master"

  echo "Rebasing $FORK_BRANCH fork-infra commits onto new $PR_BRANCH tip..."
  git checkout "$FORK_BRANCH"
  # --onto ensures only commits ABOVE old btime-proposal are replayed,
  # preserving any local squash/rewrites the user made to btime-fork.
  git rebase --onto "$PR_BRANCH" "$old_proposal" "$FORK_BRANCH"

  echo ""
  echo "Sync complete (local only):"
  printf '  %-20s %s -> %s\n' "$PR_BRANCH" "${old_proposal:0:8}" "$(git rev-parse --short "$PR_BRANCH")"
  printf '  %-20s %s -> %s\n' "$FORK_BRANCH" "$old_fork" "$(git rev-parse --short "$FORK_BRANCH")"
  echo "Inspect: git log $PR_BRANCH  |  git log $FORK_BRANCH"
  echo ""

  confirm "Push $PR_BRANCH to $ORIGIN_REMOTE (--force-with-lease)?" \
    && git push "$ORIGIN_REMOTE" "$PR_BRANCH" --force-with-lease \
    || echo "Skipped."

  confirm "Push $FORK_BRANCH to $ORIGIN_REMOTE (--force-with-lease)?" \
    && git push "$ORIGIN_REMOTE" "$FORK_BRANCH" --force-with-lease \
    || echo "Skipped."

  echo "Done."
}

# ── release subcommand ────────────────────────────────────────────────────────

do_release() {
  git fetch "$UPSTREAM_REMOTE" --tags --quiet

  # determine upstream tag
  local tag="${1:-}"
  if [[ -z "$tag" ]]; then
    # prefer newest upstream tag with no btime release yet
    tag=$(git tag --list "v*" --sort=-version:refname \
      | grep -v -- "-btime" \
      | while read -r t; do
          git tag --list "${t}-btime*" | grep -q . || { echo "$t"; break; }
        done || true)

    if [[ -n "$tag" ]]; then
      echo "Newest upstream tag without a btime release: $tag"
    else
      tag=$(git tag --list "v*" --sort=-version:refname | grep -v -- "-btime" | head -1)
      echo "All recent upstream tags already have btime releases. Latest: $tag"
    fi
  fi
  UPSTREAM_TAG="$tag"

  # determine btime tag name
  local btime_tag="${tag}-btime"
  if git tag --list "${tag}-btime*" | grep -q .; then
    local existing last n
    existing=$(git tag --list "${tag}-btime*" --sort=version:refname)
    last=$(echo "$existing" | tail -1)
    echo ""
    echo "Existing btime releases for $tag:"
    echo "$existing"
    if [[ "$last" == "${tag}-btime" ]]; then
      n=2
    else
      n=$(echo "$last" | grep -oE '[0-9]+$')
      n=$((n + 1))
    fi
    btime_tag="${tag}-btime${n}"
    echo ""
    confirm "Create additional release as $btime_tag?" || { echo "Aborted."; exit 0; }
  else
    echo "Will create: $btime_tag"
  fi

  # short-circuit if tag already exists locally
  if git rev-parse "$btime_tag" >/dev/null 2>&1; then
    echo "Tag $btime_tag already exists locally."
    confirm "Push it to $ORIGIN_REMOTE now?" \
      && git push "$ORIGIN_REMOTE" "$btime_tag" \
      || echo "Nothing pushed."
    exit 0
  fi

  # build or reuse release branch
  local release_branch="release-btime-${tag}"
  local proposal_tip
  proposal_tip=$(git rev-parse "$PR_BRANCH")

  local needs_build=true
  if git rev-parse "$release_branch" >/dev/null 2>&1; then
    local recorded
    recorded=$(git log "${release_branch}" --format="%s" \
      | grep "btime-proposal-tip:" \
      | head -1 \
      | sed 's/.*btime-proposal-tip: \([0-9a-f]*\).*/\1/' || echo "")
    if [[ "$recorded" == "$proposal_tip" ]]; then
      echo "Release branch $release_branch is up-to-date (${proposal_tip:0:8}). Skipping cherry-pick."
      needs_build=false
    else
      echo "btime-proposal changed (${recorded:0:8} -> ${proposal_tip:0:8}). Rebuilding..."
      git branch -D "$release_branch"
    fi
  fi

  if [[ "$needs_build" == true ]]; then
    echo ""
    git checkout -b "$release_branch" "$tag"

    local -a commits
    mapfile -t commits < <(btime_commits_in_order)
    echo "Applying ${#commits[@]} btime commits onto $tag:"
    for c in "${commits[@]}"; do
      git log -1 --format="  %h %s" "$c"
    done
    echo ""

    cherry_pick_with_auto_resolve "${commits[@]}"

    # Record the proposal tip in an empty commit message — no file in the tree.
    git commit --allow-empty -m "chore(release): btime-proposal-tip: ${proposal_tip} [skip ci]"

    git checkout "$FORK_BRANCH"
  fi

  # smoke test
  echo ""
  echo "Building release branch..."
  git checkout "$release_branch"
  if ! go build ./...; then
    echo "Build failed - resolve issues and rerun."
    git checkout "$FORK_BRANCH"
    exit 1
  fi
  echo "Build OK."

  # tag
  git tag "$btime_tag" -m "btime fork release based on $tag"
  git checkout "$FORK_BRANCH"
  echo "Created local tag: $btime_tag"

  # summary and push
  echo ""
  echo "Release ready:"
  echo "  Branch : $release_branch"
  echo "  Tag    : $btime_tag"
  echo "  Inspect: git log --oneline $release_branch"
  echo ""

  local warn=false
  git ls-remote --exit-code "$ORIGIN_REMOTE" "refs/heads/$PR_BRANCH" >/dev/null 2>&1 \
    || { echo "Warning: $PR_BRANCH not yet pushed."; warn=true; }
  git ls-remote --exit-code "$ORIGIN_REMOTE" "refs/heads/$FORK_BRANCH" >/dev/null 2>&1 \
    || { echo "Warning: $FORK_BRANCH not yet pushed."; warn=true; }
  [[ "$warn" == true ]] && echo "Push branches first for a clean CI release." && echo ""

  confirm "Push tag $btime_tag to $ORIGIN_REMOTE (triggers CI release)?" \
    && git push "$ORIGIN_REMOTE" "$btime_tag" \
    || echo "Tag kept locally only: $btime_tag"

  echo "Done."
}

# ── main ──────────────────────────────────────────────────────────────────────

MODE="${1:-}"
shift || true

case "$MODE" in
  sync)    do_sync ;;
  release) do_release "$@" ;;
  *)
    echo "Usage:"
    echo "  $0 sync                   # rebase btime branches onto latest upstream"
    echo "  $0 release [TAG]          # create/update btime release for TAG"
    exit 1
    ;;
esac
