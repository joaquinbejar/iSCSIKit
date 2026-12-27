#!/usr/bin/env python3
"""Fixed traces for scripts/check-trace.py: only a clean one may exit 0."""
import os, subprocess, sys, tempfile, unittest

SCRIPT = os.path.join(os.path.dirname(__file__), "../../scripts/check-trace.py")
OK = ["dext Received", "dext SlotReserved", "dext NotifyOK", "daemon Callback",
      "dext DequeueOK", "daemon DequeueOK", "daemon Response", "daemon CompleteRC",
      "dext Response", "dext Completed"]
START = "t=1000 src=daemon ev=Note daemon started"


def task(seq, steps=OK, t=2000, rc="0x0"):
    out = []
    for i, step in enumerate(steps):
        src, ev = step.split()
        extra = f" rc={rc}" if ev == "CompleteRC" else ""
        out.append(f"t={t + i} src={src} ev={ev} seq={seq} task=7{extra}")
    return out


def without(*drop):
    return [s for s in OK if s not in drop]


class CheckTrace(unittest.TestCase):
    def run_on(self, lines, *flags):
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
            if step == "daemon Response":  # absent for writes rejected locally
                continue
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
        history = "t=1001 src=daemon ev=Note dext ring overwrote 900 events (total lost 900)"
        code, out = self.run_on([START, history, *task(1, without("daemon Callback"), t=100),
                                 *task(2)])
        self.assertEqual(code, 0, out)
        self.assertIn("from earlier daemons 1", out)


if __name__ == "__main__":
    unittest.main()
