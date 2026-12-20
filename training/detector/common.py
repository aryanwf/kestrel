import os
from pathlib import Path

COCO_NAMES = [
    "person", "bicycle", "car", "motorcycle", "airplane", "bus", "train", "truck", "boat", "traffic light",
    "fire hydrant", "stop sign", "parking meter", "bench", "bird", "cat", "dog", "horse", "sheep", "cow",
    "elephant", "bear", "zebra", "giraffe", "backpack", "umbrella", "handbag", "tie", "suitcase", "frisbee",
    "skis", "snowboard", "sports ball", "kite", "baseball bat", "baseball glove", "skateboard", "surfboard",
    "tennis racket", "bottle", "wine glass", "cup", "fork", "knife", "spoon", "bowl", "banana", "apple",
    "sandwich", "orange", "broccoli", "carrot", "hot dog", "pizza", "donut", "cake", "chair", "couch",
    "potted plant", "bed", "dining table", "toilet", "tv", "laptop", "mouse", "remote", "keyboard", "cell phone",
    "microwave", "oven", "toaster", "sink", "refrigerator", "book", "clock", "vase", "scissors", "teddy bear",
    "hair drier", "toothbrush",
]
AUTORICKSHAW = 80
NAMES = COCO_NAMES + ["autorickshaw"]

PERSON, BICYCLE, CAR, MOTORCYCLE, BUS, TRAIN, TRUCK, TRAFFIC_LIGHT = 0, 1, 2, 3, 5, 6, 7, 9
ANIMALS = list(range(14, 24))
ROAD_VEHICLES = [BICYCLE, CAR, MOTORCYCLE, BUS, TRUCK]

IDD_DIRECT = {
    "person": PERSON,
    "rider": PERSON,
    "bicycle": BICYCLE,
    "car": CAR,
    "motorcycle": MOTORCYCLE,
    "bus": BUS,
    "train": TRAIN,
    "truck": TRUCK,
    "traffic light": TRAFFIC_LIGHT,
    "autorickshaw": AUTORICKSHAW,
}
IDD_RESOLVE_BY_TEACHER = {
    "animal": ANIMALS,
    "vehicle fallback": ROAD_VEHICLES,
    "caravan": [CAR, TRUCK, BUS],
    "trailer": [TRUCK],
}
IDD_DROPPED = {"traffic sign"}
IDD_COVERED = sorted(set(IDD_DIRECT.values()) | set(ANIMALS))
PSEUDO_CLASSES = [c for c in range(len(COCO_NAMES)) if c not in IDD_COVERED]

IGNORE_FILL = 114


def env_path(name: str, default: str) -> Path:
    return Path(os.environ.get(name, default))


DATASETS = env_path("KESTREL_DATASETS", r"C:\Users\xd\dev\datasets")
TRAIN_HOME = env_path("KESTREL_TRAIN_HOME", r"C:\Users\xd\dev\kestrel-train")
IDD_RAW = env_path("KESTREL_IDD_RAW", str(DATASETS / "idd_kaggle"))
IDD_OFFICIAL = env_path("KESTREL_IDD_OFFICIAL", str(DATASETS / "IDD_Detection"))
COCO_RAW = env_path("KESTREL_COCO_RAW", str(DATASETS / "coco2017"))
MIX = env_path("KESTREL_MIX", str(DATASETS / "kestrel_idd_coco"))
RUNS = env_path("KESTREL_RUNS", str(TRAIN_HOME / "runs"))


def read_yolo_labels(path: Path) -> list[tuple[int, float, float, float, float]]:
    if not path.exists():
        return []
    rows = []
    for line in path.read_text().splitlines():
        parts = line.split()
        if len(parts) == 5:
            rows.append((int(parts[0]), *map(float, parts[1:])))
    return rows


def write_yolo_labels(path: Path, rows) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text("".join(f"{c} {x:.6f} {y:.6f} {w:.6f} {h:.6f}\n" for c, x, y, w, h in rows))


def xywhn_to_xyxy(row, width: int, height: int) -> tuple[float, float, float, float]:
    _, x, y, w, h = row
    return ((x - w / 2) * width, (y - h / 2) * height, (x + w / 2) * width, (y + h / 2) * height)


def xyxy_to_xywhn(box, width: int, height: int) -> tuple[float, float, float, float]:
    x1, y1, x2, y2 = (max(0.0, box[0]), max(0.0, box[1]), min(float(width), box[2]), min(float(height), box[3]))
    return ((x1 + x2) / 2 / width, (y1 + y2) / 2 / height, (x2 - x1) / width, (y2 - y1) / height)


def iou(a, b) -> float:
    ix = max(0.0, min(a[2], b[2]) - max(a[0], b[0]))
    iy = max(0.0, min(a[3], b[3]) - max(a[1], b[1]))
    inter = ix * iy
    union = (a[2] - a[0]) * (a[3] - a[1]) + (b[2] - b[0]) * (b[3] - b[1]) - inter
    return inter / union if union > 0 else 0.0
