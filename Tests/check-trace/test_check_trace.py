#!/usr/bin/env python3
"""Fixed traces for scripts/check-trace.py: only a clean one may exit 0."""
import os, subprocess, sys, tempfile, unittest

SCRIPT = os.path.join(os.path.dirname(__file__), "../../scripts/check-trace.py")
OK = ["dext Received", "dext SlotReserved", "dext NotifyOK", "daemon Callback",
      "dext DequeueOK", "daemon DequeueOK", "daemon Response", "dext Response",
      "daemon CompleteRC", "dext Completed"]
START = "t=1000 src=daemon ev=Note daemon started"
END = "t=9000 src=daemon ev=Note daemon stopped"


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


if __name__ == "__main__":
    unittest.main()
