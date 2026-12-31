#!/usr/bin/env python3
"""A tiny in-memory iSCSI target on 127.0.0.1.

For the daemon's session tests, and for exercising the real driver on a test
Mac without any NAS (iscsi://127.0.0.1:PORT/iqn.test:t/0).

Prints one line per event: "port N", "login ISID", "read LBA", "write LBA".
Faults, each affecting one READ or WRITE:
  drop    drops the connection without answering
  hang    never answers
  silent  the connection goes silent, pings included
  late    executes, then drops the connection without answering
  slow    a WRITE is executed 3 s later, whatever happens to its connection,
          unless a LOGICAL UNIT RESET ends it first
  short   returns GOOD with one block missing and an underflow residual
Without --control, the first access to blocks 1000 to 1005 triggers them in
that order. With --control FILE, the next access after FILE appears takes the
fault named in it and removes the file. To hit a specific transfer instead
of filesystem metadata, write e.g. "slow write 1048576" or "drop read 1048576"
to the file. The last field is the exact transfer length in bytes.
"""
import argparse, hashlib, hmac, os, signal, socket, struct, threading

parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
parser.add_argument("--port", type=int, default=0)
parser.add_argument("--mib", type=int, default=2)
parser.add_argument("--control")
parser.add_argument("--power-on", action="store_true", help="each session first hears of a power on")
parser.add_argument("--cut", type=int, metavar="N", help="connection I is cut after sending I*N bytes")
parser.add_argument("--refuse-reset", action="store_true", help="answer resets with 'not supported'")
parser.add_argument("--volatile", action="store_true",
                    help="keep writes in a cache until a flush; SIGUSR1 restarts the target and loses them")
parser.add_argument("--chap", nargs="+", metavar="TEXT",
                    help="USER PASSWORD [OWN_USER OWN_PASSWORD]: refuse logins without them, and answer "
                         "mutual CHAP with the second pair. Made-up values only: they show in ps")
args = parser.parse_args() if __name__ == "__main__" else parser.parse_args([])
if args.chap and len(args.chap) not in (2, 4):
    parser.error("--chap takes two or four values")

BLOCK, BLOCKS = 512, args.mib * 2048
FAULTS = {1000: "drop", 1001: "hang", 1002: "silent", 1003: "late", 1004: "slow", 1005: "short"}
disk = bytearray(BLOCK * BLOCKS)
platter = bytearray(disk)  # what survives a restart, with --volatile
open_sockets = set()
used, lock = set(), threading.RLock()  # the signal handler takes it too
resets = 0  # LOGICAL UNIT RESETs so far


def execute_late(lba, data, before):
    def run():
        with lock:
            if resets == before:
                disk[lba * BLOCK:lba * BLOCK + len(data)] = data
                print(f"executed {lba}", flush=True)
            else:
                print(f"aborted {lba}", flush=True)
    threading.Timer(3, run).start()
    say(f"scheduled {lba} {len(data)}")


def say(text):
    with lock:
        print(text, flush=True)


def fault_for(lba, reading, length):
    with lock:
        if args.control:
            op = "read" if reading else "write"
            try:
                with open(args.control) as f:
                    fields = f.read().split()
                if not fields or fields[0] not in FAULTS.values():
                    return None
                fault, selector = fields[0], fields[1:]
                if selector and selector != [op, str(length)]:
                    return None
                if fault == "slow" and reading:
                    return None
                os.remove(args.control)
            except FileNotFoundError:
                return None
            print(f"fault {fault} {lba} {op} {length}", flush=True)
            return fault
        if lba in FAULTS and lba not in used:
            used.add(lba)
            return FAULTS[lba]


def receive(s, n):
    data = b""
    while len(data) < n:
        part = s.recv(n - len(data))
        if not part:
            raise ConnectionError
        data += part
    return data


connections = 0
sessions = {}  # ISID -> its connection


