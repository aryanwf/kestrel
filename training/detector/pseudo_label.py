import argparse
import collections
import json
from pathlib import Path

import numpy as np
from ultralytics import YOLO

from common import COCO_NAMES, MIX, PSEUDO_CLASSES, TRAIN_HOME, iou, read_yolo_labels, xywhn_to_xyxy

CACHE_CONF = 0.05
MIN_THRESHOLD, MAX_THRESHOLD, RARE_CLASS_THRESHOLD = 0.35, 0.80, 0.60
RARE_CLASS_INSTANCES = 30


def predict(teacher: YOLO, images: list[Path], imgsz: int, batch: int):
    for start in range(0, len(images), batch):
        chunk = images[start:start + batch]
        for image, result in zip(chunk, teacher.predict([str(p) for p in chunk], imgsz=imgsz, conf=CACHE_CONF,
                                                        max_det=300, device=0, quantize=16, verbose=False)):
            boxes = result.boxes
            yield image, {
                "image": str(image),
                "width": int(result.orig_shape[1]),
                "height": int(result.orig_shape[0]),
                "boxes": np.round(boxes.xyxy.cpu().numpy(), 1).tolist(),
                "conf": np.round(boxes.conf.cpu().numpy(), 4).tolist(),
                "cls": boxes.cls.cpu().numpy().astype(int).tolist(),
            }


def run_cache(teacher: YOLO, images: list[Path], cache: Path, imgsz: int, batch: int) -> None:
    done = set()
    if cache.exists():
        for line in cache.read_text().splitlines():
            try:
                done.add(json.loads(line)["image"])
            except json.JSONDecodeError:
                pass
    todo = [p for p in images if str(p) not in done]
    print(f"{cache.name}: {len(done)} cached, {len(todo)} to predict")
    with cache.open("a") as out:
        for index, (_, record) in enumerate(predict(teacher, todo, imgsz, batch), 1):
            out.write(json.dumps(record) + "\n")
            if index % 1000 == 0:
                out.flush()
                print(f"  {index}/{len(todo)}")


def load_cache(cache: Path) -> dict[str, dict]:
    records = {}
    for line in cache.read_text().splitlines():
        try:
            record = json.loads(line)
        except json.JSONDecodeError:
            continue
        records[record["image"]] = record
    return records


def label_for(image: str) -> Path:
    path = Path(image)
    return path.parent.parent.parent / "labels" / path.parent.name / f"{path.stem}.txt"


def calibrate(records: dict[str, dict], target_precision: float) -> dict:
    scored = collections.defaultdict(list)
    instances = collections.Counter()
    for image, record in records.items():
        truth = [(r[0], xywhn_to_xyxy(r, record["width"], record["height"])) for r in read_yolo_labels(label_for(image))]
        for c, _ in truth:
            instances[c] += 1
        used = set()
        order = np.argsort(record["conf"])[::-1]
        for k in order:
            c, box, conf = record["cls"][k], record["boxes"][k], record["conf"][k]
            best, best_iou = None, 0.5
            for t, (tc, tbox) in enumerate(truth):
                if tc == c and t not in used:
                    overlap = iou(box, tbox)
                    if overlap >= best_iou:
                        best, best_iou = t, overlap
            if best is not None:
                used.add(best)
            scored[c].append((conf, best is not None))
    thresholds = {}
    for c in range(len(COCO_NAMES)):
        if instances[c] < RARE_CLASS_INSTANCES:
            thresholds[c] = {"threshold": RARE_CLASS_THRESHOLD, "precision": None, "recall": None, "reason": "rare"}
            continue
        detections = sorted(scored[c], reverse=True)
        hits = np.cumsum([hit for _, hit in detections])
        precision = hits / np.arange(1, len(detections) + 1)
        passing = np.nonzero(precision >= target_precision)[0]
        chosen = detections[passing[-1]][0] if len(passing) else MAX_THRESHOLD
        chosen = float(min(MAX_THRESHOLD, max(MIN_THRESHOLD, chosen)))
        kept = [(conf, hit) for conf, hit in detections if conf >= chosen]
        thresholds[c] = {
            "threshold": round(chosen, 3),
            "precision": round(sum(h for _, h in kept) / max(1, len(kept)), 3),
            "recall": round(sum(h for _, h in kept) / instances[c], 3),
            "reason": "calibrated",
        }
    return thresholds


def main() -> None:
    parser = argparse.ArgumentParser(description="Teacher (YOLO26x) predictions for knowledge distillation on IDD.")
    parser.add_argument("--teacher", default=str(TRAIN_HOME / "weights" / "yolo26x.pt"))
    parser.add_argument("--mix", type=Path, default=MIX)
    parser.add_argument("--imgsz", type=int, default=640)
    parser.add_argument("--batch", type=int, default=16)
    parser.add_argument("--target-precision", type=float, default=0.85)
    parser.add_argument("--splits", nargs="*", default=["idd_train", "idd_val", "idd_test"])
    args = parser.parse_args()

    teacher = YOLO(args.teacher)
    cache_dir = args.mix / "teacher"
    cache_dir.mkdir(parents=True, exist_ok=True)

    coco_val = sorted((args.mix / "images" / "coco_val2017").glob("*.jpg"))
    run_cache(teacher, coco_val, cache_dir / "coco_val2017.jsonl", args.imgsz, args.batch)
    thresholds = calibrate(load_cache(cache_dir / "coco_val2017.jsonl"), args.target_precision)
    (cache_dir / "thresholds.json").write_text(json.dumps(
        {COCO_NAMES[c]: v for c, v in thresholds.items() if c in PSEUDO_CLASSES}, indent=2))
    print("thresholds written for", len(PSEUDO_CLASSES), "pseudo-label classes")

    for split in args.splits:
        images = [Path(p) for p in (args.mix / "splits" / f"{split}.txt").read_text().splitlines() if p.strip()]
        run_cache(teacher, images, cache_dir / f"{split}.jsonl", args.imgsz, args.batch)


if __name__ == "__main__":
    main()
