# DRAFT: Testing a Raft key-value store in a simulated universe, with Zig 0.17's `std.Io`

*Draft for the norn launch. Things to settle before publishing are marked TODO.*

Since Zig 0.16, I/O is an interface. A function that reads a socket, sleeps, or writes a
file takes an `std.Io`, the same way a function that allocates takes an
`std.mem.Allocator`. That one design decision makes something possible that used to
require building your whole system around it from day one: **deterministic simulation
testing** of ordinary code.

norn is an implementation of `std.Io` that does no real I/O. Give a program `norn`'s
`Io` instead of the one `main` gets, and it runs inside a simulated universe:

- one OS thread; every `async`, `concurrent`, mutex and queue operation is ordered by a
  seeded PRNG, so one seed is one execution;
- virtual time: sleeps and timeouts take no real time, the clock jumps to the next
  event;
- a simulated network: hosts, TCP-like streams, latency, partitions, resets, short
  reads and writes;
- a simulated disk: a file system per host, with a crash model that keeps only what
  was fsynced (and sometimes a torn last write);
- faults on demand, or a random mix per seed ("swarm" testing).

When a run fails, norn prints the seed. The same seed replays the same failure, step
for step.

FoundationDB, TigerBeetle's VOPR and Antithesis showed how much this finds. What is new
is that the program under test does not have to know.

## The program: a replicated key-value store

To show it on something real, I wrote a small replicated key-value store,
`examples/kv/kv.zig`: about 800 lines of Raft. It has leader election with randomized
timeouts and log replication with the consistency check. Entries commit by majority, but
only those of the leader's current term. Term, vote and log are durable: write, fsync,
rename, fsync the directory, with a checksum. Clients talk to any node; followers
redirect them to the leader.

It imports nothing but `std`. The same file runs for real:

```
$ zig build kv -- serve 0     # and 1, and 2, in other terminals
$ zig-out/bin/kv put 3 42
ok
$ zig-out/bin/kv get 3
42
```

## The test

The norn workload (`src/sim/kvstore.zig`, ~300 lines) starts three nodes and three
clients on six simulated hosts. Two clients each own a key and write 1, 2, 3, ... to it,
reading both keys in between; the third client only reads. A nemesis driven by the seed
isolates one node from the others or crashes one, one fault at a time, for 15 seconds
of virtual time. Then everything heals.

The checks are simple because each key has a single writer:

- A read that starts after the write of `v` was acknowledged must return at least `v`.
  A read must never return a value whose write had not started. Anything else is not
  linearizable.
- After the heal, every client must finish, and a final read of each key must return
  the last acknowledged write.

## The bug

Here is the bug. Reads are the common case, and replicating them through the log
costs a round trip to a majority. The tempting shortcut is to let the leader answer
reads from its own state machine: it is the leader, so it has every committed write.

It does, as long as it is still the leader. A leader cut off from the others does not
know it has been replaced. In Raft without extra checks it keeps believing it leads
until it hears a higher term, which it cannot while partitioned. Meanwhile the majority
elects a new leader and accepts new writes. Clients still talking to the old leader read
old data.

This is not a strawman. In 2014, Jepsen's analysis of etcd and Consul found exactly
this: both served stale reads by default, and both added consistent read modes in
response. (TODO: link the Jepsen posts and the etcd/Consul docs on quorum and
consistent reads.)

In `kv.zig` the shortcut is one `if`, behind `Bugs.local_reads`. norn, with that bug
on:

```
$ zig-out/bin/norn-demo --seeds 1000 --buggy
seed 0x78dde6e5fd29f054 FAIL: error.StaleRead: 73 writes acknowledged, 278 reads checked, 28 client retries, 0 node restarts after errors
  nemesis: isolate n3 at 1434ms for 4360ms; crash n2 at 6833ms for 2106ms; crash n2 at 10112ms for 4215ms;
  c3 read k0 = 34 at t=1.98s, but the write k0 = 35 was acknowledged at t=1.979s
seed 0x78dde6e5fd29f054, step 16119, t=1.98s virtual
  partition: n3 <-/-> n1
  partition: n3 <-/-> n2
  ...
replay: zig build sim -- --workload kv --seed 0x78dde6e5fd29f054 --buggy --trace trace-0x78dde6e5fd29f054.log
```

It was the fourth seed. Over 200 seeds, 25 fail. Without the bug, 1000 seeds pass, and
they also pass under swarm faults (disk errors, full disks, bit flips, failed fsyncs,
resets, short writes, latency spikes, hosts cut off at random).

