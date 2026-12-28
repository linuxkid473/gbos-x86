#!/bin/sh
# Download ONNX Runtime (Android x86_64) and MIT/Apache-2.0 face models for gbos_face.
set -eu
OUT=${OUT:-"$(dirname "$0")/../build/face_models"}
mkdir -p "$OUT"

ORT_VER="1.20.0"
ORT_URL="https://repo1.maven.org/maven2/com/microsoft/onnxruntime/onnxruntime-android/${ORT_VER}/onnxruntime-android-${ORT_VER}.aar"
YUNET_URL="https://github.com/opencv/opencv_zoo/raw/main/models/face_detection_yunet/face_detection_yunet_2023mar.onnx"
SFACE_URL="https://github.com/opencv/opencv_zoo/raw/main/models/face_recognition_sface/face_recognition_sface_2021dec_int8.onnx"
OCEC_URL="https://github.com/PINTO0309/OCEC/releases/download/onnx/ocec_s.onnx"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

if [ ! -s "$OUT/libonnxruntime.so" ] || [ ! -s "$OUT/onnxruntime_c_api.h" ]; then
  echo "Downloading ONNX Runtime Android ${ORT_VER}..."
  curl -fL "$ORT_URL" -o "$TMP/ort.aar"
  unzip -qo "$TMP/ort.aar" "jni/x86_64/libonnxruntime.so" "headers/onnxruntime_c_api.h" -d "$TMP"
  mv "$TMP/jni/x86_64/libonnxruntime.so" "$OUT/libonnxruntime.so"
  mv "$TMP/headers/onnxruntime_c_api.h" "$OUT/onnxruntime_c_api.h"
fi

[ -s "$OUT/face_detection_yunet_2023mar.onnx" ] || {
  echo "Downloading YuNet..."
  curl -fL "$YUNET_URL" -o "$OUT/face_detection_yunet_2023mar.onnx"
}

[ -s "$OUT/face_recognition_sface_2021dec_int8.onnx" ] || {
  echo "Downloading SFace INT8..."
  curl -fL "$SFACE_URL" -o "$OUT/face_recognition_sface_2021dec_int8.onnx"
}

[ -s "$OUT/ocec_s.onnx" ] || {
  echo "Downloading OCEC-S..."
  curl -fL "$OCEC_URL" -o "$OUT/ocec_s.onnx"
}

ls -lh "$OUT"
