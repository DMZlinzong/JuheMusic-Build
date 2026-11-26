#!/usr/bin/env python3
"""生成占位 App 图标（纯色 PNG，无需任何图片库）。

图标只是占位：纯色背景 + 中央白圆，提醒替换成正式图标。
正式图标做法见 ../README.md §换正式 App 图标。
"""
import json
import os
import struct
import sys
import zlib

# 用法：python3 gen_icons.py [工程根目录]，默认 ~/workspace/ios-app。
# CI 里传 $GITHUB_WORKSPACE/ios 即可。
BASE = (
    sys.argv[1]
    if len(sys.argv) > 1
    else os.path.expanduser("~/workspace/ios-app")
)
OUT = os.path.join(
    BASE, "JuheMusic-iOS/Resources/Assets.xcassets/AppIcon.appiconset"
)
# 与 AccentColor.colorset 一致的品牌色
BG = (96, 87, 242)  # RGB
FG = (255, 255, 255)


def png_bytes(size):
    """size x size 的 RGBA PNG：品牌色底 + 中央白圆。"""
    raw = bytearray()
    cx = cy = size / 2.0
    r = size * 0.30
    for y in range(size):
        raw.append(0)  # filter: None
        for x in range(size):
            dx, dy = x + 0.5 - cx, y + 0.5 - cy
            if dx * dx + dy * dy <= r * r:
                raw.extend((FG[0], FG[1], FG[2], 255))
            else:
                raw.extend((BG[0], BG[1], BG[2], 255))
    data = zlib.compress(bytes(raw), level=6)

    def chunk(kind, payload):
        c = struct.pack(">I", len(payload)) + kind + payload
        return c + struct.pack(">I", zlib.crc32(kind + payload) & 0xFFFFFFFF)

    ihdr = struct.pack(">IIBBBBB", size, size, 8, 6, 0, 0, 0)
    return (
        b"\x89PNG\r\n\x1a\n"
        + chunk(b"IHDR", ihdr)
        + chunk(b"IDAT", data)
        + chunk(b"IEND", b"")
    )


# (idiom, size, scale, filename)
SPECS = [
    ("iphone", "20x20", "2x", "icon-40.png"),
    ("iphone", "20x20", "3x", "icon-60.png"),
    ("iphone", "29x29", "2x", "icon-58.png"),
    ("iphone", "29x29", "3x", "icon-87.png"),
    ("iphone", "40x40", "2x", "icon-80.png"),
    ("iphone", "40x40", "3x", "icon-120.png"),
    ("iphone", "60x60", "2x", "icon-120.png"),
    ("iphone", "60x60", "3x", "icon-180.png"),
    ("ipad", "20x20", "1x", "icon-20.png"),
    ("ipad", "20x20", "2x", "icon-40.png"),
    ("ipad", "29x29", "1x", "icon-29.png"),
    ("ipad", "29x29", "2x", "icon-58.png"),
    ("ipad", "40x40", "1x", "icon-40.png"),
    ("ipad", "40x40", "2x", "icon-80.png"),
    ("ipad", "76x76", "1x", "icon-76.png"),
    ("ipad", "76x76", "2x", "icon-152.png"),
    ("ipad", "83.5x83.5", "2x", "icon-167.png"),
    ("ios-marketing", "1024x1024", "1x", "icon-1024.png"),
]


def main():
    os.makedirs(OUT, exist_ok=True)
    done = {}
    for idiom, size, scale, filename in SPECS:
        px = int(float(size.split("x")[0]) * (int(scale[0]) if scale != "1x" else 1))
        if filename not in done:
            with open(os.path.join(OUT, filename), "wb") as f:
                f.write(png_bytes(px))
            done[filename] = px
    contents = {
        "images": [
            {"filename": fn, "idiom": idiom, "scale": scale, "size": size}
            for idiom, size, scale, fn in SPECS
        ],
        "info": {"author": "xcode", "version": 1},
    }
    with open(os.path.join(OUT, "Contents.json"), "w") as f:
        json.dump(contents, f, indent=2)
    print(f"icons: {len(done)} files -> {OUT}")


if __name__ == "__main__":
    main()
