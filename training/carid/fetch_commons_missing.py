"""Second pass for Commons categories that did not exist under the guessed name: search category names."""
import csv
import random
import re
import time
from io import BytesIO

import pandas as pd
import requests
from PIL import Image

import common
import fetch_commons_eval as F


def find_cats(name):
    words = [w for w in re.split(r"[\s()]+", name.lower()) if w]
    j = F.api({"action": "query", "list": "search", "srnamespace": 14, "srsearch": name, "srlimit": 15})
    cats = [x["title"][len("Category:"):] for x in j.get("query", {}).get("search", [])]
    good = [c for c in cats if all(w in c.lower() for w in words[:3])]
    return good[:4]


def main(per=8):
    random.seed(1)
    raw = pd.read_csv(F.OUT / "eval2_raw.csv")
    have = set(raw.category)
    rows = raw.to_dict("records")
    nxt = len(rows)
    for cat, make, model, gen in F.CASES:
        if cat in have:
            continue
        titles = []
        for c in find_cats(cat):
            titles += [t for t in F.files_in(c) if t.lower().endswith((".jpg", ".jpeg"))]
        random.shuffle(titles)
        got = 0
        for t in titles:
            if got >= per:
                break
            j = F.api({"action": "query", "titles": t, "prop": "imageinfo", "iiprop": "url|size", "iiurlwidth": 1280})
            ii = list(j.get("query", {}).get("pages", {}).values())
            if not ii or "imageinfo" not in ii[0]:
                continue
            info = ii[0]["imageinfo"][0]
            if info["width"] < 700 or info["width"] < info["height"] * 0.7:
                continue
            try:
                r = requests.get(info["thumburl"], headers=F.UA, timeout=40)
                im = Image.open(BytesIO(r.content)).convert("RGB")
            except Exception:
                continue
            p = F.OUT / f"{nxt:04d}.jpg"; nxt += 1; im.save(p, quality=92)
            rows.append(dict(path=str(p), make=make, model=model, gt_label=gen, category=cat, title=t)); got += 1
            time.sleep(0.15)
        print(cat, got, flush=True)
    with open(F.OUT / "eval2_raw.csv", "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0].keys())); w.writeheader(); w.writerows(rows)
    print("total", len(rows))


if __name__ == "__main__":
    main()
