"""Endurance: several disks written and verified for days, with outages and restarts.

    endurance.py PLAN.json --app iSCSIKitDaemon.app [--hours 72] [--cut 1800] [--restart 14400]

It writes to the disks. Every volume must be formatted beforehand and have a file
named `.iscsikit-disposable` in its root; without it nothing is written.

PLAN.json, which may have passwords and is never printed:

    {"targets": [{"url": "iscsi://host:3260/iqn.example:disk/0", "volume": "DISK",
                  "bytes": 2147483648, "pause": 20,
                  "relay": ["host", 3260, 3460]}],
     "power": ["command", "that", "resets", "a", "virtual", "machine"],
     "boots": ["host", 3260]}

With `relay`, the outages go through a local relay (host, port, local port) and
`url` has to point to it. For a disk with several paths, `paths` is as in
targets.json and `relays` is a list of them; an outage takes one or all. With `power`, one outage in four is that command
instead: the machine loses what it had not written, and has to start by itself. `boots` is where
it serves, and its time to start does not count. The last line
is `SOAK OK` or `SOAK FAILED`, with the code hash of the daemon. After a failure everything is left as it was.
"""
import argparse
import errno
import fcntl
import hashlib
import json
import os
import plistlib
import random
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time
import traceback
from pathlib import Path

MIB = 1 << 20
F_NOCACHE, F_FULLFSYNC = 48, 51
parser = argparse.ArgumentParser()
parser.add_argument("plan", type=Path)
parser.add_argument("--app", required=True)
parser.add_argument("--hours", type=float, default=72)
parser.add_argument("--cut", type=float, default=1800)
parser.add_argument("--restart", type=float, default=14400)
args = parser.parse_args()
plan = json.loads(args.plan.read_text())
targets = plan["targets"]
work = Path(tempfile.mkdtemp(prefix="iscsikit-endurance-"))
config = work / "targets.json"
binary = args.app + "/Contents/MacOS/iSCSIKitDaemon"
stats = dict(files=0, mib=0, errors=0, cuts=0, powercuts=0, restarts=0)
lock, busy, fatal, over = threading.Lock(), threading.Event(), [], False
busy.set()
began = time.monotonic()


def say(*text):
    print(time.strftime("%H:%M:%S"), f"{time.monotonic() - began:9.1f}", *text, flush=True)


def need(condition, why):
    if not condition:
        raise RuntimeError(why)


def wait(condition, what, seconds):
    end = time.monotonic() + seconds
    while time.monotonic() < end:
        if found := condition():
            return found
        time.sleep(.3)
    raise RuntimeError("timeout: " + what)


def run(*command, seconds=300):
    result = subprocess.run(command, capture_output=True, text=True, timeout=seconds)
    need(result.returncode == 0, f"{command[:2]}: {result.stdout}{result.stderr}")
    return result.stdout


def daemon():
    found = subprocess.run(["pgrep", "-x", "iSCSIKitDaemon"], stdout=subprocess.PIPE).stdout.split()
    need(len(found) < 2, "two daemons")
    return int(found[0]) if found else None


def status():
    return json.loads(run(binary, "status", "--json", "--config", str(config), seconds=60))["targets"]


def root(target):
    return Path("/Volumes") / target["volume"]


def ready():
    return (all(t["state"] == "connected" for t in status())
            and all(root(t).is_mount() for t in targets))


def whole():
    return ready() and all(all(t.get("paths") or [True]) for t in status())


def serves(host, port):
    """Only an answer to a login counts: a forwarder takes connections for a machine that is off."""
    keys = b"InitiatorName=iqn.2026-01.test.iscsikit:boots\0SessionType=Discovery\0AuthMethod=None\0"
    login = (bytes([0x43, 0x81, 0, 0, 0]) + len(keys).to_bytes(3, "big")  # operational stage, then full feature
             + bytes([0x80, 0, 0, 1, 0, 0]) + bytes(34) + keys + bytes(-len(keys) % 4))
    try:
        with socket.create_connection((host, port), 5) as link:
            link.settimeout(5)
            link.sendall(login)
            return link.recv(1) == b"\x23"
    except OSError:
        return False


