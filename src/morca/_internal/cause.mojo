"""A likely cause for a failure, read from its error text, for the alerts
(`morca._internal.alerts`): which outside service failed, so an alert can say
"the S3 bucket answered 503" rather than leave it to the first line of one
run's error.

`classify` names the cause of one error:

| Kind | From | Target |
|---|---|---|
| `s3` | objectstore's `s3: VERB bucket[/key]: HTTP n ...` | the bucket |
| `http` | `... https://host/...: HTTP n` (a 5xx or a 429) | the host |
| `network` | curl's can't resolve, can't connect, operation or connection timed out, connection reset | the host, when the error names one |
| `memory` | out of memory, OOM-killed, or a process killed (signal 9, exit 137) | empty |

Anything else is no cause: the run's own error says more than a guess
would. `same` says whether two errors share a cause, which is how the alerts
count how widespread it is, and `cause_line` and `probe_line` write what the
alert adds. `likely_cause` puts them together over the last hour's failed
attempts, and `trip_cause` does for a watchdog `failing` trip.
"""

from std.os import getenv

from objectstore.fileio import FileIOResolver
from objectstore.s3 import S3Client
from objectstore.sigv4 import QueryParam

import morca._internal.db.notify as notify_db
from morca._internal.db.notify import RecentError
from morca._internal.state import State


@fieldwise_init
struct Cause(Copyable, Movable):
    var kind: String
    """`s3`, `http`, `network`, `memory`, or empty for none."""
    var target: String
    """The bucket or host; may be empty."""
    var status: Int
    """The HTTP status, or 0."""
    var code: String
    """The service's error code, such as `ServiceUnavailable` or
    `SlowDown`; may be empty."""

    def found(self) -> Bool:
        return self.kind.byte_length() > 0

    def same(self, other: Cause) -> Bool:
        """The same kind of failure of the same bucket or host: S3's and
        HTTP's 5xx counted together, a 429 apart."""
        if self.kind != other.kind or self.target != other.target:
            return False
        return _band(self.status) == _band(other.status)

    def what(self) -> String:
        """The failure in a few words, as an alert names it."""
        if self.kind == "s3":
            return String(
                "S3 bucket ",
                self.target,
                " answered HTTP ",
                self.status,
                _paren(self.code),
            )
        if self.kind == "http":
            return String(
                self.target, " answered HTTP ", self.status, _paren(self.code)
            )
        if self.kind == "network":
            if self.target:
                return String("couldn't reach ", self.target, _paren(self.code))
            return String("network error", _paren(self.code))
        if self.kind == "memory":
            return String("out of memory", _paren(self.code))
        return String()


def _band(status: Int) -> Int:
    if status == 429:
        return 429
    return status // 100


def _paren(code: String) -> String:
    if not code:
        return String()
    return String(" (", code, ")")


def none() -> Cause:
    return Cause(String(), String(), 0, String())


def _after(text: String, marker: String) -> Int:
    """The byte just past `marker`'s first place in `text`, or -1."""
    var at = text.find(marker).or_else(-1)
    if at < 0:
        return -1
    return at + marker.byte_length()


def _status_at(text: String, at: Int) -> Int:
    """The digits at `at`, as a number, or 0."""
    var b = text.as_bytes()
    var n = 0
    var i = at
    while i < len(b) and b[i] >= UInt8(ord("0")) and b[i] <= UInt8(ord("9")):
        n = n * 10 + Int(b[i] - UInt8(ord("0")))
        i += 1
    return n


def _letter(c: UInt8) -> Bool:
    return (c >= UInt8(ord("A")) and c <= UInt8(ord("Z"))) or (
        c >= UInt8(ord("a")) and c <= UInt8(ord("z"))
    )


def _upper(c: UInt8) -> Bool:
    return c >= UInt8(ord("A")) and c <= UInt8(ord("Z"))


