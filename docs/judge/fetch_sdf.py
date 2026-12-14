"""Fetch a hash-checked OpenSTA timing file for the locked Wirelingo v0.4 layout.

Uses either the public HTTPS Release archive recorded in sdf-public.json (no
GitHub CLI auth required), a local SDF/GDS_logs ZIP passed with --archive
(supporting both runs/wokwi/ and runs/local/ layouts), or a public GitHub
Actions GDS_logs artifact passed with --run."""

import argparse
import hashlib
from http.client import HTTPException
import io
import json
from pathlib import Path
import re
import subprocess
from urllib.error import HTTPError, URLError
from urllib.parse import urlsplit
from urllib.request import HTTPRedirectHandler, Request, build_opener
from zipfile import BadZipFile, ZipFile

from sdf_identity import verify_sdf


MANIFEST = Path(__file__).with_name("sdf-public.json")
ARTIFACTS = "https://api.github.com/repos/josusanmartin/wirelingo/actions/artifacts"
CORNER_DIRS = {"slow": "nom_slow_1p08V_125C", "typ": "nom_typ_1p20V_25C", "fast": "nom_fast_1p32V_m40C"}
ARCHIVE_ROOTS = ("runs/wokwi", "runs/local")
MAX_WIRE_BYTES = 16 * 1024**2
MAX_SDF_BYTES = 64 * 1024**2
ZIP_TAIL_BYTES = 256 * 1024
# The local ZIP header is 30 bytes, plus a name and an extra field of
# at most 65,535 bytes each.
MAX_LOCAL_HEADER = 30 + 2 * 65_535


class NoRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        return None


class HttpsOnlyRedirect(HTTPRedirectHandler):
    def redirect_request(self, req, fp, code, msg, headers, newurl):
        if urlsplit(newurl).scheme != "https":
            raise ValueError("refusing non-HTTPS redirect during SDF download")
        return super().redirect_request(req, fp, code, msg, headers, newurl)


def fetch_release_archive(spec):
    url = spec["url"]
    expected_sha = spec["sha256"]
    if urlsplit(url).scheme != "https":
        raise ValueError("release SDF archive URL must use HTTPS")
    opener = build_opener(HttpsOnlyRedirect())
    request = Request(url, headers={"Accept-Encoding": "identity"})
    try:
        with opener.open(request, timeout=30) as response:
            if urlsplit(response.geturl()).scheme != "https":
                raise ValueError("release SDF download resolved to non-HTTPS URL")
            chunks, total = [], 0
            while True:
                chunk = response.read(65536)
                if not chunk:
                    break
                total += len(chunk)
                if total > MAX_WIRE_BYTES:
                    raise ValueError("release SDF archive exceeded size limit")
                chunks.append(chunk)
    except HTTPError as response:
        with response:
            raise ValueError(f"release SDF download returned HTTP {response.code}") from None
    except (OSError, HTTPException, URLError):
        raise ValueError("release SDF download failed") from None
    blob = b"".join(chunks)
    actual_sha = hashlib.sha256(blob).hexdigest()
    if actual_sha != expected_sha:
        raise ValueError(f"release SDF archive SHA-256 mismatch: expected {expected_sha}, got {actual_sha}")
    return io.BytesIO(blob), len(blob), actual_sha


def download_url(opener, artifact):
    try:
        auth = subprocess.run(
            ["gh", "auth", "token", "--hostname", "github.com"],
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True, timeout=10,
        )
    except (OSError, subprocess.TimeoutExpired):
        raise ValueError("GitHub CLI is unavailable. Use gh auth login or pass --archive.") from None
    token = auth.stdout.strip()
    if auth.returncode or not token:
        raise ValueError("GitHub CLI is not authenticated. Use gh auth login or pass --archive.")
    request = Request(f"{ARTIFACTS}/{artifact}/zip", headers={"Authorization": f"Bearer {token}"})
    try:
        with opener.open(request, timeout=15):
            raise ValueError("GitHub did not return an artifact download redirect")
    except HTTPError as response:
        with response:
            if response.code != 302:
                raise ValueError(f"GitHub artifact API returned HTTP {response.code}") from None
            location = response.headers.get("Location", "")
    except (OSError, HTTPException):
        raise ValueError("GitHub artifact API request failed") from None
    if urlsplit(location).scheme != "https":
        raise ValueError("GitHub did not return an HTTPS artifact download URL")
    return location


