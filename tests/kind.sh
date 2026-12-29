#!/bin/sh
# morca on a kind cluster (deploy/), each run on a cluster of its own
# (morca.kube). Builds the image, loads it, applies the manifests, and with
# the scheduler's clock fixed just after a fire:
#
# - the toy, registered from the image, is fired, runs as a driver Job and
#   succeeds, morca ui shows it and the driver log the scheduler kept, its
#   driver pod's samples are kept apart from that log, and nothing
#   labelled with it is left;
# - a project's app, declared in its image's morca.toml (morca:apps, morca
#   ui as /opt/morca/bin/hello), gets its Deployment and Service from
#   `morca config apps --kube`, and answers its check with its env, the
#   lake, its secret, its memory limit and MORCA_IMAGE_BYTES; and morca ui,
#   a Deployment of its own (ui.yaml), answers /healthz throughout a
#   restart of the scheduler;
# - fanout's runs get a head and 3 workers each, and the tasks of a run
#   reach all 3; every pod's samples are kept;
# - fanout, registered with a secret, which the scheduler reads from the
#   Secret morca-secrets with the manifests' MORCA_SECRET_FETCH and no AWS,
#   gets it from a Secret of the run's own: the Job and
#   Pods hold only its name, its step sees the value (its length is
#   logged), its driver and tasks print it, yet no pod log, no log under
#   MORCA_LOGS (the driver log the scheduler keeps, the attempts') and not
#   the scheduler's own holds it, and the Secret is gone with the run;
# - a fanout driver pod deleted mid-run is resumed on a new cluster (start
#   2) and succeeds, and the first cluster is gone;
# - with MORCA_VCPU_BUDGET room for one fanout cluster, a toy run queued
#   beside two fanout runs never runs at the same time as either;
# - lake (examples/lake.mojo, in the data image deploy/Dockerfile.data
#   builds) writes an Iceberg table in the warehouse, MinIO in the cluster,
#   and reads it back;
# - every log is in the bucket (MORCA_LOGS is s3://morca/logs for the
#   scheduler and every run pod): the attempts' logs, fanout's timeline, the
#   driver's, head's and workers' logs and their samples; and the S3 keys
#   reach the pods only by reference to the Secret morca-s3, so no Job or Pod
#   in the cluster holds the secret key;
# - pods are sized from their pipeline's memory_gb, with limits: fanout's
#   (0.25) and lake's (0.375) are bigger than the toy's (none: 128Mi), and
#   fanout's head keeps the default;
# - a toy run that holds more than its pod's limit is OOMKilled, its attempt
#   says so, and its retry's pods ask for 1.5 times the memory and succeed;
# - a pod and a Secret a killed scheduler left behind are deleted when it
#   starts again, and the logs, in the bucket, are all still there and on
#   the UI;
# - after that restart, with a driver node selector no node matches, a toy
#   run says it can't be scheduled on its page, alerts once past the start
#   grace and isn't started again, then succeeds once the node is labelled;
#   and a toy run of an image that isn't there says it can't pull it,
#   alerts once, and is cancelled;
# - with the scheduler stopped, the CronJob morca-backup writes a dump to
#   the bucket, which deploy/k8s/restore restores into a new, empty
#   Postgres, and the restarted stack shows the earlier runs.
#
# KEEP_CLUSTER=1 leaves a cluster this made; KIND_CLUSTER names one to use.
# Needs docker, kind, kubectl, curl, jq and the AWS CLI (aws), which reads
# the bucket through a port-forward.
set -eu
cd "$(dirname "$0")/.."
. "$PWD/tests/port.sh"
mkdir -p build
cluster=${KIND_CLUSTER:-morca}
export KUBECONFIG="$PWD/build/kind-$cluster.yaml"
fwd=
s3fwd=
made=
cleanup() {
    [ -z "$fwd" ] || kill "$fwd" 2> /dev/null || true
    [ -z "$s3fwd" ] || kill "$s3fwd" 2> /dev/null || true
    if [ -n "$made" ] && [ "${KEEP_CLUSTER:-0}" != 1 ]; then
        kind delete cluster --name "$cluster"
    fi
}
trap cleanup EXIT
fail() {
    echo "FAIL: $*"
    kubectl -n morca get pods -o wide || true
    kubectl -n morca-runs get pods,jobs,services,secrets -o wide || true
    kubectl -n morca logs deploy/morca-scheduler -c scheduler --tail=40 || true
    # The runs as Postgres has them, the UI's side and its port-forward:
    # "no succeeded toy run on the UI" (#582) can be any of the three.
    q "SELECT id, pipeline, status, starts, error FROM orca.runs ORDER BY id" 2> /dev/null || true
    kubectl -n morca logs deploy/morca-ui --tail=40 2> /dev/null || true
    cat build/kind-forward.log 2> /dev/null || true
    exit 1
}
q() { kubectl -n morca exec statefulset/postgres -- psql -U orca -d orca -Atc "$1"; }
runs() { kubectl -n morca-runs get pods,jobs,services,secrets -l "$1" -o name 2> /dev/null; }
morca_cli() { kubectl -n morca exec deploy/morca-scheduler -c scheduler -- "$@"; }
# Until the SQL says t, for up to $2 seconds.
until_true() {
    i=0
    until [ "$(q "$1")" = t ]; do
        i=$((i + 1)); [ "$i" -lt "$2" ] || fail "waited for: $1"; sleep 1
    done
}
gone() {
    i=0
    while [ -n "$(runs "$1")" ]; do
        i=$((i + 1)); [ "$i" -lt 90 ] || fail "still there: $(runs "$1" | tr '\n' ' ')"; sleep 1
    done
}