def check_disks():
    """Only the disks that we connected, of the size expected, and marked by hand."""
    # While macOS adds devices, a disk can be missing from one status.
    ours = wait(lambda: (now := status()) and all("disk" in t for t in now) and {t["disk"] for t in now},
                "the name of every disk", 60)
    for target in targets:
        info = plistlib.loads(run("/usr/sbin/diskutil", "info", "-plist", str(root(target))).encode())
        whole = info["ParentWholeDisk"]
        stores = [s["APFSPhysicalStore"] for s in info.get("APFSPhysicalStores", [])]
        if stores:
            whole = plistlib.loads(run("/usr/sbin/diskutil", "info", "-plist", stores[0]).encode())["ParentWholeDisk"]
        size = plistlib.loads(run("/usr/sbin/diskutil", "info", "-plist", whole).encode())["TotalSize"]
        need(whole in ours and size == target["bytes"], f"{target['volume']} is not the expected disk")
        need((root(target) / ".iscsikit-disposable").exists(), f"{target['volume']} is not marked as disposable")


def serve():
    need(daemon() is None, "a daemon is already running")
    log = str(work / "daemon.log")
    run("open", "-n", "--stdout", log, "--stderr", log, args.app, "--args", "serve", "--config", str(config))
    wait((work / "control.sock").exists, "the daemon", 60)
    time.sleep(1)
    wait(ready, "every disk", 180)
    check_disks()


def halt():
    run(binary, "stop", "--config", str(config))
    wait(lambda: daemon() is None, "the daemon to stop", 150)
    need(not any(root(t).exists() for t in targets), "a volume is still mounted")


def digest(path):
    result = hashlib.sha256()
    with open(path, "rb", buffering=0) as file:
        fcntl.fcntl(file, F_NOCACHE, 1)
        while data := file.read(4 * MIB):
            result.update(data)
    return result.hexdigest()


class Writer(threading.Thread):
    def __init__(self, target):
        super().__init__(daemon=True)
        self.folder, self.pause = root(target) / "soak", target.get("pause", 20)
        self.good, self.count, self.idle, self.last = {}, 0, threading.Event(), time.time()
        self.start()

    def run(self):
        while not over:
            if not busy.is_set():
                self.idle.set()
                busy.wait()
                self.idle.clear()
            try:
                self.step()
                self.last = time.time()
            except OSError as error:
                with lock:
                    stats["errors"] += 1
                say("ERROR", self.folder.parent.name, errno.errorcode.get(error.errno))
                time.sleep(2)
            except Exception:
                return fatal.append(traceback.format_exc())
            time.sleep(random.uniform(.5, 1.5) * self.pause)

    def step(self):
        self.folder.mkdir(exist_ok=True)
        self.count += 1
        path, block, expected = self.folder / f"f{self.count}", os.urandom(MIB), hashlib.sha256()
        with open(path, "wb", buffering=0) as file:
            if self.count % 2:
                fcntl.fcntl(file, F_NOCACHE, 1)
            for shift in range(16):
                data = block[shift:] + block[:shift]
                expected.update(data)
                need(file.write(data) == len(data), "short write")
            os.fsync(file.fileno())
            fcntl.fcntl(file, F_FULLFSYNC)
        self.good[path.name] = expected.hexdigest()
        small = self.folder / "small"
        small.mkdir(exist_ok=True)
        for n in range(40):
            (small / f"{n}.tmp").write_bytes(block[:random.randrange(1, 20000)])
            (small / f"{n}.tmp").rename(small / f"{n}")
        self.verify(random.choice(list(self.good)))
        while len(self.good) > 30:
            old = next(iter(self.good))
            (self.folder / old).unlink(missing_ok=True)
            del self.good[old]
        with lock:
            stats["files"] += 1
            stats["mib"] += 16

    def verify(self, name):
        need(digest(self.folder / name) == self.good[name], f"DATA MISMATCH {self.folder / name}")


def settle(writers):
    busy.clear()
    for writer in writers:
        need(writer.idle.wait(200), f"{writer.folder} is stuck")


def verify_all(writers):
    for writer in writers:
        for name in list(writer.good):
            writer.verify(name)
        run("/usr/sbin/diskutil", "verifyVolume", str(writer.folder.parent))


def report():
    process = str(daemon())
    memory = int(run("ps", "-o", "rss=", "-p", process)) // 1024
    files = len(subprocess.run(["lsof", "-nP", "-p", process], stdout=subprocess.PIPE,
                               stderr=subprocess.DEVNULL).stdout.splitlines())
    say("STATE", json.dumps({**stats, "rssMiB": memory, "fds": files}))


