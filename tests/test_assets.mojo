"""`morca.assets`: where the store is, and that a file is fetched from its
source once, from the store after that, and never with another hash.
tests/assets.sh runs it over S3 (MinIO), with `morca assets`."""

from std.os import listdir, makedirs, remove, setenv, unsetenv
from std.os.path import exists
from std.testing import TestSuite, assert_equal, assert_false, assert_raises
from std.testing import assert_true

from objectstore.crypto import sha256_hex

from morca.assets import asset_store, fetch_once


def _root(name: String) raises -> String:
    var root = String("build/test_assets/", name)
    for d in ["src", "store", "a", "b"]:
        var dir = String(root, "/", d)
        makedirs(dir, exist_ok=True)
        for f in listdir(dir):
            remove(String(dir, "/", f))
    _ = setenv("MORCA_ASSETS", root + "/store/")
    return root^


def _put(path: String, text: String) raises:
    with open(path, "w") as f:
        f.write(text)


def _get(path: String) raises -> String:
    with open(path, "r") as f:
        return f.read()


def test_store() raises:
    _ = unsetenv("MORCA_ASSETS")
    _ = unsetenv("MORCA_LOGS")
    _ = setenv("MORCA_WAREHOUSE", "s3://public/warehouse")
    assert_equal(asset_store(), "")
    _ = setenv("MORCA_LOGS", "/var/logs")
    assert_equal(asset_store(), "")
    _ = setenv("MORCA_LOGS", "s3://own/logs")
    assert_equal(asset_store(), "s3://own/assets")
    _ = setenv("MORCA_LOGS", "s3://own")
    assert_equal(asset_store(), "s3://own/assets")
    _ = setenv("MORCA_ASSETS", "s3://other/files/")
    assert_equal(asset_store(), "s3://other/files")
    _ = unsetenv("MORCA_ASSETS")
    _ = unsetenv("MORCA_LOGS")
    _ = unsetenv("MORCA_WAREHOUSE")


def test_fetched_once() raises:
    var root = _root("once")
    var src = root + "/src/model.bin"
    var hash = sha256_hex(String("weights"))
    _put(src, "weights")
    assert_equal(fetch_once(src, hash, root + "/a"), root + "/a/model.bin")
    assert_equal(_get(root + "/a/model.bin"), "weights")
    assert_equal(_get(root + "/store/" + hash), "weights")
    # The source is gone: another machine's directory comes from the store,
    # and one that has the file needs neither.
    remove(src)
    assert_equal(
        _get(fetch_once(src, hash.upper(), root + "/b", "w.bin")), "weights"
    )
    remove(root + "/store/" + hash)
    _ = fetch_once(src, hash, root + "/a")
    # No temporary file is left.
    assert_equal(len(listdir(root + "/a")), 1)
    assert_equal(len(listdir(root + "/store")), 0)


def test_other_hash() raises:
    var root = _root("hash")
    var src = root + "/src/model.bin"
    var hash = sha256_hex(String("weights"))
    _put(src, "changed")
    with assert_raises(contains="expected " + hash):
        _ = fetch_once(src, hash, root + "/a")
    assert_false(exists(root + "/a/model.bin"))
    assert_equal(len(listdir(root + "/store")), 0)
    # A file and a copy with another hash are both replaced.
    _put(src, "weights")
    _put(root + "/a/model.bin", "half")
    _put(root + "/store/" + hash, "half")
    assert_equal(_get(fetch_once(src, hash, root + "/a")), "weights")
    assert_equal(_get(root + "/store/" + hash), "weights")


def test_store_failing() raises:
    """A store that can't be written costs a download, not the step."""
    var root = _root("failing")
    var src = root + "/src/model.bin"
    _put(src, "weights")
    _ = setenv("MORCA_ASSETS", src + "/not-a-directory")
    var hash = sha256_hex(String("weights"))
    assert_equal(_get(fetch_once(src, hash, root + "/a")), "weights")


def test_no_store() raises:
    var root = _root("none")
    _ = unsetenv("MORCA_ASSETS")
    _ = unsetenv("MORCA_LOGS")
    var src = root + "/src/model.bin"
    _put(src, "weights")
    var hash = sha256_hex(String("weights"))
    assert_equal(_get(fetch_once(src, hash, root + "/a")), "weights")


def test_refused() raises:
    var hash = sha256_hex(String("weights"))
    for bad in ["", "abc", "../" + hash[byte=3:], "z" + hash[byte=1:]]:
        with assert_raises(contains="not a SHA-256"):
            _ = fetch_once("/x/model.bin", String(bad), "build")
    for bad in ["../up", "/abs", "a//b", "dir/"]:
        with assert_raises(contains="not a file name"):
            _ = fetch_once("/x/model.bin", hash, "build", String(bad))
    for url in ["https://example.com", "https://example.com/", "/x/"]:
        with assert_raises(contains="not a file name"):
            _ = fetch_once(String(url), hash, "build")


def test_token_kept_out() raises:
    """A URL's query, which can sign it, isn't in the error."""
    var hash = sha256_hex(String("weights"))
    var said = String()
    try:
        _ = fetch_once("http://127.0.0.1:9/m.bin?token=hush", hash, "build")
    except e:
        said = String(e)
    assert_true("http://127.0.0.1:9/m.bin" in said, said)
    assert_false("hush" in said, said)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
