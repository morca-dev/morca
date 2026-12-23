"""Writes a month's rows to lake.handoff in one step and commits the files in
the next, which fails while HANDOFF_FAIL is set (tests/expire.sh): the first
step's output names files no metadata does."""

from std.os import getenv

from morca import Ctx, Mapped, Month, Monthly, Pipeline, Step, morca_main
from morca.tables import (
    DataFiles,
    Schema,
    append_files,
    ensure_table,
    table,
    write_files,
)
from rows import SCHEMA, rows


def write(mut ctx: Ctx, m: Month) raises -> DataFiles:
    var t = ensure_table(ctx, "lake.handoff", Schema.parse(SCHEMA))
    return write_files(t, rows(String(m), 3))


def commit(mut ctx: Ctx, files: DataFiles) raises -> Int64:
    if getenv("HANDOFF_FAIL"):
        raise Error("HANDOFF_FAIL is set")
    var t = table(ctx, "lake.handoff")
    return append_files(ctx, t, files)


comptime Write = Step[
    "write", Month, DataFiles, write, Mapped, writes=["lake.handoff"]
]
comptime Commit = Step[
    "commit",
    DataFiles,
    Int64,
    commit,
    Mapped,
    after=Write,
    writes=["lake.handoff"],
]
comptime Handoff = Pipeline[
    "handoff", Write, Commit, partitions=Monthly["2024-01"]
]


def main() raises:
    morca_main[Handoff]()
