import argparse
import collections
import json
import os
from concurrent.futures import ProcessPoolExecutor
from pathlib import Path

import cv2

from common import (COCO_NAMES, IDD_DIRECT, IDD_DROPPED, IDD_RAW, IDD_RESOLVE_BY_TEACHER, IGNORE_FILL, MIX, NAMES,
                    iou, read_yolo_labels, write_yolo_labels, xywhn_to_xyxy, xyxy_to_xywhn)
from pseudo_label import load_cache
from split_idd import label_path, load_names

RESOLVE_IOU, RESOLVE_CONF = 0.5, 0.25
PSEUDO_SUPPRESS_IOU = 0.6
JPEG_QUALITY = 95


def resolve(box, allowed, teacher):
    best, best_score = None, 0.0
    for tbox, conf, cls in zip(teacher["boxes"], teacher["conf"], teacher["cls"]):
        if cls not in allowed or conf < RESOLVE_CONF:
            continue
        overlap = iou(box, tbox)
        if overlap >= RESOLVE_IOU and overlap * conf > best_score:
            best, best_score = cls, overlap * conf
    return best


def relabel(idd_rows, idd_names, width, height, teacher, thresholds, use_teacher):
    kept, ignored, stats = [], [], collections.Counter()
    for row in idd_rows:
        name = idd_names[row[0]]
        box = xywhn_to_xyxy(row, width, height)
        if name in IDD_DIRECT:
            kept.append((IDD_DIRECT[name], box, "human"))
        elif name in IDD_RESOLVE_BY_TEACHER:
            target = resolve(box, IDD_RESOLVE_BY_TEACHER[name], teacher) if use_teacher else None
            if target is None:
                ignored.append(box)
                stats[f"ignored:{name}"] += 1
            else:
                kept.append((target, box, "resolved"))
                stats[f"resolved:{name}->{COCO_NAMES[target]}"] += 1
        elif name in IDD_DROPPED:
            stats[f"dropped:{name}"] += 1
    if use_teacher:
        human_boxes = [box for _, box, _ in kept] + ignored
        for tbox, conf, cls in zip(teacher["boxes"], teacher["conf"], teacher["cls"]):
            threshold = thresholds.get(cls)
            if threshold is None or conf < threshold:
                continue
            if any(iou(tbox, h) >= PSEUDO_SUPPRESS_IOU for h in human_boxes):
                stats["pseudo_suppressed"] += 1
                continue
            if any(_inside(tbox, g) for g in ignored):
                stats["pseudo_in_ignored"] += 1
                continue
            kept.append((cls, tbox, "pseudo"))
    return kept, ignored, stats


def _inside(box, region, fraction=0.5):
    ix = max(0.0, min(box[2], region[2]) - max(box[0], region[0]))
    iy = max(0.0, min(box[3], region[3]) - max(box[1], region[1]))
    area = max(1e-6, (box[2] - box[0]) * (box[3] - box[1]))
    return ix * iy / area >= fraction


def process(job):
    image_path, out_image, out_label, idd_names, teacher, thresholds, use_teacher, max_side = job
    image = cv2.imread(str(image_path))
    height, width = image.shape[:2]
    rows = read_yolo_labels(label_path(Path(image_path)))
    teacher = teacher or {"boxes": [], "conf": [], "cls": []}
    kept, ignored, stats = relabel(rows, idd_names, width, height, teacher, thresholds, use_teacher)

    if ignored:
        original = image.copy()
        for x1, y1, x2, y2 in ignored:
            image[int(max(0, y1)):int(min(height, y2 + 1)), int(max(0, x1)):int(min(width, x2 + 1))] = IGNORE_FILL
        for _, (x1, y1, x2, y2), _ in kept:
            y1i, y2i, x1i, x2i = int(max(0, y1)), int(min(height, y2 + 1)), int(max(0, x1)), int(min(width, x2 + 1))
            image[y1i:y2i, x1i:x2i] = original[y1i:y2i, x1i:x2i]

    scale = min(1.0, max_side / max(width, height))
    out_image.parent.mkdir(parents=True, exist_ok=True)
    if scale < 1.0:
        image = cv2.resize(image, (round(width * scale), round(height * scale)), interpolation=cv2.INTER_AREA)
    if scale < 1.0 or ignored:
        cv2.imwrite(str(out_image), image, [cv2.IMWRITE_JPEG_QUALITY, JPEG_QUALITY])
    elif not out_image.exists():
        try:
            os.link(image_path, out_image)
        except OSError:
            cv2.imwrite(str(out_image), image, [cv2.IMWRITE_JPEG_QUALITY, JPEG_QUALITY])

    write_yolo_labels(out_label, [(c, *xyxy_to_xywhn(box, width, height)) for c, box, _ in kept])
    for c, _, origin in kept:
        stats[f"{origin}:{NAMES[c]}"] += 1
    stats["images"] += 1
    return stats


def main() -> None:
    parser = argparse.ArgumentParser(description="Map IDD to COCO-80 + autorickshaw, add teacher pseudo-labels, mask ignore regions.")
    parser.add_argument("--source", type=Path, default=IDD_RAW)
    parser.add_argument("--mix", type=Path, default=MIX)
    parser.add_argument("--max-side", type=int, default=1280)
    parser.add_argument("--workers", type=int, default=max(1, (os.cpu_count() or 4) - 2))
    parser.add_argument("--human-only-splits", nargs="*", default=["idd_test"])
    parser.add_argument("--splits", nargs="+", default=["idd_train", "idd_val", "idd_test"])
    parser.add_argument("--limit", type=int, default=0)
    args = parser.parse_args()

    idd_names = load_names(args.source)
    thresholds_by_name = json.loads((args.mix / "teacher" / "thresholds.json").read_text())
    thresholds = {COCO_NAMES.index(name): v["threshold"] for name, v in thresholds_by_name.items()}
    summary_path = args.mix / "idd_build_summary.json"
    report = json.loads(summary_path.read_text()) if summary_path.exists() else {}
    for split in args.splits:
        use_teacher = split not in args.human_only_splits
        images = [Path(p) for p in (args.mix / "splits" / f"{split}.txt").read_text().splitlines() if p.strip()]
        if args.limit:
            images = images[:args.limit]
        cache = load_cache(args.mix / "teacher" / f"{split}.jsonl") if use_teacher else {}
        if use_teacher:
            missing = [p for p in images if str(p) not in cache]
            if missing:
                raise SystemExit(f"{split}: {len(missing)} images have no teacher predictions, run pseudo_label.py")
        jobs = [(p, args.mix / "images" / split / p.name, args.mix / "labels" / split / f"{p.stem}.txt", idd_names,
                 cache.get(str(p)), thresholds, use_teacher, args.max_side) for p in images]
        totals = collections.Counter()
        with ProcessPoolExecutor(args.workers) as pool:
            for stats in pool.map(process, jobs, chunksize=32):
                totals.update(stats)
        (args.mix / f"{split}.txt").write_text("".join(f"{args.mix / 'images' / split / p.name}\n" for p in images))
        report[split] = dict(sorted(totals.items()))
        print(split, totals["images"], "images")
    summary_path.write_text(json.dumps(report, indent=2))


if __name__ == "__main__":
    main()
