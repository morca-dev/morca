"""Snapshot expiry's queries (`morca._internal.expiry`): which datasets morca
committed to, which of their snapshots it still needs, and since when a run may have
written files to one that it can still commit."""

from postgres import Connection, Params


def retained(mut conn: Connection, dataset: String) raises -> List[Int64]:
    """The snapshots of `dataset` a live run read or committed, and those
    the last run that committed to it did, oldest first."""
    var out = List[Int64]()
    for r in conn.query(
        (
            "WITH live AS (SELECT a.id AS attempt FROM orca.attempts a JOIN"
            " orca.steps s ON s.id = a.step JOIN orca.runs r ON r.id = s.run"
            " WHERE r.status NOT IN ('succeeded', 'cancelled')), last_run AS"
            " (SELECT s.run FROM orca.commits c JOIN orca.attempts a ON a.id ="
            " c.attempt JOIN orca.steps s ON s.id = a.step WHERE c.dataset ="
            " $1 ORDER BY c.attempt DESC LIMIT 1) SELECT DISTINCT snapshot_id"
            " FROM (SELECT rd.snapshot_id FROM orca.reads rd JOIN live ON"
            " live.attempt = rd.attempt WHERE rd.dataset = $1 UNION SELECT"
            " c.snapshot_id FROM orca.commits c JOIN live ON live.attempt ="
            " c.attempt WHERE c.dataset = $1 UNION SELECT c.snapshot_id FROM"
            " orca.commits c JOIN orca.attempts a ON a.id = c.attempt JOIN"
            " orca.steps s ON s.id = a.step WHERE c.dataset = $1 AND s.run IN"
            " (SELECT run FROM last_run)) x WHERE snapshot_id >= 0 ORDER BY"
            " snapshot_id"
        ),
        Params().text(dataset),
    ):
        out.append(r.int64("snapshot_id"))
    return out^


@fieldwise_init
struct Hold(Copyable, Movable):
    """The moment since which an uncommitted file may be a run's."""

    var before_ms: Int64
    """Unix milliseconds."""
    var run: Int64
    """The run it's for, or 0 for none (then it's now)."""


def orphan_hold(mut conn: Connection, path: String) raises -> Hold:
    """The start of the oldest run that may still commit a file it has
    written under `path` (`namespace/table`), or now, less an hour in case
    the clocks differ (`morca._internal.expiry.orphan_hold` says which runs
    those are). A copied step's files are as old as the run it's from."""
    var row = conn.query(
        (
            "SELECT (extract(epoch FROM coalesce(h.since, now()) - interval '1"
            " hour') * 1000)::bigint AS before_ms, coalesce(h.run, 0)::bigint"
            " AS run FROM (SELECT 1) one LEFT JOIN LATERAL (SELECT r.id AS run,"
            " least(r.created, r.started) AS since FROM orca.runs r WHERE"
            " r.status NOT IN ('succeeded', 'cancelled', 'failed', 'deferred',"
            " 'queued') OR (r.status <> 'succeeded' AND r.ended > now() -"
            " interval '1 hour') UNION ALL SELECT r.id, least(o.created,"
            " o.started) FROM orca.runs r JOIN orca.steps s ON s.run = r.id"
            " JOIN orca.steps f ON f.id = coalesce(s.copied_from, s.id) JOIN"
            " orca.runs o ON o.id = f.run WHERE r.status <> 'succeeded' AND"
            " position(convert_to($1, 'UTF8') IN s.output) > 0 ORDER BY since"
            " LIMIT 1) h ON true"
        ),
        Params().text(String(path, "/")),
    ).row(0)
    return Hold(row.int64("before_ms"), row.int64("run"))


def committed(mut conn: Connection) raises -> List[String]:
    """Every dataset morca has committed to, by name."""
    var out = List[String]()
    for r in conn.query(
        "SELECT DISTINCT dataset FROM orca.commits WHERE dataset IS NOT"
        " NULL AND dataset <> '' ORDER BY dataset"
    ):
        out.append(r.text("dataset"))
    return out^
