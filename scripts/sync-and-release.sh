#!/usr/bin/env bash
# sync-and-release.sh - manage btime fork branches and releases.
#
# Subcommands:
#   sync    - rebase btime-proposal on upstream/master, move btime-fork onto it
#   release - create a btime release from the latest (or specified) upstream tag
#
# Usage (run from btime-fork, the only branch that has this file):
#   ./scripts/sync-and-release.sh sync
#   ./scripts/sync-and-release.sh release             # auto-detects target tag
#   ./scripts/sync-and-release.sh release v0.22.4     # explicit upstream tag
#
# Branch model:
#   btime-proposal - pure btime feature commits, rebased on upstream/master (open PR)
#   btime-fork     - btime-proposal + fork infra (see FORK_PATHS)
#
# Release branch release-btime-vX.Y.Z:
#   btime-proposal commits cherry-picked onto the exact upstream tag.
#   Persists locally so re-runs skip the cherry-pick when nothing changed.
#
# Conflicts are never resolved automatically; git rerere replays your own
# earlier resolutions.
set -euo pipefail

PR_BRANCH="btime-proposal"
FORK_BRANCH="btime-fork"
UPSTREAM_REMOTE="upstream"
ORIGIN_REMOTE="origin"
WORKFLOW="btime-release.yml"
# The only paths fork infra commits touch. Commits on btime-fork are told apart
# from btime-proposal commits by this, so keep it complete.
FORK_PATHS=(scripts docs Taskfile.yml README.md .github/workflows/$WORKFLOW)

BUILD_CMD="${BUILD_CMD:-go build ./...}"
GH="${GH:-gh}"

# ── helpers ───────────────────────────────────────────────────────────────────

die() {
  echo "Error: $*" >&2
  exit 1
}

confirm() {
  local reply=""
  read -r -p "$1 [y/N] " reply || true
  [[ "${reply,,}" == "y" ]]
}

require_clean() {
  git diff --quiet HEAD || die "commit or stash your changes to tracked files first"
}

# Newest btime-fork commit that is not fork infra, i.e. the btime-proposal tip
# btime-fork was built on, even if btime-proposal was rewritten since.
fork_base() {
  local -a exclude=()
  local p
  for p in "${FORK_PATHS[@]}"; do
    exclude+=(":(exclude)$p")
  done
  git log -1 --format=%H "$FORK_BRANCH" -- . "${exclude[@]}"
}

cherry_pick_stopped() {
  cat <<EOF

=== Conflict. Resolve it, then: ===
    git add <files>
    git cherry-pick --continue      (repeat until it is done)
    git checkout $FORK_BRANCH
    ./scripts/sync-and-release.sh release $1
The rerun replays your resolutions.
EOF
  exit 1
}

cherry_pick_all() {
  local tag="$1"
  shift

  git cherry-pick "$@" && return 0

  git rev-parse -q --verify CHERRY_PICK_HEAD >/dev/null || die "cherry-pick failed"

  # a failed step is either a conflict, a resolution replayed by rerere, or a
  # commit that the tag already contains
  while git rev-parse -q --verify CHERRY_PICK_HEAD >/dev/null; do
    [[ -z "$(git diff --name-only --diff-filter=U)" ]] || cherry_pick_stopped "$tag"

    if git diff --cached --quiet; then
      git cherry-pick --skip || true
    else
      GIT_EDITOR=true git cherry-pick --continue || true
    fi
  done
}

# ── sync subcommand ───────────────────────────────────────────────────────────

do_sync() {
  require_clean

  echo "Fetching $UPSTREAM_REMOTE..."
  git fetch "$UPSTREAM_REMOTE" --tags --quiet

  local base old_proposal old_fork
  base=$(fork_base)
  old_proposal=$(git rev-parse --short "$PR_BRANCH")
  old_fork=$(git rev-parse --short "$FORK_BRANCH")

  echo ""
  echo "Fork infra commits to keep on $FORK_BRANCH:"
  git log --oneline "$base".."$FORK_BRANCH"
  echo ""

  echo "Rebasing $PR_BRANCH onto $UPSTREAM_REMOTE/master..."
  git rebase "$UPSTREAM_REMOTE/master" "$PR_BRANCH" \
    || die "resolve, 'git rebase --continue', 'git checkout $FORK_BRANCH', then rerun sync"

  echo "Moving fork infra commits onto the new $PR_BRANCH tip..."
  git rebase --onto "$PR_BRANCH" "$base" "$FORK_BRANCH" \
    || die "resolve, then 'git rebase --continue'"

  echo ""
  echo "Sync complete (local only):"
  printf '  %-20s %s -> %s\n' "$PR_BRANCH" "$old_proposal" "$(git rev-parse --short "$PR_BRANCH")"
  printf '  %-20s %s -> %s\n' "$FORK_BRANCH" "$old_fork" "$(git rev-parse --short "$FORK_BRANCH")"
  echo ""

  local branch
  for branch in "$PR_BRANCH" "$FORK_BRANCH"; do
    if confirm "Push $branch to $ORIGIN_REMOTE (--force-with-lease)?"; then
      git push "$ORIGIN_REMOTE" "$branch" --force-with-lease
    else
      echo "Skipped."
    fi
  done
}

