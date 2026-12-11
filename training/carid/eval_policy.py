"""Tune the AutoVision + CLIP fusion policy on eval2 (extras-heavy) + the 707-photo street set (AutoVision classes).

Policy (what the app implements), per vehicle crop:
  1. p = softmax(autovision_logits[0:N]); cand = top-k AutoVision labels excluding background.
  2. pa = p[cand]/sum; pc = softmax(clip_scores[cand]); fused = (1-w)*log(pa) + w*log(pc); a* = argmax over cand.
  3. c* = argmax of clip_scores over all labels except background. If c* is not in cand, and
     clip_scores[c*] - clip_scores[a*] >= open_set_min_margin  -> answer c*, else a*.
"""
import json
import sys

import numpy as np
import pandas as pd

import common
import eval_candidates as EC
from eval_rerank import av_logits, softmax

tax = EC.tax
labels, N, BG = EC.labels, EC.NAV, EC.BG


def decide(av, sc, w, m, k=5):
    pa_all = softmax(av[:N])
    cand = [j for j in np.argsort(-av[:N]) if j != BG][:k]
    pa = pa_all[cand] / pa_all[cand].sum()
    z = sc[cand]; pc = np.exp(z - z.max()); pc /= pc.sum()
    fused = (1 - w) * np.log(pa + 1e-9) + w * np.log(pc + 1e-9)
    a = cand[int(np.argmax(fused))]
    s = sc.copy(); s[BG] = -1e9
    c = int(np.argmax(s))
    if c not in cand and sc[c] - sc[a] >= m:
        return c, "clip"
    return a, "av"


def run(df, av, sc, w, m):
    ok1 = okg = ng = 0; nclip = 0
    for i in range(len(df)):
        j, src = decide(av[i], sc[i], w, m)
        nclip += src == "clip"
        ok1 += EC.keys[j] == df.k.iloc[i]
        gl = df.gt_label.iloc[i] if "gt_label" in df else ""
        if gl:
            ng += 1; okg += labels[j] == gl
    return ok1 / len(df), (okg / ng if ng else float("nan")), nclip / len(df)

SUPER = {"ferrari", "lamborghini", "mclaren", "porsche", "aston_martin", "bentley", "rolls-royce", "maserati", "lotus", "bugatti",
         "koenigsegg", "pagani", "audi", "dodge", "ford", "chevrolet"}


def group_of(row):
    mk = row.make
    if mk == "bmw":
        return "bmw"
    if mk == "mercedes-benz":
        return "mercedes"
    if mk in SUPER and row.model in ("corvette", "viper", "gt", "r8", "458_italia", "f430", "488_gtb", "california", "812_superfast", "roma") or \
            mk in SUPER - {"audi", "dodge", "ford", "chevrolet"}:
        return "supercar"
    return "india/other"


def by_group(df, av, sc, w, m):
    g = df.apply(group_of, axis=1)
    out = {}
    for name in sorted(set(g)):
        idx = [i for i in range(len(df)) if g.iloc[i] == name]
        sub = df.iloc[idx].reset_index(drop=True)
        out[name] = dict(n=len(idx), av_only=round(run(sub, av[idx], sc[idx], 0.0, 1e9)[0], 3),
                         clip_only=round(float(np.mean([EC.keys[int(np.argmax(np.where(np.arange(len(labels)) == BG, -1e9, sc[idx][i])))] == sub.k.iloc[i] for i in range(len(idx))])), 3),
                         fused=round(run(sub, av[idx], sc[idx], w, m)[0], 3))
    return out

if __name__ == "__main__":
    name = sys.argv[1] if len(sys.argv) > 1 else "mobileclip2_s2"
    import open_clip, torch
    import reranker as R
    arch, pt = EC.CANDS[name]
    m_, _, pre = open_clip.create_model_and_transforms(arch, pretrained=pt)
    tok = open_clip.get_tokenizer(arch); m_ = m_.cuda().eval()
    size = pre.transforms[0].size; size = size if isinstance(size, int) else size[0]
    nrm = [t for t in pre.transforms if t.__class__.__name__ == "Normalize"][0]
    mean = torch.tensor(nrm.mean).view(1, 3, 1, 1).cuda(); std = torch.tensor(nrm.std).view(1, 3, 1, 1).cuda()
    ls = m_.logit_scale.exp().item()
    W = R.text_matrix(m_, tok, tax["entries"], device="cuda")
    out = {}
    for tag, df in (("eval2", EC.E2), ("street", EC.ST)):
        f = EC.feats(m_, pre, list(df.path), size, mean, std)
        out[tag] = (f @ W.T).numpy() * ls
    av = {tag: av_logits(list(df.path), False) for tag, df in (("eval2", EC.E2), ("street", EC.ST))}
    # keep the scores in logit units (logit_scale * cos), exactly what CarReranker outputs
    res = []
    for w in (0.0, 0.3, 0.5, 0.7):
        for m in (0, 1, 2, 3, 4, 6, 8, 1e9):
            e = run(EC.E2, av["eval2"], out["eval2"], w, m); s = run(EC.ST, av["street"], out["street"], w, m)
            res.append(dict(w=w, margin=m, eval2_model1=round(e[0], 4), eval2_gen1=round(e[1], 4), eval2_clip_frac=round(e[2], 3),
                            street_model1=round(s[0], 4), street_clip_frac=round(s[2], 4)))
    df = pd.DataFrame(res)
    print(df.to_string())
    df.to_csv(common.WORK / "eval2" / f"policy_{name}.csv", index=False)
    np.save(common.WORK / "eval2" / f"av_eval2.npy", av["eval2"]); np.save(common.WORK / "eval2" / f"av_street.npy", av["street"])
    np.save(common.WORK / "eval2" / f"clip_{name}_eval2.npy", out["eval2"]); np.save(common.WORK / "eval2" / f"clip_{name}_street.npy", out["street"])

    print(json.dumps(by_group(EC.E2, av['eval2'], out['eval2'], 0.5, 4), indent=1))

