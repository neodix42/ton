# Training and testing validator-engine with Clang PGO

For a running Ubuntu systemd service, use the automated SamplePGO workflow. It builds `sample-prepare`, records with `perf` for 15 minutes after initial sync, then builds and deploys `sample-use`. Set `--period MINUTES` to change the recording duration. [SamplePGO server guide](validator-pgo-server.md)

## Instrumentation-based PGO with ton-mesh

On Linux with Clang 22, the same TON checkout can build three Release variants. Use `off` for the ordinary ThinLTO baseline, `generate` to count which code paths the nodes execute, and `use` to optimize a new binary with the resulting profile. The `ton-mesh` build helper still selects its portable CPU architecture. The controller needs the Clang profiling runtime (Ubuntu package `libclang-rt-22-dev`) and `llvm-profdata-22` (`llvm-22`). The collector uses Linux PID file descriptors and Python 3.9 or later, available on Ubuntu 22.04, 24.04 and 26.04.

## 1. Build and run the training binary

Run these commands on the mesh controller. The example uses `origin` for the fork that contains `validator-runtime-pgo`. Use the same source revision and CPU, thread, memory and storage settings across the comparison. Keep the study directory outside `~/ton/build` so it survives a clean build.

```bash
cd ~/ton
git fetch origin
git switch validator-runtime-pgo
git submodule update --init --recursive
mkdir -p "$HOME/ton-pgo"
study=$(mktemp -d "$HOME/ton-pgo/run.XXXXXXXX")
mkdir "$study/raw"
git rev-parse HEAD > "$study/commit"
TON_PGO_MODE=generate ton compile-copy
build/validator-engine/validator-engine -V
sha256sum build/validator-engine/validator-engine > "$study/training-engine.sha256"
ton start
```

The training binary reports `PGO mode: generate` with `-V`. Keep `LLVM_PROFILE_FILE` unset on the controller and nodes when following these commands. Each engine publishes its completed raw file as `<db>/pgo/validator-engine-<pid>.profraw`; the other instrumented tools discard their counters by default.

These examples assume a stopped devnet before each deployment. Use `ton resume` to resume an existing stopped chain. An already running process keeps its current binary when `compile-copy` replaces the file on disk. Supply the PGO variables on **each** `ton compile-copy` command. In the normal mesh checkout, an invocation without a mode builds the ThinLTO baseline. The nodes select their own runtime paths, so SSH and sudo need no profile environment variables.

Exercise the workloads the optimized node will serve. For steady state, generate transfers while the validator is in sync and let it both produce and validate blocks. Include a C++ collator in the sample if production runs dedicated collators. For catch-up, start a training node with an older saved DB while peers already have the later blocks. Record its starting and ending masterchain seqnos. Select a representative number of processes and duration for each workload: merging adds their execution counts, so a long idle run or dozens of copies of the same workload change the training mix.

## 2. Collect from running engines

Collect **before** `ton stop`, restart, redeploy or drop. The mesh stop command uses `SIGKILL`. The collector asks each specified training PID to write its counters, waits for completion, and copies the raw profile into a new directory. Each process produces one cumulative snapshot; start a fresh training process to capture a second interval. A fresh output directory per host and workload makes it easy to merge each snapshot once.

For the controller's local genesis engine:

```bash
cd ~/ton
python3 assembly/native/collect-validator-pgo.py \
  --output "$study/raw/steady-controller" "$(cat "$HOME/ton-work/validator-engine.pid")"
```

For a remote host, run this Bash example on the controller. Set `host` to its SSH name, `phase` to the workload, and use the appropriate PID files. The remote host needs only the instrumented engine and Python. The script is sent on stdin; copying the result through SSH also works with root-owned DBs.

