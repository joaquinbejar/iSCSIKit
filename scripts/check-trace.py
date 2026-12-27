#!/usr/bin/env python3
"""Checks an iscsikitd task trace (~/Library/Logs/iSCSIKit/trace-*.log).

Every seq the dext received must show the full chain
  dext Received -> SlotReserved -> NotifyOK -> daemon Callback -> DequeueOK
  -> CompleteRC rc=0x0 -> dext Response -> Completed
with Response and Completed exactly once, or end in an explicitly recorded
failure that closed the task. A task that reached Completed with a step
missing and no recorded failure is a broken trace, not a closed failure.

Exit status 0 only when every task succeeded and nothing was lost.
--allow-failures also accepts recorded, properly closed failures (for fault
injection); it never excuses a broken chain, a STUCK task or a lost event.

The dext's event ring outlives the daemon, so a trace starts with tasks of
earlier daemon runs. Those are counted and skipped.
"""
import argparse, glob, os, re, sys
from collections import Counter, defaultdict

CHAIN = ["dext:Received", "dext:SlotReserved", "dext:NotifyOK", "daemon:Callback",
         "dext:DequeueOK", "daemon:DequeueOK", "daemon:CompleteRC", "dext:Response",
         "dext:Completed"]
# Failed inside UserProcessParallelTask: no slot survives, no Completed.
SYNC_FAIL = {"dext:BufferFailed", "dext:NoClient", "dext:NoSlot", "dext:NotifyNoCallback"}
# Failed later: must still reach Completed.
ASYNC_FAIL = {"dext:DequeueFailed", "dext:DisconnectFailed", "daemon:TransportError"}
# Recorded with seq=0: the dext was asked about a task it does not hold.
NOT_FOUND = {"dext:DequeueNotFound", "dext:ResponseNotFound"}
ONCE = ["dext:Received", "dext:Response", "dext:Completed"]

LINE = re.compile(r"t=(\d+) src=(\w+) ev=(\w+) seq=(\d+)(.*)")
START = re.compile(r"t=(\d+) src=daemon ev=Note daemon started")
LOST = re.compile(r"overwrote (\d+)")
RC = re.compile(r"\brc=0x([0-9a-f]+)")


def problems_of(evs, bad_rc):
    """(problems, failed): what is wrong with one task's events."""
    count = Counter(evs)
    problems = [f"{e} x{count[e]}" for e in ONCE if count[e] > 1]
    if not count["dext:Received"]:
        problems.append("missing dext:Received")
    if SYNC_FAIL & set(evs):
        if count["dext:Completed"]:
            problems.append("failed synchronously and also Completed")
        return problems, True
    if ASYNC_FAIL & set(evs):
        if not count["dext:Completed"]:
            problems.append("missing dext:Completed")
        return problems, True
    if bad_rc:
        problems.append(f"CompleteRC rc=0x{bad_rc}")
    missing = [c for c in CHAIN[1:] if not count[c]]
    if missing:
        problems.append("missing " + ", ".join(missing))
    return problems, False


def check(lines):
    events, first_seen, bad_rc = defaultdict(list), {}, {}
    start, lost, stuck, not_found, seen_dext = None, 0, 0, 0, False
    for line in lines:
        if m := START.search(line):
            start = int(m.group(1))
            continue
        if m := LOST.search(line):
            # Before the first dext event this is history of earlier daemons
            # that had already left the ring, not a loss of this run.
            if seen_dext:
                lost += int(m.group(1))
            continue
        if not (m := LINE.search(line)):
            continue
        t, src, ev, seq, rest = int(m[1]), m[2], m[3], int(m[4]), m[5]
        name = f"{src}:{ev}"
        seen_dext |= src == "dext"
        if name in NOT_FOUND and (start is None or t >= start):
            not_found += 1
        if ev == "STUCK":
            stuck += 1
        if not seq:
            continue
        first_seen[seq] = min(t, first_seen.get(seq, t))
        events[seq].append(name)
        if name == "daemon:CompleteRC" and (rc := RC.search(rest)) and int(rc[1], 16):
            bad_rc[seq] = rc[1]

    earlier = {s for s, t in first_seen.items() if start is not None and t < start}
    complete, failed, broken = 0, 0, []
    for seq in sorted(set(events) - earlier):
        problems, is_failure = problems_of(events[seq], bad_rc.get(seq))
        if problems:
            broken.append((seq, problems))
        elif is_failure:
            failed += 1
        else:
            complete += 1
    return dict(complete=complete, failed=failed, broken=broken, stuck=stuck, lost=lost,
                not_found=not_found, earlier=len(earlier))


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("trace", nargs="?", help="default: newest trace")
    parser.add_argument("--allow-failures", action="store_true",
                        help="accept recorded failures that were properly closed")
    args = parser.parse_args()
    path = args.trace
    if not path:
        traces = glob.glob(os.path.expanduser("~/Library/Logs/iSCSIKit/trace-*.log"))
        if not traces:
            sys.exit("no trace found in ~/Library/Logs/iSCSIKit")
        path = max(traces, key=os.path.getmtime)
    with open(path, errors="replace") as f:
        r = check(f)

    total = r["complete"] + r["failed"] + len(r["broken"])
    print(f"trace: {path}")
    print(f"tasks {total}, full chain {r['complete']}, failed-but-closed {r['failed']}, "
          f"broken {len(r['broken'])}, STUCK {r['stuck']}, not-found {r['not_found']}, "
          f"ring events lost {r['lost']}, from earlier daemons {r['earlier']}")
    # The newest few may still have been in flight when the trace was read.
    for seq, problems in r["broken"][:20]:
        print(f"  seq {seq}: {'; '.join(problems)}")
    if total == 0:
        print("no tasks in this trace: nothing was verified")
    bad = (total == 0 or r["broken"] or r["stuck"] or r["lost"] or r["not_found"]
           or (r["failed"] and not args.allow_failures))
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
