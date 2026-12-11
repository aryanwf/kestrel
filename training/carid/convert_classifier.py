"""Turn the AutoVision v5.13.0 Core ML package into Kestrel's CarClassifier.mlpackage (+ labels json).

The network is unchanged (FP16 mlprogram, 384x384 RGB image input with ImageNet scale/bias baked in,
output `logits` [1,897]). We only rename it, rewrite the metadata and write labels in the Kestrel format.
"""
import json
import shutil
import zipfile
from pathlib import Path

from coremltools.proto import Model_pb2

import common

SRC = common.AV_DIR / "cm" / "car_classifier.mlpackage"
OUT = common.OUT
PKG = OUT / "CarClassifier.mlpackage"

LICENSE = ("Weights: AutoVision v5.13.0 by bmoldo (github.com/bmoldo/carvision), PolyForm Noncommercial 1.0.0. "
           "Non-commercial use only; commercial use needs a licence from the author.")


def main():
    OUT.mkdir(parents=True, exist_ok=True)
    if PKG.exists():
        shutil.rmtree(PKG)
    shutil.copytree(SRC, PKG)
    mp = PKG / "Data" / "com.apple.CoreML" / "model.mlmodel"
    m = Model_pb2.Model()
    m.ParseFromString(mp.read_bytes())
    d = m.description
    d.metadata.author = "Kestrel (weights: AutoVision v5.13.0, bmoldo)"
    d.metadata.license = LICENSE
    d.metadata.shortDescription = "Car make/model/generation classifier, 897 classes (896 cars + background). Output: logits, apply softmax."
    d.metadata.versionString = "kestrel-carclassifier-1 (autovision 5.13.0)"
    d.metadata.userDefined["labels_file"] = "CarClassifier.labels.json"
    d.metadata.userDefined["preprocess"] = "stretch"
    d.metadata.userDefined["normalization"] = "baked in: x*0.017352 + [-2.1179,-2.0357,-1.8044] (ImageNet mean/std)"
    d.input[0].shortDescription = "RGB car crop (10% padded), stretched to 384x384"
    d.output[0].shortDescription = "Class logits aligned with CarClassifier.labels.json (index 896 = background)"
    mp.write_bytes(m.SerializeToString())

    classes = common.load_av_classes()
    labels = common.kestrel_labels(classes)
    assert len(labels) == 897 and labels[896] == "background|||"
    doc = dict(labels=labels, preprocess="stretch", input_size=384, output="logits", softmax=True,
               background_index=896, source="AutoVision v5.13.0 (bmoldo/carvision), PolyForm Noncommercial 1.0.0",
               display=common.display_names(classes))
    (OUT / "CarClassifier.labels.json").write_text(json.dumps(doc, ensure_ascii=False, indent=0), encoding="utf-8")
    zip_package(PKG)
    print("wrote", PKG, "labels", len(labels))


def zip_package(pkg: Path):
    z = pkg.parent / (pkg.name + ".zip")
    if z.exists():
        z.unlink()
    with zipfile.ZipFile(z, "w", zipfile.ZIP_DEFLATED, compresslevel=9) as zf:
        for p in sorted(pkg.rglob("*")):
            if p.is_file():
                zf.write(p, p.relative_to(pkg.parent).as_posix())
    print(z, round(z.stat().st_size / 1e6, 1), "MB")


if __name__ == "__main__":
    main()
