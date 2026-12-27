# Script Techniques Reference

The non-obvious mechanics behind `sync-and-release.sh`. Test with `task script:test`.

## Which commits are which

btime commits are those in `btime-proposal` and not in `upstream/master`:

```bash
git log --reverse upstream/master..btime-proposal
```

Fork commits cannot be found with `btime-proposal..btime-fork`: once
`btime-proposal` is rewritten (rebase, amend), its old commits on `btime-fork`
show up there too and would be replayed. Instead, the newest `btime-fork` commit
touching something outside `FORK_PATHS` is the old proposal tip. A new fork-only
file must therefore be added to `FORK_PATHS`.

## Release branches

The btime commits are cherry-picked onto the exact upstream tag, not master, so
the binary is built with the same dependencies as the official release.

Commits written against a newer master can conflict there. The script stops and
leaves the conflict to you: taking one side wholesale can drop upstream changes
or produce code that does not compile. `git rerere` records your resolution and
replays it on the rerun. The cache is local to the clone (`.git/rr-cache`).

## Skipping an already built branch

An empty commit at the end of the release branch records the proposal tip:

```
chore(release): btime-proposal-tip: <sha> [skip ci]
```

Same tip: the branch is reused, including build fixes committed on top of the
marker. Different tip: the branch is rebuilt from the tag.

## Starting the CI release

A tag push runs the workflow files of the tagged commit, and the release branch
does not contain `btime-release.yml`. The script therefore starts it with
`gh workflow run --ref btime-fork`, and the workflow checks out the tag.
