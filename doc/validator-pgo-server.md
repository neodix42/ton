# Building and running validator-engine with SamplePGO on Ubuntu

The build script finds the running validator through systemd, replaces the executable twice, and restarts the same service after each replacement. Plan for two interruptions while the node restarts and syncs. During sampling, the validator runs an optimized Release build with source line tables for profiling. [Build script](../assembly/native/build-ubuntu-shared-pgo.sh)

## Run with one command

If the server has the required dependencies and a TON checkout with SamplePGO support at `/usr/src/ton`, run the following command.

```bash
sudo /usr/src/ton/assembly/native/build-ubuntu-shared-pgo.sh
```

The script stores builds and results in `/usr/bin/ton/pgo-build`. It installs each build at the path of the running `validator-engine` executable, for example `/usr/bin/ton/validator-engine/validator-engine`. The service keeps its existing arguments, database directory, and configuration.

Sampling starts after initial sync and lasts **15 minutes** by default. On x86-64, use this command to record for 30 minutes and let the script fetch AutoFDO if it needs to record without Last Branch Records (LBR).

```bash
sudo /usr/src/ton/assembly/native/build-ubuntu-shared-pgo.sh --period 30 --fetch-autofdo
```

Specify a positive whole number of minutes as `--period MINUTES`, `--period=MINUTES`, or `period=MINUTES`. The command-line value takes precedence over the legacy `TON_PGO_SECONDS` environment variable.

For automatic rollback, the script backs up the binary that was running when you launched it. If an earlier `generate` build is overloading the node, restore a working Release build first. That version will serve the node during the first build and become the rollback copy.

To use different paths, pass them after the script name or set them through `sudo env`. This example selects `validator.service` and reduces the number of parallel Ninja jobs.

```bash
sudo env TON_SERVICE=validator.service CMAKE_BUILD_PARALLEL_LEVEL=2 \
  /opt/ton/assembly/native/build-ubuntu-shared-pgo.sh \
  TON_SRC_DIR=/opt/ton TON_BUILD_DIR=/srv/ton-build
```

## Prepare the server

The systemd service can start `validator-engine` directly or through a shell pipeline such as `validator-engine … | sed … | logger`. The script finds the validator in the service’s control group and checks its PID again after each restart. The service must contain exactly one `validator-engine` process. A wrapper must pass systemd’s `INVOCATION_ID` environment variable to the validator so it can signal initial sync.

If several services run validators, set `TON_SERVICE` to choose one, for example `sudo env TON_SERVICE=validator.service /usr/src/ton/assembly/native/build-ubuntu-shared-pgo.sh --period 30`. Services that share the same binary will pick up the installed version on their next start.

Run the script from a trusted Git checkout. It updates submodules to the revisions pinned by the current commit. With an APT repository that provides LLVM 22 enabled, install the build dependencies.

```bash
sudo apt-get update
sudo apt-get install -y build-essential cmake ninja-build git autoconf automake \
  libtool pkg-config python3 perl libjemalloc-dev clang-22 llvm-22 curl unzip
perf version
```

If `perf version` prints a version, keep the existing installation. Otherwise, on Ubuntu 24.04 (Noble) with an Ubuntu kernel, install the matching tools separately. Adding `linux-perf` to the build dependencies on Noble causes APT to abort the entire install.

```bash
sudo apt-get install -y linux-tools-common "linux-tools-$(uname -r)"
perf version
```

**Recording without LBR** requires `create_llvm_prof` with LLVM support. This converter is separate from `llvm-22`. Ubuntu 24.04's `autofdo` package for amd64 ships a converter with LLVM support disabled.

