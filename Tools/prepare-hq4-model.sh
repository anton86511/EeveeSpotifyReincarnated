#!/usr/bin/env bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "Usage: bash Tools/prepare-hq4-model.sh OUTPUT_DIRECTORY" >&2
  exit 2
fi

script_dir="$(cd "$(dirname "$0")" && pwd)"
mkdir -p "$1"
output="$(cd "$1" && pwd)"
if [[ -e "$output/InstHQ4.mlpackage" || -e "$output/InstHQ4.mlmodelc" ]]; then
  echo "Choose a directory without an existing InstHQ4 model." >&2
  exit 2
fi

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
url="https://github.com/TRvlvr/model_repo/releases/download/all_public_uvr_models/UVR-MDX-NET-Inst_HQ_4.onnx"
curl --fail --location --retry 3 --proto '=https' --proto-redir '=https' "$url" --output "$work/InstHQ4.onnx"
printf '%s  %s\n' 3c4b5b9b05090fdf238f38ba5046813982d50e2a652e9cb3324ea79720c3c9c8 "$work/InstHQ4.onnx" | shasum -a 256 -c
"${HQ4_PYTHON:-python3.12}" -m venv "$work/venv"
python="$work/venv/bin/python"
"$python" -m pip install 'torch==2.9.1' 'torchvision==0.24.1' 'coremltools==9.0' \
  'onnx2torch==1.5.15' 'onnx==1.23.2' 'onnxruntime==1.24.2' 'numpy<2.3'
"$python" "$script_dir/prepare-hq4-model.py" "$work/InstHQ4.onnx" "$work/InstHQ4.mlpackage" --bins 2560
xcrun --sdk iphoneos coremlcompiler compile "$work/InstHQ4.mlpackage" "$work"
test -d "$work/InstHQ4.mlmodelc"
mv "$work/InstHQ4.mlpackage" "$work/InstHQ4.mlmodelc" "$output/"