The replay command writes the full trace, 55,245 lines for that run. Filtered to the
network, the moment of the bug looks like this:

```
   16071 t=1.978s n2 task=173 net write conn=38 bytes=10      n2 (new leader) acks c1's put k0=35
   16075 t=1.979s c1 task=4 net read conn=38 bytes=10
   16081 t=1.979s c3 task=6 net write conn=32 bytes=25        c3 asks n3 (old leader) for k0
   16090 t=1.979s n3 task=149 net read conn=32 bytes=25
   16094 t=1.979s n3 task=149 net write conn=32 bytes=10      n3 answers at once: 34
   16115 t=1.98s n3 task=22 net write conn=25 bytes=102       n3's heartbeats go into the partition
   16116 t=1.98s n3 task=23 net write conn=26 bytes=102
   16119 t=1.98s c3 task=6 net read conn=32 bytes=10
```

Same seed, same trace, every time, on any machine, in Debug or ReleaseFast. You can add
a print statement to the store, rerun the seed, and look again.

The fix is the slow path: `get` goes through the log like a `put`, and the leader
answers once the entry is committed, which needs a majority. (ReadIndex or leases are
the fast alternatives. TODO: maybe show ReadIndex as a follow-up.)

## A second bug: forgetting fsync

`--bug no-fsync` writes the Raft state without fsync. norn's disk keeps only what was
fsynced when a host crashes, sometimes with the last write torn at a sector boundary.
The checksum catches the torn file and the node refuses to start, every 500ms, forever.
With two such nodes the cluster cannot elect a leader:

```
$ zig-out/bin/norn-demo --seeds 1000 --bug no-fsync
seed 0x9e3779b97f4a7c15 FAIL: error.ClientsStuck: 80 writes acknowledged, 244 reads checked, 29 client retries, 159 node restarts after errors
  n1 stopped 76 times, last on error.CorruptState
  n3 stopped 83 times, last on error.CorruptState
```

That is the better outcome of that bug: without the checksum, the node could have come
back with an older log and an older vote.

## The bugs I did not plant

While building these demos, norn found three bugs I had not planted:

1. **A hung shutdown in the store.** When a node stops on a disk error, it cancels its
   tasks. A task canceled in the middle of a socket write got the cancelation as
   `error.WriteFailed` from `std.Io.Writer`. It closed the connection and went back to
   waiting on its queue. In Zig a cancelation is delivered once, so it waited forever,
   and so did the node. It showed up on one seed in 200 under swarm faults. The fix is to
   check `writer.err` for `error.Canceled` and return it.
2. **A half-open connection** in the M3 echo demo, whose "correct" client turned out to
   be wrong. The server crashed after receiving everything the client had sent but
   before acknowledging it. The client had nothing left to send, so nothing ever told it
   the connection was dead. This is the textbook case for keepalives or application
   timeouts.
3. **Positional writes to stdout.** norn's own runner wrote its output with
   `File.writer`, which writes at file offsets. Redirected to a file, every run
   overwrote the previous one's output. That one was found by recording this post.

## What it costs

1000 seeds of the kv workload, each 15 seconds of virtual time with a few hundred
client operations, take about a minute on one core (ReleaseSafe). TODO: measure on a
laptop rather than a CI container, with the build cache warm.

## Limits, today

- The program must take its `Io` from its caller and use it for everything. Real threads
  (`std.Thread`), `std.process.exit`, and direct `std.posix` calls bypass norn and break
  determinism. `std.debug.print` still goes to the real stderr.
- Linux first. No UDP yet, no unix sockets, no mmap. Operations norn does not model
  panic with their name (`norn.unsupported`), never silently reach the OS.
- norn is stricter than std in places, and the other way round. For example, 0.17.1's
  `Io.Threaded` does not implement connect timeouts yet (it panics), while norn
  simulates them. Code tested under norn can still hit a gap in the real `Io`.
- Starting an unchanged `main(init)` per host is designed (`docs/main-entry.md`) but
  not built; today a scenario calls the program's functions.

## Try it

TODO: repository URL, install instructions, Zig version pin.

```
zig build demo -- --seeds 1000 --buggy
zig build demo -- --seed 0x78dde6e5fd29f054 --buggy --trace trace.log
zig build demo -- --seeds 1000 --faults swarm
```

The full recorded run, with untrimmed commands and outputs, is in
`docs/demo-run.md`.
