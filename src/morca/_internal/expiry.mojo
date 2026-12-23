"""Snapshot expiry, the scheduler's half: what morca still needs of a
dataset's history, and the binary that does the expiring.

Expiring needs iceberg, which the `morca` binary doesn't link, so it runs in
the project's `morca_maintain` binary (`morca._internal.maintain`). This side decides
what must survive whatever the table's policy says, from Postgres:

- **the snapshots a run that can still go on has read.** A step's reads are
  pinned: a retry or `resume` scans the snapshot the first attempt read,
  so a queued, running, deferred or failed run keeps every snapshot its
  attempts read, and a cancelled one, which can be resumed too, for
  `CANCELLED_DAYS` (30) after its cancel. Then they are let go, or a run
  nobody resumes would keep them for good, and resuming it is refused
  (`morca._internal.db.expiry.lost_snapshots_sql`). A succeeded run is done.
- **the snapshots such a run committed.** A retry finds the commits its
  step made before it was killed by looking through the table's snapshots
  (`morca.tables.find_commit`); one that was expired would be committed a
  second time.
- **both, of the steps such a run copied** (`morca rerun`): the attempts are
  those of the run they're from, which may have succeeded, but the outputs
  copied can name their snapshots.
- **every snapshot of the last run that committed to the dataset**, so an
  expiry never leaves fewer than one run's worth of history.

What expiry costs: `morca lineage` and the UI's dataset and snapshot pages
read Postgres only, so they still show an expired snapshot, what made it
and what it was made from; but the snapshot itself is gone from the table,
so it can no longer be read (time travel, `use_snapshot`), and a `rebuild`
reruns the pipelines from the current data, not from it.

**Orphans.** With `--remove-orphans` (or, for the scheduler's sweep,
`MORCA_EXPIRE_ORPHAN_HOURS`) the expiry is followed by the removal of files
in the table's directories that no metadata names. A file a run has written
and not committed is one of those, and its age says nothing of whether the
run still will. `orphan_hold` finds since when such files may have been
written, and everything modified after that is kept:

- **a running run** may commit whatever it has written since it was made,
  however long it goes on, and so may one that ended in the last hour,
  whose process may have been in the middle of a commit;
- **a run that isn't running** has lost what its attempts held in memory: a
  resume writes those files again. But a step's output is kept, and one
  that holds data file entries (`DataFiles`) is handed to the next step,
  which commits them. A failed, deferred or cancelled run can be resumed at
  any time, and a rerun copies the outputs of the run it's from. So one that
  hasn't succeeded holds the files since the run that made such an output,
  which is known by the table's path being in it, as an entry has its
  file's whole path. A cancelled run's files have no thirty days, as its
  snapshots do: a rerun of it is never refused.

What isn't seen: a run recorded elsewhere (in memory, in SQLite, in another
database over the same warehouse) or another writer, which only the age
protects; an output that names files in some form of its own (compressed,
say); and a rerun, asked for later, of a run that succeeded without
committing the files its output names.
"""

from std.os import getenv
from std.os.path import exists
from std.sys import argv

import morca._internal.db.expiry as expiry_db

from morca._internal.state import State
from morca._lake.names import dataset_path


comptime MAINTAIN_BINARY = String("morca_maintain")


def retained(mut db: State, dataset: String) raises -> List[Int64]:
    """The snapshots of `dataset` morca still needs (see the module doc)."""
    return expiry_db.retained(db.conn, dataset)


def orphan_hold(mut db: State, dataset: String) raises -> expiry_db.Hold:
    """Since when a file of `dataset` may be one a run has still to commit
    (see the module doc)."""
    return expiry_db.orphan_hold(db.conn, dataset_path(dataset))


def expirable(mut db: State) raises -> List[String]:
    """Every dataset morca has committed to, by name."""
    return expiry_db.committed(db.conn)


def maintain_binary() -> String:
    """`$MORCA_MAINTAIN`, else `morca_maintain` beside this binary, else on
    `PATH`; empty when there is none."""
    var set = getenv("MORCA_MAINTAIN")
    if set:
        return set
    var me = String(argv()[0])
    var slash = me.rfind("/").or_else(-1)
    if slash >= 0:
        var beside = String(me[byte = : slash + 1], MAINTAIN_BINARY)
        if exists(beside):
            return beside
    for dir in getenv("PATH").split(":"):
        if dir.byte_length() == 0:
            continue
        var p = String(dir, "/", MAINTAIN_BINARY)
        if exists(p):
            return p
    return String()


def expire_argv(
    mut db: State,
    binary: String,
    dataset: String,
    older_than: String = "",
    keep: String = "",
    dry_run: Bool = False,
    report: Bool = False,
    remove_orphans: Bool = False,
    orphans_older_than: String = "",
) raises -> List[String]:
    """The `morca_maintain expire` command line for `dataset`: the policy
    given, or the table's own (`--if-policy`, so a table without one is
    left alone), and `--retain` with what morca still needs. With
    `remove_orphans`, also what removes them, and the hold on it."""
    var a: List[String] = [binary, String("expire"), dataset]
    if older_than:
        a.append(String("--older-than"))
        a.append(older_than)
    else:
        a.append(String("--if-policy"))
    if keep:
        a.append(String("--keep"))
        a.append(keep)
    var keep_ids = retained(db, dataset)
    if len(keep_ids) > 0:
        var ids = String()
        for k in range(len(keep_ids)):
            ids.write("," if k > 0 else "", keep_ids[k])
        a.append(String("--retain"))
        a.append(ids^)
    if dry_run:
        a.append(String("--dry-run"))
    if report:
        a.append(String("--report"))
    if remove_orphans:
        a.append(String("--remove-orphans"))
        if orphans_older_than:
            a.append(String("--orphans-older-than"))
            a.append(orphans_older_than)
        var hold = orphan_hold(db, dataset)
        a.append(String("--orphans-before"))
        a.append(String(hold.before_ms))
        a.append(String("--orphans-run"))
        a.append(String(hold.run))
    return a^
