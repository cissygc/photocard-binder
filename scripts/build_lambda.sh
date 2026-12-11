#!/usr/bin/env bash
# Package the Lambda code with Linux wheels for the python3.13 runtime.
set -euo pipefail
cd "$(dirname "$0")/.."
out=build/thumbnail
rm -rf "$out" && mkdir -p "$out"
python3 -m pip install -q -r lambda/thumbnail/requirements.txt -t "$out" \
  --platform manylinux_2_28_x86_64 --implementation cp --python-version 3.13 --only-binary=:all:
cp lambda/thumbnail/handler.py "$out/"
find "$out" -name __pycache__ -type d -exec rm -rf {} +
