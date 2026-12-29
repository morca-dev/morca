#!/bin/sh
# ci-retry-runners.sh <owner/repo> <run-id>
#
# Runs a workflow run's unsuccessful jobs again when none of them ever got a
# runner (.github/workflows/nightly-retry.yml, #578), up to TRIES (3) times,
# WAIT (1200) seconds apart. Stops as soon as the run passes, or a job fails
# on a runner. Needs gh with `actions: write` on the repository.
set -eu
repo=$1
run=$2
tries=${TRIES:-3}
wait=${WAIT:-1200}
poll=${POLL:-60}

n=0
while :; do
    # The latest attempt of each job: how many didn't succeed, and how many
    # of those had a runner (runner_id is 0 or null without one).
    counts=$(gh api --paginate "repos/$repo/actions/runs/$run/jobs?filter=latest&per_page=100" \
        --jq '.jobs[] | select(.conclusion != "success" and .conclusion != "skipped" and .conclusion != "neutral")
            | if (.runner_id // 0) == 0 then "none" else "ran" end')
    if [ -z "$counts" ]; then
        echo "every job of run $run passed"
        exit 0
    fi
    if printf '%s\n' "$counts" | grep -qx ran; then
        echo "a job of run $run failed on a runner: not retried"
        exit 0
    fi
    if [ "$n" -ge "$tries" ]; then
        echo "still no runner for run $run after $tries retries"
        exit 0
    fi
    n=$((n + 1))
    echo "$(printf '%s\n' "$counts" | wc -l | tr -d ' ') jobs of run $run got no runner: retry $n of $tries in $wait s"
    sleep "$wait"
    gh api -X POST "repos/$repo/actions/runs/$run/rerun-failed-jobs" > /dev/null
    # The run says `completed` for a moment after the request.
    sleep "$poll"
    until [ "$(gh api "repos/$repo/actions/runs/$run" --jq .status)" = completed ]; do
        sleep "$poll"
    done
done
