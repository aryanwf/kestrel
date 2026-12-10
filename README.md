# Kestrel

Kestrel is a native iOS app (Swift / SwiftUI) that puts a live, on-device object-detection HUD over the camera feed, in the style of a licence-plate-reader "flock camera". Everything runs on the phone: camera at 1080p (60 fps where available), a YOLO26 Core ML model on the Neural Engine, and a SwiftUI Canvas overlay.

Phase 1 (this state): working CI pipeline, camera preview, live detection boxes with `CAR 0.93` style labels, and an fps / inference footer.

## How it is built

There is no Mac in the loop. GitHub Actions does everything (`.github/workflows/build.yml`):

1. **models** (Ubuntu): `scripts/export_models.py` exports YOLO26n, YOLO26s, YOLO26m and a licence-plate model to INT8 Core ML packages with embedded NMS. The result is cached.
2. **build** (macOS): compiles the packages with `coremlcompiler` into `Models/`, generates the Xcode project with XcodeGen (`project.yml`), builds an unsigned Release app, zips it as `Kestrel.ipa`, and replaces the rolling `latest` release.

To export models locally (macOS or x86-64 Linux, Python 3.13 or older):

```sh
pip install -r scripts/requirements.txt
python scripts/export_models.py
```

Note: the plate model is AGPL-licensed, and so are Ultralytics YOLO models.

## Install on your iPhone (from Windows)

1. Download `Kestrel.ipa` from the [latest release](https://github.com/aryanwf/kestrel/releases/tag/latest).
2. On the iPhone: Settings > Privacy & Security > **Developer Mode** > on, then restart.
3. Install [Sideloadly](https://sideloadly.io/) on the PC, plug in the phone, drag in `Kestrel.ipa`, sign in with a free Apple ID and press Start.
4. On the iPhone: Settings > General > **VPN & Device Management** > trust your Apple ID profile.
5. Open Kestrel and allow camera access.

A free Apple ID signature lasts **7 days**. Re-install the IPA with Sideloadly every week.

## Gemini API key

Make and model ID, the watchlist and scene callouts use the Gemini API (optional; badge OCR still works offline without it).

1. Get a free key at [aistudio.google.com/apikey](https://aistudio.google.com/apikey).
2. In Kestrel tap the gear (top right), paste it into **GEMINI API KEY** and press **TEST KEY**.

The key is kept in the app's UserDefaults on the phone (fine for a sideloaded personal app). Plates are shown as detected boxes (`PLATE 0.82`); plate text is never read or requested. The **MASK PLATES** setting (off by default) blacks out the plate box and vehicle crops.
## Features beyond the core HUD

All of these are in **Settings** (gear, top right of the HUD).

- **Camera lens**: 1X wide or 0.5X ultra-wide. Switches live; the CAM line shows `LENS 0.5X` and range estimates use the new lens' field of view.
- **Screen recording**: press the record button next to the gear. The header shows `REC // RECORDING 00:12`. Press the stop button to finish; iOS then shows its preview sheet where you can trim and **Save Video** to Photos. It uses ReplayKit (in-app capture, no special entitlement, so it works with a free Apple ID); the first time iOS asks permission. The microphone is off unless you enable **RECORD MICROPHONE**. **CLEAN RECORDING** hides the gear and record buttons while recording (they stay in place, invisible, so tap where the record button was to stop).
- **Host vehicle mode** (needs the Gemini key): every ~4 s a downscaled camera frame is sent to Gemini to work out which car you are sitting in from interior clues. The panel shows the clue list growing, a confidence bar, and `<MAKE MODEL> // CONFIRMED` once several answers agree. When there is no key or no network and the build has the iOS 27 SDK, Apple's on-device model is used instead (needs Apple Intelligence and iOS 27).
- **Target lock**: tap any box, tap empty space (the salient object under your finger, else a small box), or drag a rectangle to lock it. A dedicated Vision tracker follows it every camera frame (60 Hz) and is corrected by the detector's tighter box. If it is lost the HUD shows `TARGET // REACQUIRING` with dashed brackets and an edge arrow, predicts the position with gyro camera motion, and re-finds it by appearance for 5 s before `TARGET // LOST`. Tap the locked box, long-press it, or double-tap anywhere to unlock. Watchlist matches lock automatically when nothing is locked; non-vehicle targets are named by one Gemini call.
- **Adaptive quality**: if detection takes more than ~14 ms on average for 3 s at 60 Hz, the detector drops to 30 Hz (boxes stay smooth through interpolation) and returns to 60 Hz after 10 s under ~9 ms. The footer shows `DET 30HZ ADAPTIVE`; high device temperature shows `DET 30HZ THERMAL`.

## Layout

```
Kestrel/App      app entry + AppModel (shared state)
Kestrel/Camera   AVCaptureSession service + preview layer
Kestrel/Vision   Detection types + Core ML detector
Kestrel/HUD      HUD root view + Canvas overlay
scripts/         model export
project.yml      XcodeGen project definition
```

## Vehicle ID

Each vehicle track keeps a gallery of up to 4 sharp, unclipped views (up to 640 px, cut from the full-resolution frame, 10% padding). The best ones go to Gemini (1 to 3 per request) and to the optional on-device classifier; badge OCR (fast, then accurate on the best crop) adds make and model-number evidence. `Intel/VehicleIDFusion.swift` combines everything as a weighted vote and the HUD text climbs: `ID PENDING` → `TOYOTA ?` → `TOYOTA CAMRY` → `TOYOTA CAMRY // XV70 // 2018-24` → `... // CONFIRMED` (two independent sources agree, confidence 0.85 or more). The target and subject panel add `GEN C6 // 2005-13`, `6.2L V8 // 430HP // RWD` and `ALT: ...` lines. Unsure, locked or watchlist cars are asked again with the escalation model (Settings).

### Car classifier (optional)

If `Models/CarClassifier.mlmodelc` is in the app, it runs on every gallery crop on the Neural Engine and its averaged top 5 goes into the fusion and into the Gemini prompt. Without it nothing changes.

- Image input of any size; the app sends the padded vehicle crop stretched to the model input (`scaleFill`). Use `preprocess` in the labels file for `fit` (letterbox) or `center` (centre crop).
- Output: a Core ML classifier (probabilities per class), or a plain score array plus `CarClassifier.labels.json`.
- Class label: `make|model|generation|years`, for example `toyota|camry|xv70|2018-2024`. Underscores are spaces; generation may be empty (`bmw|3_series||2019-2025`); years may be `2018`, `2018-24` or `2018-2024`.
- `CarClassifier.labels.json` (optional unless the model has no embedded class labels): `["toyota|camry|xv70|2018-2024", ...]` or `{"labels": [...], "preprocess": "stretch"}`.
- CI picks it up from a GitHub release tagged `car-classifier` (attach `CarClassifier.mlpackage.zip` or `CarClassifier.mlmodelc.zip`, plus optionally `CarClassifier.labels.json`).