# ── release subcommand ────────────────────────────────────────────────────────

newest_tag_without_release() {
  local t
  for t in $(git tag --list "v*" --sort=-version:refname | grep -v -- "-btime"); do
    if [[ -z "$(git tag --list "${t}-btime*")" ]]; then
      echo "$t"
      return
    fi
  done
  die "every upstream tag has a btime release; name one explicitly"
}

next_btime_tag() {
  local tag="$1" btime_tag="$1-btime" n=1
  while git rev-parse -q --verify "refs/tags/$btime_tag" >/dev/null; do
    n=$((n + 1))
    btime_tag="${tag}-btime${n}"
  done
  echo "$btime_tag"
}

build_release_branch() {
  local tag="$1" branch="$2" proposal_tip="$3"
  local -a commits

  # replays your earlier conflict resolutions
  git config rerere.enabled true
  git config rerere.autoupdate true

  if git rev-parse -q --verify "refs/heads/$branch" >/dev/null; then
    echo "Rebuilding $branch..."
    git checkout -q "$FORK_BRANCH"
    git branch -D "$branch"
  fi

  mapfile -t commits < <(git rev-list --reverse "$UPSTREAM_REMOTE/master".."$proposal_tip")
  git checkout -b "$branch" "$tag"
  echo "Applying ${#commits[@]} btime commits onto $tag"

  cherry_pick_all "$tag" "${commits[@]}"

  # Record the proposal tip in an empty commit message - no file in the tree.
  git commit --allow-empty -m "chore(release): btime-proposal-tip: ${proposal_tip} [skip ci]"
}

do_release() {
  require_clean
  [[ "$(git branch --show-current)" == "$FORK_BRANCH" ]] || die "run this from $FORK_BRANCH"

  git fetch "$UPSTREAM_REMOTE" --tags --quiet
  git fetch "$ORIGIN_REMOTE" --tags --quiet

  local tag="${1:-}" btime_tag branch proposal_tip recorded=""
  [[ -n "$tag" ]] || tag=$(newest_tag_without_release)
  btime_tag=$(next_btime_tag "$tag")
  branch="release-btime-${tag}"
  proposal_tip=$(git rev-parse "$PR_BRANCH")

  if [[ "$btime_tag" != "${tag}-btime" ]]; then
    confirm "$tag already has a release. Create $btime_tag?" || die "aborted"
  fi

  if git rev-parse -q --verify "refs/heads/$branch" >/dev/null; then
    recorded=$(git log -1 --grep="btime-proposal-tip:" --format=%s "$branch" | sed -n 's/.*tip: \([0-9a-f]*\).*/\1/p')
  fi

  # commits you add on top of the marker to fix the build are kept
  if [[ "$recorded" == "$proposal_tip" ]]; then
    echo "$branch is up to date with $PR_BRANCH."
    git checkout -q "$branch"
  else
    build_release_branch "$tag" "$branch" "$proposal_tip"
  fi

  echo "Building $branch..."
  if ! $BUILD_CMD; then
    git checkout -q "$FORK_BRANCH"
    die "build failed; commit a fix on $branch and rerun"
  fi
  git checkout -q "$FORK_BRANCH"

  git tag "$btime_tag" "$branch" -m "btime fork release based on $tag"
  echo "Created local tag $btime_tag (inspect: git log --oneline $branch)"

  if [[ "$(git rev-parse "$FORK_BRANCH")" != "$(git rev-parse -q --verify "$ORIGIN_REMOTE/$FORK_BRANCH" || true)" ]]; then
    echo "Warning: $FORK_BRANCH differs from $ORIGIN_REMOTE; CI runs the pushed workflow."
  fi

  local -a dispatch=(workflow run "$WORKFLOW" --repo "$(git remote get-url "$ORIGIN_REMOTE")" --ref "$FORK_BRANCH" -f "tag_name=$btime_tag")

  if confirm "Push $btime_tag to $ORIGIN_REMOTE and start the CI release?"; then
    git push "$ORIGIN_REMOTE" "$btime_tag"
    $GH "${dispatch[@]}"
  else
    echo "Tag kept locally only. To release later:"
    echo "  git push $ORIGIN_REMOTE $btime_tag && gh ${dispatch[*]}"
  fi
}

# ── main ──────────────────────────────────────────────────────────────────────

# Everything runs from functions so that bash has read the whole file before a
# checkout removes or changes it.
main() {
  local mode="${1:-}"
  shift || true

  case "$mode" in
    sync) do_sync ;;
    release) do_release "$@" ;;
    *)
      echo "Usage:"
      echo "  $0 sync                   # rebase btime branches onto latest upstream"
      echo "  $0 release [TAG]          # create a btime release for TAG"
      exit 1
      ;;
  esac
}

main "$@"
exit