command -v aws > /dev/null || { echo "FAIL: kind.sh needs the AWS CLI (aws)"; exit 1; }
# The bucket's keys, as deploy/k8s's local Secret morca-s3 has them.
s3secret=morca-local-s3-secret
# The bucket, through a port-forward to MinIO, with the AWS CLI.
s3() { AWS_ACCESS_KEY_ID=morca-local AWS_SECRET_ACCESS_KEY=$s3secret AWS_REGION=us-east-1 \
    AWS_EC2_METADATA_DISABLED=true aws --endpoint-url "http://127.0.0.1:$s3port" "$@"; }
# Everything under s3://morca/logs, into build/kind-logs.
pull_logs() {
    rm -rf build/kind-logs
    s3 s3 sync --only-show-errors s3://morca/logs build/kind-logs || fail "read the logs in the bucket"
}

docker build -f deploy/Dockerfile -t morca:dev .
docker build -f deploy/k8s/minio.Dockerfile -t morca-minio:dev deploy/k8s
# lake's image: the data environment, liblake and examples/lake.mojo.
docker build -f deploy/Dockerfile.data --build-arg PIPELINES=examples/lake.mojo -t morca:data .
if ! kind get clusters 2> /dev/null | grep -qx "$cluster"; then
    kind create cluster --name "$cluster" --kubeconfig "$KUBECONFIG" --wait 120s
    made=1
else
    kind get kubeconfig --name "$cluster" > "$KUBECONFIG"
fi
kind load docker-image morca:dev morca:data morca-minio:dev --name "$cluster"

kubectl delete namespace morca morca-runs --ignore-not-found --wait
kubectl apply -f deploy/k8s/morca.yaml -f deploy/k8s/runs.yaml \
    -f deploy/k8s/local-secrets.yaml -f deploy/k8s/postgres-backup.yaml -f deploy/k8s/ui.yaml
kubectl -n morca rollout status statefulset/postgres --timeout=180s || fail "postgres"
kubectl -n morca rollout status statefulset/minio --timeout=180s || fail "minio"
free_port s3port
kubectl -n morca port-forward svc/minio "$s3port:9000" > build/kind-minio-forward.log 2>&1 &
s3fwd=$!
i=0
until s3 s3 ls s3://morca > /dev/null 2>&1; do
    i=$((i + 1)); [ "$i" -lt 60 ] || fail "no bucket morca on MinIO"; sleep 1
done
# The clock just after the toy's fire for January (03:00 UTC on 2 February);
# small pods, room for one fanout cluster (100m driver and head, 3 × 100m
# workers) and no more; a run whose heartbeat stops is restarted soon. The
# secret orca/kind-token is morca-secrets' key orca.kind-token, and fanout
# prints and logs the one it's given. A toy run of 2024-05 holds 200 MiB,
# over its 128Mi.
value=kind-s3cr3t-orca/kind-token
kubectl -n morca create secret generic morca-secrets --from-literal=orca.kind-token="$value" > /dev/null
kubectl -n morca set env deployment/morca-scheduler -c scheduler \
    MORCA_NOW=2024-02-02T03:00Z MORCA_STALE_SECONDS=10 \
    MORCA_DRIVER_CPU=100m MORCA_HEAD_CPU=100m MORCA_WORKER_CPU=100m MORCA_POD_MEMORY=128Mi \
    MORCA_VCPU_BUDGET=550m MORCA_FANOUT_SHOW_HOST=1 MORCA_FANOUT_SLEEP=1 \
    MORCA_FANOUT_SECRET=GITHUB_TOKEN MORCA_TOY_GROW=2024-05 \
    MORCA_RUN_ENV=MORCA_FANOUT_SHOW_HOST,MORCA_FANOUT_SLEEP,MORCA_FANOUT_SECRET,MORCA_TOY_GROW
kubectl -n morca rollout status deployment/morca-scheduler --timeout=180s || fail "the scheduler"
morca_cli env MORCA_NOW=2024-02-01T00:00Z morca register --image morca:dev /opt/morca/pipelines/toy \
    || fail "register the toy"

