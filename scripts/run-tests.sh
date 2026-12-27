#!/bin/bash
# Every test that needs no driver, no network and no LUN. Suites run in parallel.
set -u
cd "$(dirname "$0")/.."
out=$(mktemp -d)
trap 'rm -rf "$out"' EXIT

task_table() {
    clang++ -std=c++20 -O1 -g -Wall -Wextra -Werror -fsanitize=address,undefined \
        -fno-sanitize-recover=all -IDaemon/Sources/CISCSIKitShared/include \
        Tests/TaskTable/TaskTableTests.cpp -o "$out/task-table" &&
        "$out/task-table"
}
check_trace() { python3 Tests/check-trace/test_check_trace.py; }
fake_target() { python3 -B Tests/fake-target/test_fake_target.py; }
daemon() { (cd Daemon && PKG_CONFIG_PATH=/opt/homebrew/lib/pkgconfig swift test --skip LiveSessionTests); }

suites=(task_table check_trace fake_target daemon)
pids=()
for s in "${suites[@]}"; do
    "$s" >"$out/$s.log" 2>&1 &
    pids+=($!)
done
rc=0
for i in "${!suites[@]}"; do
    if wait "${pids[$i]}"; then
        echo "ok    ${suites[$i]}"
    else
        echo "FAIL  ${suites[$i]}"
        tail -40 "$out/${suites[$i]}.log"
        rc=1
    fi
done
exit $rc
