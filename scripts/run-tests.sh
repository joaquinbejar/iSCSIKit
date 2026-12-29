#!/bin/bash
# Every test that needs no driver, no LUN and no network beyond 127.0.0.1. Suites run in parallel.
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
agent() {
    swiftc -swift-version 6 App/AgentShutdown.swift Tests/AgentShutdown/AgentShutdownTests.swift \
        -o "$out/agent" && "$out/agent"
}
target_store() {
    swiftc -swift-version 6 App/TargetStore.swift \
        Daemon/Sources/ISCSIKitCore/TargetSecrets.swift Daemon/Sources/ISCSIKitCore/KnownDisks.swift \
        Tests/TargetStore/TargetStoreTests.swift \
        -o "$out/target-store" && "$out/target-store"
}
daemon() { (cd Daemon && PKG_CONFIG_PATH=/opt/homebrew/lib/pkgconfig swift test); }

suites=(task_table check_trace fake_target agent target_store daemon)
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
        grep -E 'error:|FAIL' "$out/${suites[$i]}.log" | head -20
        tail -20 "$out/${suites[$i]}.log"
        rc=1
    fi
done
exit $rc
