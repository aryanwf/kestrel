"""MobileCLIP2-S2 reranker: image encoder + baked text embeddings as one linear layer."""
import copy

import numpy as np
import open_clip
import timm.utils
import torch
import torch.nn as nn
import torch.nn.functional as F

import common

ARCH, PRETRAINED, SIZE = "MobileCLIP2-S3", "dfndr2b", 256


def load_clip():
    m, _, _ = open_clip.create_model_and_transforms(ARCH, pretrained=PRETRAINED)
    m.eval()
    tok = open_clip.get_tokenizer(ARCH)
    return m, tok


def text_matrix(m, tok, entries, templates=None, device="cuda", max_makes=2):
    """Prompt-ensembled, L2-normalised text embeddings [N, D]; background gets street-scene prompts."""
    m = m.to(device)
    rows = []
    with torch.no_grad():
        for e in entries:
            if e.get("background"):
                ps = ["a photo of an empty street", "a photo of a road with no cars", "a photo of a building"]
            else:
                ps = common.prompts_for(e, templates, max_makes)
            f = F.normalize(m.encode_text(tok(ps).to(device)), dim=-1).mean(0)
            rows.append(F.normalize(f, dim=-1).float().cpu())
    return torch.stack(rows)


def make_attention_static(visual, size=SIZE):
    """Replace FastViT's Attention.forward by a fixed-shape version (coremltools can't cast the traced H*W)."""
    from timm.models.fastvit import Attention
    shapes = {}
    hooks = [m.register_forward_pre_hook(lambda mod, inp, name=n: shapes.__setitem__(name, tuple(inp[0].shape)))
             for n, m in visual.named_modules() if isinstance(m, Attention)]
    with torch.no_grad():
        visual(torch.zeros(1, 3, size, size))
    for h in hooks:
        h.remove()
    for n, m in visual.named_modules():
        if isinstance(m, Attention):
            _, C, H, W = shapes[n]
            N = H * W

            def fwd(x, m=m, C=C, H=H, W=W, N=N):
                x = x.flatten(2).transpose(-2, -1)
                qkv = m.qkv(x).reshape(1, N, 3, m.num_heads, m.head_dim).permute(2, 0, 3, 1, 4)
                q, k, v = qkv[0], qkv[1], qkv[2]
                attn = ((q * m.scale) @ k.transpose(-2, -1)).softmax(dim=-1)
                x = (attn @ v).transpose(1, 2).reshape(1, N, C)
                x = m.proj(x)
                return x.transpose(-2, -1).reshape(1, C, H, W)

            m.forward = fwd
    return visual


class Reranker(nn.Module):
    """RGB 0..1 [1,3,256,256] -> scores [1,N] = logit_scale * cos(image, text)."""

    def __init__(self, clip_model, text_emb, logit_scale, delta=None):
        super().__init__()
        self.visual = copy.deepcopy(clip_model.visual)
        self.visual.trunk = timm.utils.reparameterize_model(self.visual.trunk)
        self.visual.eval()
        make_attention_static(self.visual)
        self.head = nn.Linear(text_emb.shape[1], text_emb.shape[0], bias=False)
        w = (text_emb * logit_scale).float().clone()
        if delta is not None:  # linear adapter, zero-padded for labels added after training
            w[: len(delta)] += torch.from_numpy(delta).float()
        self.head.weight.data = w

    def forward(self, x):
        f = F.normalize(self.visual(x), dim=-1)
        return self.head(f)



