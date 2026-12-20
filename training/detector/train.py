import argparse
import re
from copy import deepcopy
from pathlib import Path

import torch
import yaml
from ultralytics import YOLO
from ultralytics.nn.tasks import DetectionModel

from common import AUTORICKSHAW, CAR, COCO_NAMES, MIX, NAMES, RUNS, TRAIN_HOME

INHERITED_RECIPE_KEYS = ["momentum", "weight_decay", "box", "cls", "dfl", "hsv_h", "hsv_s", "hsv_v", "degrees",
                         "translate", "scale", "shear", "perspective", "flipud", "fliplr", "mosaic", "mixup",
                         "copy_paste"]
KEEP_RECENT_EPOCH_CHECKPOINTS = 2
KEEP_EVERY_N_EPOCHS = 10


def add_autorickshaw_head(base_weights: Path, output: Path) -> Path:
    if output.exists():
        return output
    base = YOLO(str(base_weights))
    if base.model.nc != len(COCO_NAMES):
        raise SystemExit(f"{base_weights} has {base.model.nc} classes, expected {len(COCO_NAMES)}")
    config = deepcopy(base.model.yaml)
    config["nc"] = len(NAMES)
    expanded = DetectionModel(config, nc=len(NAMES), verbose=False)
    source = base.model.float().state_dict()
    target = expanded.state_dict()
    grown = 0
    for key, value in target.items():
        old = source[key]
        if old.shape == value.shape:
            target[key] = old.clone()
        elif old.shape[0] == len(COCO_NAMES) and value.shape[0] == len(NAMES) and old.shape[1:] == value.shape[1:]:
            target[key][:len(COCO_NAMES)] = old
            target[key][AUTORICKSHAW] = old[CAR]
            grown += 1
        else:
            raise SystemExit(f"unexpected shape change at {key}: {tuple(old.shape)} -> {tuple(value.shape)}")
    expanded.load_state_dict(target)
    expanded.nc = len(NAMES)
    expanded.names = dict(enumerate(NAMES))
    expanded.args = base.model.args
    base.model = expanded
    output.parent.mkdir(parents=True, exist_ok=True)
    base.save(str(output))
    print(f"wrote {output}: {grown} class-output tensors grown 80 -> 81, autorickshaw initialised from car")
    return output


def inherited_recipe(base_weights: Path) -> dict:
    checkpoint = torch.load(base_weights, map_location="cpu", weights_only=False)
    recipe = checkpoint.get("train_args") or {}
    return {k: recipe[k] for k in INHERITED_RECIPE_KEYS if k in recipe}


def prune_epoch_checkpoints(trainer) -> None:
    weights = Path(trainer.save_dir) / "weights"
    epochs = sorted((int(m.group(1)), p) for p in weights.glob("epoch*.pt") if (m := re.fullmatch(r"epoch(\d+)\.pt", p.name)))
    for epoch, path in epochs[:-KEEP_RECENT_EPOCH_CHECKPOINTS]:
        if (epoch + 1) % KEEP_EVERY_N_EPOCHS:
            path.unlink(missing_ok=True)


def parse_overrides(pairs: list[str]) -> dict:
    overrides = {}
    for pair in pairs:
        key, _, raw = pair.partition("=")
        overrides[key] = yaml.safe_load(raw)
    return overrides


def main() -> None:
    parser = argparse.ArgumentParser(description="Fine-tune YOLO26 on IDD + COCO replay (COCO-80 + autorickshaw).")
    parser.add_argument("--data", type=Path, default=MIX / "idd_coco.yaml")
    parser.add_argument("--base", type=Path, default=TRAIN_HOME / "weights" / "yolo26l.pt")
    parser.add_argument("--project", type=Path, default=RUNS)
    parser.add_argument("--name", default="yolo26l_idd")
    parser.add_argument("--epochs", type=int, default=100)
    parser.add_argument("--patience", type=int, default=20)
    parser.add_argument("--imgsz", type=int, default=640)
    parser.add_argument("--batch", type=float, default=10)
    parser.add_argument("--nbs", type=int, default=64)
    parser.add_argument("--workers", type=int, default=8)
    parser.add_argument("--optimizer", default="MuSGD")
    parser.add_argument("--lr0", type=float, default=0.002)
    parser.add_argument("--lrf", type=float, default=0.05)
    parser.add_argument("--warmup-epochs", type=float, default=2.0)
    parser.add_argument("--close-mosaic", type=int, default=10)
    parser.add_argument("--fraction", type=float, default=1.0)
    parser.add_argument("--time", type=float, default=None, help="stop after this many hours")
    parser.add_argument("--resume", action="store_true")
    parser.add_argument("overrides", nargs="*", help="extra Ultralytics key=value settings")
    args = parser.parse_args()

    last = args.project / args.name / "weights" / "last.pt"
    if args.resume:
        if not last.exists():
            raise SystemExit(f"nothing to resume: {last} does not exist")
        model = YOLO(str(last))
        model.add_callback("on_model_save", prune_epoch_checkpoints)
        model.train(resume=True)
        return

    initial = add_autorickshaw_head(args.base, args.base.with_name(f"{args.base.stem}_coco81.pt"))
    settings = inherited_recipe(args.base)
    settings.update(
        data=str(args.data), project=str(args.project), name=args.name, exist_ok=False,
        epochs=args.epochs, patience=args.patience, imgsz=args.imgsz, batch=int(args.batch) if args.batch >= 1 else args.batch,
        nbs=args.nbs, workers=args.workers, optimizer=args.optimizer, lr0=args.lr0, lrf=args.lrf,
        warmup_epochs=args.warmup_epochs, warmup_bias_lr=0.0, cos_lr=True, close_mosaic=args.close_mosaic, amp=True, save_period=1,
        fraction=args.fraction, device=0, seed=0, deterministic=False, plots=True, cache=False,
    )
    if args.time:
        settings["time"] = args.time
    settings.update(parse_overrides(args.overrides))
    model = YOLO(str(initial))
    model.add_callback("on_model_save", prune_epoch_checkpoints)
    model.train(**settings)


if __name__ == "__main__":
    main()
