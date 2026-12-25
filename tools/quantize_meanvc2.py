#!/usr/bin/env python3
"""MeanVC2 保守 int8 量化：只对 content + diT 做动态量化，vocoder 保持 fp32。

- content_160ms.onnx / dit_120ms.onnx  →  QInt8 权重（每通道，激活运行时量化）
- vocoder.onnx                         →  不动（波形生成对量化最敏感，保音质）
- spk_*.f32 声纹                        →  不动（本身就是 int8 embedding）
"""
import os
import shutil
import sys
from onnxruntime.quantization import quantize_dynamic, QuantType

SRC = "/home/user/v4work/assets/meanvc2"
DST = "/home/user/v4work/assets/meanvc2_qint8"

QUANT = ["content_160ms.onnx", "dit_120ms.onnx"]
KEEP = ["vocoder.onnx"]  # fp32 原样拷贝


def main():
    os.makedirs(DST, exist_ok=True)
    for name in QUANT:
        src = os.path.join(SRC, name)
        dst = os.path.join(DST, name)
        if not os.path.exists(src):
            print(f"[skip] 找不到 {src}", file=sys.stderr)
            continue
        sz0 = os.path.getsize(src)
        print(f"[quant] {name}  {sz0/1e6:.1f}MB -> ...", flush=True)
        quantize_dynamic(
            model_input=src,
            model_output=dst,
            weight_type=QuantType.QInt8,
            per_channel=True,
            reduce_range=False,
        )
        sz1 = os.path.getsize(dst)
        print(f"        -> {sz1/1e6:.1f}MB  ({(1-sz1/sz0)*100:.0f}% 缩小)", flush=True)

    for name in KEEP:
        src = os.path.join(SRC, name)
        dst = os.path.join(DST, name)
        shutil.copy2(src, dst)
        print(f"[copy] {name}  {os.path.getsize(dst)/1e6:.1f}MB (fp32 原样)", flush=True)

    # 声纹全部拷贝
    n_spk = 0
    for f in sorted(os.listdir(SRC)):
        if f.startswith("spk_") and f.endswith(".f32"):
            shutil.copy2(os.path.join(SRC, f), os.path.join(DST, f))
            n_spk += 1
    print(f"[copy] spk_*.f32 x{n_spk}", flush=True)
    print(f"\n量化完成 -> {DST}", flush=True)


if __name__ == "__main__":
    main()
