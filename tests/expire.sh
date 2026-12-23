#!/bin/sh
# Snapshot expiry (morca expire, morca_maintain, the scheduler's sweep) over
# two pipelines on warehouse tables (tests/expire/): ingest writes
# lake.events a month at a time and asks for two snapshots of history
# (ensure_table properties); count reads it and writes lake.counts.
#
# - ensure_table gave both tables morca's defaults: old metadata files
#   deleted after commit, a hundred kept, thirty days of history;
# - a count run that can still resume (failed) keeps the lake.events
#   snapshot it read, however old: `morca expire` retains it;
# - the last ingest run's snapshots survive, the ones between go, and the
#   rows are all still there;
# - `morca tick` sweeps every dataset by its own policy, and leaves
#   lake.counts (thirty days) alone;
# - the snapshot a run read is still in morca lineage once it's expired;
# - morca_maintain expires through liblake (#471): it has none of
#   iceberg's code, and decides as the -D MORCA_LAKE_SOURCE=1 build does;
# - files no metadata names stay unless --remove-orphans (or, for the sweep,
#   MORCA_EXPIRE_ORPHAN_HOURS) asks; then the old ones go, and recent ones,
#   referenced ones and those a run may still commit (handoff: one step
#   writes the files, the next commits them) stay; a refusal is told beside
#   the finished expiry.
#
# Needs MORCA_DATABASE_URL (pixi run -e data test-expire starts a throwaway
# server) and jq.
set -eu
cd "$(dirname "$0")/.."
mkdir -p build
pids=
for p in ingest count handoff; do
    # shellcheck disable=SC2086
    scripts/mojo-build.sh -I src -I tests/expire -I tests/lineage $DEP_INC "tests/expire/$p.mojo" -o "build/ex-$p" &
    pids="$pids $!"
done
# shellcheck disable=SC2086
scripts/mojo-build.sh -I src $DEP_INC bin/scheduler.mojo -o build/morca &
pids="$pids $!"
# shellcheck disable=SC2086
scripts/mojo-build.sh -I src $DEP_INC bin/morca_maintain.mojo -o build/morca_maintain &
pids="$pids $!"
# shellcheck disable=SC2086
scripts/mojo-build.sh -D MORCA_LAKE_SOURCE=1 -I src $DEP_INC bin/morca_maintain.mojo -o build/morca_maintain-source &
for pid in $pids $!; do wait "$pid"; done
log=build/expire.log
: > "$log"
export MORCA_WAREHOUSE=build/expire-wh
rm -rf "$MORCA_WAREHOUSE"
fail() {
    echo "FAIL: $*"
    tail -30 "$log"
    exit 1
}
q() { psql "$MORCA_DATABASE_URL" -Atc "$1"; }
meta() { ls "$MORCA_WAREHOUSE/lake/$1/metadata/"*.metadata.json | sort | tail -1; }
snapshots() { jq -r '[.snapshots[]."snapshot-id"] | join(" ")' "$(meta "$1")"; }
nsnap() { jq '.snapshots | length' "$(meta "$1")"; }
rows() {
    jq -r '."current-snapshot-id" as $c | .snapshots[] | select(."snapshot-id" == $c) | .summary["total-records"]' "$(meta "$1")"
}

./build/morca register ./build/ex-ingest ./build/ex-count >> "$log" 2>&1 || fail "register"
for m in 2024-01 2024-02 2024-03; do
    ./build/ex-ingest run --partitions $m >> "$log" 2>&1 || fail "ingest $m"
done
./build/ex-count run --partitions 2024-01 >> "$log" 2>&1 || fail "count 2024-01"
P=$(q "SELECT snapshot_id FROM orca.reads WHERE dataset = 'lake.events' ORDER BY attempt DESC LIMIT 1")
[ -n "$P" ] || fail "count recorded no read of lake.events"
# As if it had failed after reading: a run that can still resume.
q "UPDATE orca.runs SET status = 'failed' WHERE pipeline = 'count'" > /dev/null
for m in 2024-04 2024-05 2024-06 2024-07; do
    ./build/ex-ingest run --partitions $m >> "$log" 2>&1 || fail "ingest $m"
done
[ "$(nsnap events)" -eq 7 ] || fail "lake.events has $(nsnap events) snapshots, not 7"

# morca's defaults, and the pipeline's own policy, on the table.
props=$(jq -c '.properties' "$(meta events)")
echo "$props" | jq -e '."write.metadata.delete-after-commit.enabled" == "true"
    and ."write.metadata.previous-versions-max" == "100"
    and ."history.expire.max-snapshot-age-ms" == "0"
    and ."history.expire.min-snapshots-to-keep" == "2"' > /dev/null || fail "lake.events properties: $props"
