# Streaming model

A Scout stream is an IO that can deliver the result of a computation while
that computation is still running. A consumer can start on the first row.
To trust the result, it must also establish how the producer finished.

For example, a command can write all its rows, close stdout, then fail while
checking a checksum. The reader sees exactly the same bytes and EOF as it
would on success. The process waiter supplies the missing fact at `join`.

For public usage see [Handling streams](../user/HandlingStreams.md) and
[Running commands](../user/RunningCommands.md). For the implementation start
with [ConcurrentStream](../../lib/scout/concurrent_stream.rb) and
[Open's stream helpers](../../lib/scout/open/stream.rb).

## Follow the bytes and the waits

In a pipeline, bytes travel towards the consumer. To establish success,
follow the waits in the opposite direction. Each stage is responsible for
finishing the upstream computations it uses.

```mermaid
flowchart LR
    Producer -->|bytes| Transform
    Transform -->|rows| Consumer
    Consumer -.->|waits for| Transform
    Transform -.->|waits for| Producer
```

1. The reader drains the output while the producer can still write. Joining
   first can block forever if the producer fills the pipe.
2. The writer closes its end when it finishes writing. The reader sees EOF
   after all writer descriptors are closed and buffered data has been read.
   A writer inherited by a fork can delay EOF.
3. The reader joins the associated work. A failed exit or worker exception
   can invalidate every row already read.
4. If the reader cannot continue, it should abort the affected computation.
   An upstream broken pipe may be a consequence of that decision. Look for
   the failure that caused the reader to stop.

There is no universal close order. Closing a writer lets a reader finish.
Closing a reader early can discard data or break a writer. Waiting before
draining can prevent either side from finishing.

## What the IO carries

`ConcurrentStream.setup` extends the existing object. A later call can add
another worker or callback. Repeating the same registration can add it twice.

| State | Role |
| --- | --- |
| `threads`, `pids` | Work to join, including helpers such as the stderr reader |
| `callback`, `abort_callback` | Actions on successful completion or cancellation |
| `stream_exception`, `aborted?`, `joined?` | Recorded error and lifecycle flags |
| `pair` | Opposite end of a threaded pipe for abort propagation |
| `next` | Next available reader of a persisted result |
| `filename`, `log`, `std_err`, `exit_status` | Diagnostic context, where available |
| `lock` | Optional lock released by this stream on join or abort |

Setup preserves existing stderr and abort state. It appends workers and
composes callbacks in registration order. A block supplied to setup is a
success callback, as is a block passed to `add_callback`. Assigning a callback
slot directly replaces its previous value. `annotate` forwards selected
workers, callbacks and options to another IO. It does not duplicate the
underlying computation.

### Read, close and join

`read` with `autojoin` checks for EOF and can close and join before returning.
`close` with `autojoin` can itself join. Other IO methods such as
`readpartial` do not go through this override. When changing a reader,
identify who performs the final join. [Open.consume_stream](../../lib/scout/open/stream.rb)
uses `readpartial` and explicitly joins its source after draining it.

`join` waits for registered threads except the current one, checks remaining
child PIDs, raises any stored error, runs the success callback and closes
the IO if necessary. Its cleanup marks the stream joined and attempts to
release its lock even on failure. **A true joined flag alone cannot establish
success.** The normal join path never follows `pair`.

`no_fail` suppresses specific worker and status failures during join. A
previously recorded stream exception can still be raised. In
[CMD.cmd](../../lib/scout/cmd.rb), an omitted `autojoin` takes its value from
`no_wait`. Set it explicitly when the distinction matters.

### Which failure can cross the boundary?

| Producer | What the reader can recover |
| --- | --- |
| `Open.open_pipe` with a thread | Joining the Ruby thread can re-raise the writer's exception with its backtrace. |
| `Open.open_pipe(true)` | The child logs its exception and exits. The parent checks its status with `waitpid`. |
| `CMD.cmd(..., pipe: true)` | The Open3 waiter returns a process status. A failed status can raise `ConcurrentStreamProcessFailed` even though the thread joined successfully. |

In command mode the waiter has already reaped the process. Its PID is
removed from the pending list. A signal can leave `exit_status` nil.
A separate thread drains stderr. `log` holds the last captured line and
`save_stderr` can retain more context. Shell redirection to a file bypasses
this reader. A terminal displaying that file tells you nothing about what
the waiter received. Neither status nor stderr transports a Ruby exception
object between processes.

### Abort and cleanup

`stream_raise_exception` delegates to `abort(error)`. Abort retains an
existing error, marks the stream with `AbortedStream` and runs the abort
callback with the recorded reason. Repeated aborts skip the shutdown work.
Callbacks added after failure may need to inspect `aborted?` themselves.

The abort path interrupts and joins helpers, signals remaining child PIDs
with INT and propagates to a paired end. Signalling a child does not prove it
has exited. Nested cleanup attempts to unlock even if closing raises.
`ConcurrentStream.process_stream` aborts on a block failure before the
normal close and join sequence can obscure the block exception.

`Aborted` is an exception used to stop work. `AbortedStream` is a marker
module whose `exception` can identify the upstream cause. A cancellation can
carry no error. `Open.sensible_write` and `Open.consume_stream` handle
`Aborted` separately. In `Open.consume_stream(io, false, destination, false)` the fourth argument
keeps the caller's destination IO open, including on failure.

## One producer, several readers

[Persist.persist](../../lib/scout/persist.rb) uses
`Open.tee_stream_thread_multiple` to save a result while dependent work
processes it. The main pipe feeds the saver. Each additional pipe gives a
consumer its own copy of the bytes.

```mermaid
flowchart TD
    Producer -->|blocks| Splitter
    Splitter -->|main pipe| Saver
    Splitter -->|copy A| ReaderA
    Splitter -->|copy B| ReaderB
    Saver -->|publish| Result
    ReaderA -.->|joins| Saver
    ReaderB -.->|joins| Saver
```

1. The splitter waits until the tee branches have their stream bookkeeping
   and callbacks. It then writes each block to the branches in turn.
2. On normal exhaustion it joins the source and closes the main writer.
   The saver can now finish reading. The main stream's success callback
   closes the remaining writers.
3. The saver finishes the temporary file and publishes the result.
   A copy can see EOF before publication. Persist registers the saver
   thread on the copies so their joins also wait for this work.
4. The saver releases the persistence lock in its cleanup. See
   [lock ownership](LockingAndConcurrency.md#keeplocked--streaming-persistence)
   for the handoff and early failure case.

**Every live branch needs a reader or a cancellation path.** If reader B
never starts, its pipe can fill. The splitter then cannot feed A or the
saver. Waiting for A to finish before starting B can therefore deadlock.
Small examples often fit entirely in the buffers. Test with several MiB and
start the readers concurrently. For the workflow side see
[streamed steps](https://github.com/mikisvaz/scout-gear/blob/main/doc/developer/WorkflowEngine.md#streamed-steps).

## When a test stalls

Identify the last operation each participant can complete. A reader
waiting for EOF needs all writers closed. A blocked writer needs its reader
to drain or cancel. A join needs the worker to return. A lock contender
needs the owner to release the lock or its refresh to stop.

Use an external timeout around experiments that may block. A timeout is a
test failure even when no incorrect output appeared. Check that the job
can be retried, a new owner can acquire the lock, and no partial result
was accepted. Exercise failure before the first read, after partial output
and after the final byte. See [completion tests](../../test/scout/test_stream_completion.rb),
[tee tests](../../test/scout/open/test_stream.rb) and
[command tests](../../test/scout/test_cmd.rb).
