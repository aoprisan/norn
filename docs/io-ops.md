# std.Io vtable survey (Zig 0.17.1)

Source: `lib/std/Io.zig`, `pub const VTable` (lines 51-244), read from the Zig 0.17.1 install.
**106 function pointers.** Line numbers in this document refer to Zig 0.17.1.

Changes from 0.16.0, for reference (0.16.0 had 109 ops): `netRead`, `netWrite` and
`netSend` became `Operation` variants (`net_read`, `net_write`, `net_send`) handled by
`operate`; `processReplacePath` and `processSpawnPath` were removed (spawn options
carry a `cwd` instead); `inheritParentDir` and `inheritParentFile` were added;
`netClose` now takes `[]const net.Socket`. The 0.16.0 bug in `Io.tryLockStderr` is fixed.

Plan values:

- **simulate**: norn implements it against its own model. The milestone column says when.
- **unsupported**: calls `norn.unsupported("name")`, which panics with seed and step.
- **later**: not planned for M1-M5. Until then it behaves like `unsupported`.

Every op that is not implemented yet also panics through `norn.unsupported`, so the
milestone column only says when the panic goes away. Nothing falls back to the real OS.

## Background: things that shape the plan

- **Handles are raw OS fds.** `File.Handle`, `Dir.Handle` and `net.Socket.Handle` are
  `std.posix.fd_t` (`Io/File.zig:26`, `Io/Dir.zig:15`). norn hands out its own small
  integers per host. Two values are reserved by std and must be recognised:
  `File.stdin/stdout/stderr()` are fds 0/1/2 (`Io/File.zig:91-130`) and `Dir.cwd()` is
  `AT.FDCWD` (-100) unless the root sets `std.Options.cwd` (`Io/Dir.zig:88`).
- **All blocking sync is built on the futex ops.** `Mutex`, `Condition`, `Event`,
  `Queue`/`TypeErasedQueue`, `RwLock`, `Semaphore` and `Select` are plain std code that
  calls `futexWait`/`futexWake` (`Io.zig:1681-2400`). norn only has to implement three
  futex ops to get all of them, with deterministic wake order.
- **Streaming file I/O goes through `operate`.** `File.readStreaming`/`writeStreaming`
  (`Io/File.zig:471, 610`) call `io.operate(.file_read_streaming / .file_write_streaming)`.
  That is how stdout/stderr/stdin, pipes and non-seekable files are read and written.
  Positional file I/O uses `fileReadPositional`/`fileWritePositional` directly.
- **Socket data goes through `operate` too.** Stream sockets use `.net_read` /
  `.net_write` (`Io/net.zig:1303`), datagrams use `.net_send` / `.net_receive`
  (`Io/net.zig:1113, 1185`). `net_read`/`net_write` carry an optional `control` buffer
  (ancillary data, e.g. passing fds); norn rejects non-empty control data with
  `norn.unsupported`. Connection setup (`netListenIp`, `netAccept`, `netConnectIp`, ...)
  is still separate vtable ops.
- **`error.Unimplemented` is an allowed answer** for `fileWriteFileStreaming`,
  `fileWriteFilePositional` and `netWriteFile` (sendfile-like ops): `Io.Writer` then
  falls back to read + write (`Io/Writer.zig:61, 1016-1042`). std ships `noFileWriteFile*`
  stubs that do this (`Io.zig:3243-3260`). norn uses the same answer: it is not a
  passthrough, it just routes the copy through ops norn already models.
- **Cancelation is part of the contract.** Any op with `error.Canceled` in its error set
  is a cancelation point unless the task has `CancelProtection.blocked`. norn has to track
  a per-task cancel request and protection flag, and deliver `Canceled` exactly once
  (`Io.zig:1296-1490`).
- **std ships stub implementations of every op** (`failing*`, `no*`, `unreachable*`,
  `Io.zig:2843-3620`) and a complete `Io.failing` built from them (`Io.zig:2718`). norn
  does not use them for unsupported ops (they return errors silently instead of
  panicking), but `Io.failing` is a handy baseline in norn's own tests, and the stubs are
  a reference for the signatures.

## Concurrency and cancelation (14 ops)

