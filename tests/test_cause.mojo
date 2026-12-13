"""Likely causes read from error text (`morca._internal.cause`): what each
kind of error is taken for, which errors count as the same cause, and the
lines an alert adds."""

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from morca._internal.cause import (
    cause_line,
    cause_of,
    classify,
    common_error,
    probe_line,
)
from morca._internal.db.notify import RecentError

comptime S3_LIST = (
    "morca: can't load mojo.repos: s3: LIST census-mlake-dev: HTTP 503"
    " ServiceUnavailable: Service is unable to handle request."
)
comptime S3_PUT = (
    "morca: can't create mojo.refreshed: s3: PUT"
    " census-mlake-dev/warehouse/mojo/refreshed/metadata/00000-0e8f.claim: HTTP"
    " 503 ServiceUnavailable: Service is u..."
)


def test_s3() raises:
    var c = classify(S3_LIST)
    assert_equal(c.kind, "s3")
    assert_equal(c.target, "census-mlake-dev")
    assert_equal(c.status, 503)
    assert_equal(c.code, "ServiceUnavailable")
    var put = classify(S3_PUT)
    assert_equal(put.target, "census-mlake-dev")
    assert_true(c.same(put))
    assert_equal(
        c.what(),
        "S3 bucket census-mlake-dev answered HTTP 503 (ServiceUnavailable)",
    )
    # A 404 is the step's own business, not an outage; it isn't a 5xx, so
    # it isn't the same cause as one either.
    var missing = classify(
        "s3: GET b/k: HTTP 404 NoSuchKey: The specified key does not exist."
    )
    assert_equal(missing.kind, "s3")
    assert_false(missing.same(c))


def test_http() raises:
    var c = classify(
        "GET https://api.github.com/repos/x/y: HTTP 502 Bad Gateway"
    )
    assert_equal(c.kind, "http")
    assert_equal(c.target, "api.github.com")
    assert_equal(c.status, 502)
    assert_equal(c.code, "Bad Gateway")
    var limited = classify("GET https://api.github.com/graphql: HTTP 429")
    assert_equal(limited.status, 429)
    assert_false(limited.same(c))
    # gharchive's missing hour is a 404: no cause.
    assert_false(
        classify(
            "2025-06-12 hour 17: GET"
            " https://data.gharchive.org/2025-06-12-17.json.gz: HTTP 404"
        ).found()
    )


def test_network() raises:
    var c = classify(
        "curl: Could not resolve host: api.github.com (GET"
        " https://api.github.com/x)"
    )
    assert_equal(c.kind, "network")
    assert_equal(c.target, "api.github.com")
    assert_equal(c.code, "DNS")
    assert_equal(c.what(), "couldn't reach api.github.com (DNS)")
    # morca's own step limit isn't the network.
    assert_false(classify("step fetch timed out after 2h").found())


def test_memory_and_none() raises:
    assert_equal(classify("the step was OOM-killed at 4 GB").kind, "memory")
    assert_equal(classify("process killed by signal 9").code, "killed")
    assert_false(classify("every poll failed").found())
    assert_false(classify("a step in a room of 8 GB failed").found())
    assert_false(classify("").found())


def _errors() -> List[RecentError]:
    var out: List[RecentError] = [
        RecentError(String("mojo_issues"), String(S3_LIST), 1500),
        RecentError(String("mojo_refresh"), String(S3_PUT), 600),
        RecentError(String("mojo_refresh"), String(S3_PUT), 3100),
        RecentError(String("mojo_refresh"), String("boom"), 100),
        RecentError(String("mojo_live"), String(S3_LIST), 1700),
    ]
    return out^


def test_cause_of() raises:
    assert_equal(
        cause_of(_errors(), S3_PUT),
        (
            "Likely cause: S3 bucket census-mlake-dev answered HTTP 503"
            " (ServiceUnavailable); 4 failed attempts in 3 pipelines in the"
            " last hour, the first 52 min ago."
        ),
    )
    assert_equal(cause_of(_errors(), "boom"), "")
    # Just the one: no count.
    var one: List[RecentError] = [RecentError(String("a"), String(S3_LIST), 30)]
    assert_equal(
        cause_of(one, S3_LIST),
        (
            "Likely cause: S3 bucket census-mlake-dev answered HTTP 503"
            " (ServiceUnavailable)."
        ),
    )


def test_common_error() raises:
    var refresh: List[String] = [String("mojo_refresh")]
    assert_equal(common_error(_errors(), refresh), S3_PUT)
    var none: List[String] = [String("other")]
    assert_equal(common_error(_errors(), none), "")


def test_probe_line() raises:
    var c = classify(S3_LIST)
    assert_equal(
        probe_line(c, 200, ""),
        "Checked now: census-mlake-dev answers again (HTTP 200).",
    )
    assert_equal(
        probe_line(c, 503, ""),
        "Checked now: census-mlake-dev still answers HTTP 503.",
    )
    assert_equal(probe_line(c, 403, ""), "")
    assert_equal(
        probe_line(c, 0, "curl: Timeout was reached"),
        "Checked now: census-mlake-dev doesn't answer (timed out).",
    )
    assert_equal(
        cause_line(c, 2, 1, 45),
        (
            "Likely cause: S3 bucket census-mlake-dev answered HTTP 503"
            " (ServiceUnavailable); 2 failed attempts in the last hour, the"
            " first 45 s ago."
        ),
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
