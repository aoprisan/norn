# norn: deterministic simulation for Zig 0.17 std.Io

zig_version := "0.17"
seeds := "1000"

# list recipes
default:
    @just --list

# check that the installed Zig matches the pinned minor version
check-zig:
    @zig version | grep -q '^{{zig_version}}\.' || (echo "need Zig {{zig_version}}.x, have $(zig version)"; exit 1)

# one-time: scaffold build.zig / build.zig.zon with the installed Zig
init: check-zig
    @test -f build.zig || zig init --minimal
    @echo "now edit build.zig: library module 'norn', test step, 'sim' and 'demo' steps"

build: check-zig
    zig build

# unit tests
test: check-zig
    zig build test --summary all

# unit tests in every optimize mode: the fiber switch once broke only in ReleaseFast
test-all: check-zig
    zig build test -Doptimize=Debug --summary all
    zig build test -Doptimize=ReleaseSafe --summary all
    zig build test -Doptimize=ReleaseFast --summary all

# determinism self-test: each seed twice, trace hashes must match
determinism n=seeds: check-zig
    zig build sim -- --self-test --seeds {{n}}

# determinism self-test of every workload
determinism-all n=seeds: check-zig
    zig build sim -- --self-test --seeds {{n}} --workload bank
    zig build sim -- --self-test --seeds {{n}} --workload log
    zig build sim -- --self-test --seeds {{n}} --workload echo
    zig build sim -- --self-test --seeds {{n}} --workload kv
    zig build sim -- --self-test --seeds {{n}} --workload kv --faults swarm --clock-skew
    zig build sim -- --self-test --seeds {{n}} --workload http
    zig build sim -- --self-test --seeds {{n}} --workload http --faults swarm --clock-skew

# run a simulation workload (bank, log, echo, kv, http) over many seeds
sim n=seeds workload="bank": check-zig
    zig build sim -Doptimize=ReleaseSafe -- --seeds {{n}} --workload {{workload}}

# norn must find each workload's planted bug (--buggy), and the traced re-run of the
# failing seed must fail the same way (same trace hash)
find-bugs n=seeds: check-zig
    mkdir -p zig-out
    zig build sim -Doptimize=ReleaseSafe -- --seeds {{n}} --workload bank --buggy --expect-failure --trace zig-out/find-bugs-bank.log
    zig build sim -Doptimize=ReleaseSafe -- --seeds {{n}} --workload log --buggy --expect-failure --trace zig-out/find-bugs-log.log
    zig build sim -Doptimize=ReleaseSafe -- --seeds {{n}} --workload echo --buggy --expect-failure --trace zig-out/find-bugs-echo.log
    zig build sim -Doptimize=ReleaseSafe -- --seeds {{n}} --workload kv --bug stale-reads --expect-failure --trace zig-out/find-bugs-kv-stale-reads.log
    zig build sim -Doptimize=ReleaseSafe -- --seeds {{n}} --workload kv --bug no-fsync --expect-failure --trace zig-out/find-bugs-kv-no-fsync.log
    zig build sim -Doptimize=ReleaseSafe -- --seeds {{n}} --workload http --buggy --expect-failure --trace zig-out/find-bugs-http.log
    # under swarm faults: shrinks the failure, then the traced re-run checks the shrunk replay
    zig build sim -Doptimize=ReleaseSafe -- --seeds {{n}} --workload log --buggy --faults swarm --clock-skew --expect-failure --trace zig-out/find-bugs-log-swarm.log
    zig build sim -Doptimize=ReleaseSafe -- --seeds {{n}} --workload http --buggy --faults swarm --clock-skew --expect-failure --trace zig-out/find-bugs-http-swarm.log

# macOS: compile everything, tests included, for both archs (CI also runs the tests on aarch64)
cross: check-zig
    zig build -Dtarget=aarch64-macos
    zig build -Dtarget=x86_64-macos
    zig test src/root.zig -target aarch64-macos --test-no-exec
    zig test src/root.zig -target x86_64-macos --test-no-exec

# aarch64 Linux under qemu user mode (needs qemu-aarch64-static; slow, not part of ci)
aarch64: check-zig
    mkdir -p zig-out
    zig test src/root.zig -target aarch64-linux -O ReleaseSafe --test-no-exec -femit-bin=zig-out/norn-test-aarch64
    qemu-aarch64-static zig-out/norn-test-aarch64

# swarm mode: random fault mix per seed
swarm n=seeds workload="log": check-zig
    zig build sim -Doptimize=ReleaseSafe -- --seeds {{n}} --workload {{workload}} --faults swarm --self-test

# replay one seed with its full trace, e.g. `just replay 0x3c6ef372fe94f82a echo --buggy`
replay seed workload="bank" *flags: check-zig
    zig build sim -- --workload {{workload}} --seed {{seed}} {{flags}} --trace trace-{{seed}}.log

# launch demo: the Raft key-value store in examples/kv under swarm faults
# (add flags: `just demo 1000 --buggy`, `--bug no-fsync`, `--seed X --trace t.log`)
demo n=seeds *flags: check-zig
    zig build demo -Doptimize=ReleaseSafe -- --seeds {{n}} --faults swarm {{flags}}

# the same key-value store, for real: `just kv serve 0`, `just kv put 3 42`, `just kv get 3`
kv *args: check-zig
    zig build kv -- {{args}}

fmt:
    zig fmt src examples build.zig

fmt-check:
    zig fmt --check src examples build.zig

docs: check-zig
    zig build docs

# a panic in a simulated task must be followed by the seed
panic-check: check-zig
    zig build panic-check

# everything CI runs, in three independent parts (.github/workflows/ci.yml runs them in parallel)
ci: ci-tests ci-determinism ci-sims

ci-tests: fmt-check test-all panic-check cross

ci-determinism: (determinism-all "200") (swarm "200" "log") (swarm "200" "echo") (swarm "200" "kv") (swarm "200" "http")

ci-sims: (sim "200" "bank") (sim "200" "log") (sim "200" "echo") (sim "200" "kv") (sim "200" "http") (find-bugs "200")

clean:
    rm -rf .zig-cache zig-out trace-*.log
