#!/usr/bin/env python3
"""List or edit the Immich albums that archive their photos and remove them from other albums.

  exclusive-albums.py list
  exclusive-albums.py add    <album name or id>
  exclusive-albums.py remove <album name or id>

An album is exclusive when its description contains #exclusive-archive; the trigger in
yon_exclusive_archiving_albums.sql reads that. URL and key: ~/.config/immich/auth.yml.
"""
import json
import pathlib
import re
import sys
import urllib.request

MARK = "#exclusive-archive"
MARK_RE = re.compile(r"(?:^|\s)" + re.escape(MARK) + r"(?=\s|$)")


def is_exclusive(description):
    return bool(MARK_RE.search(description or ""))


def with_mark(description):
    description = description or ""
    if is_exclusive(description):
        return description
    return f"{description}\n{MARK}" if description else MARK


def without_mark(description):
    return MARK_RE.sub("", description or "").strip()


def call(method, path, body=None):
    text = (pathlib.Path.home() / ".config/immich/auth.yml").read_text()
    cfg = dict(re.findall(r"^(url|key):\s*[\"']?([^\"'\s]+)", text, re.M))
    req = urllib.request.Request(
        cfg["url"].rstrip("/") + path, method=method,
        data=None if body is None else json.dumps(body).encode(),
        headers={"x-api-key": cfg["key"], "Content-Type": "application/json",
                 "Accept": "application/json", "User-Agent": "exclusive-albums"})
    with urllib.request.urlopen(req, timeout=60) as r:
        return json.load(r)


def main(argv):
    if argv == ["list"]:
        for a in sorted(call("GET", "/albums"), key=lambda a: a["albumName"].lower()):
            if is_exclusive(a.get("description")):
                print(a["id"], a["albumName"])
        return
    if len(argv) != 2 or argv[0] not in ("add", "remove"):
        sys.exit(__doc__)
    found = [a for a in call("GET", "/albums") if argv[1] in (a["id"], a["albumName"])]
    if len(found) != 1:
        sys.exit(f"{len(found)} albums match {argv[1]!r}; use the album id")
    album = found[0]
    old = album.get("description") or ""
    new = with_mark(old) if argv[0] == "add" else without_mark(old)
    if is_exclusive(old) != (argv[0] == "add"):
        call("PATCH", f"/albums/{album['id']}", {"description": new})
    print(f"{album['albumName']}: {'exclusive' if argv[0] == 'add' else 'normal'}")


if __name__ == "__main__":
    main(sys.argv[1:])
