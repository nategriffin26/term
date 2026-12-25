"""The pinned TLC the formal runners share: fetched once into a cache, checked against its SHA-256.

1.7.4 is the newest release whose files stay put: v1.8.0 is rebuilt from master under the same URL, so no checksum of it lasts.
"""
import hashlib
from pathlib import Path
import urllib.request

VERSION = "1.7.4"
SHA256 = "936a262061c914694dfd669a543be24573c45d5aa0ff20a8b96b23d01e050e88"
URL = f"https://github.com/tlaplus/tlaplus/releases/download/v{VERSION}/tla2tools.jar"


def jar(cache: Path) -> Path:
    path = cache / f"tla2tools-{VERSION}.jar"
    if not path.exists():
        download = path.with_suffix(".download")
        print(f"Fetching TLC {VERSION} from {URL}", flush=True)
        urllib.request.urlretrieve(URL, download)
        if hashlib.sha256(download.read_bytes()).hexdigest() != SHA256:
            download.unlink()
            raise RuntimeError("TLC checksum mismatch; do not accept a republished tag silently")
        download.replace(path)
    if hashlib.sha256(path.read_bytes()).hexdigest() != SHA256:
        raise RuntimeError(f"TLC checksum mismatch: remove {path} and rerun")
    return path
