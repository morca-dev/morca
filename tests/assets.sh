#!/bin/sh
# The asset store in S3 (morca.assets), over a throwaway MinIO
# (scripts/with-minio.sh): a file is downloaded from its source once, through
# a redirect, and by the next machine from the bucket of MORCA_LOGS; and
# `morca assets` puts, lists and removes files with no database.
set -eu
cd "$(dirname "$0")/.."
scripts/mojo-build.sh -I src $DEP_INC tests/assets/fetch.mojo -o build/assets-fetch
scripts/mojo-build.sh -I src $DEP_INC bin/scheduler.mojo -o build/morca
W=$(mktemp -d "${TMPDIR:-/tmp}/morca-assets.XXXXXX")
pid=
trap '[ -z "$pid" ] || kill "$pid" 2> /dev/null || true; rm -rf "$W"' EXIT INT TERM
fail() {
    echo "FAIL: $*"
    [ ! -f "$W/out" ] || cat "$W/out"
    exit 1
}
unset MORCA_DATABASE_URL MORCA_ASSETS || true
export MORCA_LOGS="$MORCA_S3_BUCKET/logs"

python3 tests/assets/source.py "$W/requests" > "$W/port" &
pid=$!
i=0
until [ -s "$W/port" ]; do
    i=$((i + 1))
    [ "$i" -lt 100 ] || fail "the source didn't start"
    sleep 0.1
done
url="http://127.0.0.1:$(cat "$W/port")/model.bin?sig=hush"
hash=$(python3 -c 'import hashlib; print(hashlib.sha256(bytes(range(256)) * 40000).hexdigest())')
size=10240000

./build/assets-fetch "$url" "$hash" "$W/a" > "$W/out" 2>&1 || fail "the first fetch"
[ "$(tail -n 1 "$W/out")" = "$W/a/model.bin" ] || fail "not the file's path"
grep -q "copied model.bin to $MORCA_S3_BUCKET/assets" "$W/out" || fail "not copied to the store"
! grep -q hush "$W/out" || fail "the URL's signature is in the log"
[ "$(wc -l < "$W/requests" | tr -d ' ')" = 2 ] || fail "not one download and its redirect"

./build/assets-fetch "$url" "$hash" "$W/b" > "$W/out" 2>&1 || fail "the second fetch"
grep -q "from $MORCA_S3_BUCKET/assets in" "$W/out" || fail "not from the store"
[ "$(wc -l < "$W/requests" | tr -d ' ')" = 2 ] || fail "downloaded from the source again"
cmp "$W/a/model.bin" "$W/b/model.bin" || fail "the store's copy differs"
echo "ok   downloaded once, then from the bucket"

[ "$(./build/morca assets ls)" = "$hash $size" ] || fail "assets ls: $(./build/morca assets ls)"
echo dictionary > "$W/words"
put=$(./build/morca assets put "$W/words")
seeded=${put% *}
[ "$(./build/morca assets ls | wc -l | tr -d ' ')" = 2 ] || fail "assets ls after put"
# A source nobody can reach, seeded: the store has it.
./build/assets-fetch http://127.0.0.1:9/words "$seeded" "$W/a" > "$W/out" 2>&1 || fail "a seeded file"
cmp "$W/words" "$W/a/words" || fail "the seeded file differs"
./build/morca assets rm "$seeded" > /dev/null
[ "$(./build/morca assets ls)" = "$hash $size" ] || fail "assets ls after rm"
if ./build/morca assets rm "$seeded" > "$W/out" 2>&1; then fail "removed twice"; fi
grep -q "no asset $seeded" "$W/out" || fail "rm of a missing asset"
if MORCA_LOGS=/var/logs ./build/morca assets ls > "$W/out" 2>&1; then fail "ls with no store"; fi
grep -q "no asset store" "$W/out" || fail "no store isn't said"
echo "ok   morca assets put, ls, rm"
