# Script Techniques Reference

Explains the non-obvious mechanics behind `sync-and-release.sh`.

---

## Auto-discovering btime commits

The key insight: `btime-proposal` is always rebased on top of `upstream/master`.
So the btime-specific commits are simply the ones that are **in `btime-proposal`
but not in `upstream/master`**:

```bash
git log --reverse --format="%H" upstream/master..btime-proposal
```

This produces the SHA list in chronological order (oldest first), ready for
cherry-picking. No hardcoded SHAs, no lists to maintain — it automatically
reflects whatever is in `btime-proposal` at the time of the run.

Example output today:

```
02da8ab3  feat(fs): add EntryWithBirthTime interface
16959ab2  feat(fs): implement BirthTime on localfs, virtualfs and mockfs
d955a39a  feat(snapshot): capture and store birth time in DirEntry during upload
bdb62cf0  feat(restore): restore birth time on supported platforms (macOS, Windows)
8e732130  feat(policy): add opt-in birth-time preservation via policy
e0c3cdf8  feat(ui): add btime support to ui
```

The same pattern identifies fork-specific commits on `btime-fork`:

```bash
git log --reverse --format="%H" btime-proposal..btime-fork
```

---

## Cherry-picking onto an old upstream tag

Release branches are built by cherry-picking the btime commits onto the exact
upstream release tag (e.g. `v0.22.3`), not onto master:

```bash
git checkout -b release-btime-v0.22.3 v0.22.3
git cherry-pick <sha1> <sha2> ... <shaN>
```

This ensures the release binary is compiled against the same Go/npm dependency
versions as the official kopia release — no master noise.

### Why conflicts occur

When cherry-picking commits written against a recent master onto an **old tag**,
APIs that exist in master may not exist in the old tag.  The cherry-pick applies
the diff, which references the new API, against a base that doesn't have it yet
→ conflict.

---

## Auto-resolving conflicts

### General strategy: take THEIRS

For most conflicts the cherry-picked commit (`THEIRS`) is the correct state — it
is the feature code we want.  HEAD (the old tag) just doesn't have the context
yet.

Python parses git's 3-way conflict markers reliably:

```python
LT, EQ, GT, BAR = '<'*7, '='*7, '>'*7, '|'*7

# conflict block structure:
# <<<<<<< HEAD
#   ... HEAD section (discard)
# ||||||| parent of <SHA>   (optional — only with merge.conflictstyle=diff3)
#   ... parent section (discard)
# =======
#   ... THEIRS section (keep)
# >>>>>>> <SHA> (description)

result, i = [], 0
while i < len(lines):
    if lines[i].startswith(LT):
        i += 1
        # skip HEAD
        while not lines[i].startswith(BAR) and not lines[i].startswith(EQ):
            i += 1
        # skip parent (if present)
        while not lines[i].startswith(EQ):
            i += 1
        i += 1  # skip =======
        # collect THEIRS
        while not lines[i].startswith(GT):
            result.append(lines[i])
            i += 1
        i += 1  # skip >>>>>>>
    else:
        result.append(lines[i])
        i += 1
```

Using Python instead of sed avoids regex edge-cases and handles multi-line
conflict blocks correctly regardless of indentation.

### Known fixup: `ospath` → `atomicfile` (old tags before v0.23)

`ospath.SafeLongFilename` was introduced in kopia after v0.22.  Our btime code
for Windows was written against master and uses it.  On tags older than the
introduction commit, the function does not exist.

After taking THEIRS, apply a string replacement in the file:

```python
# snapshot/restore/local_fs_output_windows.go
src = src.replace(
    'ospath.SafeLongFilename(',
    'atomicfile.MaybePrefixLongFilenameOnWindows(')

import re
src = re.sub(
    r'"github\.com/kopia/kopia/internal/ospath"',
    '"github.com/kopia/kopia/internal/atomicfile"',
    src)
```

Both functions do the same thing (prefix long paths on Windows); the older name
is just in a different package.

### Adding future fixups

When a new API incompatibility is found for old tags, add a case to
`fixup_for_old_tag()` in the script:

```bash
fixup_for_old_tag() {
  local file="$1"
  case "$file" in
    snapshot/restore/local_fs_output_windows.go)
      # existing ospath -> atomicfile fixup
      ;;
    some/other/file.go)
      # new fixup: replace newAPI with oldAPIEquivalent
      python3 -c "..." "$file"
      ;;
  esac
}
```

The function is called after `resolve_take_theirs` for every auto-resolved file,
so fixups are always applied even when there was no conflict marker (in case a
future btime commit adds a new import we need to patch).

### Idempotency: `.btime-proposal-tip`

**Problem:** building a release branch (cherry-pick + compile) is slow.
Re-running the script after pushing branches should not redo that work.
But Git has no built-in way to say "this branch was already built from these
commits."

**Solution:** append an empty commit at the end of the cherry-pick whose
**message** encodes the proposal tip SHA.  Nothing lands in the file tree.

