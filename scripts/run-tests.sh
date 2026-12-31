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
        Daemon/Sources/ISCSIKitCore/Control.swift \
        Tests/TargetStore/TargetStoreTests.swift \
        -o "$out/target-store" && "$out/target-store"
}
translations() {
    mkdir "$out/texts" && swiftc -swift-version 6 -parse-as-library -wmo -module-name iSCSIKit \
        -target arm64-apple-macos15.0 -emit-localized-strings -emit-localized-strings-path "$out/texts" \
        App/*.swift Daemon/Sources/ISCSIKitCore/{TargetSecrets,KnownDisks,Control,Probe}.swift \
        -c -o "$out/app.o" && python3 Tests/Translations/check_translations.py "$out/texts"
}
window() { mkdir "$out/window" && bash Tests/Window/run.sh "$out/window"; }
daemon() { (cd Daemon && swift test --sanitize=address --scratch-path .build/asan); }

suites=(task_table check_trace fake_target agent target_store translations window daemon)
pids=()
for s in "${suites[@]}"; do
    "$s" >"$out/$s.log" 2>&1 &
    pids+=($!)
done
rc=0
for i in "${!suites[@]}"; do
    wait "${pids[$i]}"
    status=$?
    if ((status == 0)); then
        echo "ok    ${suites[$i]}"
    elif ((status == 77)); then  # it cannot run here
        echo "skip  ${suites[$i]}: $(tail -1 "$out/${suites[$i]}.log")"
    else
        echo "FAIL  ${suites[$i]}"
        grep -E 'error:|FAIL' "$out/${suites[$i]}.log" | head -20
        tail -20 "$out/${suites[$i]}.log"
        rc=1
    fi
done
exit $rc
