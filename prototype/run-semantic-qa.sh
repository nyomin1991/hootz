#!/usr/bin/env bash
set -euo pipefail

# Build and run the semantic meeting QA harness (prototype/semantic-qa.swift)
# from a throwaway directory, then forward every argument to it.
#
#   bash prototype/run-semantic-qa.sh --self-check
#   bash prototype/run-semantic-qa.sh --list
#   bash prototype/run-semantic-qa.sh --mode live --backend apple \
#     --model-label build47-Apple-on-device --json artifacts/semantic-qa/apple.json
#
# Compiles the same shipping sources as the check-summary step in
# .github/workflows/build-ipa.yml. Nothing is written into the app target.
# The harness exits 1 when any fixture check fails; that code is propagated.

root="$(cd "$(dirname "$0")/.." && pwd)"
prototype="$root/prototype"
tmp="$(mktemp -d "${TMPDIR:-/tmp}/hootz-semantic-qa.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

xcrun swiftc -parse-as-library \
    "$prototype/MeetingHistoryView.swift" \
    "$prototype/MemoryModels.swift" \
    "$prototype/MeetingMemories.swift" \
    "$prototype/MeetingSummary.swift" \
    "$prototype/ExtractiveSummarizer.swift" \
    "$prototype/CommitmentSpotter.swift" \
    "$prototype/CalendarEventSuggestion.swift" \
    "$prototype/semantic-qa.swift" \
    -o "$tmp/semantic-qa"

status=0
"$tmp/semantic-qa" --fixtures "$prototype/semantic-qa-fixtures.json" "$@" || status=$?
exit "$status"
