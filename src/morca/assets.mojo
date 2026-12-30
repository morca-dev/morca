"""Large files a step or an app needs beside its tables, such as a model or
a dictionary: downloaded from their source once per stack, and kept in the
stack's own bucket for every machine and run after that.

```mojo
from morca.assets import fetch_once

var path = fetch_once(
    "https://example.com/model.safetensors",
    "9f86d081884c7d659a2feaa0c55ad015a3bf4f1b2b0b822cd15d6c15b0f00a08",
    "/var/tmp/models",
)
```

**The asset store** holds each file under its SHA-256: `<store>/<hash>`. It is
`MORCA_ASSETS`, a directory or a location in object storage, and by default
`s3://<bucket>/assets` in the bucket of `MORCA_LOGS`. The default is not in the
warehouse's bucket, which can be public (`morca aws`'s is). With neither
variable in object storage there is no store, and a file is downloaded once per
directory. `morca assets` lists, adds and removes its files.

Several processes may ask for the same file at once: each then fetches it, and
a reader never sees one half written. A file is held in memory while it is
fetched.
"""

import libc
from std.os import getenv, makedirs, remove, stat
from std.os.path import exists, isfile, join
from std.time import perf_counter_ns

from objectstore.crypto import Sha256, sha256_hex, to_hex
from objectstore.fileio import FileIOResolver
from objectstore.http import HttpClient

comptime DOWNLOAD_MS = 1_800_000
"""How long one attempt at a download may take."""
comptime _CHUNK = 8 << 20


def asset_store() -> String:
    """The stack's asset store, without a trailing `/`; empty for none."""
    var set = getenv("MORCA_ASSETS")
    if set:
        return String(set.rstrip("/"))
    var logs = getenv("MORCA_LOGS")
    if not logs.startswith("s3://"):
        return String()
    var rest = String(logs[byte=5:])
    var bucket = String(
        rest[byte = : rest.find("/").or_else(rest.byte_length())]
    )
    return String("s3://", bucket, "/assets") if bucket else String()


def fetch_once(
    url: String, sha256: String, dir: String, name: String = ""
) raises -> String:
    """The path of `dir/<name>`, fetched first unless it is there with the
    SHA-256 `sha256` (64 hex digits). It comes from the asset store if that
    has it, and otherwise from `url`, after which it is copied to the store.

    `name` is by default the last part of `url`'s path, and may have
    directories of its own (`1_Pooling/config.json`). `url` is `https://`,
    `http://`, or anything objectstore reads: `s3://` or a path.

    Raises if what `url` gives has another hash. The store only saves a
    download: a copy there that can't be read or has another hash is passed
    over, and one that can't be written is reported in the log."""
    var hash = _checked_hash(sha256)
    var file = name if name else _name_of(url)
    _check_name(file)
    var path = join(dir if dir else String("."), file)
    if isfile(path) and _hash_file(path) == hash:
        return path^
    var store = asset_store()
    var io = FileIOResolver()
    var t0 = perf_counter_ns()
    if store:
        var at = String(store, "/", hash)
        try:
            if io.new_input(at).exists():
                var body = io.read_all(at)
                if sha256_hex(Span(body)) == hash:
                    _place(path, Span(body))
                    _say(file, len(body), store, t0)
                    return path^
                print(
                    "morca: the copy of",
                    file,
                    "in",
                    store,
                    "has another hash; fetching it again",
                )
        except e:
            print("morca:", file, "not read from", store, ":", e)
    t0 = perf_counter_ns()
    var body = _download(url)
    var got = sha256_hex(Span(body))
    if got != hash:
        raise Error(
            "morca: ",
            _shown(url),
            " has the SHA-256 ",
            got,
            ", expected ",
            hash,
        )
    _place(path, Span(body))
    _say(file, len(body), _shown(url), t0)
    if store:
        try:
            _store(io, store, hash, Span(body))
            print("morca: copied", file, "to", store)
        except e:
            print("morca:", file, "not copied to", store, ":", e)
    return path^


def _say(file: String, size: Int, src: String, t0: Int):
    print(
        "morca: fetched ",
        file,
        " (",
        size,
        " bytes) from ",
        src,
        " in ",
        (Int(perf_counter_ns()) - t0) // 1_000_000,
        " ms",
        sep="",
    )


