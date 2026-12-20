# Indian traffic detector (YOLO26l, COCO-80 + autorickshaw)

Fine-tunes `yolo26l.pt` on the Indian Driving Dataset (IDD) plus a COCO 2017 replay set. The result keeps COCO's 80 classes
at indices 0-79 (so the app's label table is unchanged) and adds `autorickshaw` as index 80.

## Data

| Source | Use | Images |
|---|---|---|
| IDD Detection, [Kaggle YOLO copy](https://www.kaggle.com/datasets/redzapdos123/indian-driving-dataset-detections-yolov11) | train / val / test | 32,344 / 4,787 / 4,824 |
| COCO 2017 train | replay (25% of training images) | 10,781 |
| COCO 2017 train | holdout, used with IDD val for model selection | 2,000 |
| COCO 2017 val | final evaluation only | 5,000 |

The Kaggle copy has the full labelled part of IDD Detection (41,962 images, 15 classes, every image labelled, labels checked by
eye). Its 8:1:1 split is random per frame, so frames from the same drive sit in train and test. `split_idd.py` drops exact
duplicates (7 groups) and splits again by drive (city + capture time, a new drive after a 20-minute gap), so no drive crosses
splits. If you use the official download instead (needs an account at idd.insaan.iiit.ac.in), convert it with
`convert_idd_official.py` and pass `--official-val-as-test` to `split_idd.py`.

Licences: IDD is for non-commercial research (IIIT Hyderabad / Intel); the Kaggle conversion by Mridankan Mandal is CC BY-NC-SA 4.0.
COCO annotations are CC BY 4.0. The trained weights inherit these terms and the AGPL-3.0 of Ultralytics.

## Class mapping

| IDD | Target | Why |
|---|---|---|
| person, rider | person (0) | COCO labels riders as person |
| bicycle, car, motorcycle, bus, train, truck, traffic light | same COCO class | direct match |
| autorickshaw | autorickshaw (80) | new class, head initialised from `car` |
| animal | COCO animal (14-23) picked by the teacher | box kept only if YOLO26x finds an animal class at IoU >= 0.5 |
| vehicle fallback | bicycle / car / motorcycle / bus / truck picked by the teacher | same rule |
| caravan | car / truck / bus picked by the teacher | same rule |
| trailer | truck picked by the teacher | same rule |
| traffic sign | dropped | no COCO class (COCO's stop sign is pseudo-labelled instead) |

Boxes the teacher cannot resolve are painted grey (114) in the image, so the model is neither rewarded nor punished there.

## Pseudo-labels (knowledge distillation)

IDD does not label the other 62 COCO classes (backpack, umbrella, bench, ...). `pseudo_label.py` runs YOLO26x over IDD train and
val. A per-class confidence threshold is calibrated on COCO val2017 for 85% precision (clamped to 0.35-0.80, 0.60 for classes
with under 30 instances). Teacher boxes are dropped when they overlap a human box at IoU >= 0.6 or sit inside a grey region.
IDD test keeps human labels only.

## Steps

```
$env:KESTREL_DATASETS = "C:\Users\xd\dev\datasets"; $env:KESTREL_TRAIN_HOME = "C:\Users\xd\dev\kestrel-train"
python download_data.py
python prepare_coco.py --val-only
python split_idd.py
python pseudo_label.py --splits idd_train idd_val
python prepare_coco.py
python build_idd.py
python build_mix.py
python draw_samples.py --list $env:KESTREL_DATASETS\kestrel_idd_coco\idd_train.txt --output samples
.\start_training.ps1
python evaluate.py
```

`start_training.ps1` starts the run, or resumes it from `last.pt` when one exists, logs to `kestrel-train\logs`, and keeps
the PC awake while it runs. Extra arguments go to `train.py` on a fresh start only.

## Training recipe

- `yolo26l.pt` grown to 81 classes, imgsz 640, 100 epochs, patience 20, cosine LR from 0.002 (MuSGD), 2 warmup epochs,
  mosaic off for the last 10 epochs, AMP.
- Batch 10 with gradient accumulation to a nominal batch of 64 (the RTX 4070 Laptop GPU has 8 GB; batch 10 peaks at 7.5 GB).
  Use `--batch 8` if anything else needs the GPU.
- Augmentation and loss gains come from the checkpoint's own training recipe.
- A checkpoint every epoch; only the two newest and every tenth are kept.
- No multi-scale and no high-resolution finish: the app always runs at 640.

## Evaluation

`evaluate.py` compares the baseline and the fine-tuned model on IDD test (drive-disjoint, human labels) and COCO val2017. It
writes `report.md`, `results.json` and PR curves: mAP50, mAP50-95, mAP50-95 without autorickshaw (the fair COCO-80 comparison),
per-class AP and recall, and an autorickshaw audit that shows what the baseline calls autorickshaws instead.