jq -e '.properties."history.expire.max-snapshot-age-ms" == "2592000000"' "$(meta counts)" > /dev/null \
    || fail "lake.counts hasn't the thirty-day default: $(jq -c .properties "$(meta counts)")"

# An orphan from long ago, one from now, and what the table references.
E=$MORCA_WAREHOUSE/lake/events
old=$E/data/old-orphan.parquet
new=$E/data/new-orphan.parquet
plant() { printf 'orphan' > "$1" && touch -t 202401010000 "$1"; }
plant "$old"
printf 'orphan' > "$new"

# A dry run decides and changes nothing.
out=$(./build/morca expire lake.events --older-than 0s --keep 1 --dry-run) || fail "morca expire --dry-run: $out"
echo "$out" >> "$log"
echo "$out" | grep -q "^dry run lake.events: snapshots 7 -> 2 (5 expired" || fail "dry run: $out"
[ "$(nsnap events)" -eq 7 ] || fail "a dry run expired something"
# The library's expiry decides as the compiled-in code does, and only the
# compiled-in build has iceberg's code (see tests/lake.sh).
dry() { "./build/$1" expire lake.events --older-than 0s --keep 1 --dry-run --report | sed 's/; [0-9.e-]* s$//'; }
lib_out=$(dry morca_maintain) || fail "morca_maintain --dry-run: $lib_out"
src_out=$(dry morca_maintain-source) || fail "morca_maintain-source --dry-run: $src_out"
[ "$lib_out" = "$src_out" ] || fail "the library's expiry differs from the compiled-in code's:
  $lib_out
  $src_out"
iceberg_fns() { nm "$1" | awk '$3 ~ /^_?iceberg::/' | wc -l; }
[ "$(iceberg_fns build/morca_maintain)" -eq 0 ] || fail "build/morca_maintain links iceberg's code"
[ "$(iceberg_fns build/morca_maintain-source)" -gt 0 ] || fail "-D MORCA_LAKE_SOURCE=1 didn't compile the library's code in"

# The real one keeps the current snapshot (it is the last run's only one)
# and the snapshot the failed count run read.
out=$(./build/morca expire lake.events --older-than 0s --keep 1 --report) || fail "morca expire: $out"
echo "$out" >> "$log"
echo "$out" | grep -q "^expired lake.events: snapshots 7 -> 2 (5 expired)" || fail "expire: $out"
echo "$out" | grep -q "metadata files .* -> " || fail "--report counts no metadata files: $out"
snapshots events | tr ' ' '\n' | grep -qx "$P" || fail "the snapshot the failed run read ($P) was expired: $(snapshots events)"
[ "$(rows events)" = 21 ] || fail "lake.events has $(rows events) rows, not 21"
n=$(find "$MORCA_WAREHOUSE/lake/events/metadata" -name 'snap-*.avro' | wc -l | tr -d ' ')
[ "$n" -eq 2 ] || fail "$n manifest lists left for 2 snapshots"
./build/morca lineage lake.events "$P" > /dev/null || fail "lineage of an expired-around snapshot"

[ -f "$old" ] || fail "morca expire removed an orphan nobody asked it to"

# Two more months, then the scheduler's sweep by each table's policy:
# lake.events keeps two (min-snapshots-to-keep) plus the pinned one, and
# lake.counts (thirty days) is left as it is.
for m in 2024-08 2024-09; do
    ./build/ex-ingest run --partitions $m >> "$log" 2>&1 || fail "ingest $m"
done
before_counts=$(nsnap counts)
MORCA_EXPIRE_DELAY_SECONDS=0 ./build/morca tick >> "$log" 2>&1 || fail "morca tick"
grep -q "^expired lake.events: snapshots 4 -> 3" "$log" || fail "the sweep didn't expire lake.events by its policy"
grep -q "^expired lake.counts: snapshots $before_counts -> $before_counts (0 expired" "$log" \
    || grep -q "^kept lake.counts" "$log" || fail "the sweep touched lake.counts"
snapshots events | tr ' ' '\n' | grep -qx "$P" || fail "the sweep expired the pinned snapshot"
[ "$(rows events)" = 27 ] || fail "lake.events has $(rows events) rows after the sweep, not 27"

[ -f "$old" ] || fail "the sweep removed an orphan with MORCA_EXPIRE_ORPHAN_HOURS unset"

