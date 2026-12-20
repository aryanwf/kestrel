import argparse
import colorsys
import random
from pathlib import Path

import cv2

from common import NAMES, read_yolo_labels, xywhn_to_xyxy
from split_idd import label_path, load_names


def colour(index: int) -> tuple[int, int, int]:
    r, g, b = colorsys.hsv_to_rgb((index * 0.137) % 1.0, 0.85, 1.0)
    return int(b * 255), int(g * 255), int(r * 255)


def draw(image_path: Path, label_file: Path, names: list[str], width: int) -> "cv2.Mat":
    image = cv2.imread(str(image_path))
    height, original_width = image.shape[:2]
    for row in read_yolo_labels(label_file):
        x1, y1, x2, y2 = map(int, xywhn_to_xyxy(row, original_width, height))
        cv2.rectangle(image, (x1, y1), (x2, y2), colour(row[0]), 2)
        cv2.putText(image, names[row[0]], (x1, max(12, y1 - 4)), cv2.FONT_HERSHEY_SIMPLEX, 0.6, colour(row[0]), 2)
    scale = width / original_width
    return cv2.resize(image, (width, round(height * scale)), interpolation=cv2.INTER_AREA)


def main() -> None:
    parser = argparse.ArgumentParser(description="Draw labels on random images to check them by eye.")
    parser.add_argument("--list", type=Path, help="image list (*.txt) of the built 81-class dataset")
    parser.add_argument("--raw", type=Path, help="raw IDD YOLO folder (train/val/test with data.yaml)")
    parser.add_argument("--count", type=int, default=20)
    parser.add_argument("--width", type=int, default=960)
    parser.add_argument("--seed", type=int, default=0)
    parser.add_argument("--output", type=Path, required=True)
    args = parser.parse_args()

    if args.raw:
        names = load_names(args.raw)
        images = sorted(p for p in args.raw.glob("*/images/*.jpg"))
        label_for = label_path
    else:
        names = NAMES
        images = [Path(line) for line in args.list.read_text().splitlines() if line.strip()]
        label_for = lambda p: p.parent.parent.parent / "labels" / p.parent.name / f"{p.stem}.txt"
    args.output.mkdir(parents=True, exist_ok=True)
    for image in random.Random(args.seed).sample(images, min(args.count, len(images))):
        cv2.imwrite(str(args.output / f"{image.stem}.jpg"), draw(image, label_for(image), names, args.width))
    print(f"wrote {min(args.count, len(images))} images to {args.output}")


if __name__ == "__main__":
    main()
