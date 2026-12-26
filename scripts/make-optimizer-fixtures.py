#!/usr/bin/env python3
"""Regenerates NativeApp/Tests/Fixtures/Optimizer. Needs Pillow and NumPy; tests only use the output."""
import struct
import sys
from pathlib import Path

import numpy as np
from PIL import Image, ImageCms, ImageDraw, PngImagePlugin

out = Path(sys.argv[1] if len(sys.argv) > 1 else "NativeApp/Tests/Fixtures/Optimizer")
out.mkdir(parents=True, exist_ok=True)
srgb = ImageCms.ImageCmsProfile(ImageCms.createProfile("sRGB")).tobytes()


def wide_gamut():
    """The sRGB profile with Display P3 primaries and a neutral name."""
    data = bytearray(srgb)
    primaries = {b"rXYZ": (0.5151, 0.2412, -0.0011), b"gXYZ": (0.2920, 0.6922, 0.0419), b"bXYZ": (0.1571, 0.0666, 0.7841)}
    for index in range(struct.unpack(">I", data[128:132])[0]):
        tag, offset, size = struct.unpack(">4sII", data[132 + index * 12:144 + index * 12])
        if tag in primaries:
            struct.pack_into(">3i", data, offset + 8, *[round(v * 65536) for v in primaries[tag]])
        if tag == b"desc":
            body = bytes(data[offset:offset + size]).replace("sRGB".encode("utf-16-be"), "Wide".encode("utf-16-be")).replace(b"sRGB", b"Wide")
            data[offset:offset + size] = body
    data[84:100] = bytes(16)
    return bytes(data)


def photo(width, height):
    rng = np.random.default_rng(7)
    y, x = np.mgrid[0:height, 0:width]
    channels = [128 + 100 * np.sin(x / 37 + y / 91), 128 + 90 * np.sin(y / 29), 128 + 80 * np.cos((x + y) / 53)]
    return Image.fromarray((np.stack(channels, -1) + rng.normal(0, 5, (height, width, 3))).clip(0, 255).astype("uint8"))


def interface():
    image = Image.new("RGBA", (240, 160), (255, 255, 255, 0))
    draw = ImageDraw.Draw(image)
    for i in range(8):
        draw.rounded_rectangle((8 + i * 18, 6 + i * 12, 70 + i * 18, 40 + i * 12), 6, fill=(28 * i, 255 - 20 * i, 90, 255 if i % 3 else 128), outline=(0, 0, 0, 255), width=2)
    return image


exif = Image.Exif()
exif[0x0112] = 6
exif[0x010F] = "FixtureCam"
exif.get_ifd(0x8825)[1] = "N"
photo(320, 200).save(out / "rotated.jpg", quality=95, exif=exif, icc_profile=srgb)
photo(160, 120).save(out / "wide.jpg", quality=92, icc_profile=wide_gamut())

text = PngImagePlugin.PngInfo()
text.add_text("Comment", "FixtureNote " * 10)
interface().save(out / "interface.png", compress_level=1, pnginfo=text)
interface().convert("RGB").save(out / "wide.png", compress_level=1, pnginfo=text, icc_profile=wide_gamut())
turned = Image.Exif()
turned[0x0112] = 8
photo(60, 40).save(out / "rotated.png", compress_level=1, exif=turned)

frames = []
for i in range(6):
    frame = Image.new("RGB", (120, 80), (250, 250, 250))
    ImageDraw.Draw(frame).ellipse((5 + i * 12, 20, 45 + i * 12, 60), fill=(240, 90, 10 * i))
    frames.append(frame)
frames[0].save(out / "animated.png", save_all=True, append_images=frames[1:], duration=80, loop=0, compress_level=1)
noisy = [Image.blend(f, photo(120, 80), 0.4) for f in frames]
noisy[0].save(out / "animated.gif", save_all=True, append_images=noisy[1:], duration=80, loop=0, optimize=False)

(out / "drawing.svg").write_text("""<?xml version="1.0" encoding="UTF-8" standalone="no"?>
<!-- FixtureNote -->
<svg xmlns:inkscape="http://www.inkscape.org/namespaces/inkscape" xmlns="http://www.w3.org/2000/svg" width="100" height="100" viewBox="0 0 100 100" inkscape:version="1.0">
  <title>Logo</title>
  <g inkscape:label="Layer 1" fill="#ff0000">
    <rect x="10.000000" y="10.000000" width="30.123456789" height="30"/>
    <path d="M 50.000 50.000 L 60.000 50.000 L 60.000 60.000 Z"/>
  </g>
  <text x="5" y="95">H\u00e9llo</text>
</svg>
""", encoding="utf-8")
for path in sorted(out.iterdir()):
    print(path.name, path.stat().st_size)
