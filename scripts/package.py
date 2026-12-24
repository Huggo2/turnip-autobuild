#!/usr/bin/env python3
"""Package an Android Turnip driver and release notes."""
import argparse
import datetime as dt
import json
import html
import os
from pathlib import Path
import re
import struct
import subprocess
import sys
import tempfile
import zipfile

MESA_URL = "https://gitlab.freedesktop.org/mesa/mesa"
LIB = "libvulkan_freedreno.so"


def require(condition, message):
    if not condition:
        raise ValueError(message)



def line(path, pattern):
    text = path.read_text(encoding="utf-8").strip()
    require(re.fullmatch(pattern, text), f"invalid {path.name}")
    return text


def rows(path, columns):
    lines = path.read_text(encoding="utf-8").splitlines()
    require(lines and lines[0] == "\t".join(columns), f"bad header in {path.name}")
    values = [s.split("\t") for s in lines[1:]]
    require(all(len(row) == len(columns) for row in values), f"bad row in {path.name}")
    return values


def release_name():
    tag = os.getenv("RELEASE_TAG", "turnip-" + dt.datetime.now(dt.timezone.utc).strftime("%d.%m.%Y") + "-R1")
    require(re.fullmatch(r"turnip-[0-9]{2}\.[0-9]{2}\.[0-9]{4}-R[1-9][0-9]*", tag), "invalid RELEASE_TAG")
    dt.datetime.strptime(tag[7:17], "%d.%m.%Y")
    return "Turnip-" + tag[7:]


def git(mesa, *args):
    return subprocess.check_output(["git", "-C", str(mesa), *args], text=True).strip()


def changelog(mesa, base):
    previous = os.getenv("PREVIOUS_MESA_SHA", "")
    if not previous:
        return ["First build; no previous Mesa revision."]
    require(re.fullmatch("[0-9a-f]{40}", previous), "invalid PREVIOUS_MESA_SHA")
    require(subprocess.run(["git", "-C", str(mesa), "merge-base", "--is-ancestor", previous, base]).returncode == 0,
            "previous Mesa revision is not an ancestor of current Mesa main")
    log = git(mesa, "log", "--format=%H%x09%s", previous + ".." + base, "--", "src/freedreno",
              "src/gallium/drivers/freedreno", "src/gallium/winsys/freedreno")
    if not log:
        return ["No upstream Freedreno/Turnip changes since the previous build."]
    changes = []
    for line in log.splitlines():
        sha, _, subject = line.partition("\t")
        changes.append(f"- [{sha[:12]}]({MESA_URL}/-/commit/{sha}) {subject or '(no subject)'}")
    return changes


def android_api(data):


    require(len(data) >= 64 and data[:7] == b"\x7fELF\x02\x01\x01"
            and struct.unpack_from("<HHI", data, 16) == (3, 183, 1),
            "driver is not a little-endian AArch64 ELF shared object")
    phoff = struct.unpack_from("<Q", data, 32)[0]
    size, count = struct.unpack_from("<HH", data, 54)
    require(size == 56 and count and phoff + count * size <= len(data), "invalid ELF program headers")
    for pos in range(phoff, phoff + count * size, size):
        typ, _, off, _, _, length, _, _ = struct.unpack_from("<IIQQQQQQ", data, pos)
        if typ != 4:
            continue
        end = off + length
        require(end <= len(data), "truncated ELF note")
        while off + 12 <= end:
            namesz, descsz, kind = struct.unpack_from("<III", data, off)
            name = off + 12
            desc = name + ((namesz + 3) & ~3)
            off = desc + ((descsz + 3) & ~3)
            require(off <= end, "invalid ELF note lengths")
            if kind == 1 and data[name:name + namesz] == b"Android\0" and descsz >= 4:
                api = struct.unpack_from("<I", data, desc)[0]
                require(21 <= api < 1000, "invalid Android arm64 API level")
                return api
    raise ValueError("driver has no Android target API note")


def add(z, name, data):

    entry = zipfile.ZipInfo(name)
    entry.create_system = 3
    entry.external_attr = 0o100644 << 16
    z.writestr(entry, data, compress_type=zipfile.ZIP_DEFLATED)


