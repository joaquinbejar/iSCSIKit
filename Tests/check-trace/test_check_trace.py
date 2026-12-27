#!/usr/bin/env python3
"""Fixed traces for scripts/check-trace.py: only a clean one may exit 0."""
import os, subprocess, sys, tempfile, unittest

SCRIPT = os.path.join(os.path.dirname(__file__), "../../scripts/check-trace.py")
OK = ["dext Received", "dext SlotReserved", "dext NotifyOK", "daemon Callback",
      "dext DequeueOK", "daemon DequeueOK", "daemon Response", "dext Response",
      "daemon CompleteRC", "dext Completed"]
START = "t=1000 src=daemon ev=Note daemon started"
END = "t=9000 src=daemon ev=Note daemon stopped"
LOG_IN = "t=2700 src=daemon ev=Note target 0: login failed (1): offline"
DELAY = "; next try in 1000 ms"


def task(seq, steps=OK, t=2000, rc="0x0"):
    out = []
    for i, step in enumerate(steps):
        src, ev = step.split()
        extra = f" rc={rc}" if ev == "CompleteRC" and rc is not None else ""
        out.append(f"t={t + i} src={src} ev={ev} seq={seq} task=7{extra}")
    return out


def without(*drop):
    return [s for s in OK if s not in drop]


