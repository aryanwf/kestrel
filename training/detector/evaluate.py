import argparse
import collections
import json
import random
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt
import yaml
from ultralytics import YOLO

from common import AUTORICKSHAW, BUS, CAR, MIX, MOTORCYCLE, NAMES, RUNS, TRAIN_HOME, TRUCK, iou, read_yolo_labels, xywhn_to_xyxy

PLOT_CLASSES = ["autorickshaw", "car", "truck", "bus", "motorcycle", "person", "bicycle", "traffic light"]
VEHICLE_CLASSES = {CAR, TRUCK, BUS, MOTORCYCLE, AUTORICKSHAW}
MATCH_IOU, DETECTION_CONF = 0.5, 0.25


def image_list(mix: Path, set_name: str) -> list[str]:
    return [line for line in (mix / f"{set_name}.txt").read_text().splitlines() if line.strip()]


def set_yaml(mix: Path, set_name: str, limit: int, out_dir: Path) -> tuple[Path, list[str]]:
    images = image_list(mix, set_name)
    if limit and limit < len(images):
        images = sorted(random.Random(0).sample(images, limit))
    list_file = out_dir / f"{set_name}_images.txt"
    list_file.write_text("".join(f"{p}\n" for p in images))
    config = out_dir / f"{set_name}.yaml"
    config.write_text(yaml.safe_dump({"path": str(out_dir), "train": str(list_file), "val": str(list_file),
                                      "names": dict(enumerate(NAMES))}, sort_keys=False))
    return config, images


def load_model(path: str) -> YOLO:
    model = YOLO(path)
    model.model.names = dict(enumerate(NAMES))
    return model


def validate(model: YOLO, config: Path, args, out_dir: Path, run_name: str) -> dict:
    metrics = model.val(data=str(config), split="val", imgsz=args.imgsz, batch=args.batch, device=0, quantize=16,
                        conf=0.001, plots=True, workers=args.workers, project=str(out_dir), name=run_name,
                        exist_ok=True, verbose=False)
    box = metrics.box
    per_class = {}
    for i, c in enumerate(box.ap_class_index):
        p, r, ap50, ap = box.class_result(i)
        per_class[NAMES[int(c)]] = {"precision": round(float(p), 4), "recall": round(float(r), 4),
                                    "ap50": round(float(ap50), 4), "ap50_95": round(float(ap), 4)}
    curves = {NAMES[int(c)]: box.prec_values[i].tolist() for i, c in enumerate(box.ap_class_index)}
    shared = [v for name, v in per_class.items() if name != "autorickshaw"]
    return {"map50": round(float(box.map50), 4), "map50_95": round(float(box.map), 4),
            "map50_95_coco_classes": round(sum(v["ap50_95"] for v in shared) / max(1, len(shared)), 4),
            "precision": round(float(box.mp), 4), "recall": round(float(box.mr), 4),
            "per_class": per_class, "pr_curves": curves, "recall_axis": box.px.tolist() if hasattr(box.px, "tolist") else list(box.px)}


def label_of(image: str) -> Path:
    path = Path(image)
    return path.parent.parent.parent / "labels" / path.parent.name / f"{path.stem}.txt"


def autorickshaw_audit(model: YOLO, images: list[str], args) -> dict:
    outcome = collections.Counter()
    total = 0
    for start in range(0, len(images), args.batch):
        chunk = images[start:start + args.batch]
        results = model.predict(chunk, imgsz=args.imgsz, conf=DETECTION_CONF, device=0, quantize=16, verbose=False)
        for image, result in zip(chunk, results):
            height, width = result.orig_shape
            truth = [xywhn_to_xyxy(r, width, height) for r in read_yolo_labels(label_of(image)) if r[0] == AUTORICKSHAW]
            boxes = result.boxes.xyxy.cpu().numpy().tolist()
            classes = result.boxes.cls.cpu().numpy().astype(int).tolist()
            for gt in truth:
                total += 1
                matches = [(iou(gt, b), c) for b, c in zip(boxes, classes)]
                matches = [m for m in matches if m[0] >= MATCH_IOU]
                if not matches:
                    outcome["missed"] += 1
                    continue
                classes_hit = {c for _, c in matches}
                if AUTORICKSHAW in classes_hit:
                    outcome["autorickshaw"] += 1
                else:
                    best = max(matches)[1]
                    outcome[NAMES[best] if best in VEHICLE_CLASSES else "other class"] += 1
    found_any_vehicle = sum(v for k, v in outcome.items() if k in {NAMES[c] for c in VEHICLE_CLASSES})
    return {"instances": total, "outcome": dict(outcome.most_common()),
            "recall_as_autorickshaw": round(outcome["autorickshaw"] / max(1, total), 4),
            "recall_as_any_vehicle": round(found_any_vehicle / max(1, total), 4)}


