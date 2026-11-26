#!/usr/bin/env python3
"""Fetch GRUFS V1 friction tiles from 4TU.ResearchData.

GRUFS (Kosmidou-Bradley et al. 2026, Scientific Data,
doi:10.1038/s41597-026-08376-9) ships 5-degree GeoTIFF tiles inside regional
ZIP archives of up to 36 GB. This script downloads only the tiles it is given:
it reads each ZIP's central directory with HTTP range requests, downloads the
member's compressed bytes (resumable after an interruption), inflates them and
checks the tile against the CRC in the ZIP and the MD5 in the GRUFS manifest.
A tile is renamed into place only after both checks pass, so a file at its
final path is complete.

The tile list is written by `Rscript build_grufs_inputs.R --tiles`: one tile
key per line, such as `05S_015E` (southern edge, western edge).

    uv run fetch_grufs.py --tiles data/grufs/tiles_needed.txt --models ft mx

4TU serves partial content (HTTP 206) but does not advertise Accept-Ranges, so
every ranged response is checked for 206 before its body is used. Expect about
1 MB/s; parallel connections share that rate, so tiles are fetched one by one.

The data are licensed CC BY-NC-SA 4.0.
"""

import argparse
import csv
import hashlib
import io
import json
import struct
import sys
import time
import urllib.error
import urllib.request
import zipfile
import zlib
from pathlib import Path

ARTICLE = "28792355-efe3-4e84-af9e-02066772b736"
FILES_API = f"https://data.4tu.nl/v2/articles/{ARTICLE}/files"
MANIFEST = "GRUFS_V1_4TU_package_manifest.csv"
USER_AGENT = "grufs-tile-fetch/1.0"
CHUNK = 1 << 20
RETRIES = 8


def request(url, start=None, end=None, timeout=60):
    """Open url, optionally for bytes start..end (inclusive), and insist on 206."""
    headers = {"User-Agent": USER_AGENT}
    if start is not None:
        headers["Range"] = f"bytes={start}-{'' if end is None else end}"
    resp = urllib.request.urlopen(urllib.request.Request(url, headers=headers), timeout=timeout)
    if start is not None and resp.status != 206:
        resp.close()
        sys.exit(f"Server ignored the Range header for {url} (HTTP {resp.status}); refusing a full download.")
    return resp


def with_retries(what, fn):
    for attempt in range(1, RETRIES + 1):
        try:
            return fn()
        except (urllib.error.URLError, TimeoutError, ConnectionError, OSError) as e:
            if attempt == RETRIES:
                raise
            wait = min(60, 2 ** attempt)
            print(f"  {what}: {e}; retry {attempt}/{RETRIES - 1} in {wait}s", flush=True)
            time.sleep(wait)


class RemoteFile(io.RawIOBase):
    """Seekable read-only view of a remote file, one range request per read.

    Only used to read a ZIP's central directory and local headers, which are
    a few small reads; member data is downloaded separately.
    """

    def __init__(self, url):
        self.url = url
        self.pos = 0
        with with_retries("HEAD", lambda: urllib.request.urlopen(
                urllib.request.Request(url, method="HEAD", headers={"User-Agent": USER_AGENT}), timeout=60)) as r:
            self.size = int(r.headers["Content-Length"])

    def readable(self):
        return True

    def seekable(self):
        return True

    def tell(self):
        return self.pos

    def seek(self, offset, whence=io.SEEK_SET):
        base = {io.SEEK_SET: 0, io.SEEK_CUR: self.pos, io.SEEK_END: self.size}[whence]
        self.pos = base + offset
        return self.pos

    def read(self, n=-1):
        if n is None or n < 0:
            n = self.size - self.pos
        n = min(n, self.size - self.pos)
        if n <= 0:
            return b""

        def fetch():
            with request(self.url, self.pos, self.pos + n - 1) as r:
                return r.read()

        data = with_retries("read", fetch)
        self.pos += len(data)
        return data

    def readinto(self, b):
        data = self.read(len(b))
        b[: len(data)] = data
        return len(data)


def load_json(path, url):
    if not path.exists():
        with with_retries("file list", lambda: request(url)) as r:
            path.write_bytes(r.read())
    return json.loads(path.read_text())


def download_range(url, start, length, part):
    """Append bytes start..start+length-1 of url to part, resuming where it stopped."""
    done = part.stat().st_size if part.exists() else 0
    if done > length:
        part.unlink()
        done = 0
    t0, got, stalls = time.monotonic(), 0, 0
    while done < length:
        before = done
        try:
            with request(url, start + done, start + length - 1, timeout=120) as r, open(part, "ab") as f:
                while chunk := r.read(CHUNK):
                    f.write(chunk)
                    done += len(chunk)
                    got += len(chunk)
                    if got % (64 * CHUNK) < CHUNK:
                        rate = got / max(time.monotonic() - t0, 1e-6) / 1e6
                        print(f"    {done / 1e6:8.0f} / {length / 1e6:.0f} MB  {rate:.2f} MB/s", flush=True)
        except (urllib.error.URLError, TimeoutError, ConnectionError, OSError) as e:
            done = part.stat().st_size if part.exists() else 0
            stalls = 0 if done > before else stalls + 1
            if stalls >= RETRIES:
                sys.exit(f"No progress after {RETRIES} attempts ({e}). Rerun later; the download resumes from {done / 1e6:.0f} MB.")
            print(f"    interrupted at {done / 1e6:.0f} MB ({e}); resuming in 10s", flush=True)
            time.sleep(10)


