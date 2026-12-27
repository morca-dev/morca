"""One statement on a run's SQLite file, printed as the sqlite3 command does.

    python3 tests/sql.py DB SQL              rows as a|b|c, NULL as nothing
    python3 tests/sql.py --lock SECONDS DB   hold the write lock that long

The sqlite3 command itself is in conda-forge's `sqlite`, which can't be
installed beside the Mojo package of that name. A busy file is waited for,
5 s at most.
"""

import sqlite3
import sys
import time


def main(args):
    if args[0] == "--lock":
        con = sqlite3.connect(args[2], timeout=5, isolation_level=None)
        con.execute("BEGIN EXCLUSIVE")
        time.sleep(float(args[1]))
        con.execute("COMMIT")
        return
    con = sqlite3.connect(args[0], timeout=5, isolation_level=None)
    for row in con.execute(args[1]):
        print("|".join("" if v is None else str(v) for v in row))


main(sys.argv[1:])
