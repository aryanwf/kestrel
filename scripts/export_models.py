"""Export the Kestrel detectors to Core ML packages in models-out/.

Run on macOS or x86-64 Linux (Python 3.13 or older). coremltools does not run on Windows.
"""
import shutil
import sys
import urllib.request
from pathlib import Path

from ultralytics import YOLO

ROOT = Path(__file__).resolve().parent.parent
OUT = ROOT / "models-out"
WORK = OUT / "_work"

PLATE_URL = (
    "https://huggingface.co/morsetechlab/yolov11-license-plate-detection/"
    "resolve/main/license-plate-finetune-v1n.pt"
)

# (weights, output package name, imgsz)
JOBS = [
    ("yolo26n.pt", "ObjectDetector.mlpackage", 640),
    ("yolo26s.pt", "ObjectDetectorS.mlpackage", 640),
    ("yolo26m.pt", "ObjectDetectorM.mlpackage", 640),
    (PLATE_URL, "PlateDetector.mlpackage", 416),
]


def fetch(weights: str) -> Path:
    if not weights.startswith("http"):
        return Path(weights)  # ultralytics downloads it into the cwd
    dest = WORK / weights.rsplit("/", 1)[-1]
    if not dest.exists():
        print(f"downloading {weights}")
        urllib.request.urlretrieve(weights, dest)
    return dest


def export(weights: str, out_name: str, imgsz: int) -> None:
    pt = fetch(weights)
    model = YOLO(str(pt))
    kwargs = dict(format="coreml", nms=True, imgsz=imgsz)
    try:
        result = model.export(quantize=8, **kwargs)
    except TypeError:
        # older ultralytics: int8 flag instead of quantize
        result = model.export(int8=True, **kwargs)
    src = Path(result)
    if not src.is_absolute():
        src = WORK / src
    dst = OUT / out_name
    if dst.exists():
        shutil.rmtree(dst)
    shutil.move(str(src), str(dst))
    print(f"wrote {dst}")


def main() -> int:
    WORK.mkdir(parents=True, exist_ok=True)
    import os

    os.chdir(WORK)
    for job in JOBS:
        export(*job)
    shutil.rmtree(WORK, ignore_errors=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
