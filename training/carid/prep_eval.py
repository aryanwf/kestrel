import io, zipfile, random, json, os
from pathlib import Path
import pandas as pd
from PIL import Image
from huggingface_hub import HfFileSystem
from ultralytics import YOLO

random.seed(0)
OUT = Path(r"C:\Users\xd\dev\carid\eval"); (OUT / "street").mkdir(parents=True, exist_ok=True); (OUT / "reel").mkdir(exist_ok=True)
det = YOLO("yolo26s.pt")

def crop_cars(img, pad=0.10, min_frac=0.0, maxn=1):
    r = det.predict(img, classes=[2], conf=0.35, verbose=False, imgsz=640)[0]
    boxes = sorted(r.boxes.xyxy.cpu().numpy().tolist(), key=lambda b: -(b[2]-b[0])*(b[3]-b[1]))[:maxn]
    out = []
    W, H = img.size
    for x1, y1, x2, y2 in boxes:
        if (x2-x1) * (y2-y1) < min_frac * W * H: continue
        w, h = x2-x1, y2-y1
        out.append(img.crop((max(0, x1-pad*w), max(0, y1-pad*h), min(W, x2+pad*w), min(H, y2+pad*h))))
    return out

d = pd.read_csv(r"C:\Users\xd\dev\carid\meta.csv", low_memory=False)
t = d[(d.used_in_run6 == "test") & (d["filter"] == "ok") & d.make.notna()].copy()
t["ys"] = t.years.str.extract(r"^(\d{4})")[0].astype(float)
t = t[t.ys >= 2008]
# up to 12 per model, so models are spread
t = t.sample(frac=1, random_state=0); t = t[t.groupby(["make","model"]).cumcount() < 3]
t = t.sample(min(len(t), 1100), random_state=1)
fs = HfFileSystem()
rows = []
for zipname, g in t.groupby("zip"):
    try:
        with fs.open(f"datasets/timdwms/us-car-models-1948-2026/images/{zipname}", "rb") as f, zipfile.ZipFile(f) as z:
            names = set(z.namelist())
            for _, r in g.iterrows():
                fn = r.file_name
                if fn not in names: continue
                img = Image.open(io.BytesIO(z.read(fn))).convert("RGB")
                img.thumbnail((1600, 1600))
                cs = crop_cars(img, min_frac=0.08)
                if not cs: continue
                p = OUT / "street" / (Path(fn).stem + ".jpg"); cs[0].save(p, quality=92)
                rows.append(dict(path=str(p), make=r.make, model=r.model, generation=r.generation, years=r.years))
    except Exception as e:
        print("zip fail", zipname, e)
    print(zipname, len(rows), flush=True)
pd.DataFrame(rows).to_csv(OUT / "street.csv", index=False)
print("street", len(rows))

