#!/usr/bin/env python3
"""A tiny in-memory iSCSI target on 127.0.0.1, for the daemon's session tests.

Prints one line per event: "port N", "login ISID", "read LBA", "write LBA".
Touching these blocks misbehaves, once each:
  1000  drops the connection without answering
  1001  never answers
  1002  the connection goes silent, pings included
  1003  executes, then drops the connection without answering
"""
import socket, struct, threading

BLOCK, BLOCKS = 512, 4096
disk = bytearray(BLOCK * BLOCKS)
used, lock = set(), threading.Lock()


def say(text):
    with lock:
        print(text, flush=True)


def once(lba):
    with lock:
        if lba in range(1000, 1004) and lba not in used:
            used.add(lba)
            return lba
    return 0


def receive(s, n):
    data = b""
    while len(data) < n:
        part = s.recv(n - len(data))
        if not part:
            raise ConnectionError
        data += part
    return data


class Connection:
    def __init__(self, s):
        self.s, self.stat, self.cmd, self.silent = s, 1, 0, False

    def send(self, opcode, flags, itt, status=0, data=b"", ttt=0, tail=b"", isid=b"\0" * 8, count=True):
        h = struct.pack(">BBBB", opcode, flags, 0, status) + struct.pack(">I", len(data)) + isid
        h += struct.pack(">IIIII", itt, ttt, self.stat, self.cmd, self.cmd + 64) + tail.ljust(12, b"\0")
        if count:
            self.stat += 1
        self.s.sendall(h + data + b"\0" * (-len(data) % 4))

    def login(self, h, data):
        self.cmd = struct.unpack(">I", h[24:28])[0]
        answer = []
        for item in filter(None, data.decode().split("\0")):
            key, value = item.split("=", 1)
            if key in ("AuthMethod", "HeaderDigest", "DataDigest"):
                answer.append(key + "=None")
            elif key in ("InitialR2T", "ImmediateData", "DataPDUInOrder", "DataSequenceInOrder"):
                answer.append(key + "=Yes")
            elif key in ("MaxBurstLength", "FirstBurstLength", "MaxRecvDataSegmentLength",
                         "DefaultTime2Wait", "DefaultTime2Retain", "MaxOutstandingR2T",
                         "MaxConnections", "ErrorRecoveryLevel"):
                answer.append(f"{key}={value}")
        full = h[1] & 0x83 == 0x83
        if full:
            say("login " + h[8:14].hex())
        self.send(0x23, h[1] & 0x8F, struct.unpack(">I", h[16:20])[0],
                  data="".join(a + "\0" for a in answer).encode(),
                  isid=h[8:14] + (b"\0\1" if full else b"\0\0"))

    def command(self, h, data):
        itt, length = struct.unpack(">II", h[16:24])
        self.cmd = struct.unpack(">I", h[24:28])[0] + 1
        cdb, op = h[32:48], h[32]
        lba, blocks = struct.unpack(">QI", cdb[2:14])
        out = b""
        if op == 0x12:
            out = bytes([0, 0, 5, 2, 31, 0, 0, 2]) + b"FAKE    TARGET          1.0 "
        elif op == 0x9E:
            out = struct.pack(">QI", BLOCKS - 1, BLOCK).ljust(32, b"\0")
        elif op in (0x88, 0x8A):
            say(f"{'read' if op == 0x88 else 'write'} {lba}")
            fault = once(lba)
            if fault == 1000:
                raise ConnectionError
            if fault == 1001:
                return
            if fault == 1002:
                self.silent = True
                return
            if op == 0x88:
                out = bytes(disk[lba * BLOCK:(lba + blocks) * BLOCK])
            else:
                disk[lba * BLOCK:lba * BLOCK + len(data)] = data
            if fault == 1003:
                raise ConnectionError
        elif op != 0:
            sense = bytes([0x70, 0, 5, 0, 0, 0, 0, 10, 0, 0, 0, 0, 0x20, 0]).ljust(18, b"\0")
            return self.send(0x21, 0x80, itt, 2, struct.pack(">H", 18) + sense)
        if out:
            out = out[:length]
            missing = length - len(out)
            self.send(0x25, 0x81 | (2 if missing else 0), itt, 0, out, 0xFFFFFFFF,
                      struct.pack(">III", 0, 0, missing))
        else:
            self.send(0x21, 0x80, itt)

    def serve(self):
        try:
            while True:
                h = receive(self.s, 48)
                n = int.from_bytes(h[5:8], "big")
                data = receive(self.s, n + -n % 4)[:n]
                op = h[0] & 0x3F
                if self.silent:
                    continue
                if op == 0x03:
                    self.login(h, data)
                elif op == 0x01:
                    self.command(h, data)
                elif op == 0x00:
                    if not h[0] & 0x40:
                        self.cmd = struct.unpack(">I", h[24:28])[0] + 1
                    self.send(0x20, 0x80, struct.unpack(">I", h[16:20])[0], ttt=0xFFFFFFFF)
        except (ConnectionError, OSError):
            pass
        self.s.close()


listener = socket.create_server(("127.0.0.1", 0))
say(f"port {listener.getsockname()[1]}")
while True:
    connection, _ = listener.accept()
    threading.Thread(target=Connection(connection).serve, daemon=True).start()
