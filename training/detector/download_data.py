import argparse
import shutil
import subprocess
import urllib.request
import zipfile
from pathlib import Path

from common import DATASETS, IDD_RAW

IDD_KAGGLE = "https://www.kaggle.com/api/v1/datasets/download/redzapdos123/indian-driving-dataset-detections-yolov11"
COCO_FILES = {
    "val2017.zip": "http://images.cocodataset.org/zips/val2017.zip",
    "annotations_trainval2017.zip": "http://images.cocodataset.org/annotations/annotations_trainval2017.zip",
}
KAGGLE_ROOT_FOLDER = "IDDDetectionsYOLODataset/"


def fetch(url: str, destination: Path) -> None:
    done_marker = destination.with_name(destination.name + ".done")
    if done_marker.exists():
        return
    destination.parent.mkdir(parents=True, exist_ok=True)
    if shutil.which("aria2c"):
        subprocess.run(["aria2c", "-c", "-x", "16", "-s", "16", "-k", "20M", "--file-allocation=none", "--max-tries=0",
                        "--retry-wait=10", "--console-log-level=warn", "--summary-interval=60",
                        "-d", str(destination.parent), "-o", destination.name, url], check=True)
    else:
        offset = destination.stat().st_size if destination.exists() else 0
        request = urllib.request.Request(url, headers={"Range": f"bytes={offset}-"} if offset else {})
        with urllib.request.urlopen(request) as response, destination.open("ab" if offset else "wb") as out:
            shutil.copyfileobj(response, out, 1 << 22)
    with zipfile.ZipFile(destination) as archive:
        archive.namelist()
    done_marker.write_text("ok")


def extract_idd(archive_path: Path, target: Path) -> None:
    marker = target / ".extracted"
    if marker.exists():
        return
    with zipfile.ZipFile(archive_path) as archive:
        for member in archive.infolist():
            if member.is_dir() or not member.filename.startswith(KAGGLE_ROOT_FOLDER):
                continue
            out = target / member.filename[len(KAGGLE_ROOT_FOLDER):]
            if out.exists() and out.stat().st_size == member.file_size:
                continue
            out.parent.mkdir(parents=True, exist_ok=True)
            with archive.open(member) as source, out.open("wb") as sink:
                shutil.copyfileobj(source, sink, 1 << 20)
    marker.write_text("ok")


def main() -> None:
    parser = argparse.ArgumentParser(description="Download IDD (Kaggle YOLO copy) and the COCO 2017 files we need.")
    parser.add_argument("--downloads", type=Path, default=DATASETS / "downloads")
    parser.add_argument("--keep-idd-zip", action="store_true")
    args = parser.parse_args()

    idd_zip = args.downloads / "idd_kaggle_yolo.zip"
    fetch(IDD_KAGGLE, idd_zip)
    extract_idd(idd_zip, IDD_RAW)
    if not args.keep_idd_zip:
        idd_zip.unlink(missing_ok=True)
    for name, url in COCO_FILES.items():
        fetch(url, args.downloads / name)
    print("downloads complete; COCO train2017 replay images are fetched one by one by prepare_coco.py")


if __name__ == "__main__":
    main()