```bash
set -euo pipefail
host=devnet-validator-01
phase=steady
pids=$(ssh "$host" 'sudo -n cat /var/ton-work/validator-engine.pid')
remote_snapshot="/var/tmp/${study##*/}-$phase"
local_snapshot="$study/raw/$phase-$host"
expected=$(cut -d' ' -f1 "$study/training-engine.sha256")
for pid in $pids; do
  read -r actual _ < <(ssh "$host" sudo -n sha256sum "/proc/$pid/exe")
  [[ "$actual" == "$expected" ]] || { echo "Training binary mismatch on $host PID $pid" >&2; exit 1; }
done
ssh "$host" sudo -n python3 - --output "$remote_snapshot" $pids \
  < ~/ton/assembly/native/collect-validator-pgo.py
mkdir "$local_snapshot"
ssh "$host" sudo -n tar -C "$remote_snapshot" -cf - . | tar -C "$local_snapshot" -xf -
```

In bulk mode use `/var/ton-work/instances/<instance>/run/validator-engine.pid` for each active instance on that host. For example, replace the `pids=...` line above with the following for instances `v1` and `v2`:

```bash
pids=$(ssh "$host" 'sudo -n cat /var/ton-work/instances/v1/run/validator-engine.pid /var/ton-work/instances/v2/run/validator-engine.pid')
```

Repeat for each selected host, using `phase=catchup` for the process trained on synchronization. Keep the snapshot from each process only once. A Go lite server runs a different executable; use C++ processes for this profile. If training ends with `--shutdown-at`, the engine writes its snapshot before exit. Copy the completed `<db>/pgo/validator-engine-<pid>.profraw` directly from that host into a fresh scenario folder if you have not already collected that process. The live collector is the convenient path for mesh tests with several nodes.

## 3. Merge and deploy the optimized build

On the controller, using the same `study` directory:

```bash
mapfile -d '' -t raw < <(find "$study/raw" -type f -name '*.profraw' -print0)
(( ${#raw[@]} > 0 ))
llvm-profdata-22 merge -o "$study/validator.profdata" "${raw[@]}"
llvm-profdata-22 show "$study/validator.profdata"
ton stop
TON_PGO_MODE=use TON_PGO_PROFILE="$study/validator.profdata" ton compile-copy
~/ton/build/validator-engine/validator-engine -V
ton start
```

The optimized binary reports `PGO mode: use` with `-V`. The merged file belongs on the build controller. Replacing its contents and rerunning the use command recompiles against the new profile. The optimized executables carry the generated code to the nodes. Keep the training commit, profile and settings with the measured results. A new training run should write into its own study directory.

## 4. Compare against ThinLTO

Build the baseline on the same commit with `TON_PGO_MODE=off ton compile-copy`. Stop the test network before changing deployed binaries, then start or resume it with the same settings. Compare **off** versus **use** on a separate set of blocks that was held out from training. Use several runs with alternating order, the same vCPU limits, pinned CPU sets, cache state and offered load.

| Scenario | Inputs to hold fixed | Measurements |
| --- | --- | --- |
| Steady-state production and validation | Wallet workload, rates, slot settings, thread counts, CPU limits, and a fresh copy of the same initial state | p50/p95 elapsed ms/block separately for successful `collate` and `validate`; included transactions, missed slots, CPU and RSS |
| Catch-up | Restore the same DB checkpoint, use the same peer block range and target seqno for both variants | Seconds to apply the target masterchain seqno, applied blocks/s over that range, final shard lag, CPU and disk reads |

The built-in histogram `ton_block_processing_duration_seconds` exposes `operation`, `chain`, `result` and `clock`. Select `clock="elapsed"` for end-to-end latency and compare chains separately. `ton_masterchain_seqno` tracks the applied masterchain height. The training binary includes counter overhead; only the baseline and optimized binary timings answer the performance question. [Metric definitions](../metrics/METRICS.md) · [Merging profile counts](https://llvm.org/docs/CommandGuide/llvm-profdata.html#merge) · [Clang profile-guided optimization](https://clang.llvm.org/docs/UsersManual.html#profile-guided-optimization)