def main():
    global over
    need(daemon() is None and not any(root(t).exists() for t in targets), "something is still connected")
    relays, cuts = [], []
    for number, target in enumerate(targets):
        ways = target.get("relays") or ([target["relay"]] if "relay" in target else [])
        files = [work / f"cut{number}-{way}" for way in range(len(ways))]
        for way, cut in zip(ways, files):
            relays.append(subprocess.Popen([sys.executable, str(Path(__file__).with_name("relay.py")),
                                            *map(str, way), str(cut)], start_new_session=True))
        cuts += [(f"{target['volume']} path {n + 1}" if len(files) > 1 else target["volume"], [cut])
                 for n, cut in enumerate(files)]
        if len(files) > 1:
            cuts.append((target["volume"] + " every path", files))
    time.sleep(1)
    config.touch(mode=0o600)
    config.write_text(json.dumps({"allowWrites": True, "targets": [{k: t[k] for k in ("url", "paths") if k in t} for t in targets]}))
    serve()
    for target in targets:
        shutil.rmtree(root(target) / "soak", ignore_errors=True)
    writers = [Writer(t) for t in targets]
    now = time.time()
    end, next_cut, next_restart, next_report = now + args.hours * 3600, now + args.cut, now + args.restart, now
    say("started for", args.hours, "hours,", len(targets), "disks")
    while time.time() < end:
        time.sleep(1)
        need(not fatal, fatal and fatal[0])
        need(daemon(), "the daemon died")
        for writer in writers:
            need(time.time() - writer.last < 400, f"{writer.folder} has done nothing for 400 s")
        if cuts and time.time() > next_cut:
            before = stats["errors"]
            if "power" in plan and random.random() < .25:
                what = "power"
                try:
                    subprocess.run(plan["power"], capture_output=True, timeout=20)
                except subprocess.TimeoutExpired:
                    pass  # it does not say goodbye
                time.sleep(15)
                if "boots" in plan:  # a busy host can take minutes: that time is not ours
                    off = time.monotonic()
                    wait(lambda: serves(*plan["boots"]), "the NAS that lost power", 2400)
                    say(f"the NAS serves again after {time.monotonic() - off + 15:.0f} s")
                stats["powercuts"] += 1
            else:
                (name, files), seconds = random.choice(cuts), random.choice([1, 3, 8, 15, 20, 40, 90])
                what = f"cut {name} {seconds} s"
                for cut in files:
                    cut.touch()
                time.sleep(seconds)
                for cut in files:
                    cut.unlink()
                stats["cuts"] += 1
            wait(ready, "every disk", 240)
            wait(whole, "every path", 600)
            for writer in writers:
                writer.last = time.time()
            time.sleep(5)
            say(what + "; errors", stats["errors"] - before)
            next_cut = time.time() + random.uniform(.5, 1.5) * args.cut
        if time.time() > next_restart:
            settle(writers)
            halt()
            serve()
            verify_all(writers)
            stats["restarts"] += 1
            say("stopped, started again and verified")
            for writer in writers:
                writer.last = time.time()
            busy.set()
            next_restart = time.time() + args.restart
        if time.time() > next_report:
            report()
            next_report = time.time() + (3600 if args.hours > 2 else 120)
    settle(writers)
    verify_all(writers)
    report()
    over = True
    busy.set()
    for writer in writers:
        writer.join(150)
        need(not writer.is_alive(), "a writer is stuck")
        shutil.rmtree(writer.folder)
    need(not fatal, fatal and fatal[0])
    halt()
    for relay in relays:
        relay.terminate()
    shutil.rmtree(work)


signature = subprocess.run(["codesign", "-dvvv", args.app], capture_output=True, text=True).stderr
code = next((line for line in signature.splitlines() if line.startswith("CDHash=")), "CDHash=unsigned")
summary = lambda: json.dumps({**stats, "hours": args.hours, "disks": len(targets)})
try:
    main()
    good = stats["errors"] == 0
    print("SOAK OK" if good else "SOAK FAILED", code, summary(), flush=True)
    sys.exit(0 if good else 1)
except Exception:
    traceback.print_exc()
    print("SOAK FAILED", code, summary(), f"left running, {work}", flush=True)
    os._exit(1)
