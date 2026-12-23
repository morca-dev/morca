"""Snapshot expiry's queries (`morca._internal.expiry`): which datasets morca
committed to, which of their snapshots it still needs, and since when a run may have
written files to one that it can still commit."""

from postgres import Connection, Params


comptime CANCELLED_DAYS = 30
"""How long after its cancel a run keeps the snapshots it read or committed,
and can be resumed though it has some. Not a setting: the expiry and the
resume may be asked of different processes, and must agree."""


def _let_go_sql(t: String) -> String:
    """True for a run of table reference `t` cancelled so long ago that
    `retained` no longer keeps its snapshots."""
    return String(
        "(",
        t,
        ".status = 'cancelled' AND coalesce(",
        t,
        ".ended, ",
        t,
        ".created) < now() - interval '",
        CANCELLED_DAYS,
        " days')",
    )


def lost_snapshots_sql(t: String = "orca.runs") -> String:
    """True for a run of table reference `t` that `retained` has let go and
    that read or committed a snapshot, which may be gone: resumed, a step
    whose commit was expired would commit it again. The attempts are those
    `retained` looks at."""
    return String(
        "(",
        _let_go_sql(t),
        " AND EXISTS (SELECT 1 FROM orca.steps ls JOIN orca.attempts la ON",
        " la.step = coalesce(ls.copied_from, ls.id) JOIN (SELECT attempt,",
        " snapshot_id, dataset FROM orca.reads UNION ALL SELECT attempt,",
        " snapshot_id, dataset FROM orca.commits) lx ON lx.attempt = la.id",
        " WHERE ls.run = ",
        t,
        ".id AND lx.snapshot_id >= 0 AND lx.dataset <> ''))",
    )


def retained(mut conn: Connection, dataset: String) raises -> List[Int64]:
    """The snapshots of `dataset` read or committed by a run that can still
    go on (one that hasn't succeeded, nor been cancelled `CANCELLED_DAYS`
    ago) or by the steps it copied, and those the last run that committed to
    it did, oldest first."""
    var out = List[Int64]()
    for r in conn.query(
        String(
            "WITH live AS (SELECT a.id AS attempt FROM orca.runs r JOIN",
            " orca.steps s ON s.run = r.id JOIN orca.attempts a ON a.step =",
            " coalesce(s.copied_from, s.id) WHERE r.status <> 'succeeded'",
            " AND NOT ",
            _let_go_sql("r"),
            (
                "), last_run AS (SELECT s.run FROM orca.commits c JOIN"
                " orca.attempts a ON a.id = c.attempt JOIN orca.steps s ON s.id"
                " = a.step WHERE c.dataset = $1 ORDER BY c.attempt DESC LIMIT"
                " 1) SELECT DISTINCT snapshot_id FROM (SELECT rd.snapshot_id"
                " FROM orca.reads rd JOIN live ON live.attempt = rd.attempt"
                " WHERE rd.dataset = $1 UNION SELECT c.snapshot_id FROM"
                " orca.commits c JOIN live ON live.attempt = c.attempt WHERE"
                " c.dataset = $1 UNION SELECT c.snapshot_id FROM orca.commits c"
                " JOIN orca.attempts a ON a.id = c.attempt JOIN orca.steps s ON"
                " s.id = a.step WHERE c.dataset = $1 AND s.run IN (SELECT run"
                " FROM last_run)) x WHERE snapshot_id >= 0 ORDER BY snapshot_id"
            ),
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
    those are). A copied step's files are as old as the run it's from.

    A cancelled run holds its files however long ago that was, where
    `retained` lets its snapshots go: a rerun may copy its outputs at any
    time, and nothing refuses that."""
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
