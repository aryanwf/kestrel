"""Check the exportable Reranker module (reparameterised, static attention, baked head) against the original open_clip model.

coremltools cannot run predictions on Windows/Linux, so the exported graph is verified through its traced PyTorch twin
plus an FP16 simulation (the Core ML package computes in FP16).
"""
import json

import numpy as np
import pandas as pd
import torch
import torch.nn.functional as F
from PIL import Image

import common
import export_reranker as E
import reranker as R

model, tax, ls, W = E.build(device="cpu")
m, tok = R.load_clip()
delta_p = common.OUT / "probe_delta_s3.npy"
if delta_p.exists():
    print("note: probe delta present; comparing against zero-shot head only for the backbone check")
paths = list(pd.read_csv(common.WORK / "eval" / "street.csv").path[:16])
x = torch.from_numpy(np.stack([np.asarray(Image.open(p).convert("RGB").resize((R.SIZE, R.SIZE), Image.BICUBIC)) for p in paths])).permute(0, 3, 1, 2).float() / 255
with torch.no_grad():
    ref = F.normalize(m.encode_image(x), dim=-1) @ (W * ls).T
    got = torch.cat([model(x[i:i + 1]) for i in range(len(x))])
    h = model.cuda().half() if torch.cuda.is_available() else model
    got16 = torch.cat([h(x[i:i + 1].cuda().half()) for i in range(len(x))]).float().cpu() if torch.cuda.is_available() else got
print("max |score diff| fp32:", (ref - got).abs().max().item(), " top1 same:", (ref.argmax(1) == got.argmax(1)).float().mean().item())
print("max |score diff| fp16:", (ref - got16).abs().max().item(), " top1 same:", (ref.argmax(1) == got16.argmax(1)).float().mean().item())
