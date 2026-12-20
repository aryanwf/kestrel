import argparse
import collections
import json
from pathlib import Path

import yaml

from common import MIX, NAMES, read_yolo_labels

TRAIN_LISTS = ["idd_train.txt", "coco_replay.txt"]
SELECTION_LISTS = ["idd_val.txt", "coco_holdout.txt"]
EVALUATION_SETS = {"idd_val": "idd_val.txt", "idd_test": "idd_test.txt", "coco_val2017": "coco_val2017.txt",
                   "coco_holdout": "coco_holdout.txt"}


def image_list(mix: Path, name: str) -> list[str]:
    return [line for line in (mix / name).read_text().splitlines() if line.strip()]


def label_of(image: str) -> Path:
    path = Path(image)
    return path.parent.parent.parent / "labels" / path.parent.name / f"{path.stem}.txt"


def write_yaml(path: Path, mix: Path, train, val, test=None) -> None:
    config = {"path": str(mix), "train": train, "val": val, "names": dict(enumerate(NAMES))}
    if test:
        config["test"] = test
    path.write_text(yaml.safe_dump(config, sort_keys=False))


def main() -> None:
    parser = argparse.ArgumentParser(description="Write the IDD + COCO replay dataset YAMLs and report the mix.")
    parser.add_argument("--mix", type=Path, default=MIX)
    args = parser.parse_args()

    write_yaml(args.mix / "idd_coco.yaml", args.mix, TRAIN_LISTS, SELECTION_LISTS, "idd_test.txt")
    for name, list_file in EVALUATION_SETS.items():
        write_yaml(args.mix / f"eval_{name}.yaml", args.mix, list_file, list_file)

    stats = {}
    for list_file in sorted(set(TRAIN_LISTS + SELECTION_LISTS + list(EVALUATION_SETS.values()))):
        images = image_list(args.mix, list_file)
        boxes = collections.Counter(NAMES[r[0]] for image in images for r in read_yolo_labels(label_of(image)))
        stats[list_file] = {"images": len(images), "boxes": sum(boxes.values()), "per_class": dict(boxes.most_common())}
    train_images = sum(stats[f]["images"] for f in TRAIN_LISTS)
    stats["replay_fraction"] = round(stats["coco_replay.txt"]["images"] / train_images, 4)
    (args.mix / "mix_summary.json").write_text(json.dumps(stats, indent=2))
    for list_file, entry in stats.items():
        if isinstance(entry, dict):
            print(f"{list_file}: {entry['images']} images, {entry['boxes']} boxes")
    print("COCO replay share of training images:", stats["replay_fraction"])


if __name__ == "__main__":
    main()