def plot_curves(results: dict, set_name: str, out_dir: Path) -> None:
    classes = [c for c in PLOT_CLASSES if any(c in r[set_name]["pr_curves"] for r in results.values())]
    if not classes:
        return
    columns = 4
    rows = (len(classes) + columns - 1) // columns
    figure, axes = plt.subplots(rows, columns, figsize=(4 * columns, 3.6 * rows), squeeze=False)
    for axis, name in zip(axes.flat, classes):
        for label, result in results.items():
            entry = result[set_name]
            if name in entry["pr_curves"]:
                ap = entry["per_class"][name]["ap50"]
                axis.plot(entry["recall_axis"], entry["pr_curves"][name], label=f"{label} AP50 {ap:.3f}")
        axis.set_title(name)
        axis.set_xlabel("recall")
        axis.set_ylabel("precision")
        axis.set_xlim(0, 1)
        axis.set_ylim(0, 1.02)
        axis.legend(fontsize=8, loc="lower left")
    for axis in list(axes.flat)[len(classes):]:
        axis.axis("off")
    figure.suptitle(f"Precision-recall at IoU 0.5: {set_name}")
    figure.tight_layout()
    figure.savefig(out_dir / f"pr_{set_name}.png", dpi=120)
    plt.close(figure)


def markdown_report(results: dict, audits: dict, sets: list[str]) -> str:
    labels = list(results)
    lines = ["# Detector evaluation", ""]
    for set_name in sets:
        lines += [f"## {set_name}", "", "| Model | mAP50 | mAP50-95 | mAP50-95 without autorickshaw | P | R |",
                  "|---|---|---|---|---|---|"]
        for label in labels:
            r = results[label][set_name]
            lines.append(f"| {label} | {r['map50']:.4f} | {r['map50_95']:.4f} | {r['map50_95_coco_classes']:.4f} | "
                         f"{r['precision']:.4f} | {r['recall']:.4f} |")
        classes = sorted({c for label in labels for c in results[label][set_name]["per_class"]}, key=NAMES.index)
        lines += ["", "| Class | " + " | ".join(f"{l} AP50 | {l} AP50-95 | {l} R" for l in labels) + " |",
                  "|---|" + "---|" * (3 * len(labels))]
        for c in classes:
            cells = []
            for label in labels:
                entry = results[label][set_name]["per_class"].get(c)
                cells += [f"{entry['ap50']:.3f}", f"{entry['ap50_95']:.3f}", f"{entry['recall']:.3f}"] if entry else ["-"] * 3
            lines.append(f"| {c} | " + " | ".join(cells) + " |")
        lines += ["", f"![PR curves](pr_{set_name}.png)", ""]
    if audits:
        lines += ["## Autorickshaw audit (conf 0.25, IoU 0.5)", "",
                  "| Model | Set | Instances | Recall as autorickshaw | Recall as any vehicle | Outcome |", "|---|---|---|---|---|---|"]
        for (label, set_name), audit in audits.items():
            lines.append(f"| {label} | {set_name} | {audit['instances']} | {audit['recall_as_autorickshaw']:.3f} | "
                         f"{audit['recall_as_any_vehicle']:.3f} | {audit['outcome']} |")
    return "\n".join(lines) + "\n"


def main() -> None:
    parser = argparse.ArgumentParser(description="Compare the COCO baseline with the fine-tuned detector on IDD and COCO.")
    parser.add_argument("--model", action="append", default=[], metavar="LABEL=PATH",
                        help="repeatable; default baseline=yolo26l.pt and finetuned=runs/yolo26l_idd/weights/best.pt")
    parser.add_argument("--sets", nargs="+", default=["idd_test", "coco_val2017"])
    parser.add_argument("--audit-sets", nargs="*", default=["idd_test"])
    parser.add_argument("--mix", type=Path, default=MIX)
    parser.add_argument("--limit", type=int, default=0, help="evaluate on a seeded random slice of each set")
    parser.add_argument("--imgsz", type=int, default=640)
    parser.add_argument("--batch", type=int, default=16)
    parser.add_argument("--workers", type=int, default=6)
    parser.add_argument("--output", type=Path, default=RUNS / "evaluation")
    args = parser.parse_args()

    models = dict(item.split("=", 1) for item in args.model) or {
        "baseline": str(TRAIN_HOME / "weights" / "yolo26l.pt"),
        "finetuned": str(RUNS / "yolo26l_idd" / "weights" / "best.pt"),
    }
    args.output.mkdir(parents=True, exist_ok=True)
    configs = {s: set_yaml(args.mix, s, args.limit, args.output) for s in args.sets + [a for a in args.audit_sets if a not in args.sets]}

    results, audits = {}, {}
    for label, path in models.items():
        model = load_model(path)
        results[label] = {s: validate(model, configs[s][0], args, args.output, f"{s}_{label}") for s in args.sets}
        for s in args.audit_sets:
            audits[(label, s)] = autorickshaw_audit(model, configs[s][1], args)
    for set_name in args.sets:
        plot_curves(results, set_name, args.output)

    summary = {label: {s: {k: v for k, v in r.items() if k not in {"pr_curves", "recall_axis"}} for s, r in sets.items()}
               for label, sets in results.items()}
    summary["autorickshaw_audit"] = {f"{label}/{s}": a for (label, s), a in audits.items()}
    summary["models"] = models
    summary["limit"] = args.limit
    (args.output / "results.json").write_text(json.dumps(summary, indent=2))
    (args.output / "report.md").write_text(markdown_report(results, audits, args.sets))
    print((args.output / "report.md").read_text())


if __name__ == "__main__":
    main()
