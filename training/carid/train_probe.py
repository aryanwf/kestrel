"""Linear-probe adapter on frozen MobileCLIP2-S3 image features.

head = logit_scale * text_embeddings (zero-shot)  +  delta   (delta only for labels of models we have photos for)
Loss: label-level CE when the category fixes the generation, otherwise "any generation of this model" (log-sum-exp
over the model's labels). Trained on Commons photos of the eval categories excluding eval photos/photographers.
Everything stays inside one linear layer, so the CarReranker output contract does not change.
"""
import json
import re
import sys
import time

import numpy as np
import pandas as pd
import torch
import torch.nn.functional as F
from PIL import Image, ImageFilter

import common
import eval_candidates as EC
import reranker as R

labels, entries, NAV, BG = EC.labels, EC.entries, EC.NAV, EC.BG
D = common.WORK / "train2"
CACHE = D / "feats_s3.npz"
dev = "cuda"


def crop_all(df):
    from ultralytics import YOLO
    det = YOLO("yolo26s.pt")
    outs = []
    for p in df.path:
        img = Image.open(p).convert("RGB")
        res = det.predict(img, classes=[2, 7], conf=0.3, verbose=False)[0]
        b = sorted(res.boxes.xyxy.cpu().numpy().tolist(), key=lambda b: -(b[2] - b[0]) * (b[3] - b[1]))
        W, H = img.size
        if b and (b[0][2] - b[0][0]) * (b[0][3] - b[0][1]) > 0.08 * W * H:
            x1, y1, x2, y2 = b[0]; w, h = x2 - x1, y2 - y1
            img = img.crop((max(0, x1 - .1 * w), max(0, y1 - .1 * h), min(W, x2 + .1 * w), min(H, y2 + .1 * h)))
        outs.append(img)
    return outs


