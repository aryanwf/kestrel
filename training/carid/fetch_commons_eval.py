"""Download a small labelled eval set (Indian cars, BMW/Mercedes generations, supercars) from Wikimedia Commons categories.

Eval only: images are not redistributed. Each row: category -> (make, model, optional generation label).
Output: WORK/eval2/<n>.jpg + eval2.csv (path, make, model, gt_label, category)
"""
import csv
import random
import sys
import time
from pathlib import Path

import socket

import urllib3.util.connection as _c

_c.allowed_gai_family = lambda: socket.AF_INET  # the IPv6 route to Wikimedia is very slow here
import requests
from PIL import Image
from io import BytesIO

import common

API = "https://commons.wikimedia.org/w/api.php"
UA = {"User-Agent": "kestrel-carid-eval/1.0 (https://github.com/aryanwf/kestrel; research eval)"}
OUT = common.WORK / "eval2"

# category, make, model, exact merged label for generation-level GT (or "")
CASES = [
    ("Tata Nexon", "tata", "nexon", ""), ("Tata Punch", "tata", "punch", ""), ("Tata Harrier", "tata", "harrier", ""),
    ("Tata Safari (2021)", "tata", "safari", ""), ("Tata Tiago", "tata", "tiago", ""), ("Tata Altroz", "tata", "altroz", ""),
    ("Tata Tigor", "tata", "tigor", ""), ("Tata Indica", "tata", "indica", ""), ("Tata Nano", "tata", "nano", "tata|nano||2008-2018"),
    ("Tata Sumo", "tata", "sumo", ""), ("Tata Ace", "tata", "ace", ""),
    ("Mahindra Scorpio", "mahindra", "scorpio", ""), ("Mahindra Scorpio-N", "mahindra", "scorpio-n", "mahindra|scorpio-n||2022-2026"),
    ("Mahindra Thar", "mahindra", "thar", ""), ("Mahindra Thar Roxx", "mahindra", "thar_roxx", "mahindra|thar_roxx||2024-2026"),
    ("Mahindra XUV700", "mahindra", "xuv700", "mahindra|xuv700||2021-2026"), ("Mahindra XUV500", "mahindra", "xuv500", ""),
    ("Mahindra Bolero", "mahindra", "bolero", ""), ("Mahindra XUV300", "mahindra", "xuv300", "mahindra|xuv300||2019-2023"),
    ("Mahindra Marazzo", "mahindra", "marazzo", "mahindra|marazzo||2018-2023"),
    ("Maruti Suzuki Swift", "maruti_suzuki", "swift", ""), ("Maruti Suzuki Dzire", "maruti_suzuki", "dzire", ""),
    ("Maruti Suzuki Baleno", "maruti_suzuki", "baleno", ""), ("Maruti Suzuki Alto", "maruti_suzuki", "alto", ""),
    ("Maruti Suzuki Wagon R", "maruti_suzuki", "wagon_r", ""), ("Maruti Suzuki Ertiga", "maruti_suzuki", "ertiga", ""),
    ("Maruti Suzuki Brezza", "maruti_suzuki", "brezza", ""), ("Maruti Suzuki Ciaz", "maruti_suzuki", "ciaz", ""),
    ("Maruti Suzuki Fronx", "maruti_suzuki", "fronx", "maruti_suzuki|fronx||2023-2026"),
    ("Maruti Suzuki Eeco", "maruti_suzuki", "eeco", "maruti_suzuki|eeco||2010-2026"),
    ("Maruti Suzuki Grand Vitara", "maruti_suzuki", "grand_vitara", ""), ("Maruti 800", "maruti_suzuki", "800", ""),
    ("Hyundai Creta", "hyundai", "creta", ""), ("Hyundai Venue", "hyundai", "venue", ""), ("Hyundai Verna", "hyundai", "verna", ""),
    ("Hyundai Grand i10 Nios", "hyundai", "grand_i10_nios", ""), ("Hyundai i20", "hyundai", "i20", ""), ("Hyundai Exter", "hyundai", "exter", "hyundai|exter||2023-2026"),
    ("Hyundai Santro", "hyundai", "santro", ""), ("Hyundai Aura", "hyundai", "aura", "hyundai|aura||2020-2026"),
    ("Kia Sonet", "kia", "sonet", ""), ("Kia Carens", "kia", "carens", "kia|carens||2022-2026"), ("Kia Seltos", "kia", "seltos", ""),
    ("Toyota Innova Crysta", "toyota", "innova_crysta", ""), ("Toyota Fortuner", "toyota", "fortuner", ""),
    ("Toyota Innova Hycross", "toyota", "innova_hycross", "toyota|innova_hycross||2022-2026"), ("Toyota Etios", "toyota", "etios", "toyota|etios||2010-2020"),
    ("Toyota Urban Cruiser Hyryder", "toyota", "urban_cruiser_hyryder", "toyota|urban_cruiser_hyryder||2022-2026"),
    ("Toyota Glanza", "toyota", "glanza", ""), ("Honda City", "honda", "city", ""), ("Honda Amaze", "honda", "amaze", ""),
    ("Honda Elevate", "honda", "elevate", "honda|elevate||2023-2026"),
    ("Renault Kwid", "renault", "kwid", ""), ("Renault Triber", "renault", "triber", "renault|triber||2019-2026"), ("Renault Kiger", "renault", "kiger", "renault|kiger||2021-2026"),
    ("Renault Duster", "renault", "duster", ""), ("Nissan Magnite", "nissan", "magnite", ""),
    ("MG Hector", "mg", "hector", ""), ("MG Astor", "mg", "astor", "mg|astor||2021-2026"), ("MG Gloster", "mg", "gloster", "mg|gloster||2020-2026"),
    ("Skoda Kushaq", "skoda", "kushaq", "skoda|kushaq||2021-2026"), ("Skoda Slavia", "skoda", "slavia", "skoda|slavia||2022-2026"),
    ("Volkswagen Taigun", "volkswagen", "taigun", "volkswagen|taigun||2021-2026"), ("Volkswagen Virtus", "volkswagen", "virtus", "volkswagen|virtus||2022-2026"),
    ("Volkswagen Vento", "volkswagen", "vento", "volkswagen|vento||2010-2022"),
    ("Ford EcoSport", "ford", "ecosport", ""), ("Ford Endeavour", "ford", "endeavour", ""), ("Ford Figo", "ford", "figo", ""),
    ("Chevrolet Tavera", "chevrolet", "tavera", "chevrolet|tavera||2002-2017"), ("Chevrolet Beat", "chevrolet", "beat", "chevrolet|beat||2009-2017"),
    ("Hindustan Ambassador", "hindustan", "ambassador", "hindustan|ambassador||2000-2014"),
    ("Bajaj RE", "bajaj", "re_auto_rickshaw", "bajaj|re_auto_rickshaw||2005-2026"), ("Piaggio Ape", "piaggio", "ape", "piaggio|ape||2000-2026"),
    ("Jeep Compass", "jeep", "compass", ""), ("Jeep Meridian", "jeep", "meridian", "jeep|meridian||2022-2026"),
    ("Force Gurkha", "force", "gurkha", ""), ("Isuzu D-Max V-Cross", "isuzu", "d-max_v-cross", "isuzu|d-max_v-cross||2016-2026"),
    # BMW generations
    ("BMW F30", "bmw", "3_series", "bmw|3_series|f30|2011-2018"), ("BMW G20", "bmw", "3_series", "bmw|3_series|g20|2018-2025"),
    ("BMW E46", "bmw", "3_series", "bmw|3_series|e46|2000-2006"), ("BMW E90", "bmw", "3_series", "bmw|3_series|e90|2005-2011"),
    ("BMW F10", "bmw", "5_series", "bmw|5_series|f10|2010-2017"), ("BMW G30", "bmw", "5_series", "bmw|5_series|g30|2017-2023"),
    ("BMW E60", "bmw", "5_series", "bmw|5_series|e60|2003-2010"), ("BMW G11", "bmw", "7_series", "bmw|7_series|g11|2015-2022"),
    ("BMW E70", "bmw", "x5", "bmw|x5|e70|2006-2013"), ("BMW F15", "bmw", "x5", "bmw|x5|f15|2013-2018"), ("BMW G05", "bmw", "x5", "bmw|x5|g05|2018-2025"),
    ("BMW G01", "bmw", "x3", "bmw|x3|g01|2017-2025"), ("BMW F48", "bmw", "x1", "bmw|x1|f48|2015-2022"), ("BMW G29", "bmw", "z4", "bmw|z4|g29|2018-2025"),
    ("BMW G26", "bmw", "4_series_gran_coupe", "bmw|4_series_gran_coupe|g26|2021-2026"), ("BMW G80", "bmw", "m3", "bmw|m3|g80|2021-2025"),
    ("BMW iX", "bmw", "ix", ""), ("BMW i4", "bmw", "i4", ""), ("BMW i7", "bmw", "i7", "bmw|i7|g70|2022-2026"),
    # Mercedes
    ("Mercedes-Benz W205", "mercedes-benz", "c-class", "mercedes-benz|c-class|w205|2014-2021"), ("Mercedes-Benz W206", "mercedes-benz", "c-class", "mercedes-benz|c-class|w206|2021-2025"),
    ("Mercedes-Benz W204", "mercedes-benz", "c-class", "mercedes-benz|c-class|w204|2007-2014"), ("Mercedes-Benz W213", "mercedes-benz", "e-class", "mercedes-benz|e-class|w213|2016-2023"),
    ("Mercedes-Benz W212", "mercedes-benz", "e-class", "mercedes-benz|e-class|w212|2009-2015"), ("Mercedes-Benz W211", "mercedes-benz", "e-class", "mercedes-benz|e-class|w211|2002-2009"),
    ("Mercedes-Benz W222", "mercedes-benz", "s-class", "mercedes-benz|s-class|w222|2013-2020"), ("Mercedes-Benz W223", "mercedes-benz", "s-class", "mercedes-benz|s-class|w223|2020-2025"),
    ("Mercedes-Benz W463", "mercedes-benz", "g-class", ""), ("Mercedes-Benz X253", "mercedes-benz", "glc", ""), ("Mercedes-Benz X156", "mercedes-benz", "gla", "mercedes-benz|gla|x156|2013-2019"),
    ("Mercedes-Benz C117", "mercedes-benz", "cla", ""), ("Mercedes-Benz W176", "mercedes-benz", "a_class", ""), ("Mercedes-Benz V167", "mercedes-benz", "gle", ""),
    ("Mercedes-Benz EQS", "mercedes-benz", "eqs", ""), ("Mercedes-Benz W447", "mercedes-benz", "v-class", "mercedes-benz|v-class|w447|2014-2026"),
    # Supercars / luxury
    ("Ferrari 458 Italia", "ferrari", "458_italia", "ferrari|458_italia||2009-2015"), ("Ferrari F430", "ferrari", "f430", "ferrari|f430||2004-2009"),
    ("Ferrari 488 GTB", "ferrari", "488_gtb", ""), ("Ferrari California", "ferrari", "california", "ferrari|california||2008-2014"),
    ("Ferrari 812 Superfast", "ferrari", "812_superfast", ""), ("Ferrari Roma", "ferrari", "roma", ""),
    ("Lamborghini Gallardo", "lamborghini", "gallardo", "lamborghini|gallardo||2003-2013"), ("Lamborghini Murciélago", "lamborghini", "murcielago", "lamborghini|murcielago||2001-2010"),
    ("Lamborghini Huracán", "lamborghini", "huracan", ""), ("Lamborghini Aventador", "lamborghini", "aventador", ""), ("Lamborghini Urus", "lamborghini", "urus", ""),
    ("McLaren 720S", "mclaren", "720s", ""), ("McLaren 570S", "mclaren", "570s", ""), ("McLaren 650S", "mclaren", "650s", "mclaren|650s||2014-2017"),
    ("Porsche 996", "porsche", "911", "porsche|911|996|1999-2005"), ("Porsche 997", "porsche", "911", ""), ("Porsche 991", "porsche", "911", ""),
    ("Porsche 992", "porsche", "911", ""), ("Porsche 987 Boxster", "porsche", "boxster", "porsche|boxster|987|2005-2012"),
    ("Porsche Cayenne (E3)", "porsche", "cayenne", "porsche|cayenne|e3|2017-2025"), ("Porsche Macan", "porsche", "macan", ""), ("Porsche Taycan", "porsche", "taycan", ""),
    ("Porsche Panamera (970)", "porsche", "panamera", "porsche|panamera|970|2009-2016"),
    ("Aston Martin DB9", "aston_martin", "db9", "aston_martin|db9||2004-2016"), ("Aston Martin DB11", "aston_martin", "db11", ""), ("Aston Martin Vantage (2018)", "aston_martin", "vantage", ""),
    ("Bentley Continental GT", "bentley", "continental_gt", ""), ("Bentley Bentayga", "bentley", "bentayga", ""),
    ("Rolls-Royce Ghost", "rolls-royce", "ghost", ""), ("Rolls-Royce Phantom VII", "rolls-royce", "phantom", "rolls-royce|phantom|vii|2003-2017"), ("Rolls-Royce Cullinan", "rolls-royce", "cullinan", ""),
    ("Maserati GranTurismo", "maserati", "granturismo", ""), ("Maserati Ghibli (M157)", "maserati", "ghibli", ""), ("Maserati Quattroporte VI", "maserati", "quattroporte", ""),
    ("Lotus Elise", "lotus", "elise", ""), ("Lotus Evora", "lotus", "evora", ""), ("Nissan GT-R", "nissan", "gt-r", ""),
    ("Chevrolet Corvette (C6)", "chevrolet", "corvette", "chevrolet|corvette|c6|2005-2013"), ("Chevrolet Corvette (C5)", "chevrolet", "corvette", "chevrolet|corvette|c5|1997-2004"),
    ("Chevrolet Corvette (C7)", "chevrolet", "corvette", "chevrolet|corvette|c7|2014-2019"), ("Chevrolet Corvette (C8)", "chevrolet", "corvette", "chevrolet|corvette|c8|2020-2025"),
    ("Audi R8", "audi", "r8", ""), ("Bugatti Veyron", "bugatti", "veyron", ""), ("Bugatti Chiron", "bugatti", "chiron", ""),
    ("Koenigsegg Agera", "koenigsegg", "agera", ""), ("Pagani Huayra", "pagani", "huayra", ""), ("Pagani Zonda", "pagani", "zonda", "pagani|zonda||2002-2017"),
    ("Dodge Viper", "dodge", "viper", ""), ("Ford GT (2005)", "ford", "gt", "ford|gt|1st_gen|2005-2006"), ("Ford GT (2017)", "ford", "gt", "ford|gt|2nd_gen|2017-2022"),
]


