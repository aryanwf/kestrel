"""Export CarReranker.mlpackage: MobileCLIP2 image encoder + baked text embeddings (linear head) for the merged label list.

Input  image  RGB 256x256 (scale 1/255 baked in, no mean/std: MobileCLIP uses mean 0 / std 1)
Output scores [1, N] = logit_scale * cos(image_embedding, text_embedding[label]), aligned with taxonomy labels.
"""
import json
import sys
from pathlib import Path

import numpy as np
import torch

import common
import reranker as R

OUTD = common.OUT


def build(device="cuda" if torch.cuda.is_available() else "cpu"):
    tax = json.load(open(OUTD / "taxonomy.json", encoding="utf-8"))
    m, tok = R.load_clip()
    ls = m.logit_scale.exp().item()
    cache = OUTD / "text_emb_s3.npy"
    if cache.exists():
        W = torch.from_numpy(np.load(cache))
    else:
        W = R.text_matrix(m, tok, tax["entries"], device=device)
        np.save(cache, W.numpy())
    dp = OUTD / "probe_delta_s3_final.npy"
    delta = np.load(dp) if dp.exists() else None
    model = R.Reranker(m.cpu(), W, ls, delta).eval()
    return model, tax, ls, W


def convert(model, name="CarReranker", fp16=True):
    import coremltools as ct
    ex = torch.rand(1, 3, R.SIZE, R.SIZE)
    traced = torch.jit.trace(model.cpu(), ex, check_trace=False)
    ml = ct.convert(
        traced,
        inputs=[ct.ImageType(name="image", shape=(1, 3, R.SIZE, R.SIZE), scale=1 / 255.0, bias=[0, 0, 0], color_layout=ct.colorlayout.RGB)],
        outputs=[ct.TensorType(name="scores", dtype=np.float32)],
        convert_to="mlprogram",
        compute_precision=ct.precision.FLOAT16 if fp16 else ct.precision.FLOAT32,
        minimum_deployment_target=ct.target.iOS17,
        compute_units=ct.ComputeUnit.ALL,
    )
    return ml, traced


POLICY = (
    "s = CarReranker scores (logit units, same index as labels); a = log_softmax(CarClassifier logits) over the first "
    "autovision_count labels (background = background_index). cand = top-k CarClassifier labels (no background) union top-k labels of s "
    "(no background). f_j = log_softmax(s without background)[j] + rerank_weight * (a[j] if j < autovision_count else -open_set_min_margin). "
    "Answer = argmax f over cand; show the answer's make|model|generation|years. If CarClassifier is missing use argmax s."
)


def write_labels(tax, w=0.25, k=5, kappa=3.0):
    doc = dict(labels=tax["labels"], preprocess="stretch", input_size=R.SIZE, output="scores",
               autovision_count=tax["autovision_count"], background_index=896, rerank_weight=w, rerank_top_k=k,
               open_set_min_margin=kappa, policy=POLICY,
               display=[dict(make=e["make"], model=e["model"], generation=e["generation"], years=e["years"]) for e in tax["entries"]])
    (OUTD / "CarReranker.labels.json").write_text(json.dumps(doc, ensure_ascii=False, indent=0), encoding="utf-8")


if __name__ == "__main__":
    model, tax, ls, W = build()
    print("labels", len(tax["labels"]), "logit_scale", ls, flush=True)
    ml, traced = convert(model)
    ml.author = "Kestrel (MobileCLIP2-S3 by Apple, adapter by Kestrel)"
    ml.license = "Apple Machine Learning Research Model licence (MobileCLIP2 weights): research / non-commercial use."
    ml.short_description = f"Zero-shot car recogniser: MobileCLIP2-S3 image encoder + baked text embeddings + linear adapter. Output scores over {len(tax['labels'])} labels."
    ml.version = "kestrel-carreranker-1"
    ml.user_defined_metadata.update({"labels_file": "CarReranker.labels.json", "preprocess": "stretch", "input_size": str(R.SIZE),
                                      "autovision_count": str(tax["autovision_count"]), "logit_scale": str(ls)})
    out = OUTD / "CarReranker.mlpackage"
    ml.save(str(out))
    write_labels(tax)
    from convert_classifier import zip_package
    zip_package(out)
    print("saved")
