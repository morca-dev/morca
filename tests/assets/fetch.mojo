"""What tests/assets.sh runs as a step would: fetch_once <url> <sha256> <dir>."""

from std.sys import argv

from morca.assets import fetch_once


def main() raises:
    var a = argv()
    print(fetch_once(String(a[1]), String(a[2]), String(a[3])))