class Connection:
    def __init__(self, s):
        global connections
        connections += 1
        self.left = args.cut and args.cut * connections
        self.s, self.stat, self.cmd, self.silent = s, 1, 0, False
        self.attention = resets - args.power_on  # resets already reported to this session
        self.pending = {}  # ITT -> write, at most one outstanding R2T per task
        self.recv_limit = 8192
        self.send_limit = 8192
        self.burst = 262144
        self.challenge = None
        self.authenticated = not args.chap
        self.replaced = False

    def send(self, opcode, flags, itt, status=0, data=b"", ttt=0, tail=b"", isid=b"\0" * 8, count=True,
             response=0):
        h = struct.pack(">BBBB", opcode, flags, response, status) + struct.pack(">I", len(data)) + isid
        h += struct.pack(">IIIII", itt, ttt, self.stat, self.cmd, self.cmd + 64) + tail.ljust(12, b"\0")
        if count:
            self.stat += 1
        # RFC 7143 only recommends zeros as padding; Linux LIO sends leftovers.
        out = h + data + b"x" * (-len(data) % 4)
        if self.left is not None:
            out, self.left = out[:self.left], self.left - len(out)
        self.s.sendall(out)
        if self.left is not None and self.left <= 0:
            raise ConnectionError

    def authenticate(self, keys):
        """One step of CHAP with MD5 (RFC 7143, 12.1.3). None: refused."""
        def digest(number, password, challenge):
            return hashlib.md5(bytes([number]) + password.encode() + challenge).digest()

        def binary(text):
            return bytes.fromhex(text[2:]) if text[:2].lower() == "0x" else b""

        if "CHAP" in keys.get("AuthMethod", "").split(","):
            return ["AuthMethod=CHAP"]
        if "5" in keys.get("CHAP_A", "").split(","):
            self.challenge = os.urandom(16)
            return ["CHAP_A=5", "CHAP_I=7", "CHAP_C=0x" + self.challenge.hex()]
        if self.challenge is None or "CHAP_R" not in keys:
            return None
        challenge, self.challenge = self.challenge, None
        user, password = args.chap[:2]
        if keys.get("CHAP_N") != user or not hmac.compare_digest(
                binary(keys["CHAP_R"]), digest(7, password, challenge)):
            return None
        if "CHAP_C" in keys and len(args.chap) < 4:
            return None
        self.authenticated = True
        if "CHAP_C" not in keys:
            return []
        proof = digest(int(keys["CHAP_I"], 0), args.chap[3], binary(keys["CHAP_C"]))
        return ["CHAP_N=" + args.chap[2], "CHAP_R=0x" + proof.hex()]

    def login(self, h, data):
        self.cmd = struct.unpack(">I", h[24:28])[0]
        answer = []
        if b"SessionType=Discovery" in data:  # listing the targets is open, as in most NAS
            self.authenticated = True
        if not self.authenticated:
            itt = struct.unpack(">I", h[16:20])[0]
            answer = self.authenticate(dict(item.split("=", 1) for item in data.decode().split("\0") if item))
            if answer is None:
                say("refused")
                self.send(0x23, h[1] & 0x0C, itt, isid=h[8:14] + b"\0\0", tail=b"\2\1")
                raise ConnectionError
            # Only the step that proves the password may leave this stage.
            return self.send(0x23, h[1] & (0x8F if self.authenticated else 0x0C), itt,
                             isid=h[8:14] + b"\0\0", data="".join(a + "\0" for a in answer).encode())
        for item in filter(None, data.decode().split("\0")):
            key, value = item.split("=", 1)
            if key in ("AuthMethod", "HeaderDigest", "DataDigest"):
                answer.append(key + "=None")
            elif key in ("InitialR2T", "ImmediateData", "DataPDUInOrder", "DataSequenceInOrder"):
                answer.append(key + "=Yes")
            elif key == "MaxRecvDataSegmentLength":
                # Each side declares its own limit. Exercise multiple PDUs on
                # both paths even if the initiator can receive a whole MiB.
                self.send_limit = min(int(value), 65536)
                self.recv_limit = 65536
                answer.append(f"{key}={self.recv_limit}")
            elif key == "MaxBurstLength":
                self.burst = min(int(value), 262144)
                answer.append(f"{key}={self.burst}")
            elif key == "FirstBurstLength":
                answer.append(f"{key}={min(int(value), 65536)}")
            elif key in ("DefaultTime2Wait", "DefaultTime2Retain", "MaxOutstandingR2T",
                         "MaxConnections", "ErrorRecoveryLevel"):
                answer.append(f"{key}={value}")
        if b"InitiatorName=" in data:
            answer.append("TargetPortalGroupTag=1")
        full = h[1] & 0x83 == 0x83
        if full:
            say("login " + h[8:14].hex())
            with lock:
                old, sessions[h[8:14]] = sessions.get(h[8:14]), self
            if old and old is not self:  # session reinstatement (RFC 7143, 6.3.5)
                old.replaced = True
                try:
                    old.s.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass
        self.send(0x23, h[1] & 0x8F, struct.unpack(">I", h[16:20])[0],
                  data="".join(a + "\0" for a in answer).encode(),
                  isid=h[8:14] + (b"\0\1" if full else b"\0\0"))

    def request_data(self, itt):
        w = self.pending[itt]
        offset = len(w["data"])
        count = min(w["length"] - offset, self.burst)
        w.update(end=offset + count, datasn=0)
        self.send(0x31, 0x80, itt, ttt=itt, count=False,
                  tail=struct.pack(">III", w["r2tsn"], offset, count))
        w["r2tsn"] += 1

    def data_out(self, h, data):
        itt, ttt = struct.unpack(">II", h[16:24])
        datasn, offset = struct.unpack(">II", h[36:44])
        w = self.pending.get(itt)
        if (w is None or ttt != itt or datasn != w["datasn"] or offset != len(w["data"])
                or not 0 < len(data) <= self.recv_limit or offset + len(data) > w["end"]
                or bool(h[1] & 0x80) != (offset + len(data) == w["end"])):
            raise ConnectionError("invalid Data-Out")
        w["data"].extend(data)
        w["datasn"] += 1
        if len(w["data"]) == w["length"]:
            del self.pending[itt]
            self.finish_write(itt, w["lba"], w["data"], w["fault"], w["generation"])
        elif len(w["data"]) == w["end"]:
            self.request_data(itt)

    def finish_write(self, itt, lba, data, fault, generation):
        if fault == "slow":
            return execute_late(lba, data, generation)
        short = fault == "short" and len(data) >= BLOCK
        if short:
            data = data[:-BLOCK]
        with lock:
            if generation != resets:
                raise ConnectionError("write from before a reset")
            disk[lba * BLOCK:lba * BLOCK + len(data)] = data
        if fault == "late":
            raise ConnectionError
        if short:
            return self.underflow(itt)
        self.send(0x21, 0x80, itt)

    def underflow(self, itt):
        self.send(0x21, 0x82, itt, tail=struct.pack(">III", 0, 0, BLOCK))

    def data_in(self, itt, out, length):
        offset = datasn = 0
        while offset < len(out):
            end = min(offset + self.send_limit, (offset // self.burst + 1) * self.burst, len(out))
            last = end == len(out)
            missing = length - end if last else 0
            flags = 0x80 if last or end % self.burst == 0 else 0
            flags |= int(last) | (2 if missing else 0)
            self.send(0x25, flags, itt, 0, out[offset:end], 0xFFFFFFFF,
                      struct.pack(">III", datasn, offset, missing), count=last)
            offset = end
            datasn += 1

    def command(self, h, data):
        itt, length = struct.unpack(">II", h[16:24])
        self.cmd = struct.unpack(">I", h[24:28])[0] + 1
        cdb, op = h[32:48], h[32]
        lba, blocks = struct.unpack(">QI", cdb[2:14])
        if op in (0x28, 0x2A):
            lba, blocks = struct.unpack(">I", cdb[2:6])[0], struct.unpack(">H", cdb[7:9])[0]
        out = b""
        if op != 0x12 and self.attention != resets:
            self.attention = resets
            sense = bytes([0x70, 0, 6, 0, 0, 0, 0, 10, 0, 0, 0, 0, 0x29, 0]).ljust(18, b"\0")
            return self.send(0x21, 0x80, itt, 2, struct.pack(">H", 18) + sense)
        if op == 0x12 and cdb[1] & 1:
            pages = {0x00: b"\x00\x80\x83", 0x80: b"FAKE0001",
                     0x83: b"\x01\x03\x00\x08" + bytes.fromhex("5000000000000001")}
            if cdb[2] not in pages:
                sense = bytes([0x70, 0, 5, 0, 0, 0, 0, 10, 0, 0, 0, 0, 0x24, 0]).ljust(18, b"\0")
                return self.send(0x21, 0x80, itt, 2, struct.pack(">H", 18) + sense)
            out = bytes([0, cdb[2]]) + struct.pack(">H", len(pages[cdb[2]])) + pages[cdb[2]]
        elif op == 0x12:
            out = bytes([0, 0, 5, 2, 31, 0, 0, 2]) + b"FAKE    TARGET          1.0 "
        elif op == 0x9E:
            out = struct.pack(">QI", BLOCKS - 1, BLOCK).ljust(32, b"\0")
        elif op == 0x25:
            out = struct.pack(">II", BLOCKS - 1, BLOCK)
        elif op == 0xA0:
            out = struct.pack(">IIQ", 8, 0, 0)
        elif op in (0x35, 0x91):
            with lock:
                platter[:] = disk
            say("sync")
        elif op in (0x1A, 0x5A) and cdb[2] & 0x3F in (0x08, 0x3F):
            # Caching page with the write cache on, so that the host sends flushes.
            page = bytes([0x08, 0x12, 0x04]).ljust(20, b"\0")
            out = (bytes([3 + len(page), 0, 0x10, 0]) if op == 0x1A
                   else struct.pack(">H6x", 6 + len(page))) + page
        elif op in (0x88, 0x8A, 0x28, 0x2A):
            reading = op in (0x88, 0x28)
            say(f"{'read' if reading else 'write'} {lba}")
            if blocks * BLOCK != length or lba + blocks > BLOCKS:
                raise ConnectionError("block range or transfer length mismatch")
            fault = fault_for(lba, reading, length)
            if fault == "drop":
                raise ConnectionError
            if fault == "hang":
                return
            if fault == "silent":
                self.silent = True
                return
            if reading:
                out = bytes(disk[lba * BLOCK:(lba + blocks) * BLOCK])
                if fault == "short" and out:
                    out = out[:-BLOCK]
                    if not out:
                        return self.underflow(itt)
            else:
                if len(data) > min(length, self.recv_limit) or itt in self.pending:
                    raise ConnectionError("invalid immediate data")
                if len(data) < length:
                    # A reset on another connection can occur between R2Ts.
                    # A later UNIT ATTENTION must not revive this old write.
                    self.pending[itt] = dict(lba=lba, length=length, data=bytearray(data),
                                             fault=fault, r2tsn=0, generation=self.attention)
                    return self.request_data(itt)
                return self.finish_write(itt, lba, data, fault, self.attention)
            if fault == "late":
                raise ConnectionError
        elif op != 0:
            sense = bytes([0x70, 0, 5, 0, 0, 0, 0, 10, 0, 0, 0, 0, 0x20, 0]).ljust(18, b"\0")
            return self.send(0x21, 0x80, itt, 2, struct.pack(">H", 18) + sense)
        if out and length:
            self.data_in(itt, out[:length], length)
        else:
            self.send(0x21, 0x80, itt)

    def task_management(self, h):
        global resets
        if not h[0] & 0x40:
            self.cmd = struct.unpack(">I", h[24:28])[0] + 1
        supported = h[1] & 0x7F == 5 and not args.refuse_reset
        if supported:
            with lock:
                resets += 1
            self.pending.clear()
            say("reset")
        self.send(0x22, 0x80, struct.unpack(">I", h[16:20])[0], response=0 if supported else 5)

    def serve(self):
        open_sockets.add(self.s)
        try:
            while True:
                h = receive(self.s, 48)
                n = int.from_bytes(h[5:8], "big")
                data = receive(self.s, n + -n % 4)[:n]
                if self.replaced:
                    break
                op = h[0] & 0x3F
                if self.silent:
                    continue
                if op == 0x03:
                    self.login(h, data)
                elif op == 0x01:
                    self.command(h, data)
                elif op == 0x05:
                    self.data_out(h, data)
                elif op == 0x02:
                    self.task_management(h)
                elif op == 0x04:  # SendTargets
                    self.cmd = struct.unpack(">I", h[24:28])[0] + (not h[0] & 0x40)
                    here = "%s:%d,1" % self.s.getsockname()[:2]
                    self.send(0x24, 0x80, struct.unpack(">I", h[16:20])[0], ttt=0xFFFFFFFF, data="".join(
                        f"TargetName={name}\0TargetAddress={here}\0" for name in ("iqn.test:t", "iqn.test:b.last")).encode())
                elif op == 0x00:
                    if not h[0] & 0x40:
                        self.cmd = struct.unpack(">I", h[24:28])[0] + 1
                    self.send(0x20, 0x80, struct.unpack(">I", h[16:20])[0], ttt=0xFFFFFFFF)
        except (ConnectionError, OSError):
            pass
        open_sockets.discard(self.s)
        self.s.close()


def restart(*_):
    with lock:
        disk[:] = platter
        print("restarted", flush=True)
    for s in list(open_sockets):
        try:
            s.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass


if __name__ == "__main__":
    loopback = socket.inet_ntoa(struct.pack("!I", socket.INADDR_LOOPBACK))
    listener = socket.create_server((loopback, args.port))
    if args.volatile:
        signal.signal(signal.SIGUSR1, restart)
    say(f"port {listener.getsockname()[1]}")
    while True:
        connection, _ = listener.accept()
        threading.Thread(target=Connection(connection).serve, daemon=True).start()