# Orphans, when asked. By hand it needs to know what runs may still commit,
# and expires nothing without it.
before=$(meta events)
out=$(./build/morca_maintain expire lake.events --older-than 0s --keep 1 --remove-orphans 2>&1) \
    && fail "morca_maintain --remove-orphans ran without --orphans-before: $out"
echo "$out" | grep -q "needs --orphans-before" || fail "it said: $out"
[ "$(meta events)" = "$before" ] || fail "the refused command expired something"
./build/morca expire lake.events --orphans-older-than 3d > /dev/null 2>&1 && fail "--orphans-older-than alone was taken"
# A dry run names it, and removes nothing.
live=$(find "$E/data" -type f ! -name '*-orphan.parquet' | sort)
out=$(./build/morca expire lake.events --remove-orphans --dry-run) || fail "orphans, dry run: $out"
echo "$out" >> "$log"
echo "$out" | grep -q "^dry run orphans lake.events: would remove 1 files, 6 bytes (older than 72 h); kept [1-9]" || fail "orphans, dry run: $out"
echo "$out" | grep -q "/old-orphan.parquet$" || fail "the dry run doesn't name the orphan: $out"
[ -f "$old" ] || fail "a dry run removed an orphan"
# Under a day is refused, beside the expiry that was done.
code=0
out=$(./build/morca expire lake.events --remove-orphans --orphans-older-than 12h) || code=$?
echo "$out" >> "$log"
[ "$code" -eq 1 ] || fail "a refused removal exited $code"
echo "$out" | grep -q "^expired lake.events: " || fail "the expiry wasn't told beside the refusal: $out"
echo "$out" | grep -q "^orphans lake.events: refused, none removed: .*a day old" || fail "the refusal wasn't told: $out"
[ -f "$old" ] || fail "a refused removal removed an orphan"
# So is a table whose manifest lists can't be read (iceberg's refusal).
if [ "$(id -u)" -ne 0 ]; then
    chmod 000 "$E"/metadata/snap-*.avro
    code=0
    out=$(./build/morca expire lake.events --older-than 3650d --remove-orphans) || code=$?
    chmod 644 "$E"/metadata/snap-*.avro
    [ "$code" -eq 1 ] || fail "unreadable manifest lists: exited $code: $out"
    echo "$out" | grep -q "^expired lake.events: .*(0 expired" || fail "unreadable manifest lists: $out"
    echo "$out" | grep -q "^orphans lake.events: refused, none removed: .*cannot read manifest list" || fail "iceberg's refusal wasn't told: $out"
    [ -f "$old" ] || fail "iceberg refused, and an orphan went"
fi
# The real one: the old orphan goes, the new one and the table's stay.
out=$(./build/morca expire lake.events --remove-orphans) || fail "orphans: $out"
echo "$out" >> "$log"
echo "$out" | grep -q "^orphans lake.events: removed 1 files, 6 bytes" || fail "orphans: $out"
[ ! -f "$old" ] || fail "the old orphan is still there"
[ -f "$new" ] || fail "the recent orphan was removed"
[ "$(find "$E/data" -type f ! -name '*-orphan.parquet' | sort)" = "$live" ] || fail "a referenced file was removed"
[ "$(rows events)" = 27 ] || fail "lake.events has $(rows events) rows after the removal, not 27"
# The sweep's setting: refused under a day, with the expiry done, then on.
plant "$old"
: > "$log"
MORCA_EXPIRE_ORPHAN_HOURS=12 MORCA_EXPIRE_DELAY_SECONDS=0 ./build/morca tick >> "$log" 2>&1 || fail "morca tick, 12 h"
grep -q "^expired lake.events: " "$log" || fail "the sweep's expiry wasn't told beside the refusal"
grep -q "^orphans lake.events: refused" "$log" || fail "the sweep's refusal wasn't told"
[ -f "$old" ] || fail "the refused sweep removed an orphan"
MORCA_EXPIRE_ORPHAN_HOURS=72 MORCA_EXPIRE_DELAY_SECONDS=0 ./build/morca tick >> "$log" 2>&1 || fail "morca tick, 72 h"
grep -q "^orphans lake.events: removed 1 files" "$log" || fail "the sweep removed no orphan"
[ ! -f "$old" ] || fail "the sweep left the orphan"
# A removal killed for its time loses the finished expiry's line no more
# than a refused one does.
printf '#!/bin/sh\necho "expired $2: done"\nsleep 30\n' > build/slow-maintain
chmod +x build/slow-maintain
: > "$log"
MORCA_MAINTAIN=build/slow-maintain MORCA_BINARY_SECONDS=1 MORCA_EXPIRE_DELAY_SECONDS=0 \
    ./build/morca tick >> "$log" 2>&1 || true
