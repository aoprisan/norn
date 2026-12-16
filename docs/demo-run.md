# Recorded run: norn finds a stale read in a Raft key-value store

Recorded 2026-12-16 on Linux x86_64, Zig 0.17.1, ReleaseSafe build. `zig build` builds
`zig-out/bin/norn-demo`; `zig build demo -- ARGS` runs the same binary. Output is
verbatim, except where a line says "trimmed" (the task list and the last-256-events
tail of a failure report run to about 300 lines).

The store under test is `examples/kv/kv.zig`; the workload and its checks are
`src/sim/kvstore.zig`. Each seed runs three nodes (n1, n2, n3) and three clients (c1 and
c2 write, c3 only reads) for 15 seconds of virtual time under a nemesis that isolates or
crashes one node at a time, then heals everything and checks that the clients finish
and that no acknowledged write was lost. Every read is checked as it happens.

## 1. The correct store passes, and the stale-read bug is found

```
$ zig-out/bin/norn-demo --seeds 1000
1000 seeds ok, digest 0x809b6b5469277966

$ zig-out/bin/norn-demo --seeds 1000 --buggy
seed 0x78dde6e5fd29f054 FAIL: error.StaleRead: 73 writes acknowledged, 278 reads checked, 28 client retries, 0 node restarts after errors
  nemesis: isolate n3 at 1434ms for 4360ms; crash n2 at 6833ms for 2106ms; crash n2 at 10112ms for 4215ms;
  c3 read k0 = 34 at t=1.98s, but the write k0 = 35 was acknowledged at t=1.979s
seed 0x78dde6e5fd29f054, step 16119, t=1.98s virtual
  partition: n3 <-/-> n1
  partition: n3 <-/-> n2
  task 1 (root) on n1: blocked, waiting: futex
  task 2 (root) on n2: blocked, waiting: futex
  task 3 (root) on n3: blocked, waiting: futex
  ... (more tasks, trimmed)
last 256 of 55241 events:
  ... (trimmed)
     16119 t=1.98s c3 task=6 run
     16119 t=1.98s c3 task=6 net read conn=32 bytes=10
     16119 t=1.98s n3 task=149 wake notified
     16119 t=1.98s c3 task=6 block on sleep
replay: zig build sim -- --workload kv --seed 0x78dde6e5fd29f054 --buggy --trace trace-0x78dde6e5fd29f054.log
```

The first line of the failure says it all: c3 read key 0 and got 34, one millisecond
after the write of 35 to key 0 had been acknowledged to c1. The nemesis had cut n3 off
from n1 and n2 at 1434ms.

## 2. Replaying the seed, with the full trace

```
$ zig-out/bin/norn-demo --seed 0x78dde6e5fd29f054 --buggy --trace trace-0x78dde6e5fd29f054.log
trace written to trace-0x78dde6e5fd29f054.log
seed 0x78dde6e5fd29f054 FAIL: error.StaleRead: 73 writes acknowledged, 278 reads checked, 28 client retries, 0 node restarts after errors
  nemesis: isolate n3 at 1434ms for 4360ms; crash n2 at 6833ms for 2106ms; crash n2 at 10112ms for 4215ms;
  c3 read k0 = 34 at t=1.98s, but the write k0 = 35 was acknowledged at t=1.979s
seed 0x78dde6e5fd29f054, step 16119, t=1.98s virtual
  partition: n3 <-/-> n1
  partition: n3 <-/-> n2
  task 1 (root) on n1: blocked, waiting: futex
  task 2 (root) on n2: blocked, waiting: futex
  task 3 (root) on n3: blocked, waiting: futex
  ... (more tasks, trimmed)
last 256 of 55241 events:
  ... (trimmed)
     16119 t=1.98s c3 task=6 run
     16119 t=1.98s c3 task=6 net read conn=32 bytes=10
     16119 t=1.98s n3 task=149 wake notified
     16119 t=1.98s c3 task=6 block on sleep
replay: zig build sim -- --workload kv --seed 0x78dde6e5fd29f054 --buggy --trace trace-0x78dde6e5fd29f054.log
```

