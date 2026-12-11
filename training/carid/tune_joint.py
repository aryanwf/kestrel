"""Joint late-fusion policy over the merged label list (uses arrays cached by eval_policy.py).

final_j = log_softmax(clip_scores over non-background)[j] + lam * ( log_softmax(av_logits)[j]  if j < N  else -kappa )
answer = argmax_j final_j.   lam = AutoVision weight, kappa = penalty for labels AutoVision does not know (extras).
"""
import json
import sys

import numpy as np

import common
import eval_candidates as EC
from eval_policy import group_of

labels, N, BG = EC.labels, EC.NAV, EC.BG
D = common.WORK / "eval2"


def lsm(x):
    x = x - x.max(-1, keepdims=True)
    return x - np.log(np.exp(x).sum(-1, keepdims=True))


def final_scores(av, sc, lam, kappa, temp=1.0):
    s = sc.copy(); s[:, BG] = -1e9
    c = lsm(s)
    a = lsm(av / temp)                      # [n, N]
    a_full = np.concatenate([a, np.full((len(av), sc.shape[1] - N), -kappa)], 1)
    f = c + lam * a_full
    f[:, BG] = -1e9
    return f


def metrics(df, f):
    top = f.argmax(1)
    m1 = np.mean([EC.keys[j] == k for j, k in zip(top, df.k)])
    gl = [(labels[j], g) for j, g in zip(top, df.gt_label) if g] if "gt_label" in df else []
    return m1, (np.mean([a == b for a, b in gl]) if gl else float("nan"))


if __name__ == "__main__":
    name = sys.argv[1] if len(sys.argv) > 1 else "mobileclip2_s3"
    av2, avs = np.load(D / "av_eval2.npy"), np.load(D / "av_street.npy")
    c2, cs = np.load(D / f"clip_{name}_eval2.npy"), np.load(D / f"clip_{name}_street.npy")
    grp = EC.E2.apply(group_of, axis=1)
    rows = []
    for lam in (0.25, 0.5, 1.0):
      for temp in (1.0, 2.0, 3.0, 5.0, 8.0):
        for kappa in (0, 1, 2, 3, 4):
            e = metrics(EC.E2, final_scores(av2, c2, lam, kappa, temp)); s = metrics(EC.ST, final_scores(avs, cs, lam, kappa, temp))
            f2 = final_scores(av2, c2, lam, kappa, temp)
            gm = {g: round(metrics(EC.E2[grp == g].reset_index(drop=True), f2[(grp == g).values])[0], 3) for g in sorted(set(grp))}
            rows.append(dict(lam=lam, temp=temp, kappa=kappa, eval2=round(e[0], 4), eval2_gen=round(e[1], 4), street=round(s[0], 4),
                             mix=round((e[0] + s[0]) / 2, 4), **gm))
    import pandas as pd
    df = pd.DataFrame(rows).sort_values("mix", ascending=False)
    print(df.head(15).to_string())
    df.to_csv(D / f"joint_{name}.csv", index=False)