def _word_at(text: String, at: Int) -> String:
    """The error code or reason phrase at `at`: S3's `SlowDown`, or HTTP's
    `Bad Gateway`, capitalized words up to anything else."""
    var b = text.as_bytes()
    var i = at
    while i < len(b) and b[i] == UInt8(ord(" ")):
        i += 1
    var start = i
    var end = i
    while i < len(b) and _upper(b[i]):
        while i < len(b) and _letter(b[i]):
            i += 1
        end = i
        if i + 1 < len(b) and b[i] == UInt8(ord(" ")) and _upper(b[i + 1]):
            i += 1
        else:
            break
    return String(text[byte=start:end])


def _until(text: String, at: Int, stops: String) -> String:
    """`text` from `at` up to the first byte in `stops`, or its end."""
    var b = text.as_bytes()
    var s = stops.as_bytes()
    var i = at
    while i < len(b):
        var stop = False
        for c in s:
            if b[i] == c:
                stop = True
        if stop:
            break
        i += 1
    return String(text[byte=at:i])


def _http_status(text: String) -> Tuple[Int, String]:
    """The status and code after `: HTTP `, or (0, "")."""
    var at = _after(text, ": HTTP ")
    if at < 0:
        return (0, String())
    var status = _status_at(text, at)
    var digits = String(status).byte_length()
    return (status, _word_at(text, at + digits))


def _host(text: String) -> String:
    """The host of the first http(s) URL in `text`, or empty."""
    for scheme in [String("https://"), String("http://")]:
        var at = _after(text, scheme)
        if at >= 0:
            return _until(text, at, "/:? '\"")
    return String()


def classify(error: String) -> Cause:
    """The likely cause of `error`, or `none()`."""
    var lower = error.lower()

    var s3 = _after(error, "s3: ")
    if s3 >= 0:
        var verb_end = _after(String(error[byte=s3:]), " ")
        var hs = _http_status(error)
        if verb_end > 0 and hs[0] > 0:
            var target = _until(error, s3 + verb_end, "/: ")
            return Cause(String("s3"), target^, hs[0], hs[1])

    var hs = _http_status(error)
    if hs[0] >= 500 or hs[0] == 429:
        return Cause(String("http"), _host(error), hs[0], hs[1])

    var network: List[Tuple[String, String]] = [
        (String("could not resolve host"), String("DNS")),
        (String("couldn't resolve host"), String("DNS")),
        (String("name or service not known"), String("DNS")),
        (String("connection refused"), String("connection refused")),
        (String("couldn't connect"), String("can't connect")),
        (String("failed to connect"), String("can't connect")),
        (String("connection reset"), String("connection reset")),
        (String("operation timed out"), String("timed out")),
        (String("connection timed out"), String("timed out")),
        (String("timeout was reached"), String("timed out")),
    ]
    for n in network:
        if n[0] in lower:
            var target = _host(error)
            if not target:
                var at = _after(lower, "resolve host: ")
                if at >= 0:
                    target = _until(error, at, " \n")
            return Cause(String("network"), target^, 0, n[1])

    var memory: List[Tuple[String, String]] = [
        (String("out of memory"), String()),
        (String("oom-kill"), String("OOM killed")),
        (String("oomkilled"), String("OOM killed")),
        (String("signal 9"), String("killed")),
        (String("sigkill"), String("killed")),
        (String("exit code 137"), String("killed")),
        (String("exited 137"), String("killed")),
    ]
    for m in memory:
        if m[0] in lower:
            return Cause(String("memory"), String(), 0, m[1])
    return none()


