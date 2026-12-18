# Locking and Concurrency

How the Scout stack serialises access to files: a vendored `Lockfile`
implementation, three distinct lock namespaces, and the process/thread model
the locks are meant to protect.

## The vendored Lockfile

`lib/scout/open/lock/lockfile.rb` is Ara T. Howard's `lockfile` library,
version **2.1.8**, vendored and modified, and guarded so a second load is a
no-op:

```ruby
unless defined?(Lockfile)
  ... (whole class)
end
```

[`Open.init_lock`](../../lib/scout/open/lock.rb) sets these defaults in seconds.

| Setting | Vendored default | Scout default | Meaning |
| --- | ---: | ---: | --- |
| `refresh` | 8 | 2 | Interval between refreshes |
| `max_age` | 3600 | 30 | Age of the last modification at which a contender can treat the lock as stale |
| `suspend` | 1800 | 4 | Pause after removing a stale lock before retrying |

The wait for a valid lock uses a separate sleep cycle. The default timeout
and retry limit are nil. A 30-second stale threshold places no upper bound
on time spent waiting for a refreshed lock.

## What a lock looks like on disk

Acquiring `<file>` creates `<file>.lock` and a hidden sibling. The payload
written into the lock is four lines :

```text
/tmp/…/data.txt.lock contents:
  host: turbo
  pid: 6
  ppid: 3
  time: 2026-08-22 00:58:55.751779
```

(`dump_lock_id`, `lib/scout/open/lock/lockfile.rb:504-507`: `host`, `pid`,
`ppid`, `time`).

The `.lock` sibling is created by `tmpnam`/`create_tmplock` as a dot-prefixed
temporary file in the same directory and then **hard-linked** to
`<file>.lock`; the temp name embeds the pid, which is how the sweep can
recognise locks left behind by dead processes and remove them. Once the
original temp name is unlinked, `nlink` on the surviving `.lock` is 1.

Two checks answer different questions in the [vendored code](../../lib/scout/open/lock/lockfile.rb).

- `sweep` examines hidden temporary names. It uses a hostname check and
  `Process.kill(0, pid)` to decide whether the creating process is alive.
  A PID is meaningful only in the observer's PID namespace. Isolate temporary
  lock directories across incompatible namespaces when jobs do not need to
  coordinate on the same files.
- `validlock?` considers the modification time of the published lock when
  `max_age` is set. A stopped refresher can let a lock age out. A live
  refresher can keep a stalled computation's lock valid indefinitely.

A fresh timestamp establishes only that something refreshed the lock.
Before intervening, check the owning job, its readers and writers, and its
refresher. Removing a live lock can admit a second writer. The refresher
checks the recorded identity, but `unlock` unlinks by pathname. A former
owner can therefore interfere with a replacement lock.

## `Open.lock` and `LockInterrupted`

```ruby
Open.lock(file, options = {}) { ... }       # block form: unlock after
Open.lock(file, true, options) { ... }      # unlock after the block
Open.lock(file, false, options) { ... }     # caller arranges release
```

`options[:lock]` accepts a `Lockfile` instance (reuse an existing lock), a
`Path`/`String` (an alternative lock file location), or `false` (no locking
at all, and no unlock). Use the block form. `Open.lock` converts `Aborted`
or `Interrupt` during acquisition into `LockInterrupted`, a `TryAgain`
subclass. Ordinary contention follows the lockfile retry loop.

Unlock failures are caught and logged (`Exception unlocking: <path>`), never
raised over the block's own result.

## The three lock namespaces

Each subsystem locks in its own directory so the names never collide
:

| who | directory | name shape |
|---|---|---|
| `Persist` | `Persist.lock_dir` = `tmp/persist_locks`.find → `$HOME/.scout/tmp/persist_locks` | `<persistence_path>.persist` suffix |
| `Resource#lock_dir` | `$HOME/.scout/tmp/produce_locks` | `TmpFile` digest of the resource path |
| `Open.sensible_write` | `$HOME/.scout/tmp/sensible_write_locks` | digest of the output path |