class CheckTrace(unittest.TestCase):
    def run_on(self, lines, *flags, end=True):
        lines = [*lines, END] if end else lines
        with tempfile.NamedTemporaryFile("w", suffix=".log") as f:
            f.write("\n".join(lines) + "\n")
            f.flush()
            p = subprocess.run([sys.executable, SCRIPT, *flags, f.name],
                               capture_output=True, text=True)
        self.assertEqual(p.stderr, "")
        return p.returncode, p.stdout

    def assert_bad(self, lines, text, *flags):
        code, out = self.run_on(lines, *flags)
        self.assertEqual(code, 1, out)
        self.assertIn(text, out)

    def test_clean(self):
        code, out = self.run_on([START, *task(1), *task(2)])
        self.assertEqual(code, 0, out)
        self.assertIn("full chain 2", out)

    def test_legacy_login_note_and_only_its_own_continuation(self):
        lines = [START, *task(1)]
        self.assertEqual(self.run_on([*lines, LOG_IN, DELAY])[0], 0)
        for extra in ([DELAY], [LOG_IN, DELAY, DELAY], [LOG_IN, DELAY + " bad"],
                      [LOG_IN, END, DELAY], [START], [END, *task(2)]):
            self.assertEqual(self.run_on([*lines, *extra])[0], 1)

    def test_every_missing_step_fails_even_if_completed(self):
        for step in OK:
            name = step.replace(" ", ":")
            with self.subTest(step):
                self.assert_bad([START, *task(1, without(step))], f"missing {name}",
                                "--allow-failures")

    def test_double_completion(self):
        self.assert_bad([START, *task(1, OK + ["dext Completed"])], "dext:Completed x2",
                        "--allow-failures")

    def test_complete_call_failed(self):
        self.assert_bad([START, *task(1, rc="0xe00002f0")], "rc=0xe00002f0")

    def test_stuck(self):
        self.assert_bad([START, *task(1, OK + ["daemon STUCK"])], "STUCK 1", "--allow-failures")

    def test_lost_events(self):
        note = "t=2500 src=daemon ev=Note dext ring overwrote 12 events (total lost 12)"
        self.assert_bad([START, *task(1), note], "lost 12", "--allow-failures")

    def test_not_found(self):
        self.assert_bad([START, *task(1), "t=2500 src=dext ev=ResponseNotFound seq=0 task=7"],
                        "not-found 1", "--allow-failures")

    def test_empty(self):
        self.assert_bad([START], "nothing was verified")

    def test_recorded_failures_need_the_flag(self):
        for steps in (["dext Received", "dext NoSlot", "dext Completed"],
                      OK[:6] + ["dext DeadlineExpired", "dext ClientFenced", "dext Completed"],
                      ["dext Received", "dext SlotReserved", "dext DisconnectFailed",
                       "dext Completed"],
                      OK + ["daemon TransportError"]):
            with self.subTest(steps):
                lines = [START, *task(1, steps)]
                self.assert_bad(lines, "failed-but-closed 1")
                self.assertEqual(self.run_on(lines, "--allow-failures")[0], 0)

    def test_failure_never_closed(self):
        for step in ("dext DequeueFailed", "dext NoClient", "dext DeadlineExpired"):
            with self.subTest(step):
                self.assert_bad([START, *task(1, ["dext Received", step])],
                                "missing dext:Completed", "--allow-failures")

    def test_pending_at_shutdown_must_be_closed_by_the_driver(self):
        prefix = [START, *task(1, OK[:4] + ["daemon StopPending"])]
        closed = "t=2500 src=dext ev=Completed seq=1 task=7 code=0x4 value=0 extra=1"
        self.assert_bad([*prefix, closed], "failed-but-closed 1")
        self.assertEqual(self.run_on([*prefix, closed], "--allow-failures")[0], 0)
        for extra in ([], [closed.replace("0x4", "0x0")],
                      [closed.replace("extra=1", "extra=2")],
                      ["t=2200 src=dext ev=DequeueOK seq=1 task=7", closed]):
            self.assert_bad([*prefix, *extra], "invalid pending task", "--allow-failures")

    def test_earlier_daemon_history_is_skipped(self):
        history = "t=999 src=daemon ev=Note dext ring overwrote 900 events (total lost 900)"
        code, out = self.run_on([history, *task(1, without("daemon Callback"), t=100), START,
                                 *task(2)])
        self.assertEqual(code, 0, out)
        self.assertIn("from earlier daemons 1", out)

    def test_expired_callbacks_in_the_ring_belong_to_their_own_run(self):
        stale = "t=999 src=dext ev=DequeueNotFound seq=0 task=7 code=0xe00002f0 value=1 extra=0"
        for lines in ([stale, START, *task(2)], [START, stale, *task(2)]):
            code, out = self.run_on(lines)
            self.assertEqual(code, 0, out)
            self.assertIn("not-found 0", out)
        current = stale.replace("t=999 ", "t=1001 ")
        self.assert_bad([stale, START, current, *task(2)], "not-found 1", "--allow-failures")

    def test_loss_before_the_first_event_of_this_run_counts(self):
        note = "t=1001 src=daemon ev=Note dext ring overwrote 9 events (total lost 9)"
        self.assert_bad([START, note, *task(1)], "lost 9", "--allow-failures")

    def test_duplicate_of_any_step(self):
        for step in OK:
            with self.subTest(step):
                self.assert_bad([START, *task(1, OK + [step])], step.replace(" ", ":") + " x2",
                                "--allow-failures")

    def test_completion_without_a_valid_result(self):
        for rc in (None, "", "0x", "ok", "0xzz", "0x0zz"):
            with self.subTest(rc):
                self.assert_bad([START, *task(1, rc=rc)], "without a valid rc", "--allow-failures")

    def test_impossible_order(self):
        for a, b in (("dext Received", "dext Completed"), ("daemon DequeueOK", "daemon Response"),
                     ("daemon Response", "dext Response"), ("daemon Callback", "dext DequeueOK")):
            with self.subTest((a, b)):
                steps = [{a: b, b: a}.get(s, s) for s in OK]
                self.assert_bad([START, *task(1, steps)], " before ", "--allow-failures")

    def test_possible_races_are_not_errors(self):
        steps = [s for s in OK if s != "dext NotifyOK"]
        steps.insert(steps.index("daemon DequeueOK") + 1, "dext NotifyOK")
        steps.remove("dext Completed")
        steps.insert(steps.index("daemon CompleteRC"), "dext Completed")
        code, out = self.run_on([START, *task(1, steps)])
        self.assertEqual(code, 0, out)

    def test_capture_without_its_ends(self):
        code, out = self.run_on([START, *task(1)], end=False)
        self.assertEqual(code, 1)
        self.assertIn("no end mark", out)
        self.assertEqual(self.run_on([START, *task(1)], "--no-end", end=False)[0], 0)
        self.assert_bad(task(1), "no start mark", "--no-end", "--allow-failures")

    def test_damaged_lines(self):
        for line in ("t=2500 src=dext ev=Comp", "garbage",
                     "t=2500 src=daemon ev=Note ReadEvents failed: x"):
            with self.subTest(line):
                self.assert_bad([START, *task(1), line], "damaged 1", "--allow-failures")

    def test_refused_task_has_no_completion(self):
        refused = ["dext Received", "dext TargetRefused"]
        self.assert_bad([START, *task(1, refused)], "failed-but-closed 1")
        self.assertEqual(self.run_on([START, *task(1, refused)], "--allow-failures")[0], 0)
        self.assert_bad([START, *task(1, refused + ["dext Completed"])], "also completed",
                        "--allow-failures")

    def test_alarms_and_aborts(self):
        for ev in ("TimerFailed", "TargetStuck"):
            self.assert_bad([START, *task(1), f"t=2500 src=dext ev={ev} seq=0 task=0"], "alarms 1",
                            "--allow-failures")
        abort = [START, *task(1), "t=2500 src=dext ev=TaskManagement seq=0 task=0"]
        self.assert_bad(abort, "aborts 1")
        self.assertEqual(self.run_on(abort, "--allow-failures")[0], 0)