def _ago(seconds: Int) -> String:
    if seconds < 90:
        return String(seconds, " s")
    return String((seconds + 30) // 60, " min")


def cause_line(
    c: Cause, attempts: Int, pipelines: Int, first_ago: Int
) -> String:
    """`Likely cause: ...`, with how widespread it was in the last hour:
    `attempts` failed attempts of `pipelines` pipelines, the first
    `first_ago` seconds ago."""
    var out = String("Likely cause: ", c.what())
    if attempts > 1:
        out.write(
            "; ",
            attempts,
            " failed attempts",
            String(" in ", pipelines, " pipelines") if pipelines
            > 1 else String(),
            " in the last hour, the first ",
            _ago(first_ago),
            " ago",
        )
    out.write(".")
    return out^


def probe_line(c: Cause, status: Int, error: String) -> String:
    """What checking the bucket now found: `status` the HTTP status of a
    one-key LIST (0 when it didn't answer), `error` why not. Empty when
    the check says nothing: the control host can't read the bucket."""
    if status >= 200 and status < 300:
        return String(
            "Checked now: ", c.target, " answers again (HTTP ", status, ")."
        )
    if status == 401 or status == 403:
        return String()
    if status > 0:
        return String(
            "Checked now: ", c.target, " still answers HTTP ", status, "."
        )
    var why = classify(error)
    return String(
        "Checked now: ",
        c.target,
        " doesn't answer",
        String(" (", why.code, ")") if why.code else String(),
        ".",
    )


# ---------------------------------------------------------------------------
# Causes
# ---------------------------------------------------------------------------


def _probe(c: Cause) -> String:
    """`probe_line` for a one-key LIST of `c`'s bucket, sent once with a 5 s
    timeout from the control host's `AWS_*` environment; empty for a cause
    that isn't a bucket, or with `MORCA_NOTIFY_PROBE=0`."""
    if c.kind != "s3" or not c.target or getenv("MORCA_NOTIFY_PROBE") == "0":
        return String()
    try:
        var client = S3Client(
            FileIOResolver().s3_config_for(String("s3://", c.target, "/"))
        )
        client.http.timeout_ms = 5000
        client.set_max_retries(0)
        var params: List[QueryParam] = [
            QueryParam("list-type", "2"),
            QueryParam("max-keys", "1"),
        ]
        var r = client.request("GET", c.target, "", params)
        return probe_line(c, r.status, String())
    except e:
        return probe_line(c, 0, String(e))


def cause_of(errors: List[RecentError], error: String) -> String:
    """`cause_line` for `error` over `errors` (the last hour's failed
    attempts), without the check; empty when it names no cause."""
    var c = classify(error)
    if not c.found():
        return String()
    var attempts = 0
    var first = 0
    var pipelines = List[String]()
    for r in errors:
        if not classify(r.error).same(c):
            continue
        attempts += 1
        first = max(first, r.ago)
        if r.pipeline not in pipelines:
            pipelines.append(r.pipeline)
    return cause_line(c, attempts, len(pipelines), first)


def likely_cause(mut db: State, error: String) raises -> String:
    """`cause_of` the last hour's failed attempts, with what checking it
    now found on a second line; empty when `error` names no cause."""
    var c = classify(error)
    if not c.found():
        return String()
    var line = cause_of(notify_db.recent_errors(db.conn), error)
    var probe = _probe(c)
    if probe:
        line.write("\n", probe)
    return line^


def common_error(errors: List[RecentError], pipelines: List[String]) -> String:
    """Of `pipelines`' failed attempts in `errors`, the error whose cause
    the most share; empty when none names a cause."""
    var causes = List[Cause]()
    var samples = List[String]()
    var counts = List[Int]()
    for r in errors:
        if r.pipeline not in pipelines:
            continue
        var c = classify(r.error)
        if not c.found():
            continue
        var k = -1
        for i in range(len(causes)):
            if causes[i].same(c):
                k = i
        if k < 0:
            causes.append(c^)
            samples.append(r.error)
            counts.append(1)
        else:
            counts[k] += 1
    var best = -1
    for i in range(len(counts)):
        if best < 0 or counts[i] > counts[best]:
            best = i
    if best < 0:
        return String()
    return samples[best]


def trip_cause(mut db: State, pipelines: List[String]) -> String:
    """`likely_cause` of the most common cause of `pipelines`' failed
    attempts in the last hour, for a `failing` trip; empty when they name
    none, or on any error."""
    try:
        var errors = notify_db.recent_errors(db.conn)
        var error = common_error(errors, pipelines)
        if not error:
            return String()
        return likely_cause(db, error)
    except e:
        print("morca: notify: can't look for a cause:", e)
        return String()
