# Car make / model / generation recognition (on device)

Two Core ML models, published as assets of the `car-classifier` GitHub release and bundled by CI into `Models/`:

| Model | Role |
|---|---|
| `CarClassifier.mlpackage` | AutoVision v5.13.0, EfficientNetV2-S, 384x384, FP16. 897 logits (896 cars + background). |
| `CarReranker.mlpackage` | MobileCLIP2 image encoder + baked text embeddings, 256x256, FP16. Scores over a bigger label list (adds India, all BMW and Mercedes, supercars). |

Labels are `make|model|generation|years`, lowercase, underscores for spaces, generation may be empty (`bmw|3_series||2019-2025`).

We looked for a ready-made model first (see "Why not train our own"). Nothing here trains a backbone from scratch.

## CarClassifier (AutoVision)
`convert_classifier.py` renames the upstream Core ML package, rewrites its metadata and writes `CarClassifier.labels.json`
(`preprocess: "stretch"`: the app stretches the padded crop to 384x384, which is what we evaluated). The ImageNet mean/std is
inside the model (`x * 0.017352 + [-2.1179, -2.0357, -1.8044]`), so the app feeds plain RGB pixels. The graph is untouched.

## Why not train our own
Surveyed (Hugging Face, GitHub, papers): Stanford Cars models (196 classes, 2012 cars), VMMRdb models (about 50% top-1, mostly pre-2016),
CompCars models (323 to 346 classes), several unpublished or gated models, and zero-shot CLIP-family encoders. AutoVision was the only
open model with generation-level labels for current cars (431 of 897 classes start in 2017 or later). Zero-shot MobileCLIP2 covers
everything it does not know.

## Licences
- AutoVision weights: PolyForm Noncommercial 1.0.0 (bmoldo/carvision). Non-commercial use only.
- MobileCLIP2 weights: Apple AMLR licence (research / non-commercial).
- Evaluation photos: Wikimedia Commons (per-file Creative Commons licences) and the `timdwms/us-car-models-1948-2026` dataset.
  Photos and weights are never committed.

## Files
See the module docstrings. Data and checkpoints live outside the repo in `C:\Users\xd\dev\carid`.
