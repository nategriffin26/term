"""The pinned TLC the formal runners share: fetched once into a cache, checked against its SHA-256."""
import hashlib
from pathlib import Path
import urllib.request

VERSION = "1.8.0"
SHA256 = "d15655eeaff4b3f7b3d65c46b838bc0f35d131b2ef4b1e473689b62c98d4726f"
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