# Not before the UI listens: port-forward exits for good on a refused
# connection, and every later poll then fails (#582).
kubectl -n morca rollout status deployment/morca-ui --timeout=180s || fail "the UI"
free_port port
kubectl -n morca port-forward svc/morca-ui "$port:8270" > build/kind-forward.log 2>&1 &
fwd=$!
base="http://127.0.0.1:$port"
json() { curl -fsS -H 'Accept: application/json' "$base$1"; }
i=0
until [ "$(json '/runs?pipeline=toy' 2> /dev/null | jq -r '[.runs[] | select(.status == "succeeded")] | length')" = 1 ]; do
    i=$((i + 1)); [ "$i" -lt 180 ] || fail "no succeeded toy run on the UI"; sleep 1
done
toy=$(json '/runs?pipeline=toy' | jq -r '.runs[0].id')
[ "$(json "/runs/$toy" | jq -r '.run | "\(.trigger) \(.partitions)"')" = "schedule 2024-01" ] \
    || fail "run $toy: $(json "/runs/$toy")"
[ "$(json "/runs/$toy" | jq .cpu_millis)" = 100 ] || fail "the toy's CPU: $(json "/runs/$toy" | jq .cpu_millis)"
[ "$(q "SELECT pod_memory_mb FROM orca.runs WHERE id = $toy")" = 128 ] || fail "the toy's pod memory"
gone "orca.run=$toy"
curl -fsS "$base/runs/$toy/driver.log" | grep -qx "run succeeded" || fail "the toy's driver log"
# Its driver pod's samples (morca.sample), kept beside the driver log and
# out of it, in the bucket.
pull_logs
cat build/kind-logs/toy/"$toy"/metrics/morca-"$toy"-1-*.jsonl > build/kind-toy-metrics.jsonl \
    || fail "the toy's metrics"
# Its attempt's log, written by its driver pod straight to the bucket.
ls build/kind-logs/toy/"$toy"/*/*/1.log > /dev/null 2>&1 || fail "the toy's attempt logs: $(find build/kind-logs/toy | tr '\n' ' ')"
python3 tests/metrics_ok.py build/kind-toy-metrics.jsonl > /dev/null || fail "the toy's metrics"
! curl -fsS "$base/runs/$toy/driver.log" | grep -q "^orca-sample" || fail "samples in the toy's driver log"
echo "ok   the toy ran as a driver Job, its driver log and metrics were kept, and nothing of it is left"

# A project's app (#565): morca ui on $PORT as the binary hello, declared in
# the image's morca.toml, its database URL a secret.
docker build -q -t morca:apps - > /dev/null << 'EOF'
FROM morca:dev
RUN printf '#!/bin/sh\nMORCA_UI_ADDR=0.0.0.0:$PORT exec morca ui\n' > /opt/morca/bin/hello && chmod +x /opt/morca/bin/hello \
    && printf '[apps.hello]\nport = 8080\ncheck = "/healthz"\nenv = { HELLO = "1" }\nlake = true\nsecrets = { MORCA_DATABASE_URL = "orca/db-url" }\nmemory_gb = 0.25\n' > /opt/morca/morca.toml
ENV MORCA_CONFIG=/opt/morca/morca.toml
EOF
kind load docker-image morca:apps --name "$cluster"
bytes=$(docker image inspect -f '{{.Size}}' morca:apps)
docker run --rm morca:apps config apps --kube --image morca:apps --image-bytes "$bytes" > build/kind-apps.yaml \
    || fail "config apps --kube"
kubectl -n morca create secret generic morca-app-hello \
    --from-literal=MORCA_DATABASE_URL=postgresql://orca:morca-local@postgres.morca.svc:5432/orca > /dev/null
kubectl apply -f build/kind-apps.yaml > /dev/null || fail "apply the app"
kubectl -n morca rollout status deployment/hello --timeout=180s || fail "the app hello"
pod=$(kubectl -n morca get pods -l morca.app=hello -o jsonpath='{.items[0].metadata.name}')
appenv=$(kubectl -n morca exec "$pod" -- env)
for v in PORT=8080 HELLO=1 "MORCA_IMAGE_BYTES=$bytes" MORCA_WAREHOUSE=s3://morca/warehouse AWS_ACCESS_KEY_ID=morca-local \
    MORCA_DATABASE_URL=postgresql://orca:morca-local@postgres.morca.svc:5432/orca; do
    echo "$appenv" | grep -qxF "$v" || fail "the app's env has no $v"
done
[ "$(kubectl -n morca get pod "$pod" -o jsonpath='{.spec.containers[0].resources.limits.memory}')" = 256Mi ] \
    || fail "the app's memory limit"
