#!/bin/bash
cd "$(dirname "$0")"
source ./script/setup.sh

# mur — tests run against the fake window system first (fast, deterministic,
# runs anywhere), then, if those pass, the real-OS suite against macOS
# (`RealWindowSystemTest`): only on a compatible machine, a GUI session whose
# test process is trusted for Accessibility. The suite itself checks and says
# why it skipped. See AGENTS.md, "Window system seam".

run() {
    swift test "$@" \
        | sed -E '/^Test (Suite|Case).*(started|passed)/d' \
        | sed -E '/^[[:space:]]+Executed.*with 0 failures/d' \
        | sed -E '/ [[:digit:]]+(:[[:digit:]]+)+/s/:/;/g' # Replace colons with semicolons in dates to avoid treating these lines as files in vim
}

# Not in parallel: every suite's setup resets the one shared
# `FakeWindowSystem`, and `.serialized` orders tests only within a suite, so
# a suite running beside another lost its fake apps between its `init` and
# its test (`aClosedProcessIsNotRunning` failed now and then). The whole run
# takes under a second either way.
if run --skip RealWindowSystemTest --no-parallel; then
    echo "✅ Swift tests have passed against the fake window system"
else
    echo "❌ Swift tests have failed against the fake window system"
    exit 1
fi

if [ "$(uname)" != Darwin ] || [ "$(launchctl managername 2>/dev/null)" != Aqua ]; then
    echo "⏭  Real-OS suite skipped: not a macOS GUI (Aqua) session"
    exit 0
fi

log="$(mktemp -t mur-real-suite)"
if MUR_REAL_SUITE=1 run --filter RealWindowSystemTest | tee "$log"; then
    if grep -q "skipped" "$log"; then
        echo "⏭  Real-OS suite skipped: $(grep -m1 -o 'skipped: .*' "$log" | sed 's/^skipped: //')"
    else
        echo "✅ Real-OS suite has passed against this Mac"
    fi
else
    echo "❌ Real-OS suite has failed: the fake and macOS disagree (or this Mac misbehaves)"
    exit 1
fi