```
git log release-btime-v0.22.3 --oneline

e0c3cdf  feat(ui): add btime support to ui          ← last btime commit
8e73213  feat(policy): add opt-in btime via policy
...
02da8ab  feat(fs): add EntryWithBirthTime interface  ← first btime commit
v0.22.3  (upstream tag base)
b004b47  chore(release): btime-proposal-tip: e0c3cdf8... [skip ci]  ← marker
```

```bash
# appended after cherry_pick_with_auto_resolve — no file, no git add
git commit --allow-empty -m "chore(release): btime-proposal-tip: ${proposal_tip} [skip ci]"
```

**On re-run**, the script reads the SHA back from the commit log:

```bash
if git rev-parse "$release_branch" >/dev/null 2>&1; then
  recorded=$(git log "$release_branch" --format="%s" \
    | grep -oP "(?<=btime-proposal-tip: )[0-9a-f]{40}" | head -1 || echo "")
  if [[ "$recorded" == "$proposal_tip" ]]; then
    needs_build=false   # same tip → skip cherry-pick, go straight to tagging
  else
    git branch -D "$release_branch"   # tip changed → rebuild from scratch
  fi
fi
```

**Why an empty commit and not a file?**

A file in the working tree is noise: it appears in `git status`, `go build`
scans it needlessly, and it clutters the tree that upstream contributors would
see if they ever look at the release branch.  The commit message is pure
metadata — invisible to the build system, and clearly labelled `[skip ci]` so
CI ignores it.

**Why not store the state in `btime-fork`?**

`btime-fork` is rebased often; adding a state file there would create merge
conflicts on every rebase.  The release branch is the natural owner of its own
build state.

**Why the TIP sha and not individual commit SHAs?**

`btime-proposal` is a rebased branch.  After a rebase every commit gets a new
SHA even if the code is byte-for-byte identical.  The tip SHA is a single
fingerprint for the entire branch: same tip = same content.  If anything
changes (new commit, rebase, amend), the tip changes and we rebuild.

**Why not just use the tag for idempotency?**

The tag only exists at the end of the run, after the build succeeds.  We need
to detect "branch already built but not yet tagged" to avoid re-cherry-picking
on a second run where the user just declined to push the tag.

---

## `git rerere` — was it useful here?

`rerere` stands for **RE**use **RE**corded **RE**solution.  When enabled, Git
records how you resolved a conflict and silently replays the same resolution if
the identical conflict appears again.

```bash
# enabled in this repo
git config rerere.enabled true
git config rerere.autoupdate true   # auto-stage the replayed resolution
```

Resolutions are stored in `.git/rr-cache/` keyed by a hash of the conflict
pre-image (the raw conflicted hunk, before any resolution).

### Why it seemed attractive

The original `btime-fork` had dozens of messy commits.  Cherry-picking them onto
old tags produced the same conflict in `local_fs_output_windows.go` every time.
The idea was: resolve it once, rerere remembers, subsequent runs are automatic.

### Why it doesn't fit the current workflow

**1. Pre-images changed after the rebase cleanup.**

rerere identifies "the same conflict" by hashing the conflicted hunk.  After
the branch was cleaned up to 6 commits and rebased onto a new upstream tip, the
surrounding code in the conflict blocks changed.  The pre-image hash is
different → old rerere entries don't fire → the cache has 16 stale entries
that will never match anything again.

**2. rerere is machine-local.**

The `.git/rr-cache/` directory is not pushed to the remote.  Anyone cloning the
repo, or running the script on a different machine, gets no benefit.  The
Python-based resolver in the script is portable: it works identically everywhere.

**3. rerere is opaque.**

When rerere silently applies a resolution, there is no record of *what* it did
or *why*.  The Python resolver makes the logic explicit and auditable in the
script source.

**4. rerere doesn't handle semantic fixups.**

rerere replays the exact text of a previous resolution.  It cannot do the
`ospath → atomicfile` import substitution because that is a semantic transform,
not a textual replay.

### Verdict

rerere was a reasonable first instinct for a messy branch.  For the current
clean structure it adds no value and the stale cache is noise.  The script's
Python resolver is the right tool.

**To clean up the stale rerere cache:**

```bash
git rerere clear           # clears cache for conflicts in the current index
# or nuke the whole cache:
rm -rf .git/rr-cache
git config --unset rerere.enabled
git config --unset rerere.autoupdate
```

Leave rerere disabled unless you return to a workflow with many repeated
manual conflict resolutions.

---

## Debugging a failed cherry-pick

If `cherry_pick_with_auto_resolve` exits with "Unresolved conflict":

```bash
# 1. See which files are conflicted
git diff --name-only --diff-filter=U

# 2. Inspect one file
cat snapshot/restore/local_fs_output_windows.go | grep -A5 "<<<<<<"

# 3. Understand the context: what does the btime commit do vs the old tag?
git show <btime-sha> -- <file>           # what the commit changes
git show v0.22.3:<file> | head -40       # what the old tag has

# 4. Resolve manually (take THEIRS + any API translation)
#    Then add the fixup to fixup_for_old_tag() so future runs handle it

# 5. Continue the cherry-pick
git add <file>
bash scripts/sync-and-release.sh release v0.22.3
```
