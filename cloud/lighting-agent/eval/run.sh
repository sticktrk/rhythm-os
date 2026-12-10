#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/../../.."

# Cargo treats a filter matching zero tests as a success. Check that the live
# grader is registered as an ignored test before accepting its exit status.
grader=scenario_assistant_evaluations::live_model
runner=(cargo test --locked -p rhythm-os --test scenarios "$grader")
registered="$("${runner[@]}" -- --ignored --exact --list)"
if ! grep -Fxq "$grader: test" <<<"$registered"; then
    echo "The lighting model grader is missing from the hub scenario suite." >&2
    exit 1
fi
"${runner[@]}" -- --ignored --exact --nocapture