def views(img, rng):
    """5 views: plain, flip, random-crop, dark/blur, jpeg+occlusion."""
    v = [img, img.transpose(Image.FLIP_LEFT_RIGHT)]
    w, h = img.size
    s = rng.uniform(0.7, 1.0); cw, ch = int(w * s), int(h * rng.uniform(0.75, 1.0)); x, y = rng.integers(0, w - cw + 1), rng.integers(0, h - ch + 1)
    v.append(img.crop((x, y, x + cw, y + ch)))
    a = np.asarray(img).astype(np.float32) * rng.uniform(0.25, 0.6)
    v.append(Image.fromarray(np.clip(a, 0, 255).astype(np.uint8)).filter(ImageFilter.GaussianBlur(rng.uniform(0.5, 2.0))))
    b = img.copy(); arr = np.asarray(b).copy(); ox, oy = rng.integers(0, w // 2), rng.integers(0, h // 2)
    arr[oy:oy + h // 4, ox:ox + w // 3] = 90
    import io
    buf = io.BytesIO(); Image.fromarray(arr).save(buf, "JPEG", quality=int(rng.integers(25, 60))); buf.seek(0)
    v.append(Image.open(buf).convert("RGB"))
    return v


def load_clip():
    import open_clip
    m, _, pre = open_clip.create_model_and_transforms(R.ARCH, pretrained=R.PRETRAINED)
    return m.to(dev).eval(), open_clip.get_tokenizer(R.ARCH)


def encode(m, imgs):
    out = []
    for i in range(0, len(imgs), 48):
        x = np.stack([np.asarray(im.convert("RGB").resize((R.SIZE, R.SIZE), Image.BICUBIC)) for im in imgs[i:i + 48]])
        x = torch.from_numpy(x).to(dev).permute(0, 3, 1, 2).float() / 255
        with torch.no_grad(), torch.autocast("cuda", dtype=torch.float16):
            out.append(F.normalize(m.encode_image(x).float(), dim=-1).cpu())
    return torch.cat(out)


def load_df(final):
    df = pd.read_csv(D / "train2_raw.csv").fillna("")
    if final:  # ship-time model also learns from the eval photos (no held-out numbers for this one)
        e = pd.read_csv(common.WORK / "eval2" / "eval2.csv").fillna("")[["path", "make", "model", "gt_label", "category"]]
        df = pd.concat([df, e], ignore_index=True)
    return df


def build_features(m, df):
    rng = np.random.default_rng(0)
    feats, rows = [], []
    crops = crop_all(df)
    for i, (img, r) in enumerate(zip(crops, df.itertuples())):
        vs = views(img, rng)
        feats.append(encode(m, vs))
        rows += [i] * len(vs)
    return torch.cat(feats).numpy(), np.array(rows), df


def targets(df):
    """For each photo: (exact label index or -1, list of label indices of the model)."""
    lab2i = {l: i for i, l in enumerate(labels)}
    by_model = {}
    for i, l in enumerate(labels):
        if i == BG:
            continue
        by_model.setdefault(EC.keys[i], []).append(i)
    ex, mod = [], []
    for r in df.itertuples():
        k = (EC.nm(r.make), EC.norm(r.model))
        ex.append(lab2i.get(r.gt_label, -1) if r.gt_label else -1)
        mod.append(by_model.get(k, []))
    return ex, mod


def main(reg=1e-3, epochs=60, lr=3e-3, final=0):
    m, tok = load_clip()
    ls = m.logit_scale.exp().item()
    W = R.text_matrix(m, tok, entries, device=dev).to(dev) * ls
    cache = D / ("feats_s3_final.npz" if final else "feats_s3.npz")
    df = load_df(final)
    if cache.exists():
        z = np.load(cache, allow_pickle=True); X, rows = z["X"], z["rows"]
    else:
        X, rows, df = build_features(m, df)
        np.savez(cache, X=X, rows=rows)
    ex, mod = targets(df)
    keep = [i for i in range(len(df)) if ex[i] >= 0 or mod[i]]
    sel = np.array([j for j, r in enumerate(rows) if r in set(keep)])
    X = torch.from_numpy(X[sel]).to(dev); rr = rows[sel]
    print("train photos", len(keep), "views", len(sel), flush=True)
    # label masks
    M = torch.zeros(len(sel), len(labels), device=dev)
    for n, r in enumerate(rr):
        if ex[r] >= 0:
            M[n, ex[r]] = 1
        else:
            M[n, mod[r]] = 1
    trained = (M.sum(0) > 0)
    # rows that may move: every label of a model that has photos
    movable = torch.zeros(len(labels), dtype=torch.bool, device=dev)
    for i in range(len(labels)):
        if i != BG and any(EC.keys[i] == EC.keys[j] for j in torch.nonzero(trained).flatten().tolist()):
            movable[i] = True
    delta = torch.zeros_like(W, requires_grad=True)
    opt = torch.optim.AdamW([delta], lr=lr, weight_decay=0)
    blk = torch.zeros(len(labels), device=dev); blk[BG] = -1e9
    ev = {}
    for tag, df_ in (("eval2", EC.E2), ("street", EC.ST)):
        mean = torch.zeros(1, 3, 1, 1, device=dev); std = torch.ones(1, 3, 1, 1, device=dev)
        ev[tag] = EC.feats(m, None, list(df_.path), R.SIZE, mean, std).to(dev)
    def evaluate():
        out = {}
        for tag, df_ in (("eval2", EC.E2), ("street", EC.ST)):
            sc = (ev[tag] @ (W + delta * movable[:, None]).T).detach().cpu().numpy()
            out[tag] = EC.evaluate(sc, df_)["model1"]
        return out
    print("zero-shot", evaluate(), flush=True)
    for ep in range(epochs):
        perm = torch.randperm(len(X), device=dev)
        for i in range(0, len(X), 256):
            b = perm[i:i + 256]
            logits = X[b] @ (W + delta * movable[:, None]).T + blk
            lp = F.log_softmax(logits, -1)
            tgt = M[b] / M[b].sum(1, keepdim=True)
            loss = -(torch.logsumexp(lp + torch.log(M[b] + 1e-12), -1)).mean() + reg * (delta ** 2).sum()
            opt.zero_grad(); loss.backward(); opt.step()
        if ep % 10 == 9:
            print(ep + 1, round(loss.item(), 3), evaluate(), flush=True)
    d = (delta * movable[:, None]).detach().cpu().numpy()
    np.save(common.OUT / ("probe_delta_s3_final.npy" if final else "probe_delta_s3.npy"), d)
    for tag in ([] if final else ev):  # scores in logit units, same as the exported head
        np.save(common.WORK / "eval2" / f"clip_mobileclip2_s3probe_{tag}.npy", (ev[tag] @ (W + delta * movable[:, None]).T).detach().cpu().numpy())
    print("movable labels", int(movable.sum()), "final", evaluate())


if __name__ == "__main__":
    kw = {}
    for a in sys.argv[1:]:
        k, v = a.split("="); kw[k] = float(v) if "." in v or "e" in v else int(v)
    main(**kw)


