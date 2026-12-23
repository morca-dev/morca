"""Table maintenance for a project's datasets: snapshot expiry.

The `morca` binary doesn't link iceberg, so expiry runs in a binary of the
project's own, `bin/morca_maintain.mojo`,

```mojo
from morca.maintain import maintain_main

def main() raises:
    maintain_main()
```

which `morca expire` and the scheduler's periodic expiry run (it is found as
`$MORCA_MAINTAIN`, beside the `morca` binary, or on `PATH`). Run by hand it
takes the snapshots to keep besides the policy's with `--retain`; `morca
expire` works those out from Postgres (`morca._internal.expiry.retained`) and passes
them, which is how a run that can still resume keeps the snapshots it read
and the ones it committed.

    morca_maintain expire <dataset> [--older-than 30d|12h|90m|<ms>]
        [--keep N] [--retain ID,...] [--if-policy] [--dry-run] [--report]
        [--remove-orphans [--orphans-older-than 3d]
        [--orphans-before <ms>] [--orphans-run ID]]

Without `--older-than` and `--keep` the table's own
`history.expire.max-snapshot-age-ms` and `history.expire.min-snapshots-to-keep`
decide (iceberg's defaults where unset: five days, one snapshot);
`--if-policy` expires nothing when the table has no
`history.expire.max-snapshot-age-ms`, which is how the scheduler leaves
tables morca didn't create alone. An expiry gives a table morca's metadata
defaults (`write.metadata.delete-after-commit.enabled`,
`write.metadata.previous-versions-max`) when it lacks them, so its own
commit already deletes the old metadata files it drops from the log. `--report` lists `metadata/` before and
after, to count its files.

`--remove-orphans` then removes the table's orphans: files under it that
nothing in its metadata names, such as those of an attempt that died before
its commit, last modified over `--orphans-older-than` ago (three days; under
a day is refused). It is off unless asked for, runs once the expiry is done
and its line printed, and reads the metadata afresh (`iceberg.orphans` has
the rules). When it's refused, or a delete fails, its own line says why and
the exit code is `ORPHANS_LEFT` (3): the expiry stands. A file a run wrote
and hasn't committed looks just like an orphan, and the run may commit it
weeks later, so `--orphans-before` keeps every file modified since that
moment (Unix milliseconds), whatever its age. `morca expire` works it out
from Postgres (`morca._internal.expiry.orphan_hold`); this command can't, so
it removes nothing without it. A dry run needs none.

Both commands run inside liblake (`lake_expire`, `lake_orphans`, `lake_data`,
#471), as
`morca.tables` does, so `morca_maintain` compiles no iceberg; with
`-D MORCA_LAKE_SOURCE=1` the library's code is compiled in instead.
"""

from std.sys import argv, exit

from morca._lake.abi import Enc
from morca._lake.client import api
import morca._lake.calls as lake
from morca._lake.expire import ExpireAsk, Expiry
from morca._lake.orphan import ORPHANS_LEFT, OrphanAsk, OrphanReport


comptime USAGE = """usage:
  morca_maintain expire <dataset> [--older-than 30d|12h|90m|<ms>] [--keep N]
      [--retain ID,...] [--if-policy] [--dry-run] [--report]
      [--remove-orphans [--orphans-older-than 3d] [--orphans-before <ms>]
      [--orphans-run ID]]
  morca_maintain data <dataset> [--snapshot ID] [--where COL:OP:VALUE]...
      [--columns A,B] [--sort [-]COL] [--offset N] [--limit N]
      [--chart-x COL --chart-y A,B [--chart-agg avg|sum]] [--csv PATH]
      [--max-rows N] [--seconds S] [--memory-mb M] [--no-partitions]
      [--no-rows]"""


def parse_duration_ms(text: String) raises -> Int64:
    """`30d`, `12h`, `90m`, `45s` or plain milliseconds."""
    if text.byte_length() == 0:
        raise Error("morca: an empty duration")
    var unit: Int64 = 1
    var digits = text
    if text.endswith("d"):
        unit = 86_400_000
    elif text.endswith("h"):
        unit = 3_600_000
    elif text.endswith("m"):
        unit = 60_000
    elif text.endswith("s"):
        unit = 1_000
    if unit != 1:
        digits = String(text[byte = : text.byte_length() - 1])
    try:
        var n = Int64(Int(digits))
        if n < 0:
            raise Error("negative")
        return n * unit
    except:
        raise Error("morca: not a duration: ", text, " (30d, 12h, 90m, ms)")