class RemoteZip:
    """Give ZipFile seek and read access without downloading the whole artifact."""

    def __init__(self, opener, url):
        self.opener = opener
        self.url = url
        self.position = 0
        self.transferred = 0
        self.size = None
        self.get(0, 1)
        start = max(0, self.size - ZIP_TAIL_BYTES)
        self.prefetch(start, self.size - start)

    def prefetch(self, offset, count):
        if not 0 <= offset < self.size:
            raise BadZipFile("ZIP member offset is outside the archive")
        self.cached_at = offset
        self.cached = self.get(offset, min(count, self.size - offset))

    def get(self, offset, count):
        if self.transferred + count > MAX_WIRE_BYTES:
            raise ValueError("ZIP access exceeded the range-download limit. Use --archive.")
        end = offset + count - 1
        request = Request(self.url, headers={
            "Range": f"bytes={offset}-{end}",
            "Accept-Encoding": "identity",
            "Cache-Control": "no-cache",
        })
        try:
            with self.opener.open(request, timeout=15) as response:
                match = re.fullmatch(r"bytes (\d+)-(\d+)/(\d+)", response.headers.get("Content-Range", ""))
                if response.status != 206 or match is None:
                    raise ValueError("artifact storage did not honor a byte range. Use --archive.")
                first, last, size = map(int, match.groups())
                if (first, last) != (offset, end) or last >= size or self.size not in (None, size):
                    raise ValueError("artifact storage returned the wrong byte range. Use --archive.")
                data = response.read(count + 1)
        except HTTPError as response:
            with response:
                raise ValueError(f"artifact range request returned HTTP {response.code}. Use --archive.") from None
        except (OSError, HTTPException):
            raise ValueError("artifact range request failed. Use --archive.") from None
        if len(data) != count:
            raise ValueError("artifact storage returned an invalid byte count. Use --archive.")
        self.size = size
        self.transferred += count
        return data

    def seek(self, offset, whence=0):
        position = (0, self.position, self.size)[whence] + offset
        if position < 0:
            raise OSError("cannot seek before the ZIP header")
        self.position = position
        return position

    def seekable(self):
        return True

    def tell(self):
        return self.position

    def read(self, count=-1):
        remaining = max(0, self.size - self.position)
        count = remaining if count < 0 else min(count, remaining)
        if count == 0:
            return b""
        relative = self.position - self.cached_at
        if 0 <= relative and relative + count <= len(self.cached):
            data = self.cached[relative:relative + count]
        else:
            data = self.get(self.position, count)
        self.position += len(data)
        return data


def read_sdf(archive, corner, expected):
    directory = CORNER_DIRS[corner]
    suffix = f"final/sdf/{directory}/tt_um_josusanmartin_protoemu__{directory}.sdf"
    candidates = [f"{root}/{suffix}" for root in ARCHIVE_ROOTS]
    with ZipFile(archive) as zipped:
        entry = None
        for member in candidates:
            try:
                entry = zipped.getinfo(member)
                break
            except KeyError:
                continue
        if entry is None:
            raise KeyError(f"missing {candidates[0]} (or {candidates[1]}) in archive")
        if entry.file_size > MAX_SDF_BYTES:
            raise ValueError("SDF ZIP member exceeds the size limit")
        if isinstance(archive, RemoteZip):
            archive.prefetch(entry.header_offset, MAX_LOCAL_HEADER + entry.compress_size)
        raw = zipped.read(entry)
    actual, digest = verify_sdf(raw, expected)
    if actual != corner:
        raise ValueError(f"expected the {corner} SDF, found the {actual} SDF")
    return raw, digest


def main():
    manifest = json.loads(MANIFEST.read_text())
    artifacts = dict(zip(manifest.get("public_gds_runs", []), manifest.get("gds_logs_artifacts", []), strict=True))
    release_spec = manifest.get("release_sdf_archive")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True, help="new SDF file")
    parser.add_argument("--corner", choices=CORNER_DIRS, default="slow", help="delay corner (default slow)")
    origin = parser.add_mutually_exclusive_group()
    origin.add_argument("--run", type=int, choices=artifacts or None, help="public GitHub Actions GDS run ID")
    origin.add_argument("--archive", type=Path, help="verify and extract from a local SDF or GDS_logs ZIP")
    args = parser.parse_args()

    release_info = None
    try:
        if args.out.exists():
            raise ValueError(f"output already exists: {args.out}")
        archive = args.archive
        if archive is None:
            if args.run is not None:
                if args.run not in artifacts:
                    raise ValueError(f"unknown public GDS run {args.run}; pass --archive <ZIP>")
                opener = build_opener(NoRedirect())
                archive = RemoteZip(opener, download_url(opener, artifacts[args.run]))
            elif release_spec:
                archive, nbytes, zip_sha = fetch_release_archive(release_spec)
                release_info = (nbytes, zip_sha)
            elif artifacts:
                run = next(iter(artifacts))
                opener = build_opener(NoRedirect())
                archive = RemoteZip(opener, download_url(opener, artifacts[run]))
            else:
                raise ValueError("no public SDF archive recorded in sdf-public.json; pass --archive <ZIP>")
        raw, digest = read_sdf(archive, args.corner, manifest["sdf_sha256_without_date"])
        with args.out.open("xb") as output:
            try:
                output.write(raw)
                output.flush()
            except OSError:
                args.out.unlink()
                raise
    except (OSError, ValueError, BadZipFile, KeyError) as error:
        parser.exit(1, f"SDF retrieval failed: {error}\n")

    if isinstance(archive, RemoteZip):
        print(f"Read {archive.transferred:,} of {archive.size:,} ZIP bytes from public run {args.run or next(iter(artifacts))}.")
    elif release_info is not None:
        print(f"Downloaded {release_info[0]:,} release ZIP bytes (SHA-256 {release_info[1][:12]}...).")
    print(f"Hash-checked {args.corner}-corner SDF, SHA-256 with DATE cleared {digest}")


if __name__ == "__main__":
    main()
