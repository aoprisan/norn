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

# run the simulation runner over many seeds
sim n=seeds: check-zig
    zig build sim -Doptimize=ReleaseSafe -- --seeds {{n}}

# swarm mode: random fault mix per seed
swarm n=seeds: check-zig
    zig build sim -Doptimize=ReleaseSafe -- --seeds {{n}} --faults swarm

# replay one seed with full trace
replay seed: check-zig
    zig build sim -- --seed {{seed}} --trace trace-{{seed}}.log
    @echo "trace written to trace-{{seed}}.log"

# launch demo (replicated KV store)
demo n=seeds: check-zig
    zig build demo -Doptimize=ReleaseSafe -- --seeds {{n}} --faults swarm

fmt:
    zig fmt src build.zig

fmt-check:
    zig fmt --check src build.zig

docs: check-zig
    zig build docs

# everything CI runs
ci: fmt-check test-all (determinism "200") (sim "200")

clean:
    rm -rf .zig-cache zig-out trace-*.log
