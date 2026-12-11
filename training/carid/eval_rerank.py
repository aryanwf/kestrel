"""Evaluate AutoVision (TFLite, Core ML-style normalisation), the CLIP reranker alone, and the rerank mix.

Needs the eval crops from prep_eval.py / prep_reel.py in C:\\Users\\xd\\dev\\carid\\eval.
"""
import json
import re
import sys
from pathlib import Path

import numpy as np
import pandas as pd
import torch
from PIL import Image

import common
import reranker as R

EV = common.WORK / "eval"
CACHE = EV / "cache"
CACHE.mkdir(exist_ok=True)
classes = common.load_av_classes()
BG = [i for i, c in enumerate(classes) if common.is_background(c)][0]
CAR = [i for i in range(len(classes)) if i != BG]
norm = lambda s: re.sub(r"[^a-z0-9]", "", re.sub(r"\(.*?\)", "", str(s).lower()))
nm = lambda s: norm(s).replace("benz", "")
keys = [(nm(classes[i]["make"]), norm(classes[i]["model"])) for i in range(len(classes))]

street = pd.read_csv(EV / "street.csv")
street["k"] = [(nm(a), norm(b)) for a, b in zip(street.make, street.model)]
kset = set(keys[i] for i in CAR)
street = street[[k in kset for k in street.k]].reset_index(drop=True)
reel = sorted((EV / "reel").glob("*.jpg"))
S_PATHS = list(street.path)
R_PATHS = [str(p) for p in reel]


def load(p, size):
    return Image.open(p).convert("RGB").resize((size, size), Image.BICUBIC)


def av_logits(paths, exact_norm=False):
    from ai_edge_litert.interpreter import Interpreter
    it = Interpreter(model_path=str(common.AV_DIR / "car_classifier.tflite"), num_threads=8)
    it.allocate_tensors()
    i, o = it.get_input_details()[0], it.get_output_details()[0]
    nchw = i["shape"][1] == 3
    mean = np.array([0.485, 0.456, 0.406], np.float32)
    std = np.array([0.229, 0.224, 0.225], np.float32)
    out = []
    for p in paths:
        px = np.asarray(load(p, 384), np.float32)
        if exact_norm:
            x = (px / 255 - mean) / std
        else:  # what the Core ML package does inside: x*scale + bias
            x = px * 0.01735207438468933 + np.array([-2.1179039478302, -2.0357143878936768, -1.804444432258606], np.float32)
        x = x.transpose(2, 0, 1) if nchw else x
        it.set_tensor(i["index"], x[None].astype(np.float32))
        it.invoke()
        out.append(it.get_tensor(o["index"])[0])
    return np.stack(out)


def clip_feats(m_vis, paths):
    fs = []
    for i in range(0, len(paths), 32):
        x = torch.from_numpy(np.stack([np.asarray(load(p, R.SIZE)) for p in paths[i:i + 32]])).permute(0, 3, 1, 2).float() / 255
        with torch.no_grad():
            fs.append(torch.nn.functional.normalize(m_vis(x.cuda()), dim=-1).cpu())
    return torch.cat(fs)


def cached(name, fn):
    p = CACHE / f"{name}.npy"
    if p.exists():
        return np.load(p)
    a = fn()
    np.save(p, a)
    return a


def model_top(order, n=5):
    seen = []
    for j in order:
        if j == BG:
            continue
        if keys[j] not in seen:
            seen.append(keys[j])
        if len(seen) >= n:
            break
    return seen


def softmax(x):
    e = np.exp(x - x.max(-1, keepdims=True))
    return e / e.sum(-1, keepdims=True)


def rerank(av, sc, w, k=5, mode="lin"):
    """av: AutoVision logits [N,897]; sc: reranker scores [N,897]. Returns final class order per image."""
    pa = softmax(av)
    outs = []
    for i in range(len(av)):
        cand = [j for j in np.argsort(-av[i]) if j != BG][:k]
        a = pa[i][cand]; a = a / a.sum()
        c = softmax(sc[i][cand])
        s = (1 - w) * a + w * c if mode == "lin" else (1 - w) * np.log(a + 1e-9) + w * np.log(c + 1e-9)
        outs.append([cand[j] for j in np.argsort(-s)])
    return outs


def acc(orders, gt):
    t1 = t5 = 0
    for o, g in zip(orders, gt):
        top = model_top(o)
        t1 += top[0] == g
        t5 += g in top
    return t1 / len(gt), t5 / len(gt)


if __name__ == "__main__":
    gt = list(street.k)
    print("street imgs:", len(gt), "reel crops:", len(reel))
    av_exact = cached("av_street_exact", lambda: av_logits(S_PATHS, True))
    av_s = cached("av_street_cm", lambda: av_logits(S_PATHS, False))
    print("AutoVision exact-norm  model top1/top5:", acc([np.argsort(-a) for a in av_exact], gt))
    print("AutoVision Core ML-norm model top1/top5:", acc([np.argsort(-a) for a in av_s], gt))
    av_r = cached("av_reel_cm", lambda: av_logits(R_PATHS, False))

    m, tok = R.load_clip()
    ls = m.logit_scale.exp().item()
    mm = m.cuda()
    reparam = R.Reranker(m.cpu(), R.text_matrix(m, tok, classes), ls)
    reparam = reparam.cuda().eval()
    sc_vis = lambda x: reparam.visual(x)
    fs = clip_feats(sc_vis, S_PATHS); fr = clip_feats(sc_vis, R_PATHS)
    W = reparam.head.weight.detach().cpu()
    sc_s = (fs @ W.T).numpy(); sc_r = (fr @ W.T).numpy()
    np.save(CACHE / "clip_street.npy", sc_s); np.save(CACHE / "clip_reel.npy", sc_r)
    print("MobileCLIP2-S2 alone (8-prompt ensemble):", acc([np.argsort(-s) for s in sc_s], gt))
    # single prompt baseline
    m = m.cpu()
    W1 = R.text_matrix(m, tok, classes, templates=[common.TEMPLATES[0]])
    print("MobileCLIP2-S2 alone (1 prompt):", acc([np.argsort(-s) for s in (fs @ (W1 * ls).T).numpy()], gt))

    rng = np.random.RandomState(0)
    idx = rng.permutation(len(gt)); A, B = idx[: len(idx) // 2], idx[len(idx) // 2:]
    grid = [0, .1, .2, .3, .4, .5, .6, .7, .8, 1.0]
    for mode in ("lin", "log"):
        for k in (5, 3, 10):
            res = {w: acc(rerank(av_s, sc_s, w, k, mode), gt)[0] for w in grid}
            print(mode, "k", k, {w: round(v, 4) for w, v in res.items()})
    # honest estimate: tune on half A, test on B and vice versa
    for mode in ("lin", "log"):
        tot = 0
        for tune, test in ((A, B), (B, A)):
            g_t = [gt[i] for i in tune]; g_e = [gt[i] for i in test]
            bw = max(grid, key=lambda w: acc(rerank(av_s[tune], sc_s[tune], w, 5, mode), g_t)[0])
            a = acc(rerank(av_s[test], sc_s[test], bw, 5, mode), g_e)
            print(mode, "tuned w", bw, "held-out top1/top5", a); tot += a[0] / 2
        print(mode, "cv top1", round(tot, 4))
