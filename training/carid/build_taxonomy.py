"""Merge AutoVision's labels with taxonomy_extra into one list (AutoVision first, same order).

Writes OUT/taxonomy.json: {"labels": [...], "autovision_count": N, "entries": [{make, model, generation, years, aliases, make_aliases}]}
"""
import json
import re

import common
from taxonomy_extra import EXTRA, LATE, MAKE_ALIASES

norm = lambda s: re.sub(r"[^a-z0-9]", "", str(s).lower())
slug = common._slug


def span(a, b):
    return (a, b)


def overlap(a, b):
    """Intersection over union of two inclusive year ranges."""
    lo, hi = max(a[0], b[0]), min(a[1], b[1]) + 1
    union = max(a[1], b[1]) - min(a[0], b[0]) + 1
    return max(0, hi - lo) / max(1, union)


def main():
    av = common.load_av_classes()
    av_labels = common.kestrel_labels(av)
    av_disp = common.display_names(av)
    entries = []
    for c, d in zip(av, av_disp):
        entries.append(dict(make=d["make"], model=d["model"], generation=d["generation"], years=d["years"],
                            year_start=c.get("year_start"), year_end=c.get("year_end"), aliases=[], make_aliases=[d["make"]],
                            source="autovision", background=common.is_background(c)))
    # Alias map for makes already in AutoVision under another spelling
    av_make = {}
    for c in av:
        if not common.is_background(c):
            av_make[slug(c["make"])] = c["make"]

    seen = set(av_labels)
    dropped, added = [], []
    for make, items in list(EXTRA.items()) + list(LATE.items()):
        ms = slug(make)
        disp_make = av_make.get(ms, make)
        for it in items:
            model, gen, ys, ye = it[:4]
            aliases = it[4] if len(it) > 4 else []
            label = "|".join([ms, slug(model), slug(gen), f"{ys}-{ye}"])
            dup = label in seen
            if not dup:
                for c, d in zip(av, av_disp):
                    if common.is_background(c) or slug(c["make"]) != ms:
                        continue
                    ea, aa = norm(model), norm(d["model"])
                    fe, fa = norm(model + gen), norm(d["model"] + d["generation"])
                    ov = overlap((ys, ye), (c["year_start"] or 0, c["year_end"] or 0))
                    if (fe == fa and ov >= 0.5) or (ea == aa and ov >= 0.5):
                        dup = True
                        dropped.append((label, common.kestrel_labels([c])[0]))
                        break
            if dup:
                continue
            seen.add(label)
            added.append(label)
            entries.append(dict(make=disp_make, model=model, generation=gen, years=f"{ys}-{ye}", year_start=ys, year_end=ye,
                                aliases=aliases, make_aliases=MAKE_ALIASES.get(make, [disp_make]), source="extra", background=False))
    labels = av_labels + added
    assert len(labels) == len(set(labels)) == len(entries)
    for e in entries:
        if e["source"] == "autovision":
            e["make_aliases"] = MAKE_ALIASES.get(e["make"], [e["make"]])
    common.OUT.mkdir(parents=True, exist_ok=True)
    json.dump(dict(labels=labels, autovision_count=len(av_labels), entries=entries), open(common.OUT / "taxonomy.json", "w", encoding="utf-8"), indent=0)
    print("autovision", len(av_labels), "extra added", len(added), "dropped as duplicates", len(dropped), "total", len(labels))
    for d in dropped:
        print("  dup:", d[0], "~", d[1])


if __name__ == "__main__":
    main()



