#!/bin/bash
# Re-run a workflow run whose jobs GitHub cancelled because no hosted runner
# was free. A run with any other failure is left alone.
#
#   scripts/ci-retry-unassigned.sh <run-id>                    retry until done
#   scripts/ci-retry-unassigned.sh --check <run-id> <attempt>  print the verdict
#
# Needs GH_TOKEN (actions: write, checks: read) and GITHUB_REPOSITORY.
set -euo pipefail

REPO="${GITHUB_REPOSITORY:?set GITHUB_REPOSITORY to owner/repo}"
MAX_ATTEMPTS="${MAX_ATTEMPTS:-10}"
RETRY_DELAY="${RETRY_DELAY:-600}"
POLL_INTERVAL="${POLL_INTERVAL:-60}"
NO_RUNNER="was not acquired by Runner"

# Retry API reads: GitHub sometimes answers 502 during the same incidents.
api() {
    local try
    for try in 1 2 3 4 5; do
        if gh api "$@"; then return 0; fi
        sleep $((try * 5))
    done
    return 1
}

# Prints "retry" only if every unsuccessful job ran no step and carries
# GitHub's no-runner annotation; otherwise prints "leave: <reason>". A job that
# started, such as an archive that may have uploaded a build, is never retried.
verdict() {
    local run="$1" attempt="$2" jobs id name conclusion steps messages found=0
    jobs=$(api "repos/$REPO/actions/runs/$run/attempts/$attempt/jobs?per_page=100" \
        --jq '.jobs[] | select(.conclusion != "success" and .conclusion != "skipped")
              | [.id, .name, (.conclusion // "none"), (.steps | length)] | @tsv')
    while IFS=$'\t' read -r id name conclusion steps; do
        [ -n "$id" ] || continue
        found=1
        if [ "$steps" -ne 0 ]; then
            echo "leave: $name ended '$conclusion' after starting"
            return 0
        fi
        messages=$(api "repos/$REPO/check-runs/$id/annotations" --jq '.[].message')
        if [[ "$messages" != *"$NO_RUNNER"* ]]; then
            echo "leave: $name ended '$conclusion' without a no-runner annotation"
            return 0
        fi
    done <<< "$jobs"
    if [ "$found" -eq 1 ]; then echo "retry"; else echo "leave: no unsuccessful job"; fi
}

if [ "${1:-}" = "--check" ]; then
    verdict "$2" "$3"
    exit 0
fi

RUN="${1:?usage: $0 <run-id>}"
while true; do
    state=$(api "repos/$REPO/actions/runs/$RUN" --jq '[.status, .run_attempt] | @tsv')
    IFS=$'\t' read -r status attempt <<< "$state"
    if [ "$status" != "completed" ]; then
        sleep "$POLL_INTERVAL"
        continue
    fi

    result=$(verdict "$RUN" "$attempt")
    echo "run $RUN attempt $attempt: $result"
    [ "$result" = "retry" ] || exit 0
    if [ "$attempt" -ge "$MAX_ATTEMPTS" ]; then
        echo "::error::No hosted runner for run $RUN after $attempt attempts"
        exit 1
    fi

    sleep "$RETRY_DELAY"
    # Someone may have re-run it by hand during the delay.
    now=$(api "repos/$REPO/actions/runs/$RUN" --jq '[.status, .run_attempt] | @tsv')
    [ "$now" = "$state" ] || continue
    if ! gh api -X POST "repos/$REPO/actions/runs/$RUN/rerun-failed-jobs" --silent; then
        echo "re-run request failed; checking the run again"
        continue
    fi
    until [ "$(api "repos/$REPO/actions/runs/$RUN" --jq .run_attempt)" -gt "$attempt" ]; do
        sleep 5
    done
done