def _checked_hash(s: String) raises -> String:
    """`s` as the store names it, in lower case."""
    var h = String(s.lower())
    var good = h.byte_length() == 64
    for b in h.as_bytes():
        var digit = b >= UInt8(ord("0")) and b <= UInt8(ord("9"))
        var letter = b >= UInt8(ord("a")) and b <= UInt8(ord("f"))
        good = good and (digit or letter)
    if not good:
        raise Error("morca: not a SHA-256 (64 hex digits): ", s)
    return h^


def _shown(url: String) -> String:
    """`url` as logs may have it: a query can hold a signature or token."""
    return String(url[byte = : url.find("?").or_else(url.byte_length())])


def _name_of(url: String) -> String:
    var shown = _shown(url)
    var u = String(shown[byte = : shown.find("#").or_else(shown.byte_length())])
    var start = u.find("://").or_else(-3) + 3
    var slash = u.rfind("/").or_else(-1)
    if start > 0 and slash < start:
        return String()
    return String(u[byte = slash + 1 :])


def _check_name(name: String) raises:
    """Refuses a name that isn't of a file under the directory."""
    for part in name.split("/"):
        if part == "" or part == "." or part == "..":
            raise Error("morca: not a file name for an asset: '", name, "'")


def _download(url: String) raises -> List[UInt8]:
    if not (url.startswith("https://") or url.startswith("http://")):
        return FileIOResolver().read_all(url)
    var http = HttpClient()
    # Sources such as Hugging Face redirect to where the file is.
    http.follow_redirects = True
    http.timeout_ms = DOWNLOAD_MS
    try:
        var resp = http.get(url)
        if not resp.ok():
            raise Error("HTTP ", resp.status)
        return resp.body.copy()
    except e:
        raise Error(
            "morca: ",
            _shown(url),
            " not downloaded: ",
            String(e).replace(url, _shown(url)),
        )


def _hash_file(path: String) raises -> String:
    var h = Sha256()
    with open(path, "r") as f:
        while True:
            var part = f.read_bytes(_CHUNK)
            if len(part) == 0:
                break
            h.update(Span(part))
    return to_hex(Span(h.digest()))


def _place(path: String, data: Span[UInt8, _]) raises:
    """Writes the file beside `path` and renames it there, so that a reader
    finds all of it or none."""
    var parent = String(path[byte = : path.rfind("/").or_else(0)])
    if parent:
        makedirs(parent, exist_ok=True)
    var tmp = String(path, ".", libc.getpid(), ".", perf_counter_ns(), ".tmp")
    var to = path
    try:
        with open(tmp, "w") as f:
            f.write_bytes(data)
        if libc.rename(tmp.as_c_string_span(), to.as_c_string_span()) != 0:
            raise Error("morca: can't rename ", tmp, " to ", path)
    except e:
        if exists(tmp):
            remove(tmp)
        raise e^


def _store(
    io: FileIOResolver, store: String, hash: String, data: Span[UInt8, _]
) raises:
    var at = String(store, "/", hash)
    if "://" in store:
        # An object appears whole, or not at all.
        io.write(at, data)
    else:
        _place(at, data)


# ── morca assets ────────────────────────────────────────────────────────────
def assets_command(args: List[String]) raises -> Int:
    """`morca assets ls|put|rm`: the files of the asset store."""
    var verb = args[2] if len(args) > 2 else String()
    if not (
        (verb == "ls" and len(args) == 3)
        or ((verb == "put" or verb == "rm") and len(args) == 4)
    ):
        raise Error("usage: morca assets ls | put <file or URL> | rm <hash>")
    var store = asset_store()
    if not store:
        raise Error(
            "morca: no asset store: set MORCA_ASSETS to a directory or"
            " s3://bucket/prefix, or MORCA_LOGS to one in S3"
        )
    var io = FileIOResolver()
    if verb == "ls":
        # The `/` keeps `assets-old/` out of a listing by key prefix.
        for at in io.list(String(store, "/")):
            var hash = String(at[byte = at.rfind("/").or_else(-1) + 1 :])
            try:
                hash = _checked_hash(hash)
            except:
                continue
            print(hash, io.new_input(at).length())
        return 0
    if verb == "put":
        var body = _download(args[3])
        var hash = sha256_hex(Span(body))
        _store(io, store, hash, Span(body))
        print(hash, len(body))
        return 0
    var hash = _checked_hash(args[3])
    var at = String(store, "/", hash)
    if not io.new_input(at).exists():
        raise Error("morca: no asset ", hash, " in ", store)
    io.delete(at)
    print("removed", hash)
    return 0
