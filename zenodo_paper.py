"""Read the pinned Critical-Threshold Representation Theory PDF from Bash or Python."""

import argparse
import hashlib
import sys
from http.client import HTTPException
from pathlib import Path
from tempfile import TemporaryDirectory
from urllib.request import Request, urlopen


RECORD_ID = "23820713"
FILENAME = "Critical_Threshold_Representation_Theory.pdf"
URL = f"https://zenodo.org/records/{RECORD_ID}/files/{FILENAME}?download=1"
USER_AGENT = "CHEEKYSNEAKN/1.0 (+https://github.com/randogelist/CHEEKYSNEAKN)"
# The size and MD5 are published in zenodo/23820713/record.json.
SIZE = 520610
MD5 = "b93b513fe552cf7e880009ca2c47b5f5"
DEFAULT_DIR = Path(__file__).resolve().parent / "zenodo" / RECORD_ID / "files"


def _verified(data):
    return len(data) == SIZE and hashlib.md5(data, usedforsecurity=False).hexdigest() == MD5


def get_paper(directory=DEFAULT_DIR, *, refresh=False):
    """Return the verified PDF path. A refresh requests the public file directly."""
    path = Path(directory) / FILENAME
    if not refresh and path.is_file() and path.stat().st_size == SIZE:
        if _verified(path.read_bytes()):
            return path

    request = Request(URL, headers={"User-Agent": USER_AGENT, "Accept": "application/pdf"})
    with urlopen(request, timeout=60) as response:
        if response.headers.get_content_type() == "text/html":
            raise ValueError("Zenodo returned an HTML page instead of the paper.")
        data = response.read(SIZE + 1)
    if not _verified(data):
        raise ValueError("The download does not match the size and MD5 published by Zenodo.")

    path.parent.mkdir(parents=True, exist_ok=True)
    with TemporaryDirectory(dir=path.parent) as temp:
        pending = Path(temp) / FILENAME
        pending.write_bytes(data)
        pending.replace(path)
    return path


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--directory", type=Path, default=DEFAULT_DIR, help="output directory")
    parser.add_argument("--refresh", action="store_true", help="download even if a verified copy exists")
    args = parser.parse_args()
    try:
        print(get_paper(args.directory, refresh=args.refresh))
    except (OSError, HTTPException, ValueError) as error:
        sys.exit(f"Could not retrieve the paper: {error}")
