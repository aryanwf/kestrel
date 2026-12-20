import argparse
import collections
import datetime
import hashlib
import json
import random
import re
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

import yaml

from common import IDD_RAW, MIX, read_yolo_labels

DRIVE_GAP_MINUTES = 20
TIMESTAMP = re.compile(r"(\d{4})-(\d\d)-(\d\d)[_-](\d{1,2})-(\d{1,2})-(\d{1,2})")


def load_names(root: Path) -> list[str]:
    names = yaml.safe_load((root / "data.yaml").read_text())["names"]
    return [names[i] for i in sorted(names)] if isinstance(names, dict) else list(names)


def find_images(root: Path) -> list[Path]:
    return sorted(p for p in root.glob("*/images/*") if p.suffix.lower() in {".jpg", ".jpeg", ".png"})


def fingerprint(path: Path) -> str:
    return hashlib.md5(path.read_bytes()).hexdigest()


def drop_duplicates(images: list[Path]) -> tuple[list[Path], list[list[str]]]:
    with ThreadPoolExecutor(16) as pool:
        prints = list(pool.map(fingerprint, images))
    groups = collections.defaultdict(list)
    for image, key in zip(images, prints):
        groups[key].append(image)
    kept = sorted(group[0] for group in groups.values())
    duplicates = [[str(p) for p in group] for group in groups.values() if len(group) > 1]
    return kept, duplicates


def label_path(image: Path) -> Path:
    return image.parent.parent / "labels" / f"{image.stem}.txt"


def capture_time(name: str):
    city = "HYD" if name.startswith("HYD") else "BLR"
    match = TIMESTAMP.search(name)
    return city, (datetime.datetime(*map(int, match.groups())) if match else None)


def drive_ids(images: list[Path]) -> dict[Path, str]:
    stamps = {image: capture_time(image.name) for image in images}
    drive_of_stamp = {}
    for city in ("BLR", "HYD"):
        times = sorted({t for c, t in stamps.values() if c == city and t})
        drive, previous = None, None
        for t in times:
            if previous is None or (t - previous).total_seconds() > DRIVE_GAP_MINUTES * 60:
                drive = f"{city}-{t:%Y%m%d-%H%M}"
            drive_of_stamp[(city, t)] = drive
            previous = t
    return {image: drive_of_stamp.get(stamp, "undated") for image, stamp in stamps.items()}


def class_histogram(images, labels, size):
    histogram = [0] * size
    for image in images:
        for row in labels[image]:
            histogram[row[0]] += 1
    total = sum(histogram) or 1
    return [count / total for count in histogram]


def choose_split(drives, labels, num_classes, fraction, trials, seed, held_out):
    by_drive = collections.defaultdict(list)
    for image, drive in drives.items():
        by_drive[drive].append(image)
    names = sorted(by_drive)
    total = len(drives)
    overall = class_histogram(list(drives), labels, num_classes)
    rng = random.Random(seed)
    best = None
    for _ in range(trials):
        order = names[:]
        rng.shuffle(order)
        assignment, counts = {}, {split: 0 for split in held_out}
        for drive in order:
            size = len(by_drive[drive])
            for split in held_out:
                if counts[split] + size <= total * fraction * 1.15:
                    assignment[drive] = split
                    counts[split] += size
                    break
            else:
                assignment[drive] = "train"
        score = sum(abs(counts[s] / total - fraction) for s in counts)
        for split in held_out:
            members = [i for d in names if assignment[d] == split for i in by_drive[d]]
            histogram = class_histogram(members, labels, num_classes)
            score += 0.5 * sum(abs(a - b) for a, b in zip(histogram, overall))
        if best is None or score < best[0]:
            best = (score, assignment)
    return best[1], by_drive


def main() -> None:
    parser = argparse.ArgumentParser(description="Split IDD by drive so near-identical frames never cross splits.")
    parser.add_argument("--source", type=Path, default=IDD_RAW)
    parser.add_argument("--output", type=Path, default=MIX / "splits")
    parser.add_argument("--fraction", type=float, default=0.10)
    parser.add_argument("--trials", type=int, default=3000)
    parser.add_argument("--seed", type=int, default=0)
    parser.add_argument("--official-val-as-test", action="store_true",
                        help="for the official download: report on the official val split, pick val drives from train")
    args = parser.parse_args()

    names = load_names(args.source)
    images, duplicates = drop_duplicates(find_images(args.source))
    print(f"{len(images)} unique images, {len(duplicates)} duplicate groups dropped")
    labels = {image: read_yolo_labels(label_path(image)) for image in images}
    drives = drive_ids(images)
    if args.official_val_as_test:
        official_val = sorted(i for i in images if i.parent.parent.name == "val")
        pool = {i: d for i, d in drives.items() if i.parent.parent.name != "val"}
        assignment, by_drive = choose_split(pool, labels, len(names), args.fraction, args.trials, args.seed, ("val",))
        by_drive["official-val"] = official_val
        assignment["official-val"] = "test"
    else:
        assignment, by_drive = choose_split(drives, labels, len(names), args.fraction, args.trials, args.seed,
                                            ("test", "val"))

    args.output.mkdir(parents=True, exist_ok=True)
    summary = {"source": str(args.source), "images": len(images), "drives": len(by_drive), "duplicates": duplicates,
               "splits": {}}
    for split in ("train", "val", "test"):
        members = sorted(i for d in by_drive if assignment[d] == split for i in by_drive[d])
        (args.output / f"idd_{split}.txt").write_text("".join(f"{p}\n" for p in members))
        boxes = collections.Counter(names[row[0]] for i in members for row in labels[i])
        summary["splits"][split] = {
            "images": len(members),
            "drives": sorted(d for d in by_drive if assignment[d] == split),
            "boxes": dict(sorted(boxes.items())),
        }
        print(f"{split}: {len(members)} images, {sum(boxes.values())} boxes, autorickshaw {boxes.get('autorickshaw', 0)}")
    (args.output / "idd_split_summary.json").write_text(json.dumps(summary, indent=2))


if __name__ == "__main__":
    main()
