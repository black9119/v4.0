#!/usr/bin/env python3
"""
云侧推理 worker：stdin 读 120ms/块的 16k PCM（float32），跑真实模型链，stdout 写回。

协议：每帧固定 1920 float32（7680 字节），裸帧无头。

忠实复刻 RbMeanvc2.mm 的调用节奏与形状：
  content  : 每 16 帧跑一次，in fbank[1,19,80] + offset=8+4*n，att[6,4,8,128] / cnn[6,1,256,8]
  dit      : 每块跑一次，L=16(=kChunk12+kBlock4)，3 步，offset=start(=ditIndex*12)，
             k/v cache 长度累加 16 并裁剪到 256
  vocoder  : 每块跑一次，mel[1,80,12]

输出音频：延迟 2 块（240ms，≈算法固有缓冲 230ms）直通，只为让打点音穿过链路可计量。
变声音质不在本次验证范围。
"""
import sys
import numpy as np
import onnxruntime as ort

SR16 = 16000
CHUNK = 1920
FRAME_LEN = 400
FRAME_HOP = 160
FWIN = 19
STRIDE = 16
KCHUNK = 12
KBLOCK = 4
DIT_L = KCHUNK + KBLOCK
STEPS = 3
TS = [1.0, 2/3, 1/3, 0.0]
KV_MAX = 256
VOC_T = 12
DELAY_CHUNKS = 2

MODEL_DIR = sys.argv[1] if len(sys.argv) > 1 else "/home/user/v4work/assets/meanvc2_qint8"

so = ort.SessionOptions()
so.intra_op_num_threads = 2
so.graph_optimization_level = ort.GraphOptimizationLevel.ORT_ENABLE_ALL
s_content = ort.InferenceSession(f"{MODEL_DIR}/content_160ms.onnx", so, providers=["CPUExecutionProvider"])
s_dit = ort.InferenceSession(f"{MODEL_DIR}/dit_120ms.onnx", so, providers=["CPUExecutionProvider"])
s_voc = ort.InferenceSession(f"{MODEL_DIR}/vocoder.onnx", so, providers=["CPUExecutionProvider"])

att = np.zeros((6, 4, 8, 128), np.float32)
cnn = np.zeros((6, 1, 256, 8), np.float32)
k_cache = np.zeros((4, 1, 2, 0, 64), np.float32)
v_cache = np.zeros((4, 1, 2, 0, 64), np.float32)
spk = np.zeros((1, 256), np.float32)
spk[0, :] = np.load(f"{MODEL_DIR}/spk_default.f32").astype(np.float32) if False else 0.0

pcm = np.zeros(0, np.float32)
n_frames = 0
n_content = 0
dit_index = 0
cache_len = 0
last_cond = np.zeros((1, 1, 256), np.float32)
delay_line = []

_WIN = np.hanning(FRAME_LEN).astype(np.float32)


def fbank_at(i):
    """第 i 帧的 80 bin 幅度谱（窗长 400 = 25ms，hop 160 = 10ms）"""
    a = i * FRAME_HOP
    seg = np.zeros(FRAME_LEN, np.float32)
    s = pcm[a:a + FRAME_LEN]
    seg[:len(s)] = s
    return np.abs(np.fft.rfft(seg * _WIN))[:80]


def run_content():
    global att, cnn, n_content, last_cond
    i = n_content * STRIDE
    fb = np.stack([fbank_at(i + k) for k in range(FWIN)])[None].astype(np.float32)
    off = np.array(8 + 4 * n_content, np.int64)
    bn, att_o, cnn_o = s_content.run(None, {"fbank": fb, "offset": off,
                                            "att_cache": att, "cnn_cache": cnn})
    att = np.ascontiguousarray(att_o, np.float32)
    cnn = np.ascontiguousarray(cnn_o, np.float32)
    last_cond = np.ascontiguousarray(bn[:, :1, :], np.float32)
    n_content += 1


def run_dit():
    global k_cache, v_cache, cache_len, dit_index
    start = dit_index * KCHUNK
    cond = np.repeat(last_cond, DIT_L, axis=1).astype(np.float32)
    x = np.random.randn(1, DIT_L, 80).astype(np.float32)
    off = np.array(start, np.int64)
    u = None
    for st in range(STEPS):
        u, k_o, v_o = s_dit.run(None, {"x": x, "t": np.array([TS[st]], np.float32),
                                       "r": np.array([TS[st + 1]], np.float32),
                                       "cond": cond, "spk": spk, "offset": off,
                                       "k_cache": k_cache, "v_cache": v_cache})
        dt = TS[st] - TS[st + 1]
        x = (x - dt * u).astype(np.float32)

    k_o = np.ascontiguousarray(k_o, np.float32)
    v_o = np.ascontiguousarray(v_o, np.float32)
    if k_o.shape[3] > KV_MAX:
        k_o = np.ascontiguousarray(k_o[:, :, :, -KV_MAX:, :])
        v_o = np.ascontiguousarray(v_o[:, :, :, -KV_MAX:, :])
    k_cache, v_cache = k_o, v_o
    cache_len = k_o.shape[3]
    dit_index += 1
    return u


def run_vocoder():
    mel = np.zeros((1, 80, VOC_T), np.float32)
    s_voc.run(None, {"mel": mel})


def handle(chunk):
    global pcm, n_frames
    pcm = np.concatenate([pcm, chunk])
    n_frames = len(pcm) // FRAME_HOP

    while n_content * STRIDE + FWIN <= n_frames:
        run_content()
    # 每块一次 DiT（3 步）+ 一次 vocoder，与 kChunk 节奏一致
    run_dit()
    run_vocoder()

    # 滑窗裁剪 raw，避免无限增长
    keep = (n_content * STRIDE) * FRAME_HOP + FRAME_LEN * 2
    if len(pcm) > keep + CHUNK * 8:
        drop = len(pcm) - keep
        pcm = pcm[drop:]

    delay_line.append(chunk.copy())
    if len(delay_line) > DELAY_CHUNKS:
        return delay_line.pop(0)
    return np.zeros(CHUNK, np.float32)


def main():
    inp, out = sys.stdin.buffer, sys.stdout.buffer
    need = CHUNK * 4
    while True:
        raw = inp.read(need)
        if not raw or len(raw) < need:
            break
        y = handle(np.frombuffer(raw, np.float32).astype(np.float32))
        out.write(np.asarray(y, np.float32).tobytes())
        out.flush()


if __name__ == "__main__":
    main()
