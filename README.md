# Kestrel

Kestrel is a native iOS app (Swift / SwiftUI) that puts a live, on-device object-detection view over the camera feed: thin boxes with short labels, car make and model, and a lock card for the object you tap. Everything runs on the phone: camera at 1080p (45 fps by default, 60 or 30 with another profile), a YOLO26 Core ML model on the Neural Engine, and a SwiftUI Canvas overlay.

## What is on screen

The screen is kept simple. Plain system type, sentence case, metric units (switchable in Settings).

- **Boxes and labels**: a thin rounded box per object with a small dark label on its top-left corner: `Car 91%`, `Truck 88%`, `Person 94%`, `Bicycle`, `Traffic light · Red` (with a dot in the light's colour), `Stop sign`, or the object's name (`Bench`, `Dog`). Vehicles are white, people soft yellow, other objects light grey.
- **Car make and model**: when the app is confident, a second line on the car's label: `Toyota Camry · 2018–24`. Nothing is shown for a guess.
- **Plates**: a thin outline only, no label.
- **Locked target**: tap an object to lock it. Its box turns yellow and slightly thicker, and a small card at the bottom shows a thumbnail, the name (make and model, or what Gemini calls it, for example `Street lamp`), the colour, the distance (`12 m`) and how long it has been tracked (`0:14`). The card says `Searching…` or `Lost` when the target is not tracked normally. Tap ✕ on the card to unlock. When the target is outside the view, a small chevron on the screen edge points to it.
- **Top line**: local time, GPS speed (only when moving) and weather, for example `14:02 · 42 km/h · 18°C Cloudy`.
- **Buttons**: round translucent settings and record buttons in the top right corner, a small red timer while recording, and a warning icon only when Gemini has a problem (no key, daily limit reached, offline). Tap the warning icon to open Settings.

Session totals, recent reads, frame counters, pixel readouts and per-box distance are not shown. The performance line, tracker numbers and plate model status are in Settings > Advanced (turn on **Performance line** or **Tracker debug**).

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
2. In Kestrel tap the gear (top right), open **Car ID**, paste it into **Gemini API key** and press **Test key**.

The key is kept in the app's UserDefaults on the phone (fine for a sideloaded personal app). Plates are shown as thin outlines; plate text is never read or requested. The **Mask plates** setting (Advanced) (off by default) blacks out the plate box and vehicle crops.

## Gemini free tier

Settings > Car ID has an **API tier** switch, **Free** by default. On Free the app budgets its Gemini calls so a drive does not burn the day's quota in minutes.

**Find your limits.** Per-model requests per minute (RPM), per day (RPD) and tokens per minute (TPM) are not published; they are shown only at [aistudio.google.com/rate-limit](https://aistudio.google.com/rate-limit) (signed in, project of your key). Limits are per project, not per key, and RPD resets at midnight Pacific. Settings > **Car ID free tier limits** has a button that opens that page; type the numbers into the RPM / RPD / TPM boxes. Blank boxes use cautious defaults: flash-lite 10 RPM / 500 RPD, 3.8-flash and 4-hydrogen 5 RPM / 100 RPD, TPM not enforced.

**Models.** gemini-3.5-flash-lite, gemini-3.8-flash and gemini-4-hydrogen are free. gemini-4-neon is paid only (marked, and hidden on FREE). Thinking is always sent explicitly: `minimal` only to flash-lite, `low` at the least for the others (they reject `minimal`).

**Quota manager.**
- One token bucket per model at 70% of RPM, one request in flight per model.
- Daily counters per model (calls and prompt / output / thinking tokens), reset at midnight America/Los_Angeles, shown in Settings > **Car ID usage today**.
- On HTTP 429 it waits for the server's `retryDelay`, or 5 s x 2^n (max 60 s) with jitter. A per-day 429 pauses that model until the reset. HTTP 403 `FREE_TIER_VERIFICATION_REQUIRED` shows a warning icon (`Verify your account in AI Studio` in Settings; verify your phone number in AI Studio).
- At zero the warning icon appears (`Gemini limit reached` in Settings) and Gemini calls pause until the reset.

**Priority.** One queue, most important first: locked target (vehicle or non-vehicle) > watchlist candidates > new-vehicle first pass > escalations > scene callouts > host vehicle. 20% of each day is kept for the first two. Requests whose track ended, or whose car was confirmed meanwhile, are dropped unsent.

**Features throttle as the day runs down** (share of the relevant model's RPD left):

| Left | What runs |
| --- | --- |
| above 50% | everything: first pass (max 1 call per car, up to 8 new cars a minute, best view first, 2 crops, medium image resolution), one escalation per car, scene callouts every 18 s, host vehicle every 12 s (60 s once confirmed; host mode is off by default) |
| 40-50% | host vehicle off, images drop to low resolution |
| 30-40% | scene callouts off |
| 20-30% | escalation off |
| under 20% | only locked targets and watchlist candidates |
| 0 | all calls paused until the reset |

When Gemini is throttled the HUD keeps improving IDs on the device: the car classifier (if installed), badge OCR and the Foundation Models fallback run for cars that Gemini cannot take.

PAID keeps the old behaviour (no budget, 2 requests at once) but still sends valid thinking levels and handles 429s. On the free tier Google may use submitted images to improve its products; use PAID if that matters.

## OpenRouter (optional)

Get a key at [openrouter.ai/settings/keys](https://openrouter.ai/settings/keys) and paste it in Settings > Car ID > OpenRouter. It can replace Gemini or back it up when Gemini is limited. The free `nvidia/nemotron-3.5-super-vl:free` model may log your images.

## Features beyond the core HUD

All of these are in **Settings** (gear, top right of the HUD).

- **Camera lens**: 1X wide or 0.5X ultra-wide. Switches live; range estimates use the new lens' field of view.
- **Screen recording**: press the record button next to the gear. A small red timer (`0:12`) shows while recording. Press the stop button to finish; iOS then shows its preview sheet where you can trim and **Save Video** to Photos. It uses ReplayKit (in-app capture, no special entitlement, so it works with a free Apple ID); the first time iOS asks permission. The microphone is off unless you enable **Record microphone**. **Hide buttons while recording** hides the gear and record buttons while recording (they stay in place, invisible, so tap where the record button was to stop).
- **Host vehicle mode** (needs the Gemini key): every ~4 s a downscaled camera frame is sent to Gemini to work out which car you are sitting in from interior clues. A small card shows `Your car`, the best match once several answers agree, and the latest clues. Off by default. When there is no key or no network and the build has the iOS 27 SDK, Apple's on-device model is used instead (needs Apple Intelligence and iOS 27).
- **Target lock**: tap any box, tap empty space (the salient object under your finger, else a small box), or drag a rectangle to lock it. A dedicated Vision tracker follows it every camera frame (60 Hz) and is corrected by the detector's tighter box. If it is lost the box turns dashed and the card says `Searching…`, with an edge chevron; it predicts the position with gyro camera motion and re-finds it by appearance for 5 s before the card says `Lost`. Tap ✕ on the card, tap the locked box, long-press it, or double-tap anywhere to unlock. Watchlist matches lock automatically when nothing is locked; non-vehicle targets are named by one Gemini call.
- **Adaptive quality**: if detection takes more than 90% of a camera frame on average for 3 s (20 ms at 45 fps, so YOLO26m normally never trips it), the detector drops to 30 Hz (boxes stay smooth through interpolation) and returns to full rate after 10 s under 62% of a frame. The debug text shows `DET M 30HZ ADAPTIVE` (active model, then rate); a hot phone shows `DET M 30HZ THERMAL`. MAX never lowers the rate.

## Performance profiles

Settings > Detection > **Profile** trades quality for heat. Switches live (the camera format and the detector change in the background).

| Profile | Camera | Detector | What the time is spent on |
| --- | --- | --- | --- |
| FAST | 1080p60 | YOLO26n | Lowest latency and heat. Plates every 2nd detection on the 3 nearest vehicles, lock may fall back to the cheaper Vision tracker level, 1 classifier crop per window. |
| BALANCED (default) | 1080p45 | YOLO26m | The extra 5.5 ms per frame buys plates on the 5 nearest vehicles every detection, a target lock that always stays `.accurate`, a vehicle crop every 0.3 s per car and up to 3 classifier crops per detector window. |
| MAX | 1080p30 | YOLO26m, every frame | Plates every frame, a crop every 0.25 s per car, 3 classifier crops per window. |

Everyone starts on BALANCED with YOLO26m: the old FAST/QUALITY detector setting is ignored (it was mostly the untouched default) and a profile derived from it by an earlier build is reset once; later picks are kept. Heat handling is lenient because sessions are short (3 to 4 minutes): `fair` changes nothing; at `serious` the ID classifier and reranker pause first, and if it lasts 15 s more detection drops to 30 Hz, plates are throttled and the lock may use its cheaper level; only at `critical` does YOLO26m fall back to YOLO26s. The camera pins the frame duration to the profile's rate (so the auto-exposure time never exceeds 1/45 s in BALANCED, which helps at night) and picks, among the 1080p formats that can do that rate, the one with the lowest top frame rate. The top line and cards redraw at 15 Hz; the box canvas follows the display link.

### Neural Engine scheduler

`Perf/ANEScheduler.swift` is one queue for everything that shares the Neural Engine with the detector. Priority: detector > target lock > plates > car classifier / reranker > feature prints. The detector and lock run on their own queues and are only measured; plates, classifier, reranker and prints are jobs that start only when the detector is idle and their measured cost fits before the next detector pass (after reserving the lock's cost). Plates may take 60% of a window while lower priority work waits; a job that waited 1.5 s runs anyway (once a second at most). Under a serious thermal state the classifier and reranker are paused, under critical also prints and plates. Per-profile limits: classifier crops per window, prints per frame, plates per frame.

### Timings and benchmark

Settings > Advanced > **Performance line** (or **Tracker debug**) adds `PRF 45FPS DET 10.4 PLT 2.1 LCK 1.8 MOT 0.6 TRK 0.3 CLS 9.7 PRT 1.1 HUD 3.2 THERM NOM`: rolling average milliseconds per stage (detector, plates, lock, motion, tracker, classifier, reranker, feature prints, main-thread HUD canvas draw), camera fps and thermal state. Every call is also an `os_signpost` interval (subsystem `com.aryanwf.kestrel`, category `perf`) for Instruments.

Settings > Advanced > **Run benchmark** runs YOLO26n, s and m for about 3 s each on live camera frames (first results skipped), shows mean and p95 inference time and rate, recommends BALANCED unless YOLO26m averages over 20 ms (where the governor would drop to 30 Hz), and can apply it. Share the text it produces.

## Layout

```
Kestrel/App      app entry + AppModel (shared state)
Kestrel/Camera   AVCaptureSession service + preview layer
Kestrel/Vision   Detection types + Core ML detector
Kestrel/HUD      Root view, box overlay (Canvas), top bar, lock card, settings
scripts/         model export
project.yml      XcodeGen project definition
```

## Vehicle ID

Each vehicle track keeps a gallery of up to 4 sharp, unclipped views (up to 640 px, cut from the full-resolution frame, 10% padding). The best ones go to Gemini (1 to 3 per request) and to the optional on-device classifier; badge OCR (fast, then accurate on the best crop) adds make and model-number evidence. `Intel/VehicleIDFusion.swift` combines everything as a weighted vote and the text on screen climbs from nothing to `Toyota Camry` to `Toyota Camry · 2018–24` (the strings inside the app stay upper case and are converted to normal capitalisation with a brand table: BMW, GMC, Mercedes-Benz, McLaren, and so on). Nothing is shown until the make and model pass the strict display threshold. Unsure, locked or watchlist cars are asked again with the second opinion model (Settings > Car ID).

### Car classifier (optional)

If `Models/CarClassifier.mlmodelc` and/or `Models/CarReranker.mlmodelc` are in the app, they run on every gallery crop on the Neural Engine (classifier first, both paused at thermal `.serious`). Scores are averaged per track and fused: `f = s + 0.25 * a` for the 897 classifier labels and `f = s - 3.0` for the extra labels (`s` = reranker log-softmax without background, `a` = classifier log-softmax; parameters come from `CarReranker.labels.json`). With one model alone, that model's top label is used. The fused top 5 goes into the VehicleIDFusion "classifier" source and into the Gemini prompt (which also says the user drives in India). Maruti Suzuki and Suzuki count as the same make. Settings > Tracker debug shows the on-device top 3 with scores and per-model milliseconds. The two models add roughly 330 MB to the IPA, which is fine for sideloading.

- Image input of any size; the app sends the padded vehicle crop stretched to the model input (`scaleFill`). Use `preprocess` in the labels file for `fit` (letterbox) or `center` (centre crop).
- Output: a Core ML classifier (probabilities per class), or a plain score array plus `CarClassifier.labels.json`.
- Class label: `make|model|generation|years`, for example `toyota|camry|xv70|2018-2024`. Underscores are spaces; generation may be empty (`bmw|3_series||2019-2025`); years may be `2018`, `2018-24` or `2018-2024`.
- `CarClassifier.labels.json` (optional unless the model has no embedded class labels): `["toyota|camry|xv70|2018-2024", ...]` or `{"labels": [...], "preprocess": "stretch"}`.
- CI picks it up from a GitHub release tagged `car-classifier` (attach `CarClassifier.mlpackage.zip` or `CarClassifier.mlmodelc.zip`, plus optionally `CarClassifier.labels.json`).
- The release ships `CarClassifier` (AutoVision v5.13.0, 897 classes, PolyForm Noncommercial) and `CarReranker` (MobileCLIP2-S3 zero-shot head over 1,652 labels incl. India, all BMW/Mercedes and supercars; Apple AMLR licence). Models, contract, fusion policy, numbers and licences: [training/carid/README.md](training/carid/README.md).

## Strict display

Settings > Detection > **Only show confident detections** (on by default) shows only what the app is sure about. A box needs 4 confident detections in a row, a smoothed confidence of at least 0.60 (signs and signals 0.65, other objects 0.70) and a minimum size (vehicles 0.6% of the frame); it stays until the confidence drops 0.1 below. A box with no new detection disappears after 0.2 s, while the tracker keeps coasting it internally. Class names need a 70% vote, colours and signal states 70% agreement, range a steady estimate. Car make and model appear at 0.75 fusion confidence (generation, years and spec at 0.85 or CONFIRMED); no `Toyota?`, alternatives or unresolved labels. Scene callouts and the host vehicle need Gemini confidence at the threshold. Tracker debug draws hidden tracks dim and dashed. Turn strict display off for everything the tracker keeps.

