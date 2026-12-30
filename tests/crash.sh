#!/bin/sh
# A run whose process crashes mid-step, under the scheduler's local runner,
# over examples/toy.mojo built with line tables (-g1, as the project image
# builds): the crash's stack dump is in the run's driver.log, symbolized,
# and the attempt it ended failed with the abort's message and the step's
# frame (morca.crash) rather than staying `running`. Needs MORCA_DATABASE_URL
# (pixi run test-crash starts a throwaway server) and llvm-symbolizer on
# PATH, which the pixi environment has.
set -eu
cd "$(dirname "$0")/.."
mkdir -p build
# shellcheck disable=SC2086
scripts/mojo-build.sh -g1 -I src $DEP_INC examples/toy.mojo -o build/toy-g1
# shellcheck disable=SC2086
scripts/mojo-build.sh -I src $DEP_INC bin/scheduler.mojo -o build/morca

log=build/crash.log
: > "$log"
export MORCA_LOGS=build/crash-logs MORCA_STALE_SECONDS=2 MORCA_SAMPLE_SECONDS=0
rm -rf "$MORCA_LOGS"
sched=
fail() {
    echo "FAIL: $*"
    tail -40 "$log"
    [ -z "$sched" ] || kill "$sched" 2> /dev/null || true
    exit 1
}
q() { psql "$MORCA_DATABASE_URL" -qAtc "$1"; }

MORCA_NOW=2024-01-15T00:00Z ./build/morca register ./build/toy-g1 >> "$log" 2>&1 || fail "register"
MORCA_NOW=2024-01-15T00:00Z ./build/morca backfill toy 2024-02 >> "$log" 2>&1 || fail "backfill"
MORCA_NOW=2024-01-15T00:00Z MORCA_TOY_CRASH=2024-02 ./build/morca scheduler >> "$log" 2>&1 &
sched=$!

# The crashed attempt's error, once its step has the same one, in one query:
# the scheduler records the attempt before it copies the error onto the step,
# and starts a run whose process died again as soon as its heartbeat is stale,
# which clears the step's error until that start crashes too.
i=0
while :; do
    err=$(q "SELECT a.error FROM orca.attempts a JOIN orca.steps s ON a.step = s.id
        WHERE s.step = 'measure' AND s.partition = '2024-02'
        AND a.error LIKE 'crashed%' AND s.error = a.error ORDER BY a.id LIMIT 1")
    [ -z "$err" ] || break
    i=$((i + 1))
    [ "$i" -lt 300 ] || fail "no step has its attempt's crash: steps $(q "SELECT string_agg(id || ':' || coalesce(error, '-'), ' | ' ORDER BY id) FROM orca.steps"), attempts $(q "SELECT string_agg(id || ':' || coalesce(error, '-'), ' | ' ORDER BY id) FROM orca.attempts")"
    sleep 0.1
done
kill "$sched"
wait "$sched" 2> /dev/null || true
sched=

run=$(q "SELECT max(id) FROM orca.runs")
echo "$err" | grep -q "^crashed: .*crashing 2024-02 as asked; at measure .*toy.mojo:[0-9]" \
    || { cat "$MORCA_LOGS/toy/$run/driver.log" >> "$log"; fail "the attempt's error: $err"; }
grep -q "^--- start 1" "$MORCA_LOGS/toy/$run/driver.log" || fail "no start line in the driver log"
grep -q "^ *#[0-9]* 0x[0-9a-f]* measure .*toy.mojo:" "$MORCA_LOGS/toy/$run/driver.log" \
    || fail "no symbolized frame in the driver log"
echo "ok   a crashed attempt failed with its stack dump's first frames: $err"