grep -q "took longer than 1 s, and was killed; it printed: expired lake\.[a-z]*: done" "$log" \
    || fail "a killed expiry's output wasn't told"

# A run that wrote files in one step and failed before the next committed
# them, months ago by every clock: only morca knows they aren't orphans.
./build/morca register ./build/ex-handoff >> "$log" 2>&1 || fail "register handoff"
./build/ex-handoff run --partitions 2024-01 >> "$log" 2>&1 || fail "handoff 2024-01"
H=$MORCA_WAREHOUSE/lake/handoff
find "$H/data" -type f | sort > build/expire-handoff.before
HANDOFF_FAIL=1 ./build/ex-handoff run --partitions 2024-02 >> "$log" 2>&1 && fail "handoff 2024-02 didn't fail"
held=$(find "$H/data" -type f | sort | comm -13 build/expire-handoff.before -)
[ "$(echo "$held" | grep -c parquet)" -eq 1 ] || fail "handoff left these files: $held"
R=$(q "SELECT max(id) FROM orca.runs WHERE pipeline = 'handoff'")
q "UPDATE orca.runs SET created = '2024-02-01', started = '2024-02-01', ended = '2024-02-03' WHERE id = $R" > /dev/null
touch -t 202402020000 "$held"
plant "$H/data/old-orphan.parquet"
out=$(./build/morca_maintain expire lake.handoff --remove-orphans --dry-run)
echo "$out" | grep -q "would remove 2 files" || fail "age alone should take the run's file too: $out"
hold() {
    plant "$H/data/old-orphan.parquet"
    out=$(./build/morca expire lake.handoff --remove-orphans) || fail "orphans, $1: $out"
    echo "$out" >> "$log"
    echo "$out" | grep -q "^orphans lake.handoff: removed 1 files.*since run $2 began" || fail "orphans, $1: $out"
    [ -f "$held" ] || fail "$1: a file it may still commit was removed"
}
hold "a failed run" "$R"
q "UPDATE orca.runs SET status = 'cancelled' WHERE id = $R" > /dev/null
hold "a cancelled run" "$R"
# A rerun is newer than the outputs it copies.
./build/morca rerun "$R" commit --allow-append >> "$log" 2>&1 || fail "rerun"
R2=$(q "SELECT max(id) FROM orca.runs WHERE pipeline = 'handoff'")
[ "$R2" -gt "$R" ] || fail "no rerun was queued"
q "UPDATE orca.runs SET status = 'succeeded' WHERE id = $R" > /dev/null
hold "a rerun" "$R2"
q "UPDATE orca.runs SET status = 'failed' WHERE id = $R" > /dev/null
q "UPDATE orca.runs SET status = 'cancelled' WHERE id = $R2" > /dev/null
# A running run holds what it wrote whether or not an output names it.
q "UPDATE orca.runs SET status = 'running', heartbeat = now() WHERE id = $R" > /dev/null
q "UPDATE orca.steps SET output = NULL WHERE run IN ($R, $R2)" > build/expire-steps.out
hold "a running run" "$R"
q "UPDATE orca.runs SET status = 'failed', heartbeat = NULL WHERE id = $R" > /dev/null
out=$(./build/morca expire lake.handoff --remove-orphans --dry-run)
echo "$out" | grep -q "would remove 1 files" || fail "a run with nothing left to commit still holds its file: $out"

# Once the run is done with, its snapshot can go.
q "UPDATE orca.runs SET status = 'succeeded' WHERE pipeline = 'count'" > /dev/null
out=$(./build/morca expire lake.events) || fail "morca expire by policy: $out"
echo "$out" >> "$log"
echo "$out" | grep -q "^expired lake.events: snapshots 3 -> 2" || fail "the released snapshot stayed: $out"
snapshots events | tr ' ' '\n' | grep -qx "$P" && fail "the released snapshot $P is still there"
# MORCA_EXPIRE_HOURS=0 turns the sweep off.
: > "$log"
MORCA_EXPIRE_HOURS=0 MORCA_EXPIRE_DELAY_SECONDS=0 ./build/morca tick >> "$log" 2>&1 || fail "morca tick"
grep -q "lake.events" "$log" && fail "MORCA_EXPIRE_HOURS=0 still expired"
echo "ok   expire"
