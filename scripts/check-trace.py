#!/usr/bin/env python3
"""Checks an iscsikitd task trace (~/Library/Logs/iSCSIKit/trace-*.log).

Every seq the dext received must show the full chain, each step exactly once
and in a possible order:
  dext Received -> SlotReserved -> NotifyOK -> daemon Callback -> dext DequeueOK
  -> daemon DequeueOK -> Response -> CompleteRC rc=0x0 -> dext Response
  -> Completed
or end in an explicitly recorded failure that closed the task. A task that
reached Completed with a step missing and no recorded failure is a broken trace,
not a closed failure.

Exit status 0 only when every task succeeded, nothing was lost, and the trace
runs from the start of the daemon to its orderly end.
--allow-failures also accepts recorded, properly closed failures (for fault
injection); it never excuses a broken chain, a STUCK task or a lost event.
--no-end accepts a trace without its end, of a daemon that is running or was
killed. What such a trace does not show was not verified.

The dext's event ring outlives the daemon, so a trace starts with tasks of
earlier daemon runs, before the "daemon started" mark. Those are counted and
skipped.
"""
import argparse, glob, os, re, sys
from collections import Counter, defaultdict
from trace_records import records

CHAIN = ["dext:Received", "dext:SlotReserved", "dext:NotifyOK", "daemon:Callback",
         "dext:DequeueOK", "daemon:DequeueOK", "daemon:Response", "daemon:CompleteRC",
         "dext:Response", "dext:Completed"]
# Failed, and must still reach Completed.
FAIL = {"dext:BufferFailed", "dext:NoClient", "dext:NoSlot",
        "dext:DequeueFailed", "dext:DisconnectFailed", "dext:DeadlineExpired",
        "dext:DeadlineLatched", "dext:ClientFenced", "daemon:TransportError"}
# Failed at once: the kernel ends the task itself, so there is no Completed.
REFUSED = "dext:TargetRefused"
# What must not happen before what. Both sides stamp with the same clock. Only
# pairs that are really ordered: the dext records NotifyOK and Completed after
# the call returns, when the other side may already have gone on.
ORDER = [("dext:Received", "dext:SlotReserved"), ("dext:SlotReserved", "dext:NotifyOK"),
         ("dext:SlotReserved", "daemon:Callback"), ("daemon:Callback", "dext:DequeueOK"),
         ("dext:DequeueOK", "daemon:DequeueOK"), ("daemon:DequeueOK", "daemon:Response"),
         ("daemon:Response", "dext:Response"), ("dext:Response", "daemon:CompleteRC"),
         ("dext:Response", "dext:Completed"), ("dext:Received", "dext:Completed")]
# Recorded with seq=0: the dext was asked about a task it does not hold.
NOT_FOUND = {"dext:DequeueNotFound", "dext:ResponseNotFound"}
# Never acceptable, and not tied to a task.
ALARMS = {"dext:TimerFailed", "dext:TargetStuck"}

LINE = re.compile(r"^t=(\d+) src=(dext|daemon) ev=(\w+) seq=(\d+) task=\d+(?= |$)(.*)$")
NOTE = re.compile(r"^t=(\d+) src=daemon ev=Note (.*)$")
LOST = re.compile(r"overwrote (\d+)")
RC = re.compile(r" rc=0x([0-9a-f]+)(?= |$)")


