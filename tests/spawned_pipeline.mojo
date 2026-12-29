"""A pipeline whose task says whether its worker ran `main` from the start,
as a local run's workers do so that tasks can use threads (tests/cli.sh)."""

import libc
from std.os import getenv, setenv

from dista import Task
from morca import Ctx, Mapped, Month, Pipeline, Step, Tasks, morca_main


def own_main(x: Int) raises -> Bool:
    return getenv("SPAWNED_MAIN") == String(libc.getpid())


comptime OwnMain = Task[Int, Bool, own_main]
comptime SpawnedTasks = Tasks[OwnMain]


def ask(mut ctx: Ctx, m: Month) raises -> Int:
    ref rt = ctx.runtime[SpawnedTasks]()
    for i in range(20):
        if not rt.take(rt.remote[OwnMain](i)):
            raise Error("a worker was forked, not started")
    return 20


comptime Ask = Step["ask", Month, Int, ask, Mapped]
comptime Spawned = Pipeline["spawned", Ask, tasks=SpawnedTasks]


def main() raises:
    _ = setenv("SPAWNED_MAIN", String(libc.getpid()))
    morca_main[Spawned]()
