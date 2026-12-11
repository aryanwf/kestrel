"""Final numbers for the chosen policy (candidate-restricted joint fusion) + reel crops with the ship-time head.

Policy (labels.json: rerank_weight=w, rerank_top_k=k, open_set_min_margin=kappa, autovision_count=N):
  s    = CarReranker scores (logit units, merged label list)           [index aligned with labels]
  a    = log_softmax(CarClassifier logits)                              [first N labels, background at N-1]
  cand = top-k AutoVision labels (no background) U top-k labels of s (no background)
  f_j  = log_softmax(s without background)[j] + w * (a[j] if j < N else -kappa)
  answer = argmax_{j in cand} f_j
"""
import json
import sys

import numpy as np

import common
import eval_candidates as EC
from eval_policy import group_of
from tune_joint import lsm, D

labels, N, BG = EC.labels, EC.NAV, EC.BG
W_, K_, KAPPA = 0.25, 5, 3.0


def decide(av, sc, w=W_, k=K_, kappa=KAPPA):
    s = sc.copy(); s[BG] = -1e9
    c = lsm(s)
    a = lsm(av)
    a_full = np.concatenate([a, np.full(len(sc) - N, -kappa)])
    f = c + w * a_full
    cand = set([j for j in np.argsort(-av)[:k + 1] if j != BG][:k]) | set(np.argsort(-s)[:k].tolist())
    cand = sorted(cand)
    order = sorted(cand, key=lambda j: -f[j])
    return order


def top_models(order, n=5):
    seen = []
    for j in order:
        if EC.keys[j] not in seen:
            seen.append(EC.keys[j])
        if len(seen) >= n:
            break
    return seen


def score(df, av, sc, mode):
    m1 = m5 = g1 = ng = 0
    for i in range(len(df)):
        if mode == "av":
            order = [j for j in np.argsort(-av[i]) if j != BG][:30]
        elif mode == "clip":
            order = [j for j in np.argsort(-sc[i]) if j != BG][:30]
        else:
            order = decide(av[i], sc[i])
        top = top_models(order)
        m1 += top[0] == df.k.iloc[i]; m5 += df.k.iloc[i] in top
        gl = df.gt_label.iloc[i] if "gt_label" in df else ""
        if gl:
            ng += 1; g1 += labels[order[0]] == gl
    n = len(df)
    return dict(model1=round(m1 / n, 3), model5=round(m5 / n, 3), gen1=round(g1 / ng, 3) if ng else None)


if __name__ == "__main__":
    av2, avs = np.load(D / "av_eval2.npy"), np.load(D / "av_street.npy")
    zs2, zss = np.load(D / "clip_mobileclip2_s3_eval2.npy"), np.load(D / "clip_mobileclip2_s3_street.npy")
    pr2, prs = np.load(D / "clip_mobileclip2_s3probe_eval2.npy"), np.load(D / "clip_mobileclip2_s3probe_street.npy")
    rep = {}
    for tag, df, av, zs, pr in (("eval2", EC.E2, av2, zs2, pr2), ("street", EC.ST, avs, zss, prs)):
        rep[tag] = {"autovision": score(df, av, zs, "av"), "s3_zero_shot": score(df, av, zs, "clip"),
                    "s3_adapter": score(df, av, pr, "clip"), "fused_zero_shot": score(df, av, zs, "fused"), "fused_adapter": score(df, av, pr, "fused")}
    grp = EC.E2.apply(group_of, axis=1)
    rep["eval2_by_group"] = {}
    for g in sorted(set(grp)):
        idx = np.where(grp.values == g)[0]
        sub = EC.E2.iloc[idx].reset_index(drop=True)
        rep["eval2_by_group"][g] = dict(n=len(idx), autovision=score(sub, av2[idx], zs2[idx], "av")["model1"],
                                         s3_zero_shot=score(sub, av2[idx], zs2[idx], "clip")["model1"],
                                         s3_adapter=score(sub, av2[idx], pr2[idx], "clip")["model1"],
                                         fused_adapter=score(sub, av2[idx], pr2[idx], "fused")["model1"])
    print(json.dumps(rep, indent=1))
    json.dump(rep, open(D / "final_report.json", "w"), indent=1)
