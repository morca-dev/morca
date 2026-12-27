"""Paths made absolute, for the command line and for where datasets are."""

import libc


def absolute(path: String) raises -> String:
    """`path`, made absolute against the working directory."""
    if path.startswith("/"):
        return path
    var buf = List[UInt8](length=4096, fill=0)
    var r = libc.getcwd(buf.unsafe_ptr(), 4096)
    if not r:
        raise Error("absolute: getcwd failed")
    var n = 0
    while buf[n] != 0:
        n += 1
    var cwd = String(from_utf8_lossy=Span(buf)[:n])
    var rel = path.removeprefix("./")
    return String(cwd, "/", rel)
