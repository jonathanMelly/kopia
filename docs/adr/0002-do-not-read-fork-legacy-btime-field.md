# 0002 - Do not read the fork's earlier btime field

## Status

Accepted. Supersedes the legacy-read part of
[0001](0001-birth-time-in-entry-attributes-map.md); the rest of 0001 still applies.

## Context

`v0.22.3-btime` wrote birth time as a top-level `btime` field. Reading both
places would put code for a format upstream never had into the upstream PR.

## Decision

Only `attributes.time.btime` is read and written.

## Consequences

- Birth times in snapshots made with `v0.22.3-btime` are restored only by that
  release. Their content and other metadata restore with any version.
- A new snapshot captures birth time again from the source files.
- A migration tool is written only if old birth times that no longer exist on
  the source files must be kept (`task btime:check-old` finds such snapshots).

Rejected: reading both fields (in the PR or in fork releases).
