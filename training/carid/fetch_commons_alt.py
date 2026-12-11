"""Third pass: explicit alternative Commons category names for classes the first two passes missed."""
import csv
import random
import time
from io import BytesIO

import pandas as pd
import requests
from PIL import Image

import fetch_commons_eval as F

ALT = {
    "Maruti Suzuki Swift": ["Suzuki Swift (2010)", "Suzuki Swift (2017)", "Maruti Swift"],
    "Maruti Suzuki Dzire": ["Suzuki Dzire", "Suzuki Dzire (2017)", "Maruti Dzire"],
    "Maruti Suzuki Baleno": ["Suzuki Baleno (2015)"],
    "Maruti Suzuki Wagon R": ["Maruti Wagon R", "Suzuki Wagon R"],
    "Maruti Suzuki Ertiga": ["Maruti Ertiga", "Suzuki Ertiga"],
    "Maruti Suzuki Brezza": ["Suzuki Vitara Brezza", "Maruti Brezza"],
    "Maruti Suzuki Ciaz": ["Suzuki Ciaz", "Maruti Ciaz"],
    "Maruti Suzuki Fronx": ["Suzuki Fronx"],
    "Maruti Suzuki Eeco": ["Maruti Eeco", "Suzuki Eeco"],
    "Maruti Suzuki Grand Vitara": ["Suzuki Grand Vitara (2022)", "Maruti Grand Vitara"],
    "Hyundai Grand i10 Nios": ["Hyundai i10 (AI3)"],
    "Hyundai Aura": ["Hyundai Aura (AI3 SDN)", "Hyundai Aura"],
    "Toyota Innova Crysta": ["Toyota Innova (AN140)"],
    "Toyota Innova Hycross": ["Toyota Innova Hycross", "Toyota Innova (AGA20)", "Toyota Innova HyCross"],
    "MG Astor": ["MG Astor"], "MG Gloster": ["MG Gloster"], "Skoda Kushaq": ["Skoda Kushaq", "Škoda Kushaq"],
    "Skoda Slavia": ["Škoda Slavia", "Skoda Slavia"], "Jeep Meridian": ["Jeep Meridian"], "Isuzu D-Max V-Cross": ["Isuzu D-Max"],
    "Tata Safari (2021)": ["Tata Safari II", "Tata Safari"], "Mahindra Scorpio-N": ["Mahindra Scorpio N", "Mahindra Scorpio-N"],
    "Tata Harrier": ["Tata Harrier", "Tata Harrier (2019)"], "Mercedes-Benz V167": ["Mercedes-Benz GLE (V167)", "Mercedes-Benz V167"],
    "Porsche Cayenne (E3)": ["Porsche Cayenne (E3)", "Porsche Cayenne (PO536)"], "Maserati Ghibli (M157)": ["Maserati Ghibli (M157)", "Maserati Ghibli III"],
    "Ford GT (2005)": ["Ford GT (2005)", "Ford GT"], "Ford GT (2017)": ["Ford GT (2017)", "Ford GT (second generation)"],
}


def main(per=8):
    random.seed(2)
    raw = pd.read_csv(F.OUT / "eval2_raw.csv")
    cnt = raw.category.value_counts().to_dict()
    rows = raw.to_dict("records"); nxt = len(rows)
    case = {c[0]: c for c in F.CASES}
    for cat, alts in ALT.items():
        if cnt.get(cat, 0) >= 5:
            continue
        _, make, model, gen = case[cat]
        titles = []
        for a in alts:
            titles += [t for t in F.files_in(a) if t.lower().endswith((".jpg", ".jpeg"))]
        random.shuffle(titles)
        got = cnt.get(cat, 0)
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
                im = Image.open(BytesIO(requests.get(info["thumburl"], headers=F.UA, timeout=40).content)).convert("RGB")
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
