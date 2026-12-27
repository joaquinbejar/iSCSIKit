"""Read task traces, including pre-escaping libiscsi diagnostics."""
import re

LOGIN_FAILURE = re.compile(r"t=\d+ src=daemon ev=Note target \d+: login failed \(\d+\): .+\n")
RETRY = re.compile(r"; next try in \d+ ms\n")


def records(stream):
    previous = ""
    for number, line in enumerate(stream, 1):
        # Older logs contain the newline from libiscsi immediately before
        # the retry delay. Accept only that exact pair of physical lines.
        if line.startswith(";") and RETRY.fullmatch(line) and LOGIN_FAILURE.fullmatch(previous):
            previous = ""
            continue
        previous = line
        if line != "\n":
            yield number, line
