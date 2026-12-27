# 0001 - Store birth time in an extensible entry attributes map

## Status

Superseded in part by 0002

## Context

Birth time is non-core metadata. In the review of kopia/kopia#3643 (xattr support),
a maintainer asked for a design that can also carry other attributes (Windows ACLs,
extra stat fields), grouped by type, and not collected by default.

## Decision

`DirEntry` has an optional `attributes` field: a map of attribute type to a map of
attribute name to raw JSON value. Birth time is `attributes.time.btime`.
Capture is off by default (`preserveBirthTime` policy); restore applies what was
captured unless skipped. The `btime` field written by earlier fork releases is
still read and never written.

## Consequences

- New attribute types need no change to the entry format; unknown ones survive a
  decode/encode round trip.
- Values are decoded on demand and are not type checked by the compiler.
- Fork releases older than this decision ignore birth time in newer snapshots.
- There is no per-type collection filter yet.

Rejected options:

- A dedicated `btime` field: smallest change, but every new attribute widens `DirEntry`.
- A strongly typed struct per attribute type: safer, but a version that does not know
  a type drops it when it rewrites an entry.
