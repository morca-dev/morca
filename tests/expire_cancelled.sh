#!/bin/sh
# Resuming a cancelled run after a snapshot expiry (#634), over the pipelines
# of tests/expire/: ingest writes lake.events a month at a time, count scans
# it, and again commits to lake.again in one step and reads the snapshot that
# commit made in the next.
#
# - a cancelled run keeps the snapshots it read and committed, so a resume
#   reads what its first attempt did and finds the commit it made rather than
#   making it twice;
# - thirty days after the cancel they are let go, and Resume is refused, as
#   it would otherwise commit the same rows again; a run that read and
#   committed nothing still resumes;
# - a rerun keeps the snapshots of the steps it copied, which their outputs
#   may name, though the run they're from has succeeded.
#
# Needs MORCA_DATABASE_URL (pixi run -e data test-expire-cancelled starts a
# throwaway server), curl and jq.
set -eu
cd "$(dirname "$0")/.."
. "$PWD/tests/port.sh"
mkdir -p build
pids=
for p in ingest count again; do
    # shellcheck disable=SC2086
    scripts/mojo-build.sh -I src -I tests/expire -I tests/lineage $DEP_INC "tests/expire/$p.mojo" -o "build/ex-$p" &
    pids="$pids $!"
done
# shellcheck disable=SC2086
scripts/mojo-build.sh -I src $DEP_INC bin/scheduler.mojo -o build/morca &
pids="$pids $!"
# shellcheck disable=SC2086
scripts/mojo-build.sh -I src $DEP_INC bin/morca_maintain.mojo -o build/morca_maintain &
for pid in $pids $!; do wait "$pid"; done
log=build/expire-cancelled.log
: > "$log"
export MORCA_WAREHOUSE=build/expire-cancelled-wh
export MORCA_LOGS=build/expire-cancelled-logs
rm -rf "$MORCA_WAREHOUSE" "$MORCA_LOGS"
ui=
trap '[ -z "$ui" ] || kill "$ui" 2> /dev/null || true' EXIT
fail() {
    echo "FAIL: $*"
    tail -30 "$log"
    exit 1
}
q() { psql "$MORCA_DATABASE_URL" -Atc "$1"; }
meta() { ls "$MORCA_WAREHOUSE/lake/$1/metadata/"*.metadata.json | sort | tail -1; }
has() { jq -e --arg s "$2" '[.snapshots[]."snapshot-id" | tostring] | index($s) != null' "$(meta "$1")" > /dev/null; }
rows() {
    jq -r '."current-snapshot-id" as $c | .snapshots[] | select(."snapshot-id" == $c) | .summary["total-records"]' "$(meta "$1")"
}
last_run() { q "SELECT max(id) FROM orca.runs WHERE pipeline = '$1'"; }
status() { q "SELECT status FROM orca.runs WHERE id = $1"; }
committed() {
    q "SELECT c.snapshot_id FROM orca.commits c JOIN orca.attempts a ON a.id = c.attempt JOIN orca.steps s ON s.id = a.step WHERE s.run = $1 ORDER BY c.attempt LIMIT 1"
}
expire() {
    out=$(./build/morca expire "$1" --older-than 0s --keep 1) || fail "morca expire $1: $out"
    echo "$out" >> "$log"
}
# post RUN ACTION: the code, with the answer in $log.body.
post() {
    curl -s -o "$log.body" -w '%{http_code}' -H 'Accept: application/json' -H "Origin: $base" -X POST "$base/runs/$1/$2"
}
# go BINARY RUN: what the scheduler does with a queued run.
go() { "./build/$1" resume "$2" >> "$log" 2>&1; }

./build/morca register ./build/ex-ingest ./build/ex-count ./build/ex-again >> "$log" 2>&1 || fail "register"
free_port port
base="http://127.0.0.1:$port"
MORCA_UI_ADDR="127.0.0.1:$port" ./build/morca ui >> "$log" 2>&1 &
ui=$!
i=0
until curl -fs "$base/" > /dev/null 2>&1; do
    i=$((i + 1)); [ "$i" -lt 100 ] || fail "morca ui didn't start"; sleep 0.1
done

