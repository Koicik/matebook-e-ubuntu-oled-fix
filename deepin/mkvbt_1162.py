#!/usr/bin/env python3
"""生成 hblank=1162 的 VBT（htotal 3722），消掉内核那条 expected 3723 / found 3722 的报错。

在 vbt_video.bin（已把 general_params bit5 清零 = 视频模式）的基础上改时序：
    dclk  381990   -> 双链路 pclk 190995，bitrate 1 145 970，target == bitrate -> ratio 100%
    hblank 1162    -> htotal 3722（偶数，与转码器实际存储值一致）
    vblank 110     -> vtotal 1710（保持原厂）
刷新率 = 381990000 / (3722 * 1710) = 60.018 Hz

用法：
    python3 mkvbt_1162.py [源VBT] [输出VBT]
默认：/lib/firmware/vbt_video.bin -> /lib/firmware/vbt_60h.bin
"""

import struct
import sys

SRC = sys.argv[1] if len(sys.argv) > 1 else "/lib/firmware/vbt_video.bin"
DST = sys.argv[2] if len(sys.argv) > 2 else "/lib/firmware/vbt_60h.bin"

DCLK, HACT, HBL, VACT, VBL, TBF, CK = 7936, 7940, 7942, 7948, 7950, 4262, 0x1A
CLK = 381990
HB = 1162

b = bytearray(open(SRC, "rb").read())

# general_params 的 bit5 必须是 0（视频模式）。若源文件已修正，这里只是核对。
gp = struct.unpack_from("<I", b, 4253)[0]
if gp & 0x20:
    struct.pack_into("<I", b, 4253, gp & ~0x20)
    print("general_params bit5 原为 1，已清零（命令模式 -> 视频模式）")

struct.pack_into("<I", b, DCLK, CLK)
struct.pack_into("<H", b, HBL, HB)
struct.pack_into("<H", b, VBL, 110)

pclk = CLK // 2                 # 双链路每口半速
bitrate = pclk * 24 // 4        # bpp 24 / 4 lane -> pclk * 6
struct.pack_into("<I", b, TBF, bitrate)   # target == bitrate -> ratio 100%

# BDB 校验和：0x1a 这一个字节要让**整个 VBT 文件**逐字节求和的低 8 位为 0。
# 注意不是只算头部 0x20 字节——按头部算会得到一个看似合理、但会被 i915 拒掉的值。
b[CK] = 0
b[CK] = (0x100 - (sum(b) & 0xFF)) & 0xFF

open(DST, "wb").write(bytes(b))

hactive = struct.unpack_from("<H", b, HACT)[0]
vactive = struct.unpack_from("<H", b, VACT)[0]
print(f"hactive={hactive} hblank={HB} htotal={hactive + HB}")
print(f"vactive={vactive} vblank=110 vtotal={vactive + 110}")
print(f"dclk={CLK} pclk={pclk} target_burst={bitrate} ratio=100%")
print(f"refresh={CLK / (hactive + HB) / (vactive + 110):.3f} Hz")
print(f"checksum byte=0x{b[CK]:02x}  whole-file sum={sum(b) & 0xFF}")
print(f"written: {DST}")
