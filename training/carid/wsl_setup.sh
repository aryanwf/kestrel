set -e
curl -LsSf https://astral.sh/uv/install.sh | sh >/dev/null 2>&1
export PATH=$HOME/.local/bin:$PATH
uv --version
uv venv --python 3.12 ~/ve
uv pip install --python ~/ve/bin/python torch==2.7.0 torchvision==0.22.0 --index-url https://download.pytorch.org/whl/cpu 2>&1 | tail -1
uv pip install --python ~/ve/bin/python coremltools open_clip_torch timm numpy pandas pillow transformers sentencepiece protobuf 2>&1 | tail -1
~/ve/bin/python -c "import coremltools.libmilstoragepython as l; print('blobwriter ok')"
