"""Commons images for the linear probe: same categories as the eval set (plus a few train-only ones), but never the eval
photos and never the eval photographers (so near-duplicate shots of the same car cannot leak into the eval).

Output: WORK/train2/*.jpg + train2_raw.csv (path, make, model, gt_label, category, artist). Photos stay local (not redistributed).
"""
import csv
import json
import random
import re
import time
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from io import BytesIO

import pandas as pd
import requests
from PIL import Image

import common
import fetch_commons_eval as F
from fetch_commons_alt import ALT

OUT = common.WORK / "train2"
PER = 40

TRAIN_ONLY = [
    ("Tata Sierra", "tata", "sierra"), ("Tata Curvv", "tata", "curvv"), ("Tata Hexa", "tata", "hexa"), ("Tata Zest", "tata", "zest"),
    ("Tata Bolt", "tata", "bolt"), ("Tata Aria", "tata", "aria"), ("Mahindra XUV 3XO", "mahindra", "xuv_3xo"), ("Mahindra XUV400", "mahindra", "xuv400"),
    ("Mahindra Bolero Neo", "mahindra", "bolero_neo"), ("Mahindra KUV100", "mahindra", "kuv100"), ("Mahindra TUV300", "mahindra", "tuv300"),
    ("Mahindra Xylo", "mahindra", "xylo"), ("Mahindra Verito", "mahindra", "verito"), ("Mahindra Quanto", "mahindra", "quanto"),
    ("Mahindra BE 6", "mahindra", "be_6"), ("Mahindra XEV 9e", "mahindra", "xev_9e"),
    ("Maruti Celerio", "maruti_suzuki", "celerio"), ("Maruti Ignis", "maruti_suzuki", "ignis"), ("Maruti S-Presso", "maruti_suzuki", "s-presso"),
    ("Maruti XL6", "maruti_suzuki", "xl6"), ("Maruti Invicto", "maruti_suzuki", "invicto"), ("Maruti Ritz", "maruti_suzuki", "ritz"),
    ("Maruti Zen", "maruti_suzuki", "zen"), ("Maruti Omni", "maruti_suzuki", "omni"), ("Maruti Gypsy", "maruti_suzuki", "gypsy"),
    ("Honda Jazz", "honda", "jazz"), ("Honda WR-V", "honda", "wr-v"), ("Honda Brio", "honda", "brio"), ("Honda Mobilio", "honda", "mobilio"),
    ("Hyundai Alcazar", "hyundai", "alcazar"), ("Hyundai Eon", "hyundai", "eon"), ("Hyundai Xcent", "hyundai", "xcent"), ("Hyundai Accent", "hyundai", "accent"),
    ("Kia Syros", "kia", "syros"), ("Toyota Rumion", "toyota", "rumion"), ("Toyota Taisor", "toyota", "taisor"), ("Toyota Corolla Altis", "toyota", "corolla_altis"),
    ("Nissan Terrano", "nissan", "terrano"), ("Nissan Micra", "nissan", "micra"), ("Nissan Sunny", "nissan", "sunny"),
    ("MG Comet EV", "mg", "comet_ev"), ("MG Windsor EV", "mg", "windsor_ev"), ("Citroën C3 (India)", "citroen", "c3"), ("Citroën Basalt", "citroen", "basalt"),
    ("Datsun Go", "datsun", "go"), ("Datsun redi-GO", "datsun", "redi-go"), ("Ford Aspire", "ford", "aspire"), ("Ford Freestyle", "ford", "freestyle"),
    ("Fiat Linea", "fiat", "linea"), ("Skoda Rapid", "skoda", "rapid"), ("Mahindra Bolero Pik-Up", "mahindra", "bolero_pik-up"),
    ("Tata Intra", "tata", "intra"), ("Tata Magic", "tata", "magic"), ("Ashok Leyland Dost", "ashok_leyland", "dost"), ("TVS King", "tvs", "king"),
    ("Mahindra Jeeto", "mahindra", "jeeto"), ("Force Traveller", "force", "traveller"), ("Hindustan Contessa", "hindustan", "contessa"),
]


def artist_of(meta):
    a = (meta or {}).get("Artist", {}).get("value", "")
    return re.sub(r"<[^>]+>", "", a).strip().lower()


def info(titles, width):
    out = {}
    for i in range(0, len(titles), 40):
        j = F.api({"action": "query", "titles": "|".join(titles[i:i + 40]), "prop": "imageinfo",
                   "iiprop": "url|size|extmetadata", "iiextmetadatafilter": "Artist", "iiurlwidth": width})
        for p in j.get("query", {}).get("pages", {}).values():
            if "imageinfo" in p:
                out[p["title"]] = p["imageinfo"][0]
    return out


def work(case):
    cat, make, model, gen, eval_titles, eval_artists = case
    random.seed(hash(cat) & 0xFFFF)
    cats = [cat] + ALT.get(cat, [])
    titles = []
    for c in cats:
        titles += [t for t in F.files_in(c, limit=150) if t.lower().endswith((".jpg", ".jpeg"))]
    titles = [t for t in dict.fromkeys(titles) if t not in eval_titles]
    random.shuffle(titles)
    meta = info(titles[:120], 800)
    by_artist = defaultdict(list)
    for t in titles[:120]:
        m = meta.get(t)
        if not m or m["width"] < 600 or m["width"] < m["height"] * 0.7:
            continue
        a = artist_of(m.get("extmetadata"))
        if a and a in eval_artists:
            continue
        by_artist[a].append((t, m["thumburl"]))
    picks = []
    while len(picks) < PER and any(by_artist.values()):
        for a in list(by_artist):
            if by_artist[a] and len(picks) < PER:
                picks.append((a, *by_artist[a].pop()))
    rows = []
    for a, t, url in picks:
        try:
            im = Image.open(BytesIO(requests.get(url, headers=F.UA, timeout=40).content)).convert("RGB")
        except Exception:
            continue
        rows.append(dict(img=im, make=make, model=model, gt_label=gen, category=cat, artist=a, title=t))
        time.sleep(0.05)
    return cat, rows


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    raw = pd.read_csv(F.OUT / "eval2_raw.csv")
    ea = defaultdict(set)
    meta = info(list(raw.title), 100)
    for _, r in raw.iterrows():
        a = artist_of(meta.get(r.title, {}).get("extmetadata"))
        if a:
            ea[r.category].add(a)
    et = defaultdict(set)
    for _, r in raw.iterrows():
        et[r.category].add(r.title)
    cases = [(c, mk, md, g, et[c], ea[c]) for c, mk, md, g in F.CASES] + [(c, mk, md, "", set(), set()) for c, mk, md in TRAIN_ONLY]
    rows, n = [], 0
    with ThreadPoolExecutor(4) as ex:
        for cat, rs in ex.map(work, cases):
            for r in rs:
                p = OUT / f"{n:05d}.jpg"; n += 1
                r.pop("img").save(p, quality=90)
                rows.append(dict(path=str(p), **r))
            print(cat, len(rs), flush=True)
    with open(OUT / "train2_raw.csv", "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0].keys())); w.writeheader(); w.writerows(rows)
    print("total", len(rows))


if __name__ == "__main__":
    main()
