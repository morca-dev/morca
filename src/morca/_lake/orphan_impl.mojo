"""Orphan removal inside liblake: `lake_orphans`' work, over iceberg's
`Table.remove_orphan_files`, whose module (`iceberg.orphans`) has the rules:
what counts as referenced, what is never touched, and when it refuses.
"""

from iceberg.catalog.filesystem import Table
from iceberg.orphans import (
    DEFAULT_ORPHAN_AGE_MS,
    MIN_ORPHAN_AGE_MS,
    OrphanOptions,
)

from morca._lake.impl import load_dataset
from morca._lake.names import dataset_path
from morca._lake.orphan import SHOWN, OrphanAsk, OrphanReport


def _check_location(table: Table, dataset: String) raises:
    """Raises unless the table names its files under its dataset's path.
    `ask.before_ms` was worked out by looking for that path in the outputs
    of runs (`morca._internal.db.expiry`), so a table that spells its files
    another way may have some a run still holds."""
    var loc = String(table.metadata.location.rstrip("/"))
    var path = dataset_path(dataset)
    if not loc.endswith(String("/", path)):
        raise Error(
            "morca: ",
            dataset,
            "'s metadata puts it at ",
            loc,
            ", not under ",
            path,
            ", so morca can't tell which of its files a run may still commit",
        )


def remove_orphans(ask: OrphanAsk) raises -> OrphanReport:
    """Removes (or, on a dry run, finds) the files under `ask.dataset`'s
    table that nothing in its metadata references, loaded here afresh, so
    after any expiry's commit. Raises, having removed nothing, when iceberg
    refuses or the age asked for is under a day."""
    var older = ask.older_than_ms
    if older < 0:
        older = DEFAULT_ORPHAN_AGE_MS
    # Before a run raises it, so whether an age is taken doesn't depend on
    # what is running. iceberg checks the age it's given too.
    if older < MIN_ORPHAN_AGE_MS:
        raise Error(
            "morca: orphans must be at least a day old to be removed: a run"
            " may have written files it hasn't committed yet"
        )
    var table = load_dataset(ask.dataset)
    _check_location(table, ask.dataset)
    var options = OrphanOptions(older, ask.dry_run)
    var run: Int64 = 0
    if ask.before_ms >= 0 and options.now_ms - ask.before_ms > older:
        options.older_than_ms = options.now_ms - ask.before_ms
        run = ask.run
    var r = table.remove_orphan_files_with(options)
    var files = List[String]()
    if ask.dry_run:
        for k in range(min(len(r.orphans), SHOWN)):
            files.append(r.orphans[k].location)
    var failure = String()
    if len(r.failed) > 0:
        failure = String(r.failed[0], ": ", r.failures[0])
    return OrphanReport(
        ask.dataset,
        r.dry_run,
        len(r.orphans),
        r.orphan_bytes,
        len(r.deleted),
        r.deleted_bytes,
        len(r.failed),
        failure^,
        r.listed,
        r.referenced,
        r.kept_recent,
        options.older_than_ms,
        run,
        files^,
    )
