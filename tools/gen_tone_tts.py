#!/usr/bin/env python3
"""生成三个电信提示音（中英双语），输出 /tmp/tts_*.mp3。

关机 / 正忙 / 无法接通，中文用晓晓女声，英文用 Aria 女声。
之后用 ffmpeg 拼接中文 + 0.6s 静音 + 英文，转 24kHz 16bit mono WAV。
"""
import asyncio
import edge_tts

ZH = "zh-CN-XiaoxiaoNeural"
EN = "en-US-AriaNeural"

ITEMS = [
    ("power_off",
     "对不起，您拨打的电话已关机，请稍后再拨。",
     "Sorry! The number you dialed is powered off. Please dial again later."),
    ("in_call",
     "对不起，您拨打的电话正在通话中，请稍后再拨。",
     "Sorry! The number you are calling is busy. Please dial again later."),
    ("unreachable",
     "对不起，您拨打的电话暂时无法接通，请稍后再拨。",
     "Sorry! The number you dialed cannot be connected for the moment. "
     "Please dial again later."),
]


async def main():
    for name, zh, en in ITEMS:
        await edge_tts.Communicate(zh, ZH).save(f"/tmp/tts_{name}_zh.mp3")
        await edge_tts.Communicate(en, EN).save(f"/tmp/tts_{name}_en.mp3")
        print("TTS done:", name)


if __name__ == "__main__":
    asyncio.run(main())