def inflate(part, tmp, method):
    """Inflate a raw ZIP member into tmp; return (crc32, md5, size)."""
    crc, md5, size = 0, hashlib.md5(), 0
    d = zlib.decompressobj(-zlib.MAX_WBITS) if method == zipfile.ZIP_DEFLATED else None
    with open(part, "rb") as src, open(tmp, "wb") as dst:
        while block := src.read(16 * CHUNK):
            out = d.decompress(block) if d else block
            crc, size = zlib.crc32(out, crc), size + len(out)
            md5.update(out)
            dst.write(out)
        if d:
            out = d.flush()
            crc, size = zlib.crc32(out, crc), size + len(out)
            md5.update(out)
            dst.write(out)
    return crc, md5.hexdigest(), size


def fetch_tile(zf, remote, row, dest):
    model = row["model"]
    member = next((i for i in zf.infolist() if i.filename.replace("\\", "/").split("/")[-1] == row["filename"]), None)
    if member is None:
        sys.exit(f"{row['filename']} is not in the {row['region']} {model} package.")
    if member.compress_type not in (zipfile.ZIP_STORED, zipfile.ZIP_DEFLATED):
        sys.exit(f"{row['filename']}: unsupported ZIP compression {member.compress_type}.")

    remote.seek(member.header_offset)
    header = remote.read(30)
    if header[:4] != b"PK\x03\x04":
        sys.exit(f"{row['filename']}: no local file header at offset {member.header_offset}.")
    name_len, extra_len = struct.unpack("<HH", header[26:30])
    data_start = member.header_offset + 30 + name_len + extra_len

    part = dest.with_name(dest.name + ".zpart")
    tmp = dest.with_name(dest.name + ".tmp")
    print(f"  {row['filename']}: {member.compress_size / 1e6:.0f} MB", flush=True)
    download_range(remote.url, data_start, member.compress_size, part)

    crc, md5, size = inflate(part, tmp, member.compress_type)
    problems = []
    if crc != member.CRC:
        problems.append("CRC")
    if size != int(row["size_bytes"]):
        problems.append(f"size {size} != {row['size_bytes']}")
    if row["md5"] and md5 != row["md5"]:
        problems.append("MD5")
    if problems:
        tmp.unlink()
        part.unlink()
        sys.exit(f"{row['filename']} failed verification ({', '.join(problems)}); the partial download was removed, rerun to fetch it again.")
    tmp.replace(dest)
    part.unlink()
    print(f"  {row['filename']}: verified", flush=True)


def main():
    p = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    p.add_argument("--tiles", required=True, type=Path, help="file with one tile key (e.g. 05S_015E) per line")
    p.add_argument("--models", nargs="+", default=["ft", "mx"], choices=["ft", "mx"], help="ft = Foot, mx = Mixed")
    p.add_argument("--out", type=Path, default=Path("data/grufs"))
    a = p.parse_args()

    a.out.mkdir(parents=True, exist_ok=True)
    keys = [k.strip() for k in a.tiles.read_text().splitlines() if k.strip() and not k.startswith("#")]
    files = {f["name"]: f["download_url"] for f in load_json(a.out / "4tu_files.json", FILES_API)}

    manifest_path = a.out / MANIFEST
    if not manifest_path.exists():
        with with_retries("manifest", lambda: request(files[MANIFEST])) as r:
            manifest_path.write_bytes(r.read())
    manifest = {r["filename"]: r for r in csv.DictReader(manifest_path.open(newline=""))}

    for model in a.models:
        rows = []
        for k in keys:
            name = f"GRUFS_V1_{model}_{k}.tif"
            if name not in manifest:
                sys.exit(f"{name} is not in the GRUFS manifest.")
            rows.append(manifest[name])
        (a.out / model).mkdir(exist_ok=True)
        todo = [r for r in rows if not (a.out / model / r["filename"]).exists()]
        gb = sum(int(r["size_bytes"]) for r in todo) / 1e9
        print(f"{model}: {len(rows)} tiles, {len(rows) - len(todo)} already present, {len(todo)} to fetch ({gb:.1f} GB)", flush=True)

        for package in sorted({f"GRUFS_V1_{r['region']}_{model}.zip" for r in todo}):
            if package not in files:
                sys.exit(f"{package} is not listed on 4TU.")
            remote = RemoteFile(files[package])
            zf = zipfile.ZipFile(io.BufferedReader(remote, buffer_size=1 << 16))
            for r in todo:
                if f"GRUFS_V1_{r['region']}_{model}.zip" == package:
                    fetch_tile(zf, remote, r, a.out / model / r["filename"])

    print("done", flush=True)


if __name__ == "__main__":
    main()