The three directories, with an example of each lock file name:

```text
Persist.lock_dir                => $HOME/.scout/tmp/persist_locks
persist lock file               => .../persist_locks/<key>.persist
Resource#lock_dir               => $HOME/.scout/tmp/produce_locks
produce lock file               => .../produce_locks/<flattened·produce·path>
sensible_write lock dir         => $HOME/.scout/tmp/sensible_write_locks
```

(The `·flattened·` component is `TmpFile.tmp_for_file` output: each `/`
in the produce path is flattened to `·` so the lock file name stays a
single path component.)

(See [PersistenceAndResources.md](PersistenceAndResources.md) for how
`persist` uses its lock, and [StreamingModel.md](StreamingModel.md) for
`sensible_write`.)

## KeepLocked — streaming persistence

The lock protects the computation for a cache key through publication.
It can outlive the Ruby block that started the work. Once the saver has
finished, another job can use the file even if a reader is still processing
its own buffered data.

```mermaid
sequenceDiagram
    participant Caller
    participant Persist
    participant Saver
    Caller->>Persist: Request result
    Persist->>Persist: Acquire key lock and check cache
    Persist->>Saver: Start saving with lock responsibility
    Persist-->>Caller: Return reader via KeepLocked
    alt Producer succeeds
        Saver->>Saver: Join producer and publish file
    else Saving fails
        Saver->>Saver: Abort main stream and clean up
    end
    Saver->>Saver: Attempt unlock in ensure
    Caller->>Saver: Join through reader
```

1. On a file-backed lookup, `Open.lock` holds the persistence lock while
   `Persist.persist` checks the cache. A cache hit needs no saver.
2. On a streamed miss, Persist starts the saver and raises
   `KeepLocked.new(reader)`. `Open.lock` returns the payload and skips its
   usual unlock. `KeepLocked < DontPersist < Exception` lets this handoff
   pass through ordinary `StandardError` rescues.
3. The saver owns the unlock in its `ensure`. It can finish even before the
   caller receives the reader. Tying the unlock to input EOF would permit
   early release before the final move. A setup failure before the first
   read might never reach EOF at all.
4. `Open.sensible_write` has its own write lock and temporary file.
   It checks producer completion before moving the file. The saver attempts
   to abort the main stream on failure so dependent readers can finish
   with an error.

The diagram shows one possible scheduling order. A caller can start its
join while the saver is still working. See the [streaming model](StreamingModel.md)
and [lock regression tests](../../test/scout/test_stream_completion.rb).

## The fork/thread model

- A forked `Open.open_pipe` registers a child PID for `join_pids`.
  `CMD.cmd` uses an Open3 waiter thread. Sending INT during abort and
  reaping a child are distinct operations.
- A threaded pipe pairs its two ends for cancellation. On successful join
  the stream waits for its workers before running completion callbacks.
- Filesystem locks coordinate independent processes using the same key.

## Thread-safety caveats

- `Log::LAST` is a shared top-level `String` — a write from one thread is
  visible to the next with no synchronisation.
- `Scout::Config` holds **no mutex**; concurrent `set`/`get`/`with_config`
  is not atomic. See [Configuration.md](Configuration.md).
- `Persist` likewise has no lock on its class-level state.
- `ConcurrentStream` callbacks fire at `join`, in registration order, once
  each; they are not protected against being added from two threads at once.
- `Open.wait`'s `LAST_TIME` hash (see [RemoteData.md](../user/RemoteData.md))
  is unsynchronised shared state.

If you need real parallel writers on the same key, take the relevant lock
namespace yourself, or serialise at the call site.

## Related pages

- [ErrorHandling.md](ErrorHandling.md) — `LockInterrupted`, `KeepLocked` and
  the other control-flow exceptions.
- [PersistenceAndResources.md](PersistenceAndResources.md) — what the
  persist lock actually guards.
- [StreamingModel.md](StreamingModel.md) — `sensible_write`, forked pipes and
  `ConcurrentStream`.
