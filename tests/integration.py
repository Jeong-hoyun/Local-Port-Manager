"""Exercise the production C collector and termination code with owned loopback sockets."""

import contextlib
import os
from pathlib import Path
import select
import signal
import socket
import subprocess
import sys
import time

LOOPBACK = "127.0.0.1"


def serve(port, ignore_term):
    if ignore_term:
        signal.signal(signal.SIGTERM, signal.SIG_IGN)
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as tcp:
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as udp:
            tcp.bind((LOOPBACK, port))
            port = tcp.getsockname()[1]
            udp.bind((LOOPBACK, port))
            tcp.listen()
            print(port, flush=True)
            while True:
                signal.pause()


@contextlib.contextmanager
def fixture(port=0, ignore_term=False):
    command = [sys.executable, str(Path(__file__).resolve()), "serve", str(port), str(int(ignore_term))]
    with subprocess.Popen(command, stdout=subprocess.PIPE, text=True) as child:
        try:
            if not select.select([child.stdout], [], [], 5)[0]:
                raise RuntimeError("Fixture did not become ready")
            line = child.stdout.readline().strip()
            if not line.isdecimal():
                raise RuntimeError("Fixture did not report a port")
            yield child, int(line)
        finally:
            if child.poll() is None:
                child.kill()
                child.wait(timeout=5)


def wait_for_owners(probe, port, expected_pids):
    expected = {(protocol, LOOPBACK, str(port), str(pid))
                for protocol in ("TCP", "UDP") for pid in expected_pids}
    deadline = time.monotonic() + 8
    while True:
        output = subprocess.check_output([probe], text=True, timeout=7)
        rows = {tuple(row.split("\t")) for row in output.splitlines()}
        observed = {row for row in rows if row[2] == str(port) and row[1] == LOOPBACK}
        if observed == expected:
            return
        if time.monotonic() >= deadline:
            raise AssertionError(f"Expected {expected}, found {observed}")
        time.sleep(0.1)


def run(probe):
    subprocess.run([probe, "verify-occupancy"], check=True, timeout=5)
    try:
        with socket.socket() as check:
            check.bind((LOOPBACK, 0))
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as check:
            check.bind((LOOPBACK, 0))
    except PermissionError:
        print("SKIP: this environment does not allow binding loopback sockets")
        return 1 if os.environ.get("REQUIRE_LIVE_TESTS") == "1" else 0

    with fixture() as (child, port):
        wait_for_owners(probe, port, {child.pid})
        subprocess.run([probe, "terminate", str(child.pid)], check=True, timeout=7)
        if child.wait(timeout=5) != -signal.SIGTERM:
            raise AssertionError("Fixture did not exit from SIGTERM")
        wait_for_owners(probe, port, set())
        with fixture(port) as (replacement, _):
            wait_for_owners(probe, port, {replacement.pid})
    print("PASS: TCP/UDP discovery, SIGTERM, release, and rebind")

    with fixture(ignore_term=True) as (child, port):
        wait_for_owners(probe, port, {child.pid})
        subprocess.run([probe, "terminate", str(child.pid)], check=True, timeout=7)
        wait_for_owners(probe, port, {child.pid})
    print("PASS: a process that ignores SIGTERM keeps both sockets")


if __name__ == "__main__":
    if len(sys.argv) == 4 and sys.argv[1] == "serve":
        serve(int(sys.argv[2]), bool(int(sys.argv[3])))
    else:
        sys.exit(run(sys.argv[1]))
