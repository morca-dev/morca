"""Orphan removal as it crosses liblake: what `morca_maintain expire
--remove-orphans` asks for once the expiry is done (`OrphanAsk`), and what
the removal did (`OrphanReport`), each encoded in `morca._lake.abi`'s way.
No iceberg here; the library's `morca._lake.orphan_impl` does the work.
"""

from morca._lake.abi import Dec, Enc, RawDec


comptime ORPHANS_LEFT = 3
"""`morca_maintain expire`'s exit code when the expiry was done but the
orphan removal asked for wasn't, or not wholly: refused, or a delete
failed."""

comptime SHOWN = 20
"""How many files a dry run names; it counts them all."""


@fieldwise_init
struct OrphanAsk(Copyable, Movable):
    """One dataset's orphan removal."""

    var dataset: String
    var older_than_ms: Int64
    """Remove what was last modified longer ago than this; -1 for iceberg's
    default, three days. Under a day is refused."""
    var before_ms: Int64
    """Keep what was modified at or after this moment (Unix milliseconds)
    whatever its age, for the runs that may still commit it; -1 for none."""
    var run: Int64
    """The run `before_ms` is for, to name in the report; 0 for none."""
    var dry_run: Bool

    def encode(self) -> Enc:
        var e = Enc()
        e.str(self.dataset)
        e.int(self.older_than_ms)
        e.int(self.before_ms)
        e.int(self.run)
        e.bool(self.dry_run)
        return e^

    @staticmethod
    def decode(addr: Int, n: Int) raises -> Self:
        var d = RawDec(addr, n)
        var dataset = d.str()
        var older = d.int()
        var before = d.int()
        var run = d.int()
        var dry_run = d.bool()
        return Self(dataset^, older, before, run, dry_run)


@fieldwise_init
struct OrphanReport(Copyable, Movable, Writable):
    """What one dataset's orphan removal did, for the line `morca_maintain`
    prints after the expiry's."""

    var dataset: String
    var dry_run: Bool
    var found: Int
    """The orphans: removed, or that would be."""
    var found_bytes: Int
    var deleted: Int
    var deleted_bytes: Int
    var failed: Int
    var failure: String
    """The first file that couldn't be deleted, and why."""
    var listed: Int
    var referenced: Int
    var kept_recent: Int
    """Unreferenced, but too young to remove."""
    var older_than_ms: Int64
    """The age that decided: the one asked for, or more for `run`."""
    var run: Int64
    """The run the age was raised for; 0 when it wasn't."""
    var files: List[String]
    """On a dry run, the first `SHOWN` orphans."""

    def encode(self) -> Enc:
        var e = Enc()
        e.str(self.dataset)
        e.bool(self.dry_run)
        e.int(Int64(self.found))
        e.int(Int64(self.found_bytes))
        e.int(Int64(self.deleted))
        e.int(Int64(self.deleted_bytes))
        e.int(Int64(self.failed))
        e.str(self.failure)
        e.int(Int64(self.listed))
        e.int(Int64(self.referenced))
        e.int(Int64(self.kept_recent))
        e.int(self.older_than_ms)
        e.int(self.run)
        e.strs(self.files)
        return e^

    @staticmethod
    def decode(b: Span[UInt8, _]) raises -> Self:
        var d = Dec(b)
        var dataset = d.str()
        var dry_run = d.bool()
        var found = Int(d.int())
        var found_bytes = Int(d.int())
        var deleted = Int(d.int())
        var deleted_bytes = Int(d.int())
        var failed = Int(d.int())
        var failure = d.str()
        var listed = Int(d.int())
        var referenced = Int(d.int())
        var kept_recent = Int(d.int())
        var older = d.int()
        var run = d.int()
        var files = d.strs()
        return Self(
            dataset^,
            dry_run,
            found,
            found_bytes,
            deleted,
            deleted_bytes,
            failed,
            failure^,
            listed,
            referenced,
            kept_recent,
            older,
            run,
            files^,
        )

    def write_to(self, mut w: Some[Writer]):
        if self.dry_run:
            w.write(
                "dry run orphans ",
                self.dataset,
                ": would remove ",
                self.found,
                " files, ",
                self.found_bytes,
                " bytes",
            )
        else:
            w.write(
                "orphans ",
                self.dataset,
                ": removed ",
                self.deleted,
                " files, ",
                self.deleted_bytes,
                " bytes",
            )
        w.write(
            " (older than ",
            self.older_than_ms // 3_600_000,
            " h); kept ",
            self.kept_recent,
            " newer; listed ",
            self.listed,
            " files, ",
            self.referenced,
            " referenced",
        )
        if self.run > 0:
            w.write(
                "; kept what was written since run ",
                self.run,
                " began, which may still commit it",
            )
        if self.failed > 0:
            w.write("; couldn't delete ", self.failed, ", first ", self.failure)
        for f in self.files:
            w.write("\n  ", f)
        if len(self.files) > 0 and self.found > len(self.files):
            w.write("\n  and ", self.found - len(self.files), " more")
