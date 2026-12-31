"""Package the working copies of tracked Terrainy files, without demo assets or tests."""

import subprocess
from pathlib import Path
from zipfile import ZIP_DEFLATED, ZipFile

ROOT = Path(__file__).resolve().parents[1]
ADDON = "addons/terrainy"


def main() -> None:
    files = subprocess.check_output(
        ["git", "ls-files", "-z", "--", ADDON, f":!{ADDON}/demo", f":!{ADDON}/tests"],
        cwd=ROOT,
    ).decode("utf-8").split("\0")
    if f"{ADDON}/plugin.cfg" not in files:
        raise SystemExit("No tracked Terrainy plugin found in this checkout.")

    output = ROOT / "dist" / "terrainy.zip"
    output.parent.mkdir(exist_ok=True)
    with ZipFile(output, "w", compression=ZIP_DEFLATED) as archive:
        archive.write(ROOT / "LICENSE", f"{ADDON}/LICENSE")
        for name in files:
            if name:
                archive.write(ROOT / name, name)
    print(f"Created {output} ({output.stat().st_size:,} bytes)")


if __name__ == "__main__":
    main()
