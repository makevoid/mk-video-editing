#!/usr/bin/env python3
"""Cut artwork drawn on a flat key colour out to a clean RGBA PNG (Media::Python#chroma_key, rake image:key).

usage: chromakey.py IN.png OUT.png [--key ff00ff] [--lo 0.18] [--hi 0.42] [--trim]

For stills: generated or scanned art on a flat background (image models return soft, bloomed mattes when asked for
transparency; a flat opaque key colour keyed here comes out sharp). --key defaults to the median colour of the image
border. Alpha is the chroma distance to the key, normalised 0..1 between --lo and --hi; the key's contribution is then
removed from edge pixels (C = (P - (1-a)K) / a) and what remains of the key's hue is pulled to neutral, so white
petals, thin stems and hair do not keep a coloured fringe. --trim crops to the opaque bounding box.
Prints {"out", "width", "height", "key", "coverage"} as JSON.
"""
import argparse
import json

import numpy as np
from PIL import Image, ImageFilter

p = argparse.ArgumentParser()
p.add_argument("src")
p.add_argument("out")
p.add_argument("--key", default="")
p.add_argument("--lo", type=float, default=0.18)
p.add_argument("--hi", type=float, default=0.42)
p.add_argument("--trim", action="store_true")
a = p.parse_args()

img = np.asarray(Image.open(a.src).convert("RGB")).astype(np.float32) / 255.0
if a.key:
    key = np.array([int(a.key.lstrip("#")[i:i + 2], 16) for i in (0, 2, 4)], np.float32) / 255.0
else:
    b = max(2, min(img.shape[0], img.shape[1]) // 100)
    border = np.concatenate([img[:b].reshape(-1, 3), img[-b:].reshape(-1, 3), img[:, :b].reshape(-1, 3), img[:, -b:].reshape(-1, 3)])
    key = np.median(border, axis=0).astype(np.float32)
dist = np.linalg.norm(img - key, axis=2) / np.sqrt(3.0)
alpha = np.clip((dist - a.lo) / (a.hi - a.lo), 0, 1)
alpha = np.asarray(Image.fromarray((alpha * 255).astype(np.uint8)).filter(ImageFilter.GaussianBlur(0.6))).astype(np.float32) / 255.0
alpha = np.clip((alpha - 0.08) / 0.92, 0, 1)                       # choke the edge slightly
safe = np.maximum(alpha, 1e-3)[..., None]
rgb = np.clip((img - (1 - alpha[..., None]) * key) / safe, 0, 1)   # remove the key from partially covered pixels
# Spill: where the key's strong channels still exceed its weak ones (magenta: red and blue above green), clamp them.
hi_ch = [i for i in range(3) if key[i] > 0.5]
lo_ch = [i for i in range(3) if key[i] <= 0.5]
if hi_ch and lo_ch:
    ref = rgb[..., lo_ch].max(axis=2)
    spill = np.clip(np.minimum.reduce([rgb[..., i] for i in hi_ch]) - ref - 0.06, 0, 1)
    for i in hi_ch:
        rgb[..., i] -= spill * 0.9
out = Image.fromarray((np.dstack([rgb, alpha]) * 255).round().astype(np.uint8), "RGBA")
if a.trim:
    box = out.getchannel("A").point(lambda v: 255 if v > 8 else 0).getbbox()
    if box:
        out = out.crop(box)
out.save(a.out)
print(json.dumps({"out": a.out, "width": out.size[0], "height": out.size[1],
                  "key": "".join(f"{int(round(float(c) * 255)):02x}" for c in key),
                  "coverage": round(float((np.asarray(out.getchannel("A")) > 8).mean()), 4)}))