The trace file has 55,245 lines (`# trace hash 0x73be9eca8ae7302d` at the end). The
lines around the stale read, filtered to network events:

```
   16071 t=1.978s n2 task=173 net write conn=38 bytes=10
   16071 t=1.979s c1 net deliver conn=38 bytes=10
   16075 t=1.979s c1 task=4 net read conn=38 bytes=10
   16075 t=1.979s c1 task=4 net write conn=38 bytes=25
   16081 t=1.979s c3 task=6 net write conn=32 bytes=25
   16081 t=1.979s n2 net deliver conn=38 bytes=25
   16083 t=1.979s n2 task=173 net read conn=38 bytes=25
   16089 t=1.979s n2 task=173 net write conn=38 bytes=10
   16089 t=1.979s n3 net deliver conn=32 bytes=25
   16090 t=1.979s n3 task=149 net read conn=32 bytes=25
   16094 t=1.979s n3 task=149 net write conn=32 bytes=10
   16097 t=1.979s c1 net deliver conn=38 bytes=10
   16102 t=1.979s c1 task=4 net read conn=38 bytes=10
   16115 t=1.98s n3 task=22 net write conn=25 bytes=102
   16116 t=1.98s n3 task=23 net write conn=26 bytes=102
   16117 t=1.98s c3 net deliver conn=32 bytes=10
   16119 t=1.98s c3 task=6 net read conn=32 bytes=10
```

Reading it: c1's put of k0 = 35 is answered by n2, the new leader (`conn=38`, the
10-byte reply at step 16071, read by c1 at 16075). In the same millisecond c3 sends a
get to n3 (`conn=32`, step 16081). n3 was the leader before the partition and still
thinks it is. It reads the request and answers at once (16090, 16094) from its own
state machine, without a round trip to anyone. Its heartbeats to n1 and n2 (the 102-byte
writes at 16115-16116) go into the partition. c3 receives 34 at t=1.98s.

## 3. Swarm faults, and the second bug

```
$ zig-out/bin/norn-demo --seeds 1000 --faults swarm
1000 seeds ok, digest 0x26a30bfac159f76c

$ zig-out/bin/norn-demo --seeds 1000 --bug no-fsync
seed 0x9e3779b97f4a7c15 FAIL: error.ClientsStuck: 80 writes acknowledged, 244 reads checked, 29 client retries, 159 node restarts after errors
  n1 stopped 76 times, last on error.CorruptState
  n3 stopped 83 times, last on error.CorruptState
  nemesis: crash n3 at 489ms for 3380ms; crash n1 at 5845ms for 1333ms; isolate n1 at 9153ms for 796ms; crash n2 at 11065ms for 2752ms;
seed 0x9e3779b97f4a7c15, step 67015, t=45s virtual
  task 166 (root) on n3: blocked, waiting: sleep
  task 296 (root) on n1: blocked, waiting: sleep
  task 678 (root) on n2: blocked, waiting: futex
  ... (more tasks, trimmed)
last 256 of 241124 events:
  ... (trimmed)
     67014 t=44.997s n2 task=679 block on sleep
     67015 t=44.997s n2 task=678 run
     67015 t=44.997s n2 task=678 block on futex
     67015 t=45s - clock
replay: zig build sim -- --workload kv --seed 0x9e3779b97f4a7c15 --bug no-fsync --trace trace-0x9e3779b97f4a7c15.log
```

Without fsync, a crash leaves a state file whose checksum does not match. The node
refuses to start on it (it is restarted every 500ms and fails each time); with two of
three nodes in that state, the cluster cannot elect a leader and the clients never
finish.

## 4. The same code, for real

Three real processes on localhost, real TCP, real files (`zig build kv -- serve N` in
three terminals). Then:

```
$ zig-out/bin/kv put 3 42
ok
$ zig-out/bin/kv get 3
42
$ zig-out/bin/kv put 3 43
ok
$ zig-out/bin/kv get 3
43
$ kill <node 0>
$ zig-out/bin/kv put 5 7
ok
$ zig-out/bin/kv get 5
7
$ zig-out/bin/kv get 3
43
```

After node 0 is killed, the other two elect a leader and keep serving, with the
earlier write still there.
