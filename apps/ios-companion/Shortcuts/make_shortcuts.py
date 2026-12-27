#!/usr/bin/env python3
"""Sign the Mark Message Read shortcut so a Mac can import it.

macOS only: it uses Apple's `shortcuts sign`. The source is the unsigned
shortcut in source/ (an XML plist); the signed file lands next to this script.

    python3 make_shortcuts.py
"""
import plistlib
import subprocess
import tempfile
from pathlib import Path

HERE = Path(__file__).resolve().parent


def main():
    sources = sorted((HERE / "source").glob("*.plist"))
    if not sources:
        raise SystemExit("no shortcuts in source/")
    with tempfile.TemporaryDirectory() as tmp:
        for source in sources:
            unsigned = Path(tmp) / f"{source.stem}.shortcut"  # `shortcuts sign` wants .shortcut
            unsigned.write_bytes(plistlib.dumps(plistlib.loads(source.read_bytes()), fmt=plistlib.FMT_BINARY))
            signed = HERE / f"{source.stem}.shortcut"
            subprocess.run(["shortcuts", "sign", "--mode", "anyone", "--input", str(unsigned),
                            "--output", str(signed)], check=True)
            print(f"signed {signed.name}")


if __name__ == "__main__":
    main()
