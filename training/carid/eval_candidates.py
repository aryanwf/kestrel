"""Zero-shot candidates on the merged taxonomy: Commons eval2 (India/BMW/Mercedes/supercars) + the 707-photo US/EU street set."""
import json
import re
import sys
import time

import numpy as np
import open_clip
import pandas as pd
import torch
import torch.nn.functional as F
from PIL import Image

import common
import reranker as R

tax = json.load(open(common.OUT / "taxonomy.json", encoding="utf-8"))
entries, labels, NAV = tax["entries"], tax["labels"], tax["autovision_count"]
BG = [i for i, e in enumerate(entries) if e["background"]][0]
norm = lambda s: re.sub(r"[^a-z0-9]", "", re.sub(r"\(.*?\)", "", str(s).lower()))
nm = lambda s: norm(s).replace("benz", "").replace("maruti", "")  # Maruti Suzuki == Suzuki for scoring
_ev = lambda s: re.sub(r"(ev|electric)$", "", norm(s)) or norm(s)  # Tiago EV == Tiago for scoring
keys = [(nm(l.split("|")[0]), _ev(l.split("|")[1])) for l in labels]

E2 = pd.read_csv(common.WORK / "eval2" / "eval2.csv").fillna("")
E2["k"] = [(nm(m), _ev(x)) for m, x in zip(E2.make, E2.model)]
ST = pd.read_csv(common.WORK / "eval" / "street.csv")
ST["k"] = [(nm(a), _ev(b)) for a, b in zip(ST.make, ST.model)]
kset = set(k for i, k in enumerate(keys) if i != BG)
ST = ST[[k in kset for k in ST.k]].reset_index(drop=True)
E2 = E2[[k in kset for k in E2.k]].reset_index(drop=True)
print("eval2 imgs", len(E2), "street imgs", len(ST), flush=True)

CANDS = {
    "mobileclip2_s2": ("MobileCLIP2-S2", "dfndr2b"), "mobileclip2_s3": ("MobileCLIP2-S3", "dfndr2b"),
    "mobileclip2_b": ("MobileCLIP2-B", "dfndr2b"), "mobileclip2_s4": ("MobileCLIP2-S4", "dfndr2b"),
    "siglip2_b16_256": ("ViT-B-16-SigLIP2-256", "webli"), "siglip2_b32_256": ("ViT-B-32-SigLIP2-256", "webli"),
}


def feats(model, pre, paths, size, mean, std):
    out = []
    for i in range(0, len(paths), 32):
        x = np.stack([np.asarray(Image.open(p).convert("RGB").resize((size, size), Image.BICUBIC)) for p in paths[i:i + 32]])
        x = torch.from_numpy(x).cuda().permute(0, 3, 1, 2).float() / 255
        x = (x - mean) / std
        with torch.no_grad(), torch.autocast("cuda", dtype=torch.float16):
            out.append(F.normalize(model.encode_image(x).float(), dim=-1).cpu())
    return torch.cat(out)


def top_models(order, n=5):
    seen = []
    for j in order:
        if j == BG:
            continue
        if keys[j] not in seen:
            seen.append(keys[j])
        if len(seen) >= n:
            break
    return seen


def evaluate(sc, df):
    n = len(df); m1 = m5 = g1 = g5 = ng = mk1 = 0
    for i in range(n):
        order = np.argsort(-sc[i])
        top = top_models(order)
        g = df.k.iloc[i]
        m1 += top[0] == g; m5 += g in top; mk1 += top[0][0] == g[0]
        gl = df.gt_label.iloc[i] if "gt_label" in df else ""
        if gl:
            ng += 1
            lab5 = [labels[j] for j in order[:5]]
            g1 += labels[order[0]] == gl; g5 += gl in lab5
    return dict(n=n, make1=round(mk1 / n, 3), model1=round(m1 / n, 3), model5=round(m5 / n, 3), gen_n=ng,
                gen1=round(g1 / max(ng, 1), 3), gen5=round(g5 / max(ng, 1), 3))


if __name__ == "__main__":
    sel = sys.argv[1:] or list(CANDS)
    res = {}
    for name in sel:
        arch, pt = CANDS[name]
        t0 = time.time()
        m, _, pre = open_clip.create_model_and_transforms(arch, pretrained=pt)
        tok = open_clip.get_tokenizer(arch)
        m = m.cuda().eval()
        size = pre.transforms[0].size; size = size if isinstance(size, int) else size[0]
        nrm = [t for t in pre.transforms if t.__class__.__name__ == "Normalize"][0]
        mean = torch.tensor(nrm.mean).view(1, 3, 1, 1).cuda(); std = torch.tensor(nrm.std).view(1, 3, 1, 1).cuda()
        W = R.text_matrix(m, tok, entries, device="cuda")
        f2 = feats(m, pre, list(E2.path), size, mean, std); fs = feats(m, pre, list(ST.path), size, mean, std)
        r = dict(eval2=evaluate((f2 @ W.T).numpy(), E2), street=evaluate((fs @ W.T).numpy(), ST),
                 img_params_M=round(sum(p.numel() for p in m.visual.parameters()) / 1e6, 1), size=size, secs=round(time.time() - t0))
        res[name] = r
        print(name, json.dumps(r), flush=True)
        del m; torch.cuda.empty_cache()
    json.dump(res, open(common.WORK / "eval2" / "candidates.json", "w"), indent=1)


