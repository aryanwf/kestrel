# Car make / model / generation recognition (on device)

Two Core ML models, published as assets of the `car-classifier` GitHub release and bundled by CI into `Models/`
(the build step skips cleanly when the release or an asset is missing):

| Model | Role | Size |
|---|---|---|
| `CarClassifier.mlpackage` | AutoVision v5.13.0, EfficientNetV2-S, 384x384, FP16. 897 logits (896 cars + background). | 41 MB zip |
| `CarReranker.mlpackage` | MobileCLIP2-S3 image encoder + baked text embeddings + linear adapter, 256x256, FP16. Scores over 1,652 labels (AutoVision's 897 first, then 755 extras). | 234 MB zip (253 MB package) |

Labels are `make|model|generation|years`, lowercase, underscores for spaces, generation may be empty (`bmw|3_series||2019-2025`).
`CarClassifier.labels.json` lists 897 labels (index 896 is `background|||`). `CarReranker.labels.json` lists 1,652; the first 897 are
exactly CarClassifier's, in the same order.

We looked for a ready-made model first, and nothing here trains a backbone: AutoVision is used as is; MobileCLIP2 is used as is plus a
small linear adapter (a few million weights) trained on frozen image features.

## App contract

### CarClassifier
- Input `image`: RGB, 384x384. Stretch the padded crop (`preprocess: "stretch"`, Vision `scaleFill`). ImageNet mean/std is inside the model
  (`x * 0.017352 + [-2.1179, -2.0357, -1.8044]`), so feed plain 0..255 RGB.
- Output `logits` `[1, 897]` (float). Apply softmax. Aligned with `CarClassifier.labels.json`.

### CarReranker
- Input `image`: RGB, 256x256, stretch the padded crop (`scaleFill`). `scale = 1/255`, no mean/std (MobileCLIP uses mean 0, std 1).
- Output `scores` `[1, 1652]` (float32) = `logit_scale * cos(image embedding, label embedding) + adapter`. Not probabilities. Aligned with `CarReranker.labels.json`.
- Policy (parameters are in `CarReranker.labels.json`: `rerank_weight` w = 0.25, `rerank_top_k` k = 5, `open_set_min_margin` kappa = 3.0,
  `autovision_count` N = 897, `background_index` = 896):

```
s = scores; a = log_softmax(CarClassifier logits)                       # N values
cand = top-k of CarClassifier (no background) U top-k of s (no background)
c = log_softmax(s with background removed)
f[j] = c[j] + w * (a[j] if j < N else -kappa)                           # kappa: penalty for labels CarClassifier does not know
answer = argmax f over cand
```
  If CarClassifier is not available, use `argmax s` (skip background). If CarReranker is missing, use CarClassifier alone.

## Results
Held-out numbers (the adapter was trained without the eval photos or their photographers; the shipped adapter also saw the eval photos, so
its own numbers would be inflated). Model-level = same make and model, any generation. Photos are cut with YOLO26s (car crop, 10% pad), the same
way the app crops.

| Set | CarClassifier alone | CarReranker alone | Fused (policy above) |
|---|---|---|---|
| Street set: 742 US/EU photos (Commons, 2008+) top-1 / top-5 model | 81.9 / 89.6 | 76.1 / 94.5 | **83.4 / 97.2** |
| New classes: 1,048 Commons photos (India, BMW, Mercedes, supercars) top-1 / top-5 model | 43.3 / 47.8 | 76.1 / 93.5 | **76.3 / 92.9** |
| Same set, generation-level top-1 (469 photos with a generation label) | 26.2 | 75.7 | 73.8 |

New-class set by group (model top-1): BMW 143 photos: 79.0 -> 92.3 fused. Mercedes 110: 72.7 -> 86.4. Supercars 348: 63.2 -> 85.9.
Indian and other cars 447: 9.2 -> 61.3 (zero-shot CLIP alone 63.5). India is the weak spot: Commons has few photos of recent Indian cars
(Tata Punch, XUV700, Taigun and others had none left after we removed eval photographers), so the adapter did not help there.

Backbone choice, zero-shot on the 1,638-label list (new-class set / street set, model top-1): MobileCLIP2-S2 61.2 / 71.6, **S3 66.3 / 75.0**,
MobileCLIP2-B 62.8 / 72.7, S4 (322M) 69.4 / 76.7, SigLIP2-B/16 65.3 / 70.0, SigLIP2-B/32 61.9 / 68.2. S3 (125M parameters) won on accuracy
per millisecond.

Latency (estimates, not measured on a device): Apple lists MobileCLIP2-S3 at 8.0 ms on an iPhone 12 Pro Max (A14), so roughly 3 to 5 ms on A19.
AutoVision EfficientNetV2-S at 384 px is probably 8 to 15 ms. Measure on the phone before relying on these.

Core ML predictions need macOS, so on Windows we verified the traced PyTorch module against the original (max score difference 3e-5 in FP32,
0.18 logit units in FP16, same top-1) and the Core ML spec/metadata. The CarClassifier graph is unchanged from upstream.

## Taxonomy (`taxonomy_extra.py`, `build_taxonomy.py`)
1,652 labels = 897 AutoVision + 755 extras, built from manufacturer/Wikipedia model histories (not machine-verified). Extras: India
2005 to 2026 (Maruti Suzuki, Tata, Mahindra, Hyundai, Kia, Toyota, Honda, Renault, Nissan/Datsun, MG, Skoda/VW, Citroen, Jeep, Force, older
Chevrolet/Ford/Fiat, auto-rickshaws and small commercials), every BMW and Mercedes line with generation codes since 2000 (plus AMG and
Maybach), supercars/hypercars/luxury (Ferrari, Lamborghini, McLaren, Porsche 911 by generation, Aston Martin, Bentley, Rolls-Royce, Bugatti,
Koenigsegg, Pagani, Rimac, Maserati, Lotus, Corvette C5 to C8, Viper, GT-R, R8) and a few 2025/26 model-year gaps. Entries that overlap an
AutoVision label (same make and model, similar years) are dropped so AutoVision's strings stay the single source for those cars.
Prompts (12 templates, plus the "Maruti" short name for Maruti Suzuki, India-road, night, rain, dashcam, front/rear/side) are averaged per label.

## Reproduce
Python 3.12 venv with `requirements.txt` (CUDA torch for eval/adapter). Export needs Linux or macOS (coremltools' weight writer is not on
Windows); `wsl_setup.sh` sets that up in WSL. Data and checkpoints live outside the repo (`C:\Users\xd\dev\carid`).

1. `convert_classifier.py` (AutoVision -> `CarClassifier.mlpackage` + labels).
2. `build_taxonomy.py`, then `fetch_commons_eval.py` / `fetch_commons_missing.py` / `fetch_commons_alt.py` (eval photos), `crop_eval2.py`,
   `prep_eval.py` (US/EU street set), `prep_reel.py` (reel crops).
3. `eval_candidates.py` (backbones), `eval_policy.py` + `tune_joint.py` (fusion), `final_report.py`, `reel_report.py`.
4. `fetch_commons_train.py` then `train_probe.py reg=1e-3 epochs=60` (held-out) and `... final=1` (ship-time adapter).
5. `export_reranker.py` (in WSL), `verify_reranker.py`.

## Caveats
- Not covered or weak: cars newer than the taxonomy, rare trims, EV variants are scored as their petrol twin when looking at models
  (Tiago EV = Tiago). A 2025 Subaru Forester in the reel crops was misread by both models (AutoVision: Santa Fe/Pilot, CLIP: Jeep Meridian).
- Low-resolution side views from a phone are harder than Commons photos; expect lower numbers than the table.
- INT8 quantisation of CarReranker (about 130 MB) was not applied because it cannot be checked on Windows; it is the first thing to try on a Mac.

## Licences
- AutoVision weights: PolyForm Noncommercial 1.0.0 (https://github.com/bmoldo/carvision). Non-commercial use only; commercial use needs the author's licence.
- MobileCLIP2 weights: Apple AMLR licence (https://github.com/apple/ml-mobileclip), research / non-commercial.
- Adapter training and evaluation photos: Wikimedia Commons (each file has its own Creative Commons licence) and
  `timdwms/us-car-models-1948-2026` (per-image CC licences). No photos, weights or datasets are committed to this repository.
