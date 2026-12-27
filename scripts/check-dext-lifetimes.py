#!/usr/bin/env python3
"""Check dext task lifetimes across daemon restarts on one controller.

Supply full trace files in chronological order, from the first daemon to
the last. The last daemon must stop cleanly. The dext ring can recover a
completion missing from a killed daemon's log. Only identical dext records
in different files are replayed history. A repeated event within one file
is a duplicate, even if the timestamps match.

Checks one receipt, at most one dequeue and response, and one terminal
event per sequence. A target answer must match the dext's completion.
An unmatched callback is an error unless the same task had expired.
For traced READ and WRITE commands, also compare the CDB, requested length
and successful completion. Use check-trace.py separately for the daemon
steps in each uninterrupted run. Neither check proves storage durability.
"""
import argparse
from collections import Counter
import re
import sys
from trace_records import records

EVENT = re.compile(r"t=(\d+) src=dext ev=(\w+) "
                   r"seq=(\d+) task=(\d+) code=(0x[0-9a-f]+) value=(\d+) extra=(\d+)")
COMMAND = re.compile(r't=(\d+) src=daemon ev=Command seq=(\d+) task=(\d+) '
                     r'cdb="(READ|WRITE)\(\d+\) lba \d+ blocks (\d+)"')
START = re.compile(r"t=(\d+) src=daemon ev=Note daemon started")
END = re.compile(r"t=\d+ src=daemon ev=Note daemon stopped")


def check(paths, block_size):
    seen, terminal, commands = {}, {}, {}
    dequeued, responses, expired, late = {}, {}, {}, set()
    buckets = {"Received": seen, "Completed": terminal, "TargetRefused": terminal,
               "DequeueOK": dequeued, "Response": responses, "DeadlineExpired": expired}
    errors = []
    previous_start, end = None, False
    for path in paths:
        start, end = None, False
        local = set()
        with open(path, errors="replace") as stream:
            for line_no, line in records(stream):
                if end or not line.endswith("\n") or not line.startswith("t="):
                    errors.append(f"{path}:{line_no} damaged or misplaced record")
                line = line.rstrip("\n")
                if " src=daemon ev=Note " in line:
                    if m := START.fullmatch(line):
                        stamp = int(m[1])
                        if start is not None or (previous_start is not None and stamp <= previous_start):
                            errors.append(f"{path} duplicate or out of order start")
                        start = previous_start = stamp
                    elif END.fullmatch(line):
                        if start is None:
                            errors.append(f"{path} end before start")
                        end = True
                    elif start is not None and ("overwrote" in line or "ReadEvents failed" in line):
                        errors.append(f"{path}:{line_no} lost events")
                elif m := EVENT.fullmatch(line):
                    stamp, kind, seq, task, code, count, extra = m.groups()
                    if kind in ("TimerFailed", "TargetStuck") or kind.startswith("Unknown"):
                        errors.append(f"{path}:{line_no} dext alarm {kind}")
                    if kind in ("DequeueNotFound", "ResponseNotFound"):
                        key = (kind, int(count), int(task), int(stamp))
                        if int(seq) or key in local:
                            errors.append(f"{path}:{line_no} invalid or repeated {kind}")
                        local.add(key)
                        late.add(key)
                    if kind not in buckets:
                        continue
                    seq = int(seq)
                    bucket = buckets[kind]
                    event = (kind, int(stamp), int(task), int(code, 16), int(count), int(extra))
                    if seq in bucket and (bucket[seq] != event or (kind, seq) in local):
                        errors.append(f"seq {seq} duplicate or conflicting {kind}")
                    local.add((kind, seq))
                    bucket[seq] = event
                elif m := COMMAND.fullmatch(line):
                    stamp, seq, task, op, blocks = m.groups()
                    if int(seq) in commands:
                        errors.append(f"seq {seq} duplicate command")
                    commands[int(seq)] = (int(stamp), int(task), op, int(blocks) * block_size)
                elif " src=dext ev=" in line or " src=daemon ev=STUCK " in line:
                    errors.append(f"{path}:{line_no} invalid dext event or alarm")
                elif ' src=daemon ev=Command ' in line and ('cdb="READ(' in line or 'cdb="WRITE(' in line):
                    errors.append(f"{path}:{line_no} malformed read or write command")
        if start is None:
            errors.append(f"{path} missing start")
    if not end:
        errors.append("last trace missing end")
    if not seen:
        errors.append("no tasks")
    else:
        numbers = sorted(seen)
        if numbers[0] != 1:
            errors.append(f"missing prefix before seq {numbers[0]}")
        for a, b in zip(numbers, numbers[1:]):
            if b != a + 1:
                errors.append(f"sequence gap after {a}")
    for seq in (terminal.keys() | commands.keys() | dequeued.keys() | responses.keys() | expired.keys()) - seen.keys():
        errors.append(f"seq {seq} missing receipt")
    for kind, seq, task, stamp in late:
        expiry = expired.get(seq)
        if not expiry or expiry[2] != task or expiry[1] > stamp:
            errors.append(f"seq {seq} unexplained {kind}")
    totals, sizes = Counter(), {"READ": Counter(), "WRITE": Counter()}
    for seq, (_, issued, task, direction, requested, _) in seen.items():
        if seq not in terminal:
            errors.append(f"seq {seq} missing terminal event")
            continue
        kind, finished, owner, status, transferred, response = terminal[seq]
        totals[kind] += 1
        if task != owner or finished < issued:
            errors.append(f"seq {seq} wrong task or completion time")
        previous = issued
        for bucket in (dequeued, expired, responses):
            if seq in bucket:
                event, stamp, event_task, _, _, _ = bucket[seq]
                if event_task != task or not previous <= stamp <= finished or kind == "TargetRefused":
                    errors.append(f"seq {seq} wrong task or time for {event}")
                previous = stamp
        if seq in responses and (seq not in dequeued or seq in expired):
            errors.append(f"seq {seq} invalid response after expiry or without dequeue")
        if kind == "Completed" and response == 2:
            if seq not in responses or responses[seq][3:] != (status, transferred, 0):
                errors.append(f"seq {seq} no matching target answer")
            if transferred > requested:
                errors.append(f"seq {seq} transferred more bytes than requested")
        if seq in commands:
            stamp, command_task, op, length = commands[seq]
            if seq not in dequeued or not dequeued[seq][1] <= stamp <= responses.get(seq, terminal[seq])[1]:
                errors.append(f"seq {seq} command outside dequeue and response")
            if (task != command_task or requested != length or kind != "Completed"
                    or direction != (1 if op == "WRITE" else 2)):
                errors.append(f"seq {seq} command mismatch")
            if status == 0 and response == 2:
                if transferred != length:
                    errors.append(f"seq {seq} byte count mismatch")
                sizes[op][length] += 1
            else:
                totals["failed_io"] += 1
    print(f"received {len(seen)}, completed {totals['Completed']}, refused {totals['TargetRefused']}, "
          f"failed READ/WRITE {totals['failed_io']}, errors {len(errors)}")
    print(f"dequeued {len(dequeued)}, answered {len(responses)}, expired {len(expired)}, "
          f"late callbacks {len(late)}")
    for op, counts in sizes.items():
        print(f"{op} successful {sum(counts.values())}, max bytes {max(counts, default=0)}, "
              f"1 MiB {counts[1 << 20]}")
    for error in errors[:20]:
        print(error)
    return bool(errors)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--block-size", type=int, default=512)
    parser.add_argument("traces", nargs="+")
    args = parser.parse_args()
    if args.block_size <= 0:
        parser.error("block size must be positive")
    sys.exit(check(args.traces, args.block_size))
