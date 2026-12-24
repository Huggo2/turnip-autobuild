#!/usr/bin/env python3
import csv
import hashlib
import json
import re
import sys
from pathlib import Path

manifest = Path(sys.argv[1])
scripts = Path(__file__).resolve().parent


def sha(path):
    value = path.read_text().strip()
    if not re.fullmatch(r"[0-9a-f]{40}", value):
        raise SystemExit(f"Invalid source SHA: {path}")
    return value


def rows(name, columns):
    with (manifest / name).open(newline="") as stream:
        return [[row[column] for column in columns] for row in csv.DictReader(stream, delimiter="\t", quoting=csv.QUOTE_NONE)]


inputs = {
    "mesa": sha(manifest / "mesa-sha.txt"),
    "mrs": rows("mrs.tsv", ("iid", "status", "head_sha")),
    "patches": rows("patches.tsv", ("filename", "sha256", "status")),
    "tree": sha(manifest / "source-tree.txt"),
    "workflow": hashlib.sha256((scripts.parent / ".github/workflows/build.yml").read_bytes()).hexdigest(),
    "scripts": [[path.name, hashlib.sha256(path.read_bytes()).hexdigest()] for path in sorted(scripts.iterdir()) if path.is_file()],
}
digest = hashlib.sha256(json.dumps(inputs, sort_keys=True, separators=(",", ":")).encode()).hexdigest()
(manifest / "input-fingerprint.txt").write_text(digest + "\n")
