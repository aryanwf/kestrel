import cv2, sys
from pathlib import Path
from PIL import Image
sys.path.insert(0, r"C:\Users\xd\dev\carid")
from ultralytics import YOLO
det = YOLO("yolo26s.pt")
OUT = Path(r"C:\Users\xd\dev\carid\eval\reel"); OUT.mkdir(parents=True, exist_ok=True)
vids = [r"C:\Users\xd\AppData\Local\Temp\opencode\reel2\DgfgAhCRgEi.mp4", r"C:\Users\xd\AppData\Local\Temp\opencode\reel\DggDB0JPQ4a.mp4"]
n = 0
for v in vids:
    cap = cv2.VideoCapture(v); fps = cap.get(cv2.CAP_PROP_FPS) or 30; total = int(cap.get(cv2.CAP_PROP_FRAME_COUNT))
    step = int(fps * 0.75)
    for i in range(0, total, step):
        cap.set(cv2.CAP_PROP_POS_FRAMES, i); ok, fr = cap.read()
        if not ok: break
        img = Image.fromarray(cv2.cvtColor(fr, cv2.COLOR_BGR2RGB)); W, H = img.size
        r = det.predict(img, classes=[2], conf=0.4, verbose=False)[0]
        for x1, y1, x2, y2 in r.boxes.xyxy.cpu().numpy().tolist():
            w, h = x2-x1, y2-y1
            if w < 96 or h < 64: continue
            c = img.crop((max(0, x1-.1*w), max(0, y1-.1*h), min(W, x2+.1*w), min(H, y2+.1*h)))
            c.save(OUT / f"{Path(v).stem}_{i:05d}_{int(x1)}.jpg", quality=92); n += 1
print("reel crops", n)