def expire_dataset(ask: ExpireAsk) raises -> Expiry:
    """Expires `ask.dataset`'s snapshots, inside liblake
    (`morca._lake.expire_impl`): older than `ask.older_than_ms` ago (or by
    the table's properties when that is -1), keeping at least `ask.keep`
    (or the table's `history.expire.min-snapshots-to-keep`) and every
    snapshot in `ask.retain`."""
    var b = lake.expire(api(), ask.encode())
    return Expiry.decode(b)


def remove_orphans(ask: OrphanAsk) raises -> OrphanReport:
    """Removes `ask.dataset`'s orphans, inside liblake
    (`morca._lake.orphan_impl`); raises, with nothing removed, when it's
    refused."""
    var b = lake.orphans(api(), ask.encode())
    return OrphanReport.decode(b)


def _orphans_after(expiry: Expiry, ask: OrphanAsk) -> Bool:
    """The orphan removal after `expiry`, and its line; whether all of it
    was done."""
    if expiry.skipped:
        print("orphans ", ask.dataset, ": left alone too", sep="")
        return True
    try:
        var r = remove_orphans(ask)
        print(r)
        return r.failed == 0
    except e:
        print("orphans ", ask.dataset, ": refused, none removed: ", e, sep="")
        return False


def data_text(args: List[String]) raises -> String:
    """What `morca_maintain data` prints for `args` (those after `data`),
    read inside liblake (`morca._lake.dataread`)."""
    var e = Enc()
    e.strs(args)
    var b = lake.data(api(), e)
    return String(unsafe_from_utf8=Span(b))


def _usage(msg: String = ""):
    if msg:
        print(msg)
    print(USAGE)


def maintain_main() raises:
    """The `morca_maintain` command (see the module doc)."""
    var args = List[String]()
    for a in argv():
        args.append(String(a))
    if len(args) >= 3 and args[1] == "data":
        # The UI's data view (morca._lake.dataread, in liblake).
        var rest = List[String]()
        for k in range(2, len(args)):
            rest.append(args[k])
        print(data_text(rest))
        return
    if len(args) < 3 or args[1] != "expire":
        _usage()
        raise Error("morca_maintain: expected `expire <dataset>`")
    var dataset = args[2]
    var older: Int64 = -1
    var keep = -1
    var retain = List[Int64]()
    var if_policy = False
    var dry_run = False
    var report = False
    var orphans = False
    var orphan_age: Int64 = -1
    var orphans_before: Int64 = -1
    var orphans_run: Int64 = 0
    var i = 3
    while i < len(args):
        var a = args[i]
        if a == "--older-than" and i + 1 < len(args):
            older = parse_duration_ms(args[i + 1])
            i += 2
        elif a == "--keep" and i + 1 < len(args):
            keep = Int(args[i + 1])
            i += 2
        elif a == "--retain" and i + 1 < len(args):
            for part in args[i + 1].split(","):
                if part.byte_length() > 0:
                    retain.append(Int64(Int(String(part))))
            i += 2
        elif a == "--if-policy":
            if_policy = True
            i += 1
        elif a == "--dry-run":
            dry_run = True
            i += 1
        elif a == "--report":
            report = True
            i += 1
        elif a == "--remove-orphans":
            orphans = True
            i += 1
        elif a == "--orphans-older-than" and i + 1 < len(args):
            orphan_age = parse_duration_ms(args[i + 1])
            i += 2
        elif a == "--orphans-before" and i + 1 < len(args):
            orphans_before = Int64(Int(args[i + 1]))
            i += 2
        elif a == "--orphans-run" and i + 1 < len(args):
            orphans_run = Int64(Int(args[i + 1]))
            i += 2
        else:
            _usage()
            raise Error("morca_maintain: unknown argument: ", a)
    if not orphans and (orphan_age >= 0 or orphans_before >= 0):
        raise Error("morca_maintain: --orphans-* go with --remove-orphans")
    if orphans and not dry_run and orphans_before < 0:
        raise Error(
            "morca_maintain: --remove-orphans needs --orphans-before, the"
            " moment since which a run may have written files it can still"
            " commit; `morca expire --remove-orphans` works it out"
        )
    var done = expire_dataset(
        ExpireAsk(dataset, older, keep, retain^, if_policy, dry_run, report)
    )
    # Flushed, so it's told even if the removal is killed for its time.
    print(done, flush=True)
    if orphans and not _orphans_after(
        done,
        OrphanAsk(dataset, orphan_age, orphans_before, orphans_run, dry_run),
    ):
        exit(ORPHANS_LEFT)
