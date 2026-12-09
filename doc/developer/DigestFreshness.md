# File digest freshness

`Misc.digest_file` uses a sibling `<file>.md5` as an optional precomputed
identity only when the source and sidecar are regular files and the sidecar's
mtime is at least as recent as both the source's mtime and ctime. Missing or
stale sidecars are ignored; digest lookup does not write or delete them.
An absent source cannot be identified solely by a leftover sidecar. FIFO
and socket identity is still derived from filesystem metadata, not content.

The ctime check deliberately invalidates some valid sidecars (e.g. following
permission changes) rather than risk a stale identity after an ordinary
write, timestamp restoration or atomic replacement. Timestamp checks are
not a guarantee of sidecar correctness; filesystem timestamp resolution,
concurrent changes and a newly written incorrect sidecar are limitations.
Precomputed digests should be written after the source has been finalized.

`Misc.digest_str` no longer memoizes file-like plain Strings by pathname
alone. Each invocation resolves the Path and its digest afresh. This may
increase the cost of repeatedly hashing unchanged files but avoids reusing
a stale pathname-keyed identity in a long-lived process. Ordinary non-file
strings and native Path digest dispatch keep their prior behavior.

## Deferred issues

- The existing >10 MB `fast_file_md5` policy samples three regions and the
  file size; it is approximate. This patch deliberately retains existing
  digest values and does not migrate all large-file job identities to full
  content hashes. Assess a strict identity policy for mutable large files
  separately, including migration costs. The historical `file_md5` rescue
  behavior and races during file reads are also unchanged.
- BGZF is not currently qualified/supported in this deployment. Legacy code
  in rbbt-util may be useful for a later dedicated port. The `.bgz` path in
  `Open.open` calls `bgunzip(io, options.dup)`, while the reviewed helper
  accepts only one argument and depends on `Bgzf`. Do not enable or repair
  it in this digest intervention. Ordinary `.gz` and `.zip` handling is
  unchanged.
