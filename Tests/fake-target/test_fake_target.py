"""Exercise the target state machine without opening a socket."""
import struct
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

import fake_target as target


class TargetTests(unittest.TestCase):
    def test_short_io_reports_one_block_missing(self):
        for blocks in (1, 2):
            for op in (0x28, 0x2a):
                with self.subTest(op=op, blocks=blocks), patch.object(target, "disk", bytearray(1024)), \
                        patch.object(target, "fault_for", return_value="short"):
                    conn = target.Connection(Mock())
                    cmd = bytearray(48)
                    struct.pack_into(">II", cmd, 16, 7, blocks * 512)
                    cmd[32] = op
                    struct.pack_into(">H", cmd, 39, blocks)
                    reading = op == 0x28
                    conn.command(cmd, b"" if reading else b"A" * (blocks * 512))
                    packet, = conn.s.sendall.call_args.args
                    data = reading and blocks == 2
                    self.assertEqual(packet[:4], bytes([0x25, 0x83, 0, 0] if data else [0x21, 0x82, 0, 0]))
                    self.assertEqual(struct.unpack_from(">I", packet, 44)[0], 512)
                    self.assertEqual(packet[48:], bytes(512) if data else b"")
                    expected = b"A" * 512 if not reading and blocks == 2 else b""
                    self.assertEqual(target.disk, expected.ljust(1024, b"\0"))

    def test_control_waits_for_selected_transfer_and_fires_once(self):
        with tempfile.TemporaryDirectory() as directory:
            path = Path(directory) / "control"
            with patch.object(target.args, "control", path):
                path.write_text("late write 1048576")
                self.assertIsNone(target.fault_for(0, False, 4096))
                self.assertIsNone(target.fault_for(0, True, 1048576))
                self.assertEqual(target.fault_for(0, False, 1048576), "late")
                self.assertFalse(path.exists())
                self.assertIsNone(target.fault_for(0, False, 1048576))
                path.write_text("slow")
                self.assertIsNone(target.fault_for(0, True, 4096))
                self.assertEqual(target.fault_for(0, False, 4096), "slow")
                path.write_text("drop read 512")
                self.assertIsNone(target.fault_for(0, False, 512))
                self.assertEqual(target.fault_for(0, True, 512), "drop")

    def test_reset_between_bursts_fences_the_original_write(self):
        for fault in (None, "slow"):
            with self.subTest(fault=fault), patch.object(target, "resets", 0), \
                    patch.object(target, "disk", bytearray(1024)), \
                    patch.object(target, "fault_for", return_value=fault), \
                    patch.object(target.threading, "Timer") as timer:
                conn = target.Connection(Mock())
                conn.burst = 512
                cmd = bytearray(48)
                struct.pack_into(">II", cmd, 16, 7, 1024)
                cmd[32] = 0x2a
                struct.pack_into(">H", cmd, 39, 2)
                conn.command(cmd, b"")
                pdu = bytearray(48)
                pdu[1] = 0x80
                struct.pack_into(">II", pdu, 16, 7, 7)
                conn.data_out(pdu, b"a" * 512)
                other = target.Connection(Mock())
                reset = bytearray(48)
                reset[1] = 5
                other.task_management(reset)
                conn.command(bytes(48), b"")  # consume UNIT ATTENTION
                self.assertEqual(conn.attention, 1)
                struct.pack_into(">I", pdu, 40, 512)
                if fault == "slow":
                    conn.data_out(pdu, b"b" * 512)
                    timer.call_args.args[1]()  # expire the timer synchronously
                else:
                    with self.assertRaises(ConnectionError):
                        conn.data_out(pdu, b"b" * 512)
                self.assertEqual(target.disk, bytes(1024))


if __name__ == "__main__":
    unittest.main()