| name | what it does | norn plan | notes |
|---|---|---|---|
| `async` | Start `start(context, result)` maybe concurrently; may run it inline and return `null` | simulate | M1. Always creates a fiber (returning `null` = run inline is allowed but explores fewer interleavings). Config flag can choose inline per seed. Context bytes must be copied. |
| `concurrent` | Like `async` but must get its own unit of concurrency, or `error.ConcurrencyUnavailable` | simulate | M1. Never fails by default; config flag can force `ConcurrencyUnavailable` to test fallback paths. |
| `await` | Block until the future's task is done, copy result out | simulate | M1. Suspends the calling fiber; a scheduling point. |
| `cancel` | Request cancel of a future, then await it | simulate | M1. Sets the task's cancel flag; its next cancelation point returns `error.Canceled`. |
| `groupAsync` | Spawn a task owned by a `Group` (no future) | simulate | M1. `Group.token`/`state` are free for the implementation to use. |
| `groupConcurrent` | Same, but must be concurrent | simulate | M1. Same as `concurrent`. |
| `groupAwait` | Wait for all tasks of the group | simulate | M1. Cancelation point. |
| `groupCancel` | Cancel all tasks of the group, then wait | simulate | M1. |
| `recancel` | Re-arm a cancel request that was already delivered | simulate | M1. Per-task flag. |
| `swapCancelProtection` | Set the task's cancel protection, return the old value | simulate | M1. Per-task flag. |
| `checkCancel` | Pure cancelation point | simulate | M1. Also a good scheduling point. |
| `futexWait` | Sleep while `*ptr == expected`, with timeout; cancelable | simulate | M1. Wait queue keyed by address, but wake order must not depend on the address: keep waiters in a per-key FIFO and let the PRNG choose among them. Spurious wakeups may be injected (allowed by futex semantics, good at finding bugs). |
| `futexWaitUncancelable` | Same, not a cancelation point, no timeout | simulate | M1. |
| `futexWake` | Wake up to `max_waiters` waiters on `ptr` | simulate | M1. Which waiters wake is a PRNG choice. |

## Operations and batches (4 ops)