def package(mesa, manifest, driver, out):
    shortsha = "[0-9a-f]{40}"
    fingerprint = (manifest / "input-fingerprint.txt").read_text(encoding="utf-8")
    require(re.fullmatch(r"[0-9a-f]{64}\n?", fingerprint), "invalid input-fingerprint.txt")
    fingerprint = fingerprint.rstrip("\n")
    base, head, tree = [line(manifest / f, shortsha)
                        for f in ("mesa-sha.txt", "source-sha.txt", "source-tree.txt")]
    actual = subprocess.check_output(["git", "-C", str(mesa), "rev-parse", "HEAD", "HEAD^{tree}"],
                                     text=True).splitlines()
    require(actual == [head, tree], "Mesa checkout does not match the prepared source manifest")
    require(subprocess.run(["git", "-C", str(mesa), "merge-base", "--is-ancestor", base, head]).returncode == 0,
            "upstream Mesa revision is not an ancestor of the prepared source")
    version = line(mesa / "VERSION", r"[0-9]+\.[0-9]+\.[0-9]+(?:-[A-Za-z0-9._+-]+)?")
    name = release_name()
    changes = changelog(mesa, base)
    subject = git(mesa, "show", "-s", "--format=%s", base)
    mr_notes = []
    for iid, status, sha, url, title in rows(manifest / "mrs.tsv", ("iid", "status", "head_sha", "url", "title")):
        require(re.fullmatch("[1-9][0-9]*", iid) and re.fullmatch(shortsha, sha)
                and url == f"{MESA_URL}/-/merge_requests/{iid}"
                and status in {"merged-in-main", "included-by-earlier-mr", "merged-for-build"}
                and title.strip(),
                "invalid MR in source manifest")
        title = re.sub(r"([\\`*_{}\[\]])", r"\\\1", html.escape(title, quote=False)).replace("@", "&#64;")
        mr_notes.append(f"- [!{iid}]({url}) — {title} ({status}) · [head `{sha[:12]}`]({MESA_URL}/-/commit/{sha})")
    patch_notes = []
    patch_statuses = {"applied": "applied", "already-applied": "already applied (skipped)",
                      "conflict-skipped": "**conflict — skipped**",
                      "ambiguous-skipped": "**ambiguous — skipped**"}
    for filename, digest, status in rows(manifest / "patches.tsv", ("filename", "sha256", "status")):
        require(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._+ -]*\.patch", filename)
                and re.fullmatch("[0-9a-f]{64}", digest)
                and status in patch_statuses, "invalid patch in source manifest")
        patch_notes.append(f"- `patches/{filename}` — {patch_statuses[status]}")
    data = driver.read_bytes()
    api = android_api(data)
    meta = {"schemaVersion": 1, "name": name, "vendor": "Mesa",
            "driverVersion": version, "author": "Hugo", "packageVersion": name[7:],
            "description": "Android ARM64 KGSL Vulkan driver for AdrenoTools-compatible apps.",
            "minApi": api, "libraryName": LIB}
    require(os.getenv("NDK_ROOT"), "set NDK_ROOT to the NDK used to build the driver")
    ndk = Path(os.environ["NDK_ROOT"])
    ndk_rev = re.search(r"^Pkg\.Revision\s*=\s*([0-9.]+)[ \t]*$",
                        (ndk / "source.properties").read_text(encoding="utf-8"), re.MULTILINE)
    sdk = os.getenv("MESA_ANDROID_SDK") or "37"
    require(ndk_rev and re.fullmatch(r"[0-9]+", sdk), "invalid NDK revision or Mesa platform SDK")
    recipe = os.getenv("GITHUB_SHA", "")
    recipe_rows = [f"- GitHub build recipe commit: `{recipe}`"] if re.fullmatch(shortsha, recipe) else []
    notes = [
        f"Mesa {version} · Android ARM64/KGSL · API {api}", "",
        f"- Mesa: [{base[:12]}]({MESA_URL}/-/commit/{base})", f"- Latest upstream commit: {subject}",
        "", "### Mesa upstream changes compared to previous build", *changes,
        "", "### Merge requests", *(mr_notes or ["None."]), "",
        "### Patches", *(patch_notes or ["None."]), "",
        "<details><summary>Build details</summary>", "",
        f"- Build inputs: `{fingerprint}`",
        f"- Prepared commit: `{head}` · tree `{tree}`",
        f"- NDK: `{ndk_rev[1]}` · SDK: `{sdk}`", *recipe_rows,
        "",
        "Driver code by Mesa contributors; see "
        f"[Mesa license information]({MESA_URL}/-/blob/{base}/docs/license.rst) and "
        f"[license texts]({MESA_URL}/-/tree/{base}/licenses).", "", "</details>", ""]
    out.mkdir(parents=True, exist_ok=True)
    require(not any(out.iterdir()), "output directory must be empty")
    with tempfile.TemporaryDirectory(dir=out) as tmp:
        stage = Path(tmp)
        asset = stage / f"{name}.zip"
        with zipfile.ZipFile(asset, "w") as z:
            add(z, "meta.json", (json.dumps(meta, indent=2) + "\n").encode())
            add(z, LIB, data)
        (stage / "release-notes.md").write_text("\n".join(notes), encoding="utf-8")
        for p in stage.iterdir():
            p.replace(out / p.name)
    print(out / asset.name)


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    for key in ("mesa", "manifest", "driver", "out"):
        cli.add_argument("--" + key, required=True, type=Path)
    try:
        package(**vars(cli.parse_args()))
    except (OSError, ValueError, subprocess.CalledProcessError) as err:
        sys.exit(f"package: {err}")
