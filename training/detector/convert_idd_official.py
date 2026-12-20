import argparse
import os
import xml.etree.ElementTree as ET
from pathlib import Path

import yaml

from common import IDD_OFFICIAL, IDD_RAW, write_yolo_labels, xyxy_to_xywhn

IDD_NAMES = [
    "animal", "autorickshaw", "bicycle", "bus", "car", "caravan", "motorcycle", "person", "rider",
    "traffic light", "traffic sign", "trailer", "train", "truck", "vehicle fallback",
]
SPELLING_FIXES = {"motorbike": "motorcycle", "vehicle_fallback": "vehicle fallback", "traffic_light": "traffic light",
                  "traffic_sign": "traffic sign", "auto rickshaw": "autorickshaw"}


def parse_xml(path: Path):
    root = ET.parse(path).getroot()
    width = int(float(root.findtext("size/width")))
    height = int(float(root.findtext("size/height")))
    rows, unknown = [], []
    for obj in root.iter("object"):
        name = obj.findtext("name", "").strip().lower()
        name = SPELLING_FIXES.get(name, name)
        if name not in IDD_NAMES:
            unknown.append(name)
            continue
        box = obj.find("bndbox")
        x1, y1, x2, y2 = (float(box.findtext(k)) for k in ("xmin", "ymin", "xmax", "ymax"))
        if x2 - x1 < 1 or y2 - y1 < 1:
            continue
        rows.append((IDD_NAMES.index(name), *xyxy_to_xywhn((x1, y1, x2, y2), width, height)))
    return rows, unknown


def link_or_copy(src: Path, dst: Path) -> None:
    dst.parent.mkdir(parents=True, exist_ok=True)
    if dst.exists():
        return
    try:
        os.link(src, dst)
    except OSError:
        dst.write_bytes(src.read_bytes())


def convert(source: Path, output: Path) -> None:
    unknown_names: dict[str, int] = {}
    for split in ("train", "val"):
        ids = [line.strip() for line in (source / f"{split}.txt").read_text().splitlines() if line.strip()]
        written = 0
        for image_id in ids:
            xml_path = source / "Annotations" / f"{image_id}.xml"
            image_path = source / "JPEGImages" / f"{image_id}.jpg"
            if not xml_path.exists() or not image_path.exists():
                continue
            rows, unknown = parse_xml(xml_path)
            for name in unknown:
                unknown_names[name] = unknown_names.get(name, 0) + 1
            stem = image_id.replace("/", "__").replace("\\", "__")
            link_or_copy(image_path, output / split / "images" / f"{stem}.jpg")
            write_yolo_labels(output / split / "labels" / f"{stem}.txt", rows)
            written += 1
        print(f"{split}: {written} of {len(ids)} images")
    (output / "data.yaml").write_text(yaml.safe_dump({"names": dict(enumerate(IDD_NAMES)), "nc": len(IDD_NAMES)}))
    if unknown_names:
        print("skipped unknown class names:", unknown_names)


def main() -> None:
    parser = argparse.ArgumentParser(description="Convert the official IDD Detection (Pascal VOC XML) to YOLO labels.")
    parser.add_argument("--source", type=Path, default=IDD_OFFICIAL)
    parser.add_argument("--output", type=Path, default=IDD_RAW.parent / "idd_official_yolo")
    args = parser.parse_args()
    convert(args.source, args.output)


if __name__ == "__main__":
    main()
