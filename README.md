# Kestrel

Kestrel is a native iOS app (Swift / SwiftUI) that puts a live, on-device object-detection HUD over the camera feed, in the style of a licence-plate-reader "flock camera". Everything runs on the phone: camera at 1080p (60 fps where available), a YOLO26 Core ML model on the Neural Engine, and a SwiftUI Canvas overlay.

Phase 1 (this state): working CI pipeline, camera preview, live detection boxes with `CAR 0.93` style labels, and an fps / inference footer.

## How it is built

There is no Mac in the loop. GitHub Actions does everything (`.github/workflows/build.yml`):

1. **models** (Ubuntu): `scripts/export_models.py` exports YOLO26n, YOLO26s and a licence-plate model to INT8 Core ML packages with embedded NMS. The result is cached.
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

The key is kept in the app's UserDefaults on the phone (fine for a sideloaded personal app). Licence plates are blacked out before any image is sent, and plate text is never requested.
## Layout

```
Kestrel/App      app entry + AppModel (shared state)
Kestrel/Camera   AVCaptureSession service + preview layer
Kestrel/Vision   Detection types + Core ML detector
Kestrel/HUD      HUD root view + Canvas overlay
scripts/         model export
project.yml      XcodeGen project definition
```