# A run that committed and then failed, cancelled; later runs; an expiry.
AGAIN_FAIL=load ./build/ex-again run --partitions 2024-01 >> "$log" 2>&1 && fail "again 2024-01 didn't fail"
C=$(last_run again)
CS=$(committed "$C")
[ -n "$CS" ] || fail "run $C recorded no commit"
[ "$(post "$C" cancel)" = 200 ] || fail "cancel: $(cat "$log.body")"
[ "$(status "$C")" = cancelled ] || fail "run $C is $(status "$C")"
for m in 2024-02 2024-03; do
    ./build/ex-again run --partitions $m >> "$log" 2>&1 || fail "again $m"
done
expire lake.again
[ "$(post "$C" resume)" = 200 ] || fail "resume: $(cat "$log.body")"
go ex-again "$C" || fail "the resumed run $C failed"
[ "$(rows again)" = 9 ] || fail "a resumed run committed twice: lake.again has $(rows again) rows, not 9"
has again "$CS" || fail "a cancelled run's commit $CS was expired"

# The same of a snapshot a cancelled run read.
./build/ex-ingest run --partitions 2024-01 >> "$log" 2>&1 || fail "ingest 2024-01"
./build/ex-count run --partitions 2024-01 >> "$log" 2>&1 || fail "count 2024-01"
R=$(last_run count)
RS=$(q "SELECT snapshot_id FROM orca.reads WHERE dataset = 'lake.events' ORDER BY attempt LIMIT 1")
# As if it had failed after reading, and been cancelled.
q "UPDATE orca.steps SET status = 'failed' WHERE run = $R" > /dev/null
q "UPDATE orca.runs SET status = 'failed' WHERE id = $R" > /dev/null
[ "$(post "$R" cancel)" = 200 ] || fail "cancel: $(cat "$log.body")"
for m in 2024-02 2024-03; do
    ./build/ex-ingest run --partitions $m >> "$log" 2>&1 || fail "ingest $m"
done
expire lake.events
has events "$RS" || fail "a cancelled run's read $RS was expired"
[ "$(post "$R" resume)" = 200 ] || fail "resume: $(cat "$log.body")"
go ex-count "$R" || fail "the resumed run $R failed"

# Thirty days on, its snapshots go, and resuming it is refused.
AGAIN_FAIL=load ./build/ex-again run --partitions 2024-04 >> "$log" 2>&1 && fail "again 2024-04 didn't fail"
O=$(last_run again)
OS=$(committed "$O")
[ "$(post "$O" cancel)" = 200 ] || fail "cancel: $(cat "$log.body")"
./build/ex-again run --partitions 2024-05 >> "$log" 2>&1 || fail "again 2024-05"
ended() { q "UPDATE orca.runs SET ended = now() - interval '$2' WHERE id = $1" > /dev/null; }
ended "$O" "29 days 23 hours"
expire lake.again
has again "$OS" || fail "the snapshot $OS went before its thirty days"
ended "$O" "30 days 1 minute"
expire lake.again
has again "$OS" && fail "a run cancelled over thirty days ago still holds $OS"
[ "$(post "$O" resume)" = 409 ] || fail "run $O was queued with its snapshots gone: $(cat "$log.body")"
grep -q "cancelled more than 30 days ago" "$log.body" || fail "the refusal: $(cat "$log.body")"
[ "$(status "$O")" = cancelled ] || fail "the refused run is $(status "$O")"
# One with nothing to lose resumes whenever.
N=$(q "INSERT INTO orca.runs (pipeline, registry_hash, partitions, trigger, status) SELECT name, registry_hash, '2024-06', 'ui', 'cancelled' FROM orca.pipelines WHERE name = 'again' RETURNING id" | head -1)
ended "$N" "90 days"
[ "$(post "$N" resume)" = 200 ] || fail "resume of a run that did nothing: $(cat "$log.body")"
go ex-again "$N" || fail "run $N failed"

# A rerun from count has load's output, a snapshot of the run it's from.
./build/ex-again run --partitions 2024-07 >> "$log" 2>&1 || fail "again 2024-07"
S=$(last_run again)
SS=$(committed "$S")
./build/morca rerun "$S" count >> "$log" 2>&1 || fail "rerun"
W=$(last_run again)
[ "$W" -gt "$S" ] || fail "no rerun was queued"
./build/ex-again run --partitions 2024-08 >> "$log" 2>&1 || fail "again 2024-08"
expire lake.again
go ex-again "$W" || fail "the rerun $W failed: its copied step's snapshot $SS was expired"
# Once it's done nothing holds it.
expire lake.again
has again "$SS" && fail "a finished rerun still holds $SS"
echo "ok   expire-cancelled"