free_port aport
kubectl -n morca port-forward svc/hello "$aport:8080" > build/kind-app-forward.log 2>&1 &
afwd=$!
i=0
until [ "$(curl -s -o /dev/null -w '%{http_code}' "http://127.0.0.1:$aport/healthz")" = 200 ]; do
    i=$((i + 1)); [ "$i" -lt 30 ] || { kill "$afwd"; fail "the app's /healthz through its Service"; }; sleep 1
done
kill "$afwd"
echo "ok   a project's declared app runs from config apps --kube and answers its check through its Service"
# The UI, a Deployment of its own, stays up while the scheduler is replaced
# (Recreate: the old one goes first).
: > build/kind-ui-up.log
(while :; do curl -s -o /dev/null -w '%{http_code}\n' --max-time 2 "$base/healthz" >> build/kind-ui-up.log; sleep 0.25; done) &
uiloop=$!
kubectl -n morca rollout restart deployment/morca-scheduler > /dev/null
kubectl -n morca rollout status deployment/morca-scheduler --timeout=180s || { kill "$uiloop"; fail "the scheduler's restart"; }
kill "$uiloop"
[ "$(grep -c . build/kind-ui-up.log)" -gt 4 ] || fail "too few UI checks: $(cat build/kind-ui-up.log)"
[ -z "$(grep -vx 200 build/kind-ui-up.log)" ] \
    || fail "the UI's /healthz during the scheduler's restart: $(sort build/kind-ui-up.log | uniq -c | tr '\n' ' ')"
echo "ok   morca ui answered /healthz throughout the scheduler's restart"

# Two fanout runs, one at a time, and a toy run beside them.
morca_cli morca register --image morca:dev --memory-gb 0.25 --secret GITHUB_TOKEN=orca/kind-token /opt/morca/pipelines/fanout > /dev/null \
    || fail "register fanout"
morca_cli morca backfill fanout 2024-01..2024-02 > /dev/null || fail "backfill fanout"
morca_cli morca backfill toy 2024-03 > /dev/null || fail "backfill the toy"
f1=$(q "SELECT min(id) FROM orca.runs WHERE pipeline = 'fanout'")
f2=$(q "SELECT max(id) FROM orca.runs WHERE pipeline = 'fanout'")

# The first: its tasks on all 3 workers, read from the workers' logs while
# they're up.
until_true "SELECT status = 'running' AND heartbeat IS NOT NULL FROM orca.runs WHERE id = $f1" 180
[ "$(runs "orca.run=$f1,orca.role=worker" | grep -c '^pod/')" -eq 3 ] || fail "3 workers for run $f1"
[ "$(runs "orca.run=$f1,orca.role=head" | wc -l | tr -d ' ')" -eq 2 ] || fail "a head pod and service for run $f1"
# Its pods' sizes: memory_gb 0.25 for the driver and workers, requests and
# limits, and the default for the head; a CPU limit on each.
size() { kubectl -n morca-runs get pods -l "orca.run=$f1,orca.role=$1" -o jsonpath='{range .items[*]}{.spec.containers[0].resources.requests.memory}/{.spec.containers[0].resources.limits.memory}/{.spec.containers[0].resources.limits.cpu} {end}'; }
case "$(size worker)" in ("256Mi/256Mi/2 256Mi/256Mi/2 256Mi/256Mi/2 ") ;; (*) fail "run $f1's workers: $(size worker)" ;; esac
case "$(size driver)" in ("256Mi/256Mi/2 ") ;; (*) fail "run $f1's driver: $(size driver)" ;; esac
case "$(size head)" in ("128Mi/128Mi/2 ") ;; (*) fail "run $f1's head: $(size head)" ;; esac
[ "$(q "SELECT pod_memory_mb FROM orca.runs WHERE id = $f1")" = $((4 * 256 + 128)) ] || fail "run $f1's pod memory"
echo "ok   fanout's pods are sized from its memory_gb, with limits"
# Its secret: in its own Secret, and only there.
[ "$(kubectl -n morca-runs get secret "morca-$f1-1-secrets" -o jsonpath='{.data.GITHUB_TOKEN}' | base64 -d)" = "$value" ] \
    || fail "run $f1's Secret"
! kubectl -n morca-runs get jobs,pods -l "orca.run=$f1" -o json | grep -qF "$value" \
    || fail "run $f1's Job or Pods hold its secret's value"
# The S3 keys: by reference to morca-s3 in every container, and the secret
# key in no Job or Pod of the cluster, the scheduler's and MinIO's included.
kubectl -n morca-runs get jobs,pods -l "orca.run=$f1" -o json > build/kind-f1-objects.json
[ "$(jq '[.. | objects | select(.name? == "AWS_SECRET_ACCESS_KEY") | select(.valueFrom.secretKeyRef.name == "morca-s3")] | length' build/kind-f1-objects.json)" -eq 6 ] \
    || fail "run $f1's containers don't all refer to morca-s3 for the secret key"
! kubectl get jobs,pods -A -o json | grep -qF "$s3secret" || fail "a Job or Pod holds the S3 secret key"
hosts=
i=0
: > build/kind-pods.log
while [ "$(q "SELECT status FROM orca.runs WHERE id = $f1")" = running ]; do
    kubectl -n morca-runs logs -l "orca.run=$f1" --prefix --tail=-1 --max-log-requests=10 \
        >> build/kind-pods.log 2> /dev/null || true
    hosts=$( (echo "$hosts"; kubectl -n morca-runs logs -l "orca.run=$f1,orca.role=worker" --prefix --tail=-1 2> /dev/null \
        | sed -n 's|^\[pod/\([^/]*\)/.*trips on .*|\1|p') | sort -u | grep . || true)
    i=$((i + 1)); [ "$i" -lt 300 ] || fail "run $f1 didn't end"; sleep 1
done
[ "$(q "SELECT status FROM orca.runs WHERE id = $f1")" = succeeded ] || fail "run $f1"
[ "$(echo "$hosts" | wc -l | tr -d ' ')" -eq 3 ] || fail "run $f1's tasks reached $(echo "$hosts" | tr '\n' ' ')"

# The second, which starts as the first ends: its driver deleted mid-run.
until_true "SELECT status = 'running' AND heartbeat IS NOT NULL FROM orca.runs WHERE id = $f2" 180
sleep 3
[ "$(q "SELECT status FROM orca.runs WHERE id = $f2")" = running ] || fail "run $f2 ended before its driver could be deleted"
kubectl -n morca-runs delete pod -l "orca.run=$f2,orca.role=driver" --wait=false > /dev/null
gone "orca.run=$f1"
pull_logs
run1=build/kind-logs/fanout/$f1
# A metrics file per pod: the driver's, the head's and the 3 workers'.
pods=$(ls "$run1/metrics" | while read -r f; do
    case "$f" in (*-head.jsonl) echo head ;; (*-worker-*.jsonl) echo worker ;; (*) echo driver ;; esac
done | sort | tr '\n' ' ')
[ "$pods" = "driver head worker worker worker " ] || fail "run $f1's metrics: $pods"
for f in $(ls "$run1/metrics"); do
    cp "$run1/metrics/$f" "build/kind-$f"
    case "$f" in (*-head.jsonl | *-worker-*) rss=--rss ;; (*) rss= ;; esac
    python3 tests/metrics_ok.py $rss "build/kind-$f" > /dev/null || fail "run $f1's $f"
done
echo "ok   fanout's run had its own head and 3 workers, and its tasks reached all 3, each with metrics"
# Its logs, all in the bucket: the attempts' and the timeline, from its
# driver pod, and the driver's, head's and workers' own, which the scheduler
# kept, the workers' with their tasks' lines.
[ -n "$(find "$run1" -mindepth 3 -name '[0-9]*.log')" ] || fail "run $f1's attempt logs: $(find "$run1" | tr '\n' ' ')"
jq -e . "$run1/timeline.json" > /dev/null || fail "run $f1's timeline"
for f in driver.log head.log worker-0.log worker-1.log worker-2.log; do
    grep -q "^--- start 1$" "$run1/$f" || fail "run $f1's $f: $(ls "$run1" | tr '\n' ' ')"
done
cat "$run1"/worker-*.log | grep -q "trips on" || fail "run $f1's workers' logs: no task lines"
! grep -q "^orca-sample" "$run1"/head.log "$run1"/worker-*.log || fail "samples in run $f1's head or worker logs"
echo "ok   fanout's attempt logs, timeline and driver, head and worker logs are in the bucket"
# Its secret reached its step, driver and tasks, masked in every log.
grep -rq "secret \*\*\* of length ${#value}" "$run1" \
    || fail "run $f1's step didn't see its secret"
grep -q "secret \*\*\*$" "$run1"/worker-*.log || fail "run $f1's worker logs in the bucket: no masked secret"
grep -q "worker-.*secret \*\*\*$" build/kind-pods.log || fail "run $f1's workers' logs: no masked secret"
curl -fsS "$base/runs/$f1/driver.log" | grep -q "^secret \*\*\*$" || fail "run $f1's driver log: no masked secret"
! grep -qF "$value" build/kind-pods.log || fail "run $f1's pod logs hold its secret's value"
! grep -rqF "$value" build/kind-logs || fail "a log under MORCA_LOGS holds the secret's value"
! kubectl -n morca logs deploy/morca-scheduler -c scheduler | grep -qF "$value" \
    || fail "the scheduler's log holds the secret's value"
echo "ok   fanout's run got its secret from a Secret of its own, no log holds it, and the Secret went with the run"
until_true "SELECT status = 'succeeded' FROM orca.runs WHERE id = $f2" 300
[ "$(q "SELECT starts FROM orca.runs WHERE id = $f2")" -eq 2 ] || fail "run $f2 started $(q "SELECT starts FROM orca.runs WHERE id = $f2") times"
gone "orca.run=$f2"
echo "ok   a run whose driver was deleted resumed on a new cluster and succeeded"

# The budget: the toy run never beside a fanout run.
until_true "SELECT status = 'succeeded' FROM orca.runs WHERE pipeline = 'toy' AND partitions = '2024-03'" 180
[ "$(q "SELECT count(*) FROM orca.runs t JOIN orca.runs f ON f.pipeline = 'fanout' WHERE t.pipeline = 'toy' AND t.partitions = '2024-03' AND t.started < f.ended AND f.started < t.ended")" -eq 0 ] \
    || fail "the toy ran beside a fanout run over the budget"
echo "ok   the budget kept the toy waiting"

# lake, from the data image, registered by its own morca: a table written
# and read in the warehouse on MinIO.
kubectl -n morca run lake-register --image=morca:data --image-pull-policy=IfNotPresent --restart=Never \
    --env=MORCA_DATABASE_URL=postgresql://orca:morca-local@postgres.morca.svc:5432/orca \
    --command -- morca register --image morca:data --memory-gb 0.375 /opt/morca/pipelines/lake > /dev/null
kubectl -n morca wait --for=jsonpath='{.status.phase}'=Succeeded pod/lake-register --timeout=180s > /dev/null \
    || { kubectl -n morca logs lake-register || true; fail "register lake"; }
kubectl -n morca delete pod lake-register --wait=false > /dev/null
morca_cli morca backfill lake 2024-01 > /dev/null || fail "backfill lake"
lake=$(q "SELECT max(id) FROM orca.runs WHERE pipeline = 'lake'")
until_true "SELECT status IN ('succeeded', 'failed') FROM orca.runs WHERE id = $lake" 300
if [ "$(q "SELECT status FROM orca.runs WHERE id = $lake")" != succeeded ]; then
    kubectl -n morca-runs logs -l "orca.run=$lake" --prefix --tail=100 || true
    q "SELECT s.step, s.partition, s.status, s.error FROM orca.steps s WHERE s.run = $lake" || true
    # The driver log, once the scheduler has kept it.
    i=0
    until s3 s3 cp "s3://morca/logs/lake/$lake/driver.log" - 2> /dev/null; do
        i=$((i + 1)); [ "$i" -lt 30 ] || break; sleep 1
    done
    pull_logs
    find build/kind-logs/lake -name '*.log' -exec sh -c 'echo "== $1"; cat "$1"' _ {} \; || true
    fail "run $lake of lake"
fi
gone "orca.run=$lake"
s3 s3 ls s3://morca/warehouse/kind/rows/metadata/ | grep -q "metadata.json" || fail "no table kind.rows in the warehouse"
pull_logs
grep -q "wrote 3 rows" "build/kind-logs/lake/$lake/write/2024-01/1.log" \
    || fail "lake's write log: $(find build/kind-logs/lake | tr '\n' ' ')"
grep -q "ROWS 3" "build/kind-logs/lake/$lake/count/_run/1.log" || fail "lake's count didn't read 3 rows"
[ "$(q "SELECT pod_memory_mb FROM orca.runs WHERE id = $lake")" = 384 ] || fail "lake's pod memory"
echo "ok   lake wrote and read an Iceberg table on MinIO, its attempt logs in the bucket"

# A toy run over its pod's memory limit: OOMKilled, and its retry's pods ask
# for 1.5 times as much (the toy holds the memory on its first attempt only).
morca_cli morca backfill toy 2024-05 > /dev/null || fail "backfill the toy's 2024-05"
oom=$(q "SELECT max(id) FROM orca.runs WHERE pipeline = 'toy' AND partitions = '2024-05'")
until_true "SELECT count(*) > 0 FROM orca.attempts a JOIN orca.steps s ON s.id = a.step WHERE s.run = $oom AND a.error LIKE 'OOMKilled: %'" 240
why=$(q "SELECT a.error FROM orca.attempts a JOIN orca.steps s ON s.id = a.step WHERE s.run = $oom AND a.error LIKE 'OOMKilled: %'")
echo "$why" | grep -q "(the driver) passed its memory limit, 128 MB, and Kubernetes killed it; its retry asks for 192 MB" \
    || fail "run $oom's attempt: $why"
# Its second start's Job, while it's there.
res=
i=0
while [ -z "$res" ]; do
    res=$(kubectl -n morca-runs get job "morca-$oom-2" -o jsonpath='{.spec.template.spec.containers[0].resources.requests.memory}/{.spec.template.spec.containers[0].resources.limits.memory}' 2> /dev/null || true)
    i=$((i + 1)); [ "$i" -lt 240 ] || fail "no second start for run $oom"; sleep 0.5
done
[ "$res" = 192Mi/192Mi ] || fail "run $oom's retry asks for $res"
until_true "SELECT status = 'succeeded' FROM orca.runs WHERE id = $oom" 240
[ "$(q "SELECT starts || ' ' || pod_memory_mb FROM orca.runs WHERE id = $oom")" = "2 192" ] \
    || fail "run $oom: $(q "SELECT starts || ' ' || pod_memory_mb FROM orca.runs WHERE id = $oom")"
gone "orca.run=$oom"
echo "ok   a toy run over its memory limit was OOMKilled, and its retry asked for 1.5 times as much and succeeded"

# What a killed scheduler left behind.
kill "$fwd"; fwd=
kubectl -n morca scale deployment/morca-scheduler --replicas=0
kubectl -n morca rollout status deployment/morca-scheduler --timeout=60s
# With requests, which the namespace's ResourceQuota insists on.
kubectl apply -f - > /dev/null << 'EOF'
apiVersion: v1
kind: Pod
metadata:
  name: morca-999-1-worker-0
  namespace: morca-runs
  labels: {orca.run: "999", orca.start: "1", orca.role: worker}
spec:
  restartPolicy: Never
  containers:
    - name: main
      image: morca:dev
      imagePullPolicy: IfNotPresent
      command: [sleep, "600"]
      resources: {requests: {cpu: 10m, memory: 16Mi}}
---
apiVersion: v1
kind: Secret
metadata:
  name: morca-999-1-secrets
  namespace: morca-runs
  labels: {orca.run: "999", orca.start: "1", orca.role: secrets}
stringData: {GITHUB_TOKEN: left-behind}
EOF
# For the stuck pods below: a driver node selector no node matches yet, a
# short start grace, and alerts on (to nowhere: orca.alerts records them).
kubectl -n morca set env deployment/morca-scheduler -c scheduler \
    MORCA_KUBE_DRIVER_NODE_SELECTOR=morca.dev/pool=on-demand MORCA_START_SECONDS=20 \
    MORCA_NOTIFY_URL=http://127.0.0.1:9/morca-kind > /dev/null
kubectl -n morca scale deployment/morca-scheduler --replicas=1
kubectl -n morca rollout status deployment/morca-scheduler --timeout=180s || fail "the scheduler again"
gone "orca.run=999"
[ -z "$(runs orca.run)" ] || fail "left over: $(runs orca.run | tr '\n' ' ')"
# The logs outlived the scheduler: in the bucket, and on the new one's UI.
mv build/kind-logs build/kind-logs-before
pull_logs
(cd build/kind-logs-before && find . -type f) | while read -r f; do
    cmp -s "build/kind-logs-before/$f" "build/kind-logs/$f" || fail "$f changed or went when the scheduler restarted"
done
rm -rf build/kind-logs-before
free_port port
kubectl -n morca port-forward svc/morca-ui "$port:8270" > build/kind-forward.log 2>&1 &
fwd=$!
base="http://127.0.0.1:$port"
i=0
until curl -fsS "$base/runs/$f1/driver.log" > build/kind-f1-driver.log 2> /dev/null; do
    i=$((i + 1)); [ "$i" -lt 60 ] || fail "run $f1's driver log on the UI after a restart"; sleep 1
done
grep -q "^secret \*\*\*$" build/kind-f1-driver.log || fail "run $f1's driver log on the UI after a restart"
curl -fsS "$base/runs/$f1/timeline.json" | jq -e . > /dev/null || fail "run $f1's timeline on the UI after a restart"
count=$(q "SELECT a.id FROM orca.attempts a JOIN orca.steps s ON s.id = a.step WHERE s.run = $lake AND s.step = 'count' ORDER BY a.id DESC LIMIT 1")
curl -fsS "$base/runs/$lake/attempts/$count/log" | grep -q "ROWS 3" || fail "lake's count log on the UI after a restart"
echo "ok   the logs are in the bucket and on the UI after the scheduler restarted"

# Pods that can't start hold their run: it says why, alerts once past the
# start grace (20 s), and isn't started again.
held() { json "/runs/$1" | jq -r '.run.held // ""'; }
alerts() { q "SELECT count(*) FROM orca.alerts WHERE kind = 'pod-stuck' AND run = $1"; }
stuck() {
    i=0
    until held "$1" | grep -qF "$2"; do
        i=$((i + 1)); [ "$i" -lt 120 ] || fail "run $1's held: $(held "$1")"; sleep 1
    done
    until_true "SELECT count(*) > 0 FROM orca.alerts WHERE kind = 'pod-stuck' AND run = $1" 60
    sleep 10
    [ "$(q "SELECT status || ' ' || starts FROM orca.runs WHERE id = $1")" = "running 1" ] \
        || fail "run $1 with stuck pods: $(q "SELECT status || ' ' || starts FROM orca.runs WHERE id = $1")"
    [ "$(alerts "$1")" = 1 ] || fail "run $1 alerted $(alerts "$1") times"
}
morca_cli morca backfill toy 2024-07 > /dev/null || fail "backfill the toy's 2024-07"
sel=$(q "SELECT max(id) FROM orca.runs WHERE pipeline = 'toy' AND partitions = '2024-07'")
stuck "$sel" "can't be scheduled (Unschedulable)"
curl -fsS "$base/runs/$sel" | grep -q "Unschedulable" || fail "run $sel's page doesn't say why it's held"
kubectl label nodes --all morca.dev/pool=on-demand > /dev/null
until_true "SELECT status = 'succeeded' FROM orca.runs WHERE id = $sel" 180
[ "$(q "SELECT starts FROM orca.runs WHERE id = $sel")" = 1 ] || fail "run $sel started again"
gone "orca.run=$sel"
echo "ok   a run no node would take said so, alerted once, and ran once a node would"
morca_cli morca register --image morca:missing /opt/morca/pipelines/toy > /dev/null \
    || fail "register the toy with a missing image"
morca_cli morca backfill toy 2024-08 > /dev/null || fail "backfill the toy's 2024-08"
img=$(q "SELECT max(id) FROM orca.runs WHERE pipeline = 'toy' AND partitions = '2024-08'")
stuck "$img" "can't pull its image ("
morca_cli morca cancel "$img" > /dev/null || fail "cancel run $img"
until_true "SELECT status = 'cancelled' FROM orca.runs WHERE id = $img" 60
gone "orca.run=$img"
echo "ok   a run whose image can't be pulled said so, alerted once, and was cancelled"

# A backup, with the scheduler and the UI stopped so nothing changes after
# it or holds a connection, restored into a new Postgres on an empty volume.
kill "$fwd"; fwd=
kubectl -n morca scale deployment/morca-scheduler deployment/morca-ui --replicas=0 > /dev/null
# rollout status is done at 0 replicas while the old pods still shut down, and
# one that then finds the new, empty Postgres creates the schema (#582).
kubectl -n morca wait --for=delete pod -l 'app in (morca-scheduler, morca-ui)' --timeout=120s > /dev/null \
    || fail "the scheduler and the UI, stopping"
kubectl -n morca create job backup-kind --from=cronjob/morca-backup > /dev/null
kubectl -n morca wait --for=condition=complete job/backup-kind --timeout=300s > /dev/null \
    || { kubectl -n morca logs job/backup-kind --all-containers || true; fail "the backup"; }
s3 s3 ls s3://morca/backups/pg/ | grep -q '[0-9]Z\.dump$' || fail "no dump in s3://morca/backups/pg/"
listing="SELECT count(*) || ': ' || string_agg(id || ' ' || pipeline || ' ' || status, ', ' ORDER BY id) FROM orca.runs"
before=$(q "$listing")
kubectl -n morca scale statefulset/postgres --replicas=0 > /dev/null
kubectl -n morca wait --for=delete pod/postgres-0 --timeout=120s > /dev/null 2>&1 || true
kubectl -n morca delete pvc data-postgres-0 --wait > /dev/null
kubectl -n morca scale statefulset/postgres --replicas=1 > /dev/null
kubectl -n morca rollout status statefulset/postgres --timeout=180s > /dev/null || fail "a new postgres"
until_true "SELECT count(*) = 0 FROM information_schema.schemata WHERE schema_name = 'orca'" 60
kubectl apply -f deploy/k8s/restore/restore.yaml > /dev/null
kubectl -n morca wait --for=condition=complete job/morca-restore --timeout=300s > /dev/null \
    || { kubectl -n morca logs job/morca-restore --all-containers || true; fail "the restore"; }
[ "$(q "$listing")" = "$before" ] || fail "the restored runs: $(q "$listing"), not $before"
kubectl -n morca scale deployment/morca-scheduler deployment/morca-ui --replicas=1 > /dev/null
kubectl -n morca rollout status deployment/morca-scheduler --timeout=180s || fail "the scheduler after the restore"
kubectl -n morca rollout status deployment/morca-ui --timeout=180s || fail "the UI after the restore"
free_port port
kubectl -n morca port-forward svc/morca-ui "$port:8270" > build/kind-forward.log 2>&1 &
fwd=$!
base="http://127.0.0.1:$port"
i=0
until [ "$(json "/runs/$f1" 2> /dev/null | jq -r .run.status)" = succeeded ]; do
    i=$((i + 1)); [ "$i" -lt 60 ] || fail "run $f1 on the UI after the restore"; sleep 1
done
[ "$(json '/runs?pipeline=fanout' | jq -r "[.runs[].id | select(. == $f1 or . == $f2)] | length")" = 2 ] \
    || fail "fanout's runs on the UI after the restore"
curl -fsS "$base/runs/$lake/attempts/$count/log" | grep -q "ROWS 3" || fail "lake's count log on the UI after the restore"
echo "ok   a backup in the bucket, restored into a new Postgres, brought the earlier runs back"
echo "ok   kind"
