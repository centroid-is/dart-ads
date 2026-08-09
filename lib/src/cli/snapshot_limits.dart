/// The pull/push snapshot contract constants, shared by both verbs so the
/// caps stay symmetric: anything `pull` can emit, `push` will accept — the
/// lossless round-trip promise would silently break if either side drifted.
library;

/// The snapshot schema tag `pull` writes and `push` validates.
const String snapshotSchema = 'dart-ads/pull/1';

/// Ceiling on snapshot item count — a hostile file cannot force an unbounded
/// allocation or an oversized single sum round-trip (threat T-8-09), and a
/// `pull` of a larger table is refused with the same cap (use `--filter`).
/// Far above any realistic symbol table.
const int snapshotMaxItems = 100000;

/// Total-value-bytes cap across all items (aligned with the 4 MiB frame
/// guard): one item with a lying huge `size` must not pass validation into a
/// giant sumWrite, and a `pull --values` whose table exceeds it is refused
/// rather than emitting a snapshot `push` would reject (WR-04).
const int snapshotMaxTotalBytes = 4 * 1024 * 1024;

/// Ceiling on the `--in` snapshot FILE size, checked before the file is read
/// into memory: the item/byte caps above cannot help if a multi-gigabyte file
/// is materialized as a String first. Generous: a max-size snapshot (100k
/// items, 4 MiB of values as hex) stays well under it.
const int snapshotMaxFileBytes = 64 * 1024 * 1024;
