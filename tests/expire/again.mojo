"""Commits a month's rows to lake.again in one step, whose output is that
commit's snapshot, and counts the rows of that snapshot in the next
(tests/expire_cancelled.sh). While AGAIN_FAIL is a step's name, that step
fails: load once it has committed, count before it reads."""

from std.os import getenv

from morca import Ctx, Mapped, Month, Monthly, Pipeline, Step, morca_main
from morca.tables import append, table
from rows import dataset, rows


def _maybe_fail(step: String) raises:
    if getenv("AGAIN_FAIL") == step:
        raise Error("AGAIN_FAIL is ", step)


def load(mut ctx: Ctx, m: Month) raises -> Int64:
    var t = dataset(ctx, "lake.again")
    var snapshot = append(ctx, t, rows(String(m), 3))
    _maybe_fail("load")
    return snapshot


def count(mut ctx: Ctx, snapshot: Int64) raises -> Int64:
    _maybe_fail("count")
    var n = 0
    var t = table(ctx, "lake.again")
    for b in t.scan().use_snapshot(snapshot).to_batches():
        n += b.num_rows
    return Int64(n)


comptime Load = Step["load", Month, Int64, load, Mapped, writes=["lake.again"]]
comptime Count = Step[
    "count",
    Int64,
    Int64,
    count,
    Mapped,
    after=Load,
    reads=["lake.again"],
]
comptime Again = Pipeline["again", Load, Count, partitions=Monthly["2024-01"]]


def main() raises:
    morca_main[Again]()
