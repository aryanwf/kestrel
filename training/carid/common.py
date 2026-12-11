"""Shared helpers: AutoVision label list -> Kestrel labels, text prompts."""
import json
import os
import re
from pathlib import Path

_P = (lambda p: Path("/mnt/c" + p[2:].replace("\\", "/"))) if os.name != "nt" else Path
WORK = _P(r"C:\Users\xd\dev\carid")
AV_DIR = _P(r"C:\Users\xd\AppData\Local\Temp\opencode\cand\av")  # AutoVision v5.13.0 release assets
OUT = WORK / "out"


def _slug(s: str) -> str:
    s = re.sub(r"\(.*?\)", "", s or "").strip().lower()
    s = re.sub(r"[|]", "", s)
    s = re.sub(r"\s+", "_", s)
    return s


def is_background(c):
    return not c.get("make") or str(c["make"]).startswith("_")


def load_av_classes():
    return json.load(open(AV_DIR / "class_mapping.json", encoding="utf-8"))


def years(c) -> str:
    a, b = c.get("year_start"), c.get("year_end")
    return f"{a}-{b}" if a and b else ""


def kestrel_labels(classes):
    """make|model|generation|years, lowercase, underscores for spaces. Background keeps its slot."""
    out = []
    for c in classes:
        if is_background(c):
            out.append("background|||")
            continue
        out.append("|".join([_slug(c["make"]), _slug(c["model"]), _slug(c.get("generation") or ""), years(c)]))
    return out


def display_names(classes):
    return [
        {"make": c.get("make") or "", "model": re.sub(r"\s*\(.*?\)", "", c.get("model") or "").strip(),
         "generation": c.get("generation") or "", "years": years(c)}
        for c in classes
    ]


TEMPLATES = [
    "a photo of a {ys} {make} {model}",
    "a {make} {model} {gen} car on the street",
    "a photo of a {make} {model}, a car made from {ys} to {ye}",
    "a dashcam photo of a {make} {model} at night",
    "a blurry photo of a {make} {model} driving on the road",
    "the rear of a {make} {model} {gen}",
    "the front of a {make} {model} {gen}",
    "a {make} {model} parked on the street",
    "a {make} {model} on an Indian road",
    "a {make} {model} in the rain",
    "a side view of a {make} {model} {gen}",
    "a photo of a {make} {model} at night with headlights on",
]


def prompts_for(e, templates=None, max_makes=2):
    """e: taxonomy entry dict (make, model, generation, year_start, year_end, aliases, make_aliases)."""
    templates = templates or TEMPLATES
    models = [re.sub(r"\s*\(.*?\)", "", e["model"]).strip()] + list(e.get("aliases") or [])
    gen = (e.get("generation") or "").strip()
    gen = f"({gen})" if gen else ""
    ys, ye = e.get("year_start") or "", e.get("year_end") or ""
    out = []
    for make in (e.get("make_aliases") or [e["make"]])[:max_makes]:
        for model in models[:2]:
            for t in templates:
                s = t.format(make=make, model=model, gen=gen, ys=ys, ye=ye)
                out.append(re.sub(r"\s+", " ", s).replace(" ,", ",").strip())
    return out

