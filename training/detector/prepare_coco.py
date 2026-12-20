import argparse
import collections
import json
import random
import urllib.request
import zipfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from PIL import Image

from common import COCO_RAW, MIX, write_yolo_labels, xyxy_to_xywhn

IMAGE_URL = "http://images.cocodataset.org/{split}/{name}"
MIN_IMAGES_PER_CLASS = 80


def load_instances(annotations_zip: Path, split: str) -> dict:
    with zipfile.ZipFile(annotations_zip) as archive:
        return json.loads(archive.read(f"annotations/instances_{split}.json"))


def yolo_rows(coco: dict) -> dict[int, list]:
    category_index = {c["id"]: i for i, c in enumerate(sorted(coco["categories"], key=lambda c: c["id"]))}
    images = {i["id"]: i for i in coco["images"]}
    rows = collections.defaultdict(list)
    for annotation in coco["annotations"]:
        if annotation.get("iscrowd"):
            continue
        image = images[annotation["image_id"]]
        x, y, w, h = annotation["bbox"]
        if w < 1 or h < 1:
            continue
        rows[image["id"]].append(
            (category_index[annotation["category_id"]], *xyxy_to_xywhn((x, y, x + w, y + h), image["width"], image["height"])))
    return rows


def sample_replay(coco: dict, rows: dict, count: int, holdout: int, seed: int):
    rng = random.Random(seed)
    ids = sorted(i["id"] for i in coco["images"])
    rng.shuffle(ids)
    holdout_ids = ids[:holdout]
    pool = ids[holdout:]
    chosen, per_class = [], collections.Counter()
    by_class = collections.defaultdict(list)
    for image_id in pool:
        for c in {r[0] for r in rows.get(image_id, [])}:
            by_class[c].append(image_id)
    taken = set()
    for c in sorted(by_class, key=lambda c: len(by_class[c])):
        for image_id in by_class[c]:
            if per_class[c] >= MIN_IMAGES_PER_CLASS:
                break
            if image_id in taken:
                continue
            taken.add(image_id)
            chosen.append(image_id)
            for k in {r[0] for r in rows.get(image_id, [])}:
                per_class[k] += 1
    for image_id in pool:
        if len(chosen) >= count:
            break
        if image_id not in taken:
            taken.add(image_id)
            chosen.append(image_id)
    return sorted(chosen), sorted(holdout_ids)


def valid_jpeg(path: Path) -> bool:
    try:
        with Image.open(path) as image:
            image.verify()
        return True
    except Exception:
        return False


def download(name: str, destination: Path) -> bool:
    if destination.exists() and destination.stat().st_size > 0 and valid_jpeg(destination):
        return True
    destination.parent.mkdir(parents=True, exist_ok=True)
    partial = destination.with_suffix(".part")
    for _ in range(4):
        try:
            urllib.request.urlretrieve(IMAGE_URL.format(split="train2017", name=name), partial)
            partial.replace(destination)
            if valid_jpeg(destination):
                return True
        except Exception:
            pass
    return False


def write_split(name: str, image_ids, coco, rows, output: Path) -> None:
    files = {i["id"]: i["file_name"] for i in coco["images"]}
    for image_id in image_ids:
        write_yolo_labels(output / "labels" / name / f"{Path(files[image_id]).stem}.txt", rows.get(image_id, []))
    lines = "".join(f"{output / 'images' / name / files[i]}\n" for i in image_ids)
    (output / f"{name}.txt").write_text(lines)


def fetch_train_images(name: str, image_ids, coco, output: Path, workers: int) -> None:
    files = {i["id"]: i["file_name"] for i in coco["images"]}
    jobs = [(files[i], output / "images" / name / files[i]) for i in image_ids]
    with ThreadPoolExecutor(workers) as pool:
        results = list(pool.map(lambda job: download(*job), jobs))
    failed = [file for (file, _), ok in zip(jobs, results) if not ok]
    if failed:
        raise SystemExit(f"{len(failed)} COCO images failed to download, run again to retry: {failed[:5]}")


def replay_count(fraction: float, idd_train_list: Path, fallback: int) -> int:
    if not idd_train_list.exists():
        return fallback
    idd_images = sum(1 for line in idd_train_list.read_text().splitlines() if line.strip())
    return round(idd_images * fraction / (1 - fraction))


def main() -> None:
    parser = argparse.ArgumentParser(description="Build COCO 2017 replay, holdout and val2017 sets in YOLO format.")
    parser.add_argument("--downloads", type=Path, default=COCO_RAW.parent / "downloads")
    parser.add_argument("--output", type=Path, default=MIX)
    parser.add_argument("--replay-fraction", type=float, default=0.25)
    parser.add_argument("--replay-images", type=int, default=0)
    parser.add_argument("--holdout-images", type=int, default=2000)
    parser.add_argument("--workers", type=int, default=32)
    parser.add_argument("--seed", type=int, default=0)
    parser.add_argument("--val-only", action="store_true")
    args = parser.parse_args()

    annotations = args.downloads / "annotations_trainval2017.zip"
    val_zip = args.downloads / "val2017.zip"

    val = load_instances(annotations, "val2017")
    val_images = args.output / "images" / "coco_val2017"
    if not val_images.exists() or len(list(val_images.glob("*.jpg"))) < len(val["images"]):
        with zipfile.ZipFile(val_zip) as archive:
            for member in archive.namelist():
                if member.endswith(".jpg"):
                    target = val_images / Path(member).name
                    if not target.exists():
                        target.parent.mkdir(parents=True, exist_ok=True)
                        target.write_bytes(archive.read(member))
    write_split("coco_val2017", sorted(i["id"] for i in val["images"]), val, yolo_rows(val), args.output)
    print(f"coco_val2017: {len(val['images'])} images")
    if args.val_only:
        return

    train = load_instances(annotations, "train2017")
    train_rows = yolo_rows(train)
    count = args.replay_images or replay_count(args.replay_fraction, args.output / "splits" / "idd_train.txt", 8500)
    replay_ids, holdout_ids = sample_replay(train, train_rows, count, args.holdout_images, args.seed)
    fetch_train_images("coco_replay", replay_ids, train, args.output, args.workers)
    fetch_train_images("coco_holdout", holdout_ids, train, args.output, args.workers)
    write_split("coco_replay", replay_ids, train, train_rows, args.output)
    write_split("coco_holdout", holdout_ids, train, train_rows, args.output)
    boxes = collections.Counter(r[0] for i in replay_ids for r in train_rows.get(i, []))
    print(f"coco_replay: {len(replay_ids)} images, {sum(boxes.values())} boxes; coco_holdout: {len(holdout_ids)} images")
    (args.output / "coco_replay_summary.json").write_text(
        json.dumps({"replay_images": len(replay_ids), "holdout_images": len(holdout_ids),
                    "replay_boxes_per_class": {str(k): v for k, v in sorted(boxes.items())}}, indent=2))


if __name__ == "__main__":
    main()
