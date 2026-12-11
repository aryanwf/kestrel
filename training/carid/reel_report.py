"""Qualitative check on the reel crops: AutoVision alone vs the fused answer (ship-time CarReranker head)."""
import collections
import json

import numpy as np
import torch

import common
import eval_candidates as EC
import eval_rerank as ER
import reranker as R
from final_report import decide

import sys

KAPPA_ = float(sys.argv[1]) if len(sys.argv) > 1 else 3.0
labels = EC.labels
m, tok = R.load_clip()
m = m.cuda().eval()
W = np.load(common.OUT / "text_emb_s3.npy") * m.logit_scale.exp().item() + (0 if __import__("os").environ.get("NODELTA") else np.load(common.OUT / "probe_delta_s3_final.npy"))
paths = ER.R_PATHS
av = np.load(common.WORK / "eval" / "cache" / "av_reel_cm.npy")
mean = torch.zeros(1, 3, 1, 1).cuda(); std = torch.ones(1, 3, 1, 1).cuda()
f = EC.feats(m, None, paths, R.SIZE, mean, std).numpy()
sc = f @ W.T
res = collections.defaultdict(collections.Counter)
rows = []
for i, p in enumerate(paths):
    a = [j for j in np.argsort(-av[i]) if j != EC.BG][0]
    o = decide(av[i], sc[i], kappa=KAPPA_)[0]
    res["autovision"][labels[a]] += 1; res["fused"][labels[o]] += 1
    rows.append(dict(file=p.split("\\")[-1], av=labels[a], fused=labels[o]))
for k in res:
    print(k, res[k].most_common(10))
json.dump(rows, open(common.WORK / "eval" / "reel_fused.json", "w"), indent=0)