class DextLifetimes(unittest.TestCase):
    received = "t=1200 src=dext ev=Received seq=1 task=7 code=0x1 value=1048576 extra=0"
    dequeued = "t=1250 src=dext ev=DequeueOK seq=1 task=7 code=0x0 value=1048648 extra=0"
    command = 't=1300 src=daemon ev=Command seq=1 task=7 cdb="WRITE(10) lba 80 blocks 2048"'
    response = "t=1350 src=dext ev=Response seq=1 task=7 code=0x0 value=1048576 extra=0"
    completed = "t=1400 src=dext ev=Completed seq=1 task=7 code=0x0 value=1048576 extra=2"
    successful = [START, received, dequeued, command, response, completed]
    restart = START.replace("1000", "1500")

    def run_logs(self, *files):
        script = os.path.join(os.path.dirname(SCRIPT), "check-dext-lifetimes.py")
        with tempfile.TemporaryDirectory() as directory:
            paths = [os.path.join(directory, str(i)) for i in range(len(files))]
            for path, lines in zip(paths, files):
                with open(path, "w") as f:
                    f.write("\n".join(lines) + "\n")
            p = subprocess.run([sys.executable, script, *paths], capture_output=True, text=True)
            self.assertEqual(p.stderr, "")
            return p.returncode, p.stdout

    def test_completion_recovered_from_ring_after_kill(self):
        code, out = self.run_logs([START, self.received, self.dequeued, self.command,
                                   "t=1399 src=daemon ev=Note session lost\n"],
                                  [self.received, self.dequeued, self.response, self.completed, self.restart, END])
        self.assertEqual(code, 0, out)
        self.assertIn("received 1, completed 1", out)
        self.assertIn("WRITE successful 1, max bytes 1048576, 1 MiB 1", out)

    def test_only_a_login_diagnostic_can_continue_on_another_line(self):
        base = self.successful
        self.assertEqual(self.run_logs([*base, LOG_IN, DELAY, END])[0], 0)
        for extra in ([DELAY], [LOG_IN, DELAY, DELAY], [LOG_IN, DELAY + " bad"]):
            self.assertEqual(self.run_logs([*base, *extra, END])[0], 1)

    def test_replay_does_not_hide_duplicates_or_missing_data(self):
        first = self.successful
        for line in (self.completed, self.completed.replace("1400", "1401"), self.command,
                     self.received.replace("seq=1", "seq=3"), self.completed.replace("task=7", "task=8")):
            with self.subTest(line=line):
                code, out = self.run_logs(first, [self.received, self.completed, line, self.restart, END])
                self.assertEqual(code, 1, out)
        for log in (first[:-1] + [END], first,
                    [*first[:-2], self.response.replace("1048576", "16384"),
                     self.completed.replace("1048576", "16384"), END],
                    [*first[:3], self.command.replace("2048", "32"), *first[4:], END],
                    [*first, self.completed.replace("Completed", "TargetRefused"), END],
                    [*first, self.restart, END],
                    [*first, "t=1500 src=daemon ev=Note dext ring overwrote 5 events", END]):
            with self.subTest(log=log):
                self.assertEqual(self.run_logs(log)[0], 1)

    def test_delivery_is_unique_across_daemons(self):
        first = [START, self.received, END.replace("9000", "1210")]
        second = [self.received, START.replace("1000", "1225"), *self.successful[2:], END]
        self.assertEqual(self.run_logs(first, second)[0], 0)
        for event in (self.dequeued, self.response):
            self.assertEqual(self.run_logs([*self.successful, event, END])[0], 1)
            self.assertEqual(self.run_logs([x for x in self.successful if x != event] + [END])[0], 1)
        for changed in (self.dequeued.replace("1250", "1251"), self.response.replace("1350", "1351")):
            self.assertEqual(self.run_logs(self.successful, [changed, self.restart, END])[0], 1)

    def test_late_callback_requires_the_same_expired_task(self):
        expiry = "t=1350 src=dext ev=DeadlineExpired seq=1 task=7 code=0x0 value=70 extra=0"
        failed = self.completed.replace("code=0x0 value=1048576 extra=2", "code=0xff value=0 extra=1")
        late = "t=1600 src=dext ev=DequeueNotFound seq=0 task=7 code=0xe00002f0 value=1 extra=0"
        first = [START, self.received, expiry, failed, END]
        self.assertEqual(self.run_logs(first, [self.restart, late, END])[0], 0)
        for invalid in (late.replace("task=7", "task=1"), late.replace("1600", "1290"),
                        late.replace("value=1", "value=2")):
            self.assertEqual(self.run_logs(first, [self.restart, invalid, END])[0], 1)
        self.assertEqual(self.run_logs([*self.successful, late, END])[0], 1)

    def test_read_failure_and_refusal_are_distinct_terminal_paths(self):
        receive = self.received.replace("code=0x1", "code=0x2")
        command = self.command.replace("WRITE", "READ")
        failed = self.completed.replace("code=0x0 value=1048576 extra=2", "code=0xff value=0 extra=1")
        refused = self.completed.replace("Completed", "TargetRefused").replace("seq=1", "seq=2")
        code, out = self.run_logs([START, receive, self.dequeued.replace("1048648", "72"), command, failed,
                                   receive.replace("seq=1", "seq=2"), refused, END])
        self.assertEqual(code, 0, out)
        self.assertIn("received 2, completed 1, refused 1, failed READ/WRITE 1", out)


if __name__ == "__main__":
    unittest.main()