| name | what it does | norn plan | notes |
|---|---|---|---|
| `operate` | Perform one `Operation`: `file_read_streaming`, `file_write_streaming`, `device_io_control`, `net_receive`, `net_send`, `net_read`, `net_write` | simulate | M1 for stdio (fds 0/1/2: stdout/stderr captured per host into the trace/log, stdin empty or scripted). M2 for simulated files and pipes. M3 (done) for `net_read`/`net_write` on stream sockets: backpressure, short reads/writes, resets, timeouts (0.17's `NetWrite.Error` has no `BrokenPipe`; writing after a local shutdown gives `SocketUnconnected`). M6 (done) for `net_send`/`net_receive` on datagram sockets: one latency per datagram (so reordering), drops on partitions, down hosts, unbound ports and a full receive queue (208 KiB), swarm loss and duplication; `peek` works, `oob`/`trunc` receive flags are **unsupported**. `device_io_control` (ioctl) and non-empty `control` data: **unsupported**. |
| `batchAwaitAsync` | Wait until at least one op in a `Batch` completes | simulate | M3 (done). Ops that would block stay on `submitted` until they can complete; `pending` is never used. |
| `batchAwaitConcurrent` | Same, with timeout, ops must run concurrently | simulate | M3 (done). `operateTimeout` (`Io.zig:562`) is built on it; tested with a socket read timeout. |
| `batchCancel` | Cancel pending ops of a batch and wait | simulate | M3 (done). Nothing is ever pending, so there is nothing to stop; `batch.userdata` stays null. |

## File system: directories (26 ops)

| name | what it does | norn plan | notes |
|---|---|---|---|
| `dirCreateDir` | mkdirat | simulate | M2 |
| `dirCreateDirPath` | mkdir -p, reports created/existed | simulate | M2 |
| `dirCreateDirPathOpen` | mkdir -p then open the dir | simulate | M2 |
| `dirOpenDir` | Open a subdirectory | simulate | M2 |
| `dirStat` | Stat an open dir | simulate | M2. Timestamps from the virtual clock. |
| `dirStatFile` | Stat a path relative to a dir | simulate | M2 |
| `dirAccess` | access/faccessat | simulate | M2 |
| `dirCreateFile` | Create/truncate a file | simulate | M2 |
| `dirCreateFileAtomic` | Create a temp file to be linked/renamed into place (`File.Atomic`) | simulate | M2. Important for the crash model: `File.Atomic.replace` = `dirRename`, `link` = `fileHardLink` or `dirRenamePreserve` (`Io/File/Atomic.zig`). Temp name from `random`, so it is seeded. |
| `dirOpenFile` | Open an existing file | simulate | M2 |
| `dirClose` | Close dir handles | simulate | M2. Closing a handle norn does not know is a panic (catches double close). |
| `dirRead` | Read directory entries | simulate | M2. Entry order is a model choice: sorted by name, without `.` and `..` (as `Threaded` filters them). PRNG-shuffled order as a fault is not done yet. |
| `dirRealPath` | Absolute path of an open dir | later | Simple once paths are tracked per host. |
| `dirRealPathFile` | Absolute path of a path relative to a dir | later | |
| `dirDeleteFile` | unlinkat | simulate | M2 |
| `dirDeleteDir` | rmdir | simulate | M2 |
| `dirRename` | renameat, replaces target | simulate | M2. Atomicity under crash is configurable (DESIGN 2, Disk). |
| `dirRenamePreserve` | rename that fails if target exists | simulate | M2. Used by `File.Atomic.link`. |
| `dirSymLink` | symlinkat | later | Needs symlink resolution in path lookup. |
| `dirReadLink` | readlinkat | later | |
| `dirSetOwner` | fchown on a dir | later | Metadata only; low value for DST. |
| `dirSetFileOwner` | fchownat | later | |
| `dirSetPermissions` | fchmod on a dir | later | |
| `dirSetFilePermissions` | fchmodat | later | |
| `dirSetTimestamps` | utimensat | later | |
| `dirHardLink` | linkat | simulate | M2. Came almost free with `fileHardLink`. |

## File system: files (28 ops)

| name | what it does | norn plan | notes |
|---|---|---|---|
| `fileStat` | fstat | simulate | M2. stdio fds report `character_device` (M1). |
| `fileLength` | Size of an open file | simulate | M2 |
| `fileClose` | Close file handles | simulate | M2 (M1 for stdio). |
| `fileWritePositional` | pwritev with splat | simulate | M2. Fault injection point: short write, `NoSpaceLeft`, `InputOutput`, torn write on crash. |
| `fileWriteFileStreaming` | sendfile-like copy, current position | simulate | M2. Returns `error.Unimplemented`; std falls back to read + write. |
| `fileWriteFilePositional` | copy_file_range-like, explicit offset | simulate | M2. Same as above. |
| `fileReadPositional` | preadv; 0 at EOF | simulate | M2. Fault injection: short read, bit flip, `InputOutput`. |
| `fileSeekBy` | lseek relative | simulate | M2 |
| `fileSeekTo` | lseek absolute | simulate | M2. This, `fileSeekBy`, `fileReadPositional` and `fileWritePositional` return `error.Unseekable` on stdio (as a pipe would), because `File.Writer` probes them there. |
| `fileSync` | fsync | simulate | M2. Defines what survives `world.crash`. Works on a directory opened as a file (`dir.openFile(io, ".", .{})`), which is how std code fsyncs a directory. Fault: slow fsync, fsync error (pending changes then dropped). |
| `fileIsTty` | isatty | simulate | M1. `false` for everything unless the host config says stdout is a terminal. |
| `fileEnableAnsiEscapeCodes` | Turn on ANSI handling (Windows) | simulate | M1. Returns `error.NotTerminalDevice` unless a tty is simulated. |
| `fileSupportsAnsiEscapeCodes` | Can this file take ANSI codes | simulate | M1. `false` by default, keeps output plain and deterministic. |
| `fileSetLength` | ftruncate | simulate | M2 |
| `fileSetOwner` | fchown | later | |
| `fileSetPermissions` | fchmod | later | |
| `fileSetTimestamps` | futimens | later | |
| `fileLock` | flock, blocking | simulate | M2. Lock files are common in storage engines. Blocking = scheduling point. |
| `fileTryLock` | flock, non-blocking | simulate | M2 |
| `fileUnlock` | Release flock | simulate | M2 |
| `fileDowngradeLock` | Exclusive to shared lock | simulate | M2 |
| `fileRealPath` | Absolute path of an open file | later | |
| `fileHardLink` | Link an (unnamed) open file into a dir | simulate | M2. Used by `File.Atomic.link` (O_TMPFILE path). |
| `fileMemoryMapCreate` | mmap a file | later | `MemoryMap` has explicit `read`/`write` sync points (`Io/File/MemoryMap.zig:14-18`), so norn could back it with a heap buffer and copy at those points. Not needed before M5. |
| `fileMemoryMapDestroy` | munmap | later | |
| `fileMemoryMapSetLength` | Resize a mapping | later | |
| `fileMemoryMapRead` | Sync file contents into the mapping | later | |
| `fileMemoryMapWrite` | Sync the mapping into the file | later | Natural crash-model hook (unsynced mapping lost). |

## Process (14 ops)

| name | what it does | norn plan | notes |
|---|---|---|---|
| `processExecutableOpen` | Open the running executable | unsupported | Used by debug info / self-exe tricks; no meaning inside a simulated host. |
| `processExecutablePath` | Path of the running executable | later | Could return a fixed fake path per host if programs need it. |
| `lockStderr` | Lock stderr for application writes, get a `File.Writer` | simulate | M1. Per-host stderr capture. Must also serialise with norn's own reporting. |
| `tryLockStderr` | Non-blocking `lockStderr` | simulate | M1 |
| `unlockStderr` | Release the stderr lock | simulate | M1 |
| `processCurrentPath` | getcwd | simulate | M2. Per-host cwd. |
| `processSetCurrentDir` | fchdir | simulate | M2 |
| `processSetCurrentPath` | chdir | simulate | M2 |
| `processReplace` | execve | unsupported | |
| `processSpawn` | Start a child process | unsupported | Idea for later: spawn = start a registered entry point as a new simulated process on the same host. Not planned. |
| `childWait` | waitpid | unsupported | Unreachable without spawn. |
| `childKill` | kill child | unsupported | Unreachable without spawn. |
| `inheritParentDir` | Adopt a dir handle passed down by the parent process (marks it close-on-exec) | unsupported | New in 0.17. A simulated host has no parent process. Later, a host config could pre-open handles. |
| `inheritParentFile` | Same, for a file handle | unsupported | New in 0.17. |

## Progress, time, randomness, crash (7 ops)

| name | what it does | norn plan | notes |
|---|---|---|---|
| `progressParentFile` | Find the parent's progress pipe (`ZIG_PROGRESS`) | simulate | M1. Always `error.EnvironmentVariableMissing`: no parent progress inside the simulation. |
| `now` | Read a clock: `real`, `awake`, `boot`, `cpu_process`, `cpu_thread` | simulate | M1. All derived from the virtual clock. `real` = seeded epoch offset + virtual ns. CPU clocks: virtual time charged to the task (or the step count). Per-host skew in M6. |
| `clockResolution` | Granularity of a clock | simulate | M1. Constant (1 ns) for all clocks. |
| `sleep` | Wait for a `Timeout` (none / duration / deadline) | simulate | M1. Registers a timer, suspends. Cancelation point. `.none` = sleep forever (until canceled). |
| `random` | Fill buffer from a CSPRNG that may keep state in memory | simulate | M1. Seeded per-host stream from the world PRNG. |
| `randomSecure` | Fresh entropy from outside the process, or `EntropyUnavailable` | simulate | M1. Same seeded stream (never real entropy). Fault: `error.EntropyUnavailable`. |
| `crashHandler` | Called by `std.debug` before printing a panic/segfault | simulate | M1. Print seed, step, virtual time, host and task. Note: std calls it on `std.Options.debug_io`, not on the program's Io (`debug.zig:569, 1676`); see the bypass section. |

## Network (13 ops)

| name | what it does | norn plan | notes |
|---|---|---|---|
| `netListenIp` | socket + bind + listen (TCP) | simulate | M3 (done). Host `i` is `10.0.x.y` (`x.y = i + 1`); also `0.0.0.0` and `127.x`. Port 0 picks an ephemeral port. Port conflicts give `AddressInUse`. IPv6: `AddressFamilyUnsupported`. |
| `netAccept` | Accept a connection | simulate | M3 (done). Blocking, cancelation point. |
| `netBindIp` | Bind a datagram socket | simulate | M6 (done). IPv4 `.dgram` sockets on (host, port); port 0 picks an ephemeral port. `allow_broadcast` gives `OptionUnsupported`. |
| `netConnectIp` | Connect (TCP) | simulate | M3 (done). One round trip; `ConnectionRefused`, `HostUnreachable` (no such host), SYN retries into a partition or a down host until `error.Timeout` (connect timeout, else 15s). |
| `netListenUnix` | Listen on a unix socket | later | Could map to an intra-host stream. |
| `netConnectUnix` | Connect a unix socket | later | |
| `netSocketCreatePair` | socketpair | simulate | M3 (done). Loopback pair, IPv4 stream only. |
| `netWriteFile` | sendfile to a socket | simulate | M3 (done). `error.Unimplemented`: std falls back to read + write. |
| `netClose` | Close sockets (takes `[]const net.Socket` in 0.17) | simulate | M3 (done). Peer sees EOF after in-flight data; closing with unread data sends a reset. Closing a listener resets connections not yet accepted. |
| `netShutdown` | shutdown(recv/send/both) | simulate | M3 (done) |
| `netInterfaceNameResolve` | Interface name to index | unsupported | Real host networking concept. |
| `netInterfaceName` | Interface index to name | unsupported | |
| `netLookup` | DNS / hosts resolution into a `Queue(LookupResult)` | simulate | M3 (done). World host names (case-insensitive), `localhost`, IPv4 literals; instant. Results are pushed into the caller's `Io.Queue`, which runs on norn's own futex, so it works unchanged (`HostName.connect` works on top). Lookup faults: later. |

## Totals

| plan | count |
|---|---|
| simulate | 76 |
| later | 21 |
| unsupported | 9 |
| **total** | **106** |

Simulate, by milestone (the milestone in which the op is first implemented):

| milestone | count | ops |
|---|---|---|
| M1 | 28 | the 14 concurrency/cancel/futex ops; `now`, `clockResolution`, `sleep`, `random`, `randomSecure`, `crashHandler`; `operate` (stdio only), `lockStderr`, `tryLockStderr`, `unlockStderr`, `fileIsTty`, `fileEnableAnsiEscapeCodes`, `fileSupportsAnsiEscapeCodes`, `progressParentFile` |
| M2 | 36 | directory and file ops (plus `operate` on files, `fileStat`/`fileClose` beyond stdio), `processCurrentPath`, `processSetCurrentDir`, `processSetCurrentPath`; `dirHardLink` moved here from later |
| M3 | 11 | `netListenIp`, `netAccept`, `netConnectIp`, `netSocketCreatePair`, `netWriteFile`, `netClose`, `netShutdown`, `netLookup`, and the 3 batch ops; plus `operate` for `net_read`/`net_write` (counted under M1) |

M1's "Done when" criterion only needs 20 of the 28: the 14 concurrency ops plus `now`,
`clockResolution`, `sleep`, `random`, `randomSecure` and `crashHandler`. The other 8
(stdio and terminal queries) are cheap and let ordinary programs that print run under
norn from M1 on.

## I/O in std that does not go through `std.Io`

Most of std now goes through an `Io` it is given. M0 checked everything outside the
backends (`Io/Threaded.zig`, `Uring.zig`, `Kqueue.zig`, `Dispatch.zig`). The rest of
`Io/`, plus `Io.zig`, `std.fs` (now only `fs.path`), `std.http`, `std.crypto.tls` and
`Certificate.Bundle` on Linux/macOS, make no direct syscalls. Below is what is left.

Severity: **breaks** = can change behaviour between runs of the same seed;
**escapes** = reaches the real OS, but does not feed back into the program (or kills it);
**fine** = gone or already routed through `Io`.

### The global debug `Io` (most important)

`std.Options.debug_io` (`std.zig:228`) is a process-wide `Io`. It defaults to
`Io.Threaded.global_single_threaded` (`std.zig:214`), a static `Threaded` instance into
which start.zig injects the real argv and env. It is used by:

- `std.debug.print`, `std.debug.lockStderr`, and `std.log.defaultLog` (`log.zig:102`);
- panics: `defaultPanic` and the segfault handler call `debug_io.vtable.crashHandler`
  (`debug.zig:569, 1676`);
- stack traces and debug-info loading (opens the executable, ELF/DWARF files, reads
  `HOME`/`XDG_CACHE_HOME`).

Severity: **escapes**. Output goes to real stderr and is not attributed to a host.
It does not feed back into the program unless the program parses its own logs.

Plan:
- The `sim` runner and `norn.run` users set `std_options.logFn` to a norn function that
  tags each line with host, task, step and virtual time, and records it in the trace.
- Keep `debug_io` real. Panics and stack traces should reach the terminal even when
  norn itself is broken. `std.debug.print` from simulated code is documented as
  "real stderr, not part of the simulation".
- The root overrides available are `std_options_debug_io`, `std_options_debug_threaded_io`
  (if `null`, also `std_options_elf_debug_info_search_paths` is required),
  `std_options_cwd`, `std_options.logFn`, `root.panic`, `root.os.heap.page_allocator`
  (`std.zig:121-235`). They are global and read from the root module, so the program
  under test cannot set them: norn's runner (or the test root) owns them.

### Real threads and thread identity

| API | Touches | Severity | Plan |
|---|---|---|---|
| `std.Thread.spawn` / `join` / `detach` | OS threads, raw futex on join | breaks | Forbidden in simulated code; documented. Tasks must use `io.async` / `io.concurrent` / `Io.Group`. |
| `std.Thread.getCurrentId` | gettid | breaks | Forbidden as an identity source. |
| `std.Thread.getCpuCount` | sched_getaffinity | breaks (mild) | Used by `crypto.blake3` parallel hashing (`crypto/blake3.zig:789, 1002`) to choose how many `Io.Group` tasks to start: the result is still right, but the schedule differs per machine. Also `SmpAllocator`. Documented. |
| `std.Thread.yield` | sched_yield | escapes | Harmless on one thread. |
| `std.Thread.Mutex`, `Futex`, `ResetEvent`, `Pool`, `WaitGroup` | | fine | Removed since 0.16. Sync is `Io.Mutex` etc., all via the futex vtable ops. |
| `DebugAllocator` with `thread_safe` | `Io.Threaded.mutexLockUncancelable` directly (`heap/debug_allocator.zig:721`) | fine | Real futex only on contention, which cannot happen on one OS thread. norn's own allocators can use `thread_safe = false`. |

### Process

| API | Touches | Severity | Plan |
|---|---|---|---|
| `std.process.exit`, `abort`, `fatal`, `cleanExit` (exits after `io` flush) | exit_group / abort | escapes (kills the whole simulation) | Documented as forbidden in simulated code. `fatal` also logs through `debug_io`. |
| `std.process.totalSystemMemory` | sysinfo | breaks | Documented. |
| `std.process.getBaseAddress` | ASLR | breaks | Documented. |
| `raiseFileDescriptorLimit`, `lockMemory*`, `protectMemory` | rlimit, mlock, mprotect | escapes | Documented. |
| env and args | | fine | Values passed in through `std.process.Init`/`Environ`; there is no global `getenv` (except raw `std.c.getenv`). norn supplies them per host. |
| `start.zig` startup: setrlimit(STACK), sigaltstack, segfault `sigaction` | | escapes | Happens once for the norn runner, not per host. Harmless. |

### Time, randomness, hashing

| API | Severity | Notes |
|---|---|---|
| `std.time` | fine | Only constants and `epoch` remain; `timestamp`, `Timer`, `Instant` are gone. |
| `std.crypto.random` | fine | Gone. Randomness is `io.random` / `io.randomSecure` (and `std.Random.IoSource`). |
| `std.HashMap` | fine | Wyhash with a fixed seed. Deterministic **unless keys are pointers** (see heap). |

### Heap and addresses

| API | Touches | Severity | Plan |
|---|---|---|---|
| `page_allocator`, `SmpAllocator`, `c_allocator` | mmap/munmap/mremap directly | breaks (indirectly) | The bytes are deterministic, addresses are not (ASLR). Hashing, sorting or printing pointers (e.g. `AutoArrayHashMap` with pointer keys) varies between runs. Documented as a rule; optional later: a fixed-base allocator via `root.os.heap.page_allocator`. |

### Testing

| API | Severity | Plan |
|---|---|---|
| `std.testing.io`, `std.testing.tmpDir` | breaks if used by simulated code | A hard-typed `Threaded` and real `.zig-cache/tmp`. Code under norn must use the `Io` norn gives it; norn never uses `std.testing.io` for simulated hosts. |
| `std.testing.random_seed` | fine | Comes from `--seed`. |

### Other escape hatches

| API | Severity | Notes |
|---|---|---|
| `std.posix.*` (trimmed to ~54 functions: `read`, `openat`, `mmap`, `poll`, `kill`, `uname`, `gethostname`, `sigaction`, ...) | breaks | Documented as forbidden. |
| `std.os.linux.*`, `std.os.windows.*`, `std.c.*` | breaks | Raw syscalls/libc. Documented as forbidden. |
| `std.Progress` SIGWINCH handler (`Progress.zig:655-665`) | escapes | Only when stderr is a real tty. Under norn `fileIsTty` is false, so it is never installed by simulated code. |
| `std.DynLib` | escapes | Path search, file reads and mmap through `debug_io` / posix. Not expected in simulated code. |
| `std.Certificate.Bundle` rescan on Windows | breaks (Windows only) | Uses crypt32 directly. Out of scope (Linux/macOS first). |
| `std.http.Client` / TLS | fine | All through `io`. Needs CA files in the simulated disk, or a bundle passed by the app. |

### Can norn detect violations?

Not fully: a direct syscall cannot be intercepted from inside the process without seccomp
or ptrace, both of which are out of scope for now. Cheap detection that is worth having:

- The determinism self-test (same seed twice, compare trace hashes) catches most leaks
  that matter, since a leak that changes behaviour changes the trace.
- Later: an optional seccomp filter in the `sim` runner that kills the process on
  syscalls norn itself does not need (`clone` for threads, sockets, `getrandom`, ...).
  This would turn "forbidden" into "loud". Open question for later.

## What an HTTP server touches (0.1.0)

The `http` workload (`src/sim/http.zig`) runs an HTTP/1.1 server and its clients as
unchanged `main` functions: `std.Io.net` listen and accept, `std.http.Server` with
keep-alive over the stream reader and writer, a task per connection (`io.concurrent`), a
worker on an `Io.Queue` with an `Io.Mutex` and `Io.Event`, and `std.http.Client` with a
timeout built from `Io.Select`. Every op on that path was already simulated:
`netListenIp`, `netAccept`, `netLookup`, `netConnectIp`, `netClose`, `operate`
(`net_read`, `net_write`), `concurrent`, `groupConcurrent`, `groupCancel`, `cancel`,
`await`, `futexWait`/`futexWake`, `sleep`, `now`, `random`. **No op was added.**

An HTTP server can still reach these, which are not simulated:

| op | plan | when a server would hit it |
|---|---|---|
| `netListenUnix`, `netConnectUnix` | later | listening on a unix socket behind a reverse proxy; `std.http.Client.connectUnix` |
| `dirRealPath`, `dirRealPathFile`, `fileRealPath` | later | a static file handler that resolves paths to block `..` escapes |
| `processExecutablePath`, `processExecutableOpen` | later / unsupported | finding assets next to the executable |
| `fileMemoryMap*` | later | serving files through mmap (std's `File.Reader` does not) |
| `dirSymLink`, `dirReadLink` | later | following symlinks in a static root |
| `dirSet*`, `fileSet*` (owner, permissions, timestamps) | later | uploads that set metadata |
| `processSpawn`, `childWait`, `childKill` | unsupported | CGI-style handlers, running a subprocess per request |
| `operate` with control data, `net_receive` oob/trunc | unsupported | fd passing (socket activation, zero-downtime restarts) |

Also not simulated, though not missing ops: `netLookup` resolves IPv4 world host names
only (IPv6 gives `UnknownHostName`), and HTTPS through `std.http.Client` rescans the
CA bundle from `/etc/ssl/...` on the host's simulated disk. That disk starts empty, so
the bundle is empty and certificate verification fails, unless the scenario writes a
bundle there first. (Not tried: no workload uses TLS yet.)

