#!/usr/bin/env python3
"""Snapshot selected Linux training validators before ton-mesh stops them."""

import argparse
import os
import shutil
import signal
import tempfile
import time
from contextlib import ExitStack
from pathlib import Path

DUMP_SIGNAL = signal.SIGRTMIN + 3


def snapshot_path(pid):
    proc = Path("/proc") / str(pid)
    executable = os.readlink(proc / "exe").removesuffix(" (deleted)")
    caught = next(
        line.split()[1]
        for line in (proc / "status").read_text().splitlines()
        if line.startswith("SigCgt:")
    )
    if Path(executable).name != "validator-engine" or not int(caught, 16) & (
        1 << (DUMP_SIGNAL - 1)
    ):
        raise ValueError(f"PID {pid} is not a ready PGO training validator")

    environment = (proc / "environ").read_bytes().split(b"\0")
    if any(
        entry.startswith(b"LLVM_PROFILE_FILE=") and entry != b"LLVM_PROFILE_FILE="
        for entry in environment
    ):
        raise ValueError(f"PID {pid} has a custom LLVM_PROFILE_FILE; collect that profile manually")

    options = argparse.ArgumentParser(add_help=False, allow_abbrev=False)
    options.add_argument("-D", "--db", default="/var/ton-work/db")
    arguments = [os.fsdecode(arg) for arg in (proc / "cmdline").read_bytes().split(b"\0")[1:-1]]
    opts, _ = options.parse_known_args(arguments)
    database = Path(opts.db)
    if database.is_absolute():
        database = proc / "root" / database.relative_to("/")
    else:
        database = proc / "cwd" / database
    path = database.resolve(strict=True) / "pgo" / f"validator-engine-{pid}.profraw"
    return path


def collect(output, pids, timeout):
    if len(set(pids)) != len(pids) or any(pid <= 0 for pid in pids):
        raise ValueError("specify distinct positive process IDs")
    if output.exists():
        raise FileExistsError(f"choose a new output directory: {output}")
    output.parent.mkdir(parents=True, exist_ok=True)
    with ExitStack() as handles:
        paths = []
        fds = []
        for pid in pids:
            fd = os.pidfd_open(pid)
            handles.callback(os.close, fd)
            paths.append(snapshot_path(pid))
            fds.append(fd)
        # Validate the whole selection before freezing any process's one-shot counters.
        for fd in fds:
            signal.pidfd_send_signal(fd, DUMP_SIGNAL)
    deadline = time.monotonic() + timeout
    with tempfile.TemporaryDirectory(dir=output.parent) as temp:
        staged = Path(temp) / "profiles"
        staged.mkdir(mode=0o700)
        for path in paths:
            # The engine publishes this path atomically after closing the completed profile.
            while not path.is_file():
                if time.monotonic() >= deadline:
                    raise TimeoutError(f"timed out waiting for {path}; inspect the validator log")
                time.sleep(0.2)
            if path.stat().st_size == 0:
                raise ValueError(f"empty profile: {path}")
            shutil.copyfile(path, staged / path.name)
        staged.rename(output)
    for path in paths:
        print(output / path.name)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--output", required=True, type=Path, help="new directory for the completed profiles"
    )
    parser.add_argument(
        "--timeout", type=int, default=120, help="seconds to wait for publication (default: 120)"
    )
    parser.add_argument("pids", type=int, nargs="+", metavar="PID")
    args = parser.parse_args()
    if args.timeout <= 0:
        parser.error("--timeout must be positive")
    try:
        collect(args.output, args.pids, args.timeout)
    except (OSError, ValueError) as error:
        parser.exit(1, f"collection failed: {error}\n")


if __name__ == "__main__":
    main()
