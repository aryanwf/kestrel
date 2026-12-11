"""YOLO26 car crops (10% pad, biggest car) for the Commons eval set -> WORK/eval2/crops + eval2.csv"""
import pandas as pd
from pathlib import Path
from PIL import Image
from ultralytics import YOLO

import common

E = common.WORK / "eval2"
(E / "crops").mkdir(exist_ok=True)
det = YOLO("yolo26s.pt")
rows = pd.read_csv(E / "eval2_raw.csv")
keep = []
for _, r in rows.iterrows():
    img = Image.open(r.path).convert("RGB")
    res = det.predict(img, classes=[2, 7], conf=0.3, verbose=False)[0]  # car, truck (pickups/vans)
    b = sorted(res.boxes.xyxy.cpu().numpy().tolist(), key=lambda b: -(b[2] - b[0]) * (b[3] - b[1]))
    W, H = img.size
    if not b:
        continue
    x1, y1, x2, y2 = b[0]
    w, h = x2 - x1, y2 - y1
    if w * h < 0.08 * W * H:
        continue
    c = img.crop((max(0, x1 - .1 * w), max(0, y1 - .1 * h), min(W, x2 + .1 * w), min(H, y2 + .1 * h)))
    p = E / "crops" / Path(r.path).name
    c.save(p, quality=92)
    d = r.to_dict(); d["path"] = str(p); keep.append(d)
pd.DataFrame(keep).to_csv(E / "eval2.csv", index=False)
print("raw", len(rows), "cropped", len(keep))
