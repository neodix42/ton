#!/usr/bin/env bash
# Train a Release validator using perf, then install a SamplePGO build in the same systemd unit.
set -euo pipefail
export LC_ALL=C
unset TON_PGO_MODE TON_PGO_PROFILE LLVM_PROFILE_FILE

die() {
  echo "SamplePGO: $*" >&2
  exit 1
}

duration=${TON_PGO_SECONDS:-900}
fetch_autofdo=false
while (( $# )); do
  case "$1" in
    TON_SRC_DIR=*) TON_SRC_DIR=${1#*=} ;;
    TON_BUILD_DIR=*) TON_BUILD_DIR=${1#*=} ;;
    --fetch-autofdo) fetch_autofdo=true ;;
    --period|--period=*|period=*)
      if [[ $1 == --period ]]; then
        (( $# >= 2 )) || die "--period requires a duration in minutes"
        shift
        period=$1
      else
        period=${1#*=}
      fi
      [[ $period =~ ^[1-9][0-9]*$ ]] || die "--period expects a positive whole number of minutes"
      duration=$((period * 60))
      [[ $((duration / 60)) == "$period" ]] || die "--period is too large"
      ;;
    -h|--help)
      cat <<'HELP'
Usage: build-ubuntu-shared-pgo.sh [--period MINUTES] [--fetch-autofdo] [TON_SRC_DIR=/usr/src/ton] [TON_BUILD_DIR=/usr/bin/ton]
Both paths can also be set in the environment. This command replaces the running
validator-engine twice, restarts its service and waits for sync after each restart.
  --period MINUTES        record after initial sync for this many whole minutes (default: 15)
                          Also accepts --period=MINUTES or period=MINUTES.
  --fetch-autofdo         download and verify Google AutoFDO v0.30.1 for this run
                          when recording without LBR (Linux x86-64 only)
Optional environment variables:
  TON_SERVICE             running systemd service (default: auto-detect)
  TON_PGO_RECORD          auto, lbr or basic (default: auto)
  TON_PGO_FREQ            samples per second (default: 49 for lbr, 199 for basic)
  TON_PGO_SECONDS         recording duration in seconds when --period is omitted
  TON_SYNC_TIMEOUT        seconds to wait for each sync (default: 3600)
  CMAKE_BUILD_PARALLEL_LEVEL  parallel jobs (default: 4)
  TON_ARCH                target architecture (default: native)
HELP
      exit 0 ;;
    *) die "Unknown argument $1. See --help." ;;
  esac
  shift
done

src=$(realpath -e -- "${TON_SRC_DIR:-/usr/src/ton}")
work=$(realpath -m -- "${TON_BUILD_DIR:-/usr/bin/ton}/pgo-build")
service=${TON_SERVICE:-}
record_mode=${TON_PGO_RECORD:-auto}
sync_timeout=${TON_SYNC_TIMEOUT:-3600}
export CMAKE_BUILD_PARALLEL_LEVEL=${CMAKE_BUILD_PARALLEL_LEVEL:-4}
for value in "$duration" "$sync_timeout" "$CMAKE_BUILD_PARALLEL_LEVEL" "${TON_PGO_FREQ:-49}"; do
  [[ $value =~ ^[1-9][0-9]*$ ]] || die "Expected a positive integer, got '$value'"
done
[[ $record_mode =~ ^(auto|basic|lbr)$ ]] || die "TON_PGO_RECORD must be auto, basic or lbr"
[[ -f $src/CMake/ValidatorPGO.cmake ]] || die "Missing ValidatorPGO.cmake in $src"
for tool in clang-22 clang++-22 llvm-profdata-22 cmake ninja git systemctl perf readelf flock; do
  command -v "$tool" >/dev/null || die "Install $tool first"
done

# In a logging pipeline MainPID is the shell. Match executables within the
# unit so perf, the sync marker and deployment all refer to the same child.
find_validator() {
  local units name leader group file proc_pid exe
  local -a filter=(--type=service --state=running '*.service') pids
  if [[ -n $service ]]; then
    filter=("$service")
  fi
  units=$(systemctl show --property=Id,MainPID,ControlGroup "${filter[@]}")
  found_pid=
  while read -r name leader group; do
    pids=("$leader")
    if [[ $group == /?* ]]; then
      for file in "/sys/fs/cgroup$group/cgroup.procs" "/sys/fs/cgroup/systemd$group/cgroup.procs"; do
        if [[ -r $file ]]; then
          mapfile -t pids < "$file"
          break
        fi
      done
    fi
    for proc_pid in "${pids[@]}"; do
      exe=$(readlink "/proc/$proc_pid/exe") || continue
      [[ ${exe##*/} == validator-engine ]] || continue
      if [[ -n $found_pid && $found_pid != "$proc_pid" ]]; then
        [[ $service != "$name" ]] || die "Multiple validator-engine processes in $name"
        die "Found validators in $service and $name. Set TON_SERVICE to select one."
      fi
      service=$name
      found_pid=$proc_pid
    done
  done < <(awk -F= '
    /^Id=/ {name=$2}
    /^MainPID=/ {pid=$2}
    /^ControlGroup=/ {group=$2}
    /^$/ {
      if (name && pid > 0) print name, pid, group
      name=pid=group=""
    }
  ' <<< "$units"$'\n')
}

[[ -z $service || ( $service =~ ^[[:alnum:]_.@:-]+$ && $service != -* ) ]] || die "Invalid service name"
find_validator
[[ -n $found_pid ]] || die "No running validator-engine found in ${service:-running systemd services}"
pid=$found_pid
engine=$(readlink -e "/proc/$pid/exe") || die "Cannot access validator PID $pid of $service"
[[ ${engine##*/} == validator-engine && -x $engine ]] || die "Unexpected executable $engine"
[[ $engine != "$work/"* ]] || die "Choose a TON_BUILD_DIR outside the running engine tree"
engine_dir=$(dirname -- "$engine")
exec 9<"$engine_dir"
flock -n 9 || die "Another deployment is using $engine_dir"
mkdir -p "$work"
exec 8<"$work"
flock -n 8 || die "Another build is using $work"
run=$(mktemp -d "$work/run.XXXXXXXX")
profile="$run/validator.sampleprof"
echo "Service $service, PID $pid, executable $engine, run $run"

check_running() {
  find_validator
  [[ $found_pid == "$pid" && /proc/$pid/exe -ef $engine ]] || die "Validator process or binary changed during the run"
  systemctl is-active --quiet "$service" || die "$service is no longer active"
}

# Probe on the current service before making any changes. Some PMUs accept -b
# but deliver empty branch stacks, particularly under virtualization.
probe_event() {
  perf record -q -p "$pid" -F 49 "$@" -o "$run/probe.data" -- sleep 2 2>> "$run/probe.log"
}

prepare_autofdo() {
  local help tool
  if [[ $fetch_autofdo == true ]]; then
    [[ $(uname -m) == x86_64 ]] || die "--fetch-autofdo requires Linux x86-64. Install create_llvm_prof for this architecture."
    for tool in curl unzip sha256sum; do
      command -v "$tool" >/dev/null || die "--fetch-autofdo requires $tool"
    done
    local archive="$run/autofdo.zip"
    local checksum=8e104e6b4881eac659636dae17a6668af5d023a1d8dfe02d7f5a4df828838fb0
    autofdo="$run/create_llvm_prof"
    echo "Downloading Google AutoFDO v0.30.1 to $run"
    curl -q -fsSL --proto '=https' -o "$archive" \
      https://github.com/google/autofdo/releases/download/v0.30.1/create_llvm_prof-x86_64-v0.30.1.zip
    echo "$checksum  $archive" | sha256sum --check --status || die "AutoFDO archive checksum mismatch"
    unzip -p "$archive" create_llvm_prof > "$autofdo"
    chmod 700 "$autofdo"
    rm -- "$archive"
  else
    autofdo=$(command -v create_llvm_prof) ||
      die "create_llvm_prof is missing from PATH. Install LLVM-enabled AutoFDO or rerun with --fetch-autofdo on x86-64."
  fi
  # The official binary exits with status 1 after displaying its help.
  help=$("$autofdo" --helpfull 2>&1 || true)
  if [[ $help != *--use_lbr* ]]; then
    [[ $fetch_autofdo == false ]] || die "Cannot run the downloaded converter. Check '$autofdo --helpfull' and mount permissions."
    die "$autofdo did not report --use_lbr support. Install LLVM-enabled AutoFDO or rerun with --fetch-autofdo on x86-64."
  fi
}

choose_recorder() {
  local reason event
  if [[ $record_mode != basic ]]; then
    if ! command -v llvm-profgen-22 >/dev/null; then
      reason="llvm-profgen-22 is missing from PATH"
    elif ! probe_event -e branches:u -b; then
      reason="perf could not record branch stacks"
    elif ! perf script -i "$run/probe.data" -F brstack 2>> "$run/probe.log" |
        awk '/0x[[:xdigit:]]+\/0x[[:xdigit:]]+/ {found=1} END {exit !found}'; then
      reason="perf returned no usable branch stacks"
    else
      record_mode=lbr
      frequency=${TON_PGO_FREQ:-49}
      events=(-e branches:u -b)
      return
    fi
    echo "$reason" >> "$run/probe.log"
    [[ $record_mode != lbr ]] || die "$reason. See $run/probe.log"
    echo "$reason. Trying basic sampling. See $run/probe.log" >&2
  fi
  record_mode=basic
  frequency=${TON_PGO_FREQ:-199}
  for event in cycles:u cpu-clock:u; do
    if probe_event -e "$event"; then
      events=(-e "$event")
      prepare_autofdo
      return
    fi
  done
  die "Cannot record perf samples on PID $pid. Check permissions and $run/probe.log"
}

build_validator() {
  local mode=$1
  shift
  local tree="$work/$mode"
  echo "Building $mode"
  nice -n 10 cmake -S "$src" -B "$tree" -G Ninja \
    -DCMAKE_C_COMPILER=clang-22 -DCMAKE_CXX_COMPILER=clang++-22 \
    -DCMAKE_BUILD_TYPE=Release -DTON_USE_JEMALLOC=ON -DTON_ARCH="${TON_ARCH:-native}" \
    -DTON_PGO_MODE="$mode" "$@"
  nice -n 10 cmake --build "$tree" --target validator-engine
  candidate="$tree/validator-engine/validator-engine"
  "$candidate" -V | tee "$run/$mode.version"
  grep -Fxq "PGO mode: $mode" "$run/$mode.version" || die "Unexpected build mode"
  [[ $(git -C "$src" rev-parse HEAD) == "$(<"$run/commit")" ]] || die "Source revision changed"
}

# Resolve the same DB argument as validator-engine in the service's mount namespace.
ready_marker() {
  local db=/var/ton-work/db args i
  mapfile -d '' -t args < "/proc/$pid/cmdline"
  for ((i=1; i<${#args[@]}; i++)); do
    case "${args[i]}" in
      -D|--db) db=${args[++i]} ;;
      --db=*) db=${args[i]#--db=} ;;
      -D?*) db=${args[i]#-D} ;;
    esac
  done
  if [[ $db == /* ]]; then
    echo "/proc/$pid/root$db/.ton-pgo-ready"
  else
    echo "/proc/$pid/cwd/$db/.ton-pgo-ready"
  fi
}

wait_for_sync() {
  local invocation marker deadline
  # Type=simple services can be considered started before execve completes.
  deadline=$((SECONDS + 15))
  while true; do
    find_validator
    if [[ -n $found_pid && /proc/$found_pid/exe -ef $engine ]]; then
      pid=$found_pid
      break
    fi
    (( SECONDS < deadline )) || die "Service did not start $engine"
    sleep 1
  done
  check_running
  invocation=$(systemctl show "$service" --property=InvocationID --value)
  [[ $invocation =~ ^[[:xdigit:]]{32}$ ]] || die "Missing systemd InvocationID"
  marker=$(ready_marker)
  deadline=$((SECONDS + sync_timeout))
  echo "Waiting for initial sync, PID $pid, invocation $invocation"
  until [[ -f $marker && $(<"$marker") == "$invocation" ]]; do
    (( SECONDS < deadline )) || die "Sync timed out after $sync_timeout seconds"
    sleep 2
    check_running
  done
  check_running
  echo "Initial sync complete"
}

# Stage in the service directory so the rename is atomic across filesystems.
replace_engine() {
  stage=$(mktemp "$engine_dir/.validator-engine.XXXXXXXX")
  cp -- "$1" "$stage"
  cp --attributes-only --preserve=all -- "$run/validator-engine.before" "$stage"
  mv -fT -- "$stage" "$engine"
  stage=
}

rollback() {
  local rc=$?
  trap - EXIT INT HUP TERM
  if [[ -n $stage && -f $stage ]]; then
    rm -- "$stage"
  fi
  if cmp -s "$engine" "$prepared" || cmp -s "$engine" "$candidate"; then
    echo "Restoring $run/validator-engine.before and restarting $service" >&2
    replace_engine "$run/validator-engine.before"
    systemctl restart "$service"
    systemctl is-active "$service"
  else
    echo "Executable changed externally. Backup: $run/validator-engine.before" >&2
  fi
  exit "$rc"
}

deploy_validator() {
  check_running
  replace_engine "$candidate"
  systemctl restart "$service"
  wait_for_sync
}

check_running
choose_recorder
echo "Selected $record_mode recording using ${events[*]}"
git -C "$src" submodule update --init --recursive
git -C "$src" rev-parse HEAD > "$run/commit"
build_validator sample-prepare
prepared=$candidate
check_running
cp -a -- "$engine" "$run/validator-engine.before"
stage=
trap rollback EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP
deploy_validator

echo "Sampling PID $pid for $duration seconds at $frequency Hz"
perf record -p "$pid" -F "$frequency" "${events[@]}" -o "$run/perf.data" -- sleep "$duration"
check_running
build_id=$(readelf -n "$prepared" | awk '/Build ID:/ {print $3}')
[[ -n $build_id ]] || die "Missing validator build ID"
perf buildid-list -i "$run/perf.data" > "$run/build-ids"
grep -q "^$build_id " "$run/build-ids" || die "No samples for the expected validator build ID"
if [[ $record_mode == lbr ]]; then
  llvm-profgen-22 --binary="$prepared" --perfdata="$run/perf.data" --output="$profile" --format=extbinary
else
  "$autofdo" --binary="$prepared" --profile="$run/perf.data" --out="$profile" --use_lbr=false --format=extbinary
fi
llvm-profdata-22 show --sample "$profile" |
  awk '/^Function: .*: [1-9][0-9]*,/ {count++} END {print count+0, "sampled functions"; exit !count}' ||
  die "Invalid or empty sample profile"
build_validator sample-use -DTON_PGO_PROFILE="$profile"
deploy_validator
trap - EXIT INT TERM HUP
echo "Optimized validator running in $service, PID $pid"
echo "Profile: $profile"
echo "Backup: $run/validator-engine.before"