On Linux x86-64, `--fetch-autofdo` downloads [Google AutoFDO v0.30.1](https://github.com/google/autofdo/releases/tag/v0.30.1) into the private run directory only when basic sampling is selected. The script checks the archive's SHA-256 before extraction and verifies the converter before replacing the validator. This leaves system tools unchanged. LBR recording skips the download.

Without this flag, basic sampling uses the converter on the script's `PATH`. Check for `--use_lbr` with `sudo create_llvm_prof --helpfull 2>&1 | grep -- --use_lbr`. For a persistent installation on Linux x86-64, run the following commands once.

```bash
(
  set -e
  cd "$(mktemp -d)"
  curl -fL -o tool.zip https://github.com/google/autofdo/releases/download/v0.30.1/create_llvm_prof-x86_64-v0.30.1.zip
  echo '8e104e6b4881eac659636dae17a6668af5d023a1d8dfe02d7f5a4df828838fb0  tool.zip' | sha256sum -c -
  unzip tool.zip
  sudo install -m 0755 create_llvm_prof /usr/local/bin/create_llvm_prof
)
```

## What happens during a run

1. The script identifies the service and probes `perf` on the validator PID. If branch stacks and `llvm-profgen-22` are available, it selects `branches:u -b`. Otherwise, it tries instruction address sampling with `cycles:u`, then `cpu-clock:u`, and uses `create_llvm_prof --use_lbr=false` for conversion.
2. It builds only the `validator-engine` target with `-DTON_PGO_MODE=sample-prepare`, backs up the original binary, and atomically installs the prepared binary. The first restart launches this build.
3. After initial sync, the validator writes the systemd invocation ID to `<database directory>/.ton-pgo-ready`. The script starts recording with `perf` only when the marker matches the current `InvocationID`. Keep the node under its usual workload for the recording period.
4. The script checks the build ID, converts the recording to `validator.sampleprof`, and verifies that the profile contains functions with nonzero counts. The prepared validator continues running during the second build.
5. It builds `sample-use` with the absolute path to the profile, installs the result, and restarts the service. The run completes once the validator syncs again. Only the build needs the profile file.

| Parameter | Default | Purpose |
| --- | --- | --- |
| `TON_SRC_DIR` | `/usr/src/ton` | Repository root |
| `TON_BUILD_DIR` | `/usr/bin/ton` | Parent directory for `pgo-build` |
| `TON_SERVICE` | Auto-detect | Service name, required when multiple validators are running |
| `TON_PGO_RECORD` | `auto` | `lbr` requires branch stacks, `basic` selects AutoFDO |
| `--fetch-autofdo` | Off | Download a verified converter for basic sampling on Linux x86-64 |
| `TON_PGO_FREQ` | `49` with LBR, `199` without LBR | Target sampling frequency in Hz |
| `--period MINUTES` | `15` | Recording duration after sync, in whole minutes |
| `TON_PGO_SECONDS` | `900` | Legacy duration in seconds, used when the command line omits the period |
| `TON_SYNC_TIMEOUT` | `3600` | Maximum time in seconds to wait for sync after each restart |
| `CMAKE_BUILD_PARALLEL_LEVEL` | `4` | Number of parallel build jobs. Reduce to 1 or 2 under heavy load |
| `TON_ARCH` | `native` | Set to `x86-64` for compatibility across different x86-64 CPUs |

`CMAKE_BUILD_PARALLEL_LEVEL` sets the number of Ninja jobs. The ThinLTO linker and some dependencies can use additional threads. To limit the script and its child processes to the equivalent of two CPU cores in total, run them in a separate systemd scope. The validator runs in its own service.

```bash
sudo systemd-run --scope -p CPUQuota=200% /usr/src/ton/assembly/native/build-ubuntu-shared-pgo.sh
```

## Results and recovery

The script prints the profile and backup paths when it finishes. Each run has a separate `run.XXXXXXXX` directory containing `commit`, the `perf.data` recording, the `validator.sampleprof` profile, and the original `validator-engine.before` binary. Check the build mode with `-V`.

```bash
sudo /usr/bin/ton/pgo-build/sample-use/validator-engine/validator-engine -V
```

Look for `PGO mode: sample-use`. If a step fails after the binary replacement, including a sync timeout, the script attempts to restore the backup and restart the service. If another process has replaced the executable, the script leaves it in place for the administrator to inspect.

If the script switches to basic sampling, it prints the reason and the path to `probe.log`. Check for a missing `llvm-profgen-22`, denied `perf` events, or empty branch stacks. Event availability depends on the CPU and virtual machine settings. If both basic events fail, resolve the `perf` error before retrying.

If the script reports `Invalid or empty sample profile`, check the workload during recording. A short recording on a lightly loaded node may yield too few samples. Retry with a longer `--period`.

To roll back manually after a successful or interrupted run, use the run directory and executable path printed at startup. Substitute the actual service name.

```bash
(
  set -e
  run=/usr/bin/ton/pgo-build/run.XXXXXXXX
  engine=/usr/bin/ton/validator-engine/validator-engine
  unit=validator.service
  tmp=$(sudo mktemp "$(dirname "$engine")/.validator-engine.XXXXXXXX")
  sudo cp --preserve=all -- "$run/validator-engine.before" "$tmp"
  sudo mv -T -- "$tmp" "$engine"
  sudo systemctl restart "$unit"
  systemctl is-active "$unit"
)
```

## Rebuild with an existing SamplePGO profile

To rebuild the same commit, pass the `.sampleprof` file directly to CMake. This example builds in a separate directory. Deploy the binary to the service separately. Use your run directory and the original `TON_ARCH` value.

```bash
profile=/usr/bin/ton/pgo-build/run.XXXXXXXX/validator.sampleprof
build=/usr/bin/ton/pgo-build/reuse
sudo llvm-profdata-22 show --sample "$profile" > /dev/null &&
  sudo cmake -S /usr/src/ton -B "$build" -G Ninja \
    -DCMAKE_C_COMPILER=clang-22 -DCMAKE_CXX_COMPILER=clang++-22 \
    -DCMAKE_BUILD_TYPE=Release -DTON_USE_JEMALLOC=ON -DTON_ARCH=native \
    -DTON_PGO_MODE=sample-use -DTON_PGO_PROFILE="$profile" &&
  sudo cmake --build "$build" --target validator-engine --parallel 4
```

## Instrumentation-based PGO for a test network

The `generate` and `use` modes use a separate profile format, `.profdata`. A `generate` build updates atomic counters as it runs, which can slow down sync considerably under heavy load.

These steps assume Linux x86-64, a checkout in `/usr/src/ton`, and build directories under `/usr/bin/ton/pgo-build`. Run the commands in a single Bash session. Resolve any build errors before installing the binary.

- **If you already have a `.profdata` file**, follow steps 1, 2, and 5. You can skip training.
- **To collect a new profile**, follow all five steps. Build `generate` and `use` from the same commit with the same compiler and architecture settings.

### 1. Prepare the source tree and directories

Install the usual TON build dependencies, CMake, Ninja, Clang 22, and `llvm-profdata-22`. Training requires the Clang runtime (Ubuntu package `libclang-rt-22-dev`) and Python 3.9 or later for profile collection. Build as a user with write access to the TON checkout.

```bash
cd /usr/src/ton
git switch validator-runtime-pgo
git submodule update --init --recursive
git rev-parse --short HEAD

work=/usr/bin/ton/pgo-build
sudo mkdir -p /usr/bin/ton
sudo install -d -m 0755 -o "$(id -u)" -g "$(id -g)" "$work"

unset TON_PGO_MODE TON_PGO_PROFILE LLVM_PROFILE_FILE
common=(
  -S /usr/src/ton -G Ninja
  -DCMAKE_BUILD_TYPE=Release
  -DCMAKE_C_COMPILER=clang-22
  -DCMAKE_CXX_COMPILER=clang++-22
  -DPORTABLE=ON
  -DTON_ARCH=x86-64
)
jobs=8
```

Reduce `jobs` if memory is limited. If your deployed validator uses extra options such as `-DTON_USE_JEMALLOC=ON`, add them to the `common` array for both builds.

### 2. Select the installed validator

For a running node managed by systemd, enter the service name. Inspect its startup command and enter the full path to the binary it uses, for example `/usr/bin/ton/validator-engine` or `/usr/bin/ton/validator-engine/validator-engine`.

```bash
read -r -p 'Validator systemd service name: ' unit
systemctl show "$unit" --property=ExecStart --no-pager
read -r -p 'Full path to the installed validator-engine: ' engine
```

Define this deployment function. On the first call, it saves the previous binary. Each call installs the selected build and restarts the same service with its existing arguments, configuration, and database.

```bash
deploy_engine() (
  set -eu
  target=$(realpath -e -- "$engine")
  test -f "$target" && test -x "$target" || exit 1
  "$1" -V
  if ! sudo test -e "$target.before-pgo"; then
    sudo cp --preserve=all -- "$target" "$target.before-pgo"
  fi
  stage=$(sudo mktemp -- "$(dirname -- "$target")/.validator-engine.XXXXXXXX")
  sudo install -m 0755 -- "$1" "$stage"
  sudo mv -T -- "$stage" "$target"
  sudo systemctl restart "$unit"
  systemctl is-active "$unit"
)
```

If you start the node manually, skip step 2. In steps 3 and 5, stop the previous process and start the indicated binary with the node’s usual arguments. Only one validator can open the same database at a time.

### 3. Build and launch the training validator

```bash
cmake -B "$work/generate" "${common[@]}" -DTON_PGO_MODE=generate &&
  cmake --build "$work/generate" --target validator-engine --parallel "$jobs"

training="$work/generate/validator-engine/validator-engine"
"$training" -V
```

Check for **`PGO mode: generate`**. The bundled collector requires `LLVM_PROFILE_FILE` to be empty or unset in the service environment as well.

```bash
deploy_engine "$training"
```

Exercise the node under a representative workload. For a validator, include collation and validation of blocks containing transactions. To optimize catch-up sync, include processing a backlog of blocks in the training run.

### 4. Collect the profile before stopping or restarting the node

Run these commands on the server hosting the training validator. Select its PID. If several nodes are running, identify the right one by the database directory in its `-D` argument.

```bash
ps -C validator-engine -o pid,user,args
read -r -p 'Training validator-engine PID: ' pid

mkdir -p "$HOME/ton-pgo"
study=$(mktemp -d "$HOME/ton-pgo/run.XXXXXXXX")
git -C /usr/src/ton rev-parse HEAD > "$study/commit"
profile="$study/validator.profdata"

sudo python3 /usr/src/ton/assembly/native/collect-validator-pgo.py \
  --output "$study/raw" "$pid" &&
  sudo chown -R "$(id -u):$(id -g)" "$study/raw" &&
  llvm-profdata-22 merge -o "$profile" "$study"/raw/*.profraw &&
  llvm-profdata-22 show "$profile"
```

The script asks the validator to write its counters and waits for the completed file. Each process provides one cumulative snapshot. To combine several training processes on the same server, pass their PIDs as separate, space-delimited arguments to the script. The `merge` command picks up all their files from `raw`.

### 5. Build with the profile and launch the optimized validator

Step 4 sets the `profile` variable. If you are using an **existing profile**, copy it from your workstation with `scp /path/to/profile.profdata user@server:validator.profdata`, then run `profile="$HOME/validator.profdata"` on the server. For a new commit, collect a fresh profile because Clang may skip counts for functions that have changed.

```bash
llvm-profdata-22 show "$profile" &&
  cmake -B "$work/use" "${common[@]}" \
    -DTON_PGO_MODE=use -DTON_PGO_PROFILE="$profile" &&
  cmake --build "$work/use" --target validator-engine --parallel "$jobs"

optimized="$work/use/validator-engine/validator-engine"
"$optimized" -V
```

Check for **`PGO mode: use`**. Install the binary and inspect the service after it restarts.

```bash
deploy_engine "$optimized"
sudo journalctl -u "$unit" -n 30 --no-pager
```

The build only needs the `.profdata` file at compile time. To deploy to other nodes with compatible architectures and system libraries, copy `/usr/bin/ton/pgo-build/use/validator-engine/validator-engine`. To restore the saved version under systemd, run `deploy_engine "$(realpath -e -- "$engine").before-pgo"`.