def problems_of(evs):
    """(problems, failed): what is wrong with one task's events, (name, t, rest)."""
    count = Counter(name for name, _, _ in evs)
    when = {}
    for name, t, _ in evs:
        when.setdefault(name, t)
    problems = [f"{e} x{count[e]}" for e in CHAIN if count[e] > 1]
    problems += [f"{b} before {a}" for a, b in ORDER if a in when and b in when and when[b] < when[a]]
    problems += [f"unknown event {e}" for e in count if ":Unknown" in e]
    if not count["dext:Received"]:
        problems.append("missing dext:Received")
    if count["daemon:StopPending"]:
        # Admission closed after unmount. The dext still owns the pending
        # task and its target drain ends it with DEVICE NOT PRESENT.
        if (count["daemon:StopPending"] != 1
                or any(count[step] != 1 for step in CHAIN[:4])
                or any(count[step] for step in CHAIN[4:-1])
                or count[REFUSED]
                or not any(name == "dext:Completed" and rest == " code=0x4 value=0 extra=1"
                           for name, _, rest in evs)):
            problems.append("invalid pending task at shutdown")
        return problems, True
    if count[REFUSED]:
        if count["dext:Completed"]:
            problems.append("refused and also completed")
        return problems, True
    if FAIL & set(count):
        if not count["dext:Completed"]:
            problems.append("missing dext:Completed")
        return problems, True
    for name, _, rest in evs:
        if name == "daemon:CompleteRC":
            rc = RC.search(rest)
            if not rc:
                problems.append("CompleteRC without a valid rc")
            elif int(rc[1], 16):
                problems.append(f"CompleteRC rc=0x{rc[1]}")
    missing = [c for c in CHAIN[1:] if not count[c]]
    if missing:
        problems.append("missing " + ", ".join(missing))
    return problems, False


def check(lines):
    events, first_seen = defaultdict(list), {}
    start, ended = None, False
    lost = stuck = not_found = damaged = alarms = aborts = 0
    for _, line in records(lines):
        complete_line, line = line.endswith("\n"), line.rstrip("\n")
        if ended or not complete_line:
            damaged += 1
            continue
        if m := NOTE.match(line):
            text = m[2]
            if text == "daemon started":
                if start is not None:
                    damaged += 1
                    continue
                # The initial ring dump includes callbacks from earlier daemons.
                # Events with seq=0 cannot be filtered by first_seen below.
                start = int(m[1])
                lost = stuck = not_found = damaged = alarms = aborts = 0
            elif text == "daemon stopped":
                ended = complete_line
            elif n := LOST.search(text):
                lost += int(n[1])
            elif text.startswith("ReadEvents failed"):
                damaged += 1
            continue
        if not (m := LINE.match(line)):
            damaged += 1
            continue
        t, name, seq, rest = int(m[1]), f"{m[2]}:{m[3]}", int(m[4]), m[5]
        if start is None or t >= start:
            not_found += name in NOT_FOUND
            alarms += name in ALARMS
            aborts += name == "dext:TaskManagement"
            stuck += name == "daemon:STUCK"
        if seq:
            first_seen[seq] = min(t, first_seen.get(seq, t))
            events[seq].append((name, t, rest))

    earlier = {s for s, t in first_seen.items() if start is not None and t < start}
    complete, failed, broken = 0, 0, []
    for seq in sorted(set(events) - earlier):
        problems, is_failure = problems_of(events[seq])
        if problems:
            broken.append((seq, problems))
        elif is_failure:
            failed += 1
        else:
            complete += 1
    return dict(complete=complete, failed=failed, broken=broken, stuck=stuck, lost=lost,
                not_found=not_found, earlier=len(earlier), damaged=damaged, alarms=alarms,
                aborts=aborts, started=start is not None, ended=ended)


def main():
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("trace", nargs="?", help="default: newest trace")
    parser.add_argument("--allow-failures", action="store_true",
                        help="accept recorded failures that were properly closed")
    parser.add_argument("--no-end", action="store_true",
                        help="accept a trace whose daemon has not stopped in order")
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
          f"ring events lost {r['lost']}, damaged {r['damaged']}, alarms {r['alarms']}, "
          f"aborts {r['aborts']}, from earlier daemons {r['earlier']}")
    # The newest few may still have been in flight when the trace was read.
    for seq, problems in r["broken"][:20]:
        print(f"  seq {seq}: {'; '.join(problems)}")
    if total == 0:
        print("no tasks in this trace: nothing was verified")
    if not r["started"]:
        print("no start mark: the beginning of the trace is missing")
    if not r["ended"]:
        print("no end mark: what happened after the last line is not known")
    bad = (total == 0 or r["broken"] or r["stuck"] or r["lost"] or r["not_found"]
           or r["damaged"] or r["alarms"] or not r["started"]
           or (not r["ended"] and not args.no_end)
           or ((r["failed"] or r["aborts"]) and not args.allow_failures))
    sys.exit(1 if bad else 0)


if __name__ == "__main__":
    main()
