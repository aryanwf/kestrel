# Kestrel

Native iOS app (Swift / SwiftUI) that overlays live, on-device object detection and car make and model ID on the camera feed.

## Install

1. Open the [LiveContainer one-tap link](livecontainer://install?url=https%3A%2F%2Fgithub.com%2Faryanwf%2Fkestrel%2Freleases%2Fdownload%2Flatest%2FKestrel.ipa), or download [Kestrel.ipa](https://github.com/aryanwf/kestrel/releases/download/latest/Kestrel.ipa) and sideload it (for example with Sideloadly).
2. When updating, choose **Replace** to keep your settings. The app shows a banner when an update is available. Inside LiveContainer, tap the banner to update in place; Kestrel downloads the new build, swaps it in and restarts, keeping your settings and data.

## Setup

Open Settings (gear, top right):

- Add a Gemini API key from [aistudio.google.com/apikey](https://aistudio.google.com/apikey).
- Optional: add an OpenRouter key.
- Enter your free-tier limits (RPM / RPD / TPM) from [aistudio.google.com/rate-limit](https://aistudio.google.com/rate-limit).

## Features

- Detection and tracking at 1080p with YOLO26 on the Neural Engine
- Target lock: tap an object to follow it
- Car make and model ID, on device and in the cloud
- Licence plate outlines (plate text is never read)
- Performance profiles: FAST, BALANCED, MAX, ULTRA
- Screen recording
- Front camera with TrueDepth night vision
- 3D scans of faces and objects with TrueDepth or LiDAR, with sharp photo textures, saved to a Scans library

## Models and licences

| Model | Use | Licence |
| --- | --- | --- |
| YOLO26 n / s / m / l / x | Object detection | AGPL |
| Plate model | Plate outlines | AGPL |
| AutoVision | Car classifier | PolyForm Noncommercial |
| MobileCLIP2 | Car reranker | Apple research licence |

Training and model details: [training/carid/README.md](training/carid/README.md).

## Building

GitHub Actions builds every PR, and merges to `main` publish the `latest` release. See [CONTRIBUTING.md](CONTRIBUTING.md).