def api(params):
    for _ in range(4):
        try:
            r = requests.get(API, params={**params, "format": "json"}, headers=UA, timeout=30)
            if r.status_code == 200:
                return r.json()
        except Exception:
            pass
        time.sleep(2)
    return {}


def files_in(cat, depth=1, limit=60):
    out, subs = [], []
    cont = {}
    while len(out) < limit:
        j = api({"action": "query", "list": "categorymembers", "cmtitle": f"Category:{cat}", "cmtype": "file|subcat", "cmlimit": 200, **cont})
        for m in j.get("query", {}).get("categorymembers", []):
            (subs if m["title"].startswith("Category:") else out).append(m["title"])
        if "continue" in j:
            cont = j["continue"]
        else:
            break
    if depth and len(out) < 25:
        for s in subs[:12]:
            out += files_in(s[len("Category:"):], depth - 1, limit)
    return out


def main(per=8):
    OUT.mkdir(parents=True, exist_ok=True)
    random.seed(0)
    taxo = {l for l in __import__("json").load(open(common.OUT / "taxonomy.json"))["labels"]}
    rows, missing = [], []
    for cat, make, model, gen in CASES:
        if gen and gen not in taxo:
            print("!! gt label not in taxonomy:", gen)
        titles = [t for t in files_in(cat) if t.lower().endswith((".jpg", ".jpeg"))]
        if not titles:
            missing.append(cat); continue
        random.shuffle(titles)
        got = 0
        for t in titles:
            if got >= per:
                break
            j = api({"action": "query", "titles": t, "prop": "imageinfo", "iiprop": "url|size", "iiurlwidth": 1280})
            ii = list(j.get("query", {}).get("pages", {}).values())
            if not ii or "imageinfo" not in ii[0]:
                continue
            info = ii[0]["imageinfo"][0]
            if info["width"] < 700 or info["width"] < info["height"] * 0.7:
                continue
            try:
                r = requests.get(info["thumburl"], headers=UA, timeout=40)
                im = Image.open(BytesIO(r.content)).convert("RGB")
            except Exception:
                continue
            p = OUT / f"{len(rows):04d}.jpg"; im.save(p, quality=92)
            rows.append(dict(path=str(p), make=make, model=model, gt_label=gen, category=cat, title=t))
            got += 1
            time.sleep(0.15)
        print(cat, got, flush=True)
    with open(OUT / "eval2_raw.csv", "w", newline="", encoding="utf-8") as f:
        w = csv.DictWriter(f, fieldnames=list(rows[0].keys())); w.writeheader(); w.writerows(rows)
    print("images", len(rows), "missing categories:", missing)


if __name__ == "__main__":
    main()

