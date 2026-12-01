#!/usr/bin/env python3
"""Checks the screenshots of sphere_linux_run.sh: the view of renderer C on Linux turns as a sphere seen from its centre
does, not as a flat picture slides (IMMUCH360-NOTE.md of media_kit_video, patch 19).

- directions.mkv, whose colour is its own direction (red the longitude, green the latitude): in every screenshot each
  pixel of the video shows the direction the view printed by the app looks at there, for a pinhole camera at the
  centre of the sphere (the pass's own formula, common/renderer/projection_shaders.h); the best flat model (longitude
  a linear function of the column, latitude of the row) is far worse, since the rows of a view are curves of the frame.
- lakeside.mp4 (a CC0 panorama): each screenshot after a turn is the previous one warped by the sphere's rotation, much
  closer than the previous one slid by the best uniform shift.

Writes report.json and a contact sheet per clip (contact-<clip>.png) into the folder, and fails when a check fails.
Usage: sphere_linux_check.py <folder of sphere_linux_run.sh>
"""

import json
import math
import re
import sys
from pathlib import Path

import numpy as np
from PIL import Image, ImageDraw

LINE = re.compile(r"^(\S+) (\S+) view \[(.*)\] area \[(.*)\] window \[(.*)\]$")


def parse(folder):
    shots = []
    for line in (folder / "shots.txt").read_text().splitlines():
        match = LINE.match(line.strip())
        if not match:
            continue
        clip, file, view, area, window = match.groups()
        numbers = re.findall(r"-?\d+(?:\.\d+)?", view)
        yaw, pitch, fov = (float(n) for n in numbers) if len(numbers) == 3 else (0.0, 0.0, 90.0)
        ax, ay, aw, ah = (int(n) for n in area.split())
        geometry = dict(re.findall(r"(\w+)=(\d+)", window))
        x, y = int(geometry["X"]), int(geometry["Y"])
        image = np.asarray(Image.open(folder / file).convert("RGB")).astype(np.float64)
        crop = image[y + ay:y + ay + ah, x + ax:x + ax + aw]
        shots.append({"clip": clip, "file": file, "view": (yaw, pitch, fov), "crop": crop})
    return shots


def rotation(yaw, pitch):
    """Rows of Ry(yaw) Rx(pitch), projection_view.h's YawPitchRows"""
    y, p = math.radians(yaw), math.radians(max(-90.0, min(90.0, pitch)))
    cy, sy, cp, sp = math.cos(y), math.sin(y), math.cos(p), math.sin(p)
    return np.array([[cy, -sy * sp, sy * cp], [0.0, cp, sp], [-sy, -cy * sp, cy * cp]])


def directions(view, width, height):
    """The unit direction each output pixel shows, the first row the top of the view"""
    yaw, pitch, fov = view
    half = math.tan(math.radians(fov) / 2)
    aspect = width / height
    tx = (np.arange(width) + 0.5) / width
    ty = (np.arange(height) + 0.5) / height
    rx = -half * aspect + 2 * half * aspect * tx
    ry = half - 2 * half * ty
    ray = np.stack(np.broadcast_arrays(rx[None, :], ry[:, None], np.ones((height, 1))), axis=-1)
    d = ray @ rotation(yaw, pitch).T
    return d / np.linalg.norm(d, axis=-1, keepdims=True)


def lon_lat(d):
    return np.degrees(np.arctan2(d[..., 0], d[..., 2])), np.degrees(np.arcsin(np.clip(d[..., 1], -1, 1)))


def wrap(degrees):
    return (degrees + 180.0) % 360.0 - 180.0


def check_directions(shot):
    crop = shot["crop"]
    height, width, _ = crop.shape
    seen_lon = (crop[..., 0] / 255.0 - 0.5) * 360.0
    seen_lat = (crop[..., 1] / 255.0 - 0.5) * 180.0
    lon, lat = lon_lat(directions(shot["view"], width, height))
    # Away from the seam behind (the frame's last and first columns blend there) and the poles
    mask = (np.abs(lon) < 170) & (np.abs(lat) < 80) & (np.abs(seen_lon) < 170)
    error = np.maximum(np.abs(wrap(seen_lon - lon)) * np.cos(np.radians(lat)), np.abs(seen_lat - lat))[mask]
    # The best flat model: the longitude linear in the column, the latitude linear in the row
    rows, columns = np.mgrid[0:height, 0:width]
    flat_lon = np.polyval(np.polyfit(columns[mask], seen_lon[mask], 1), columns)
    flat_lat = np.polyval(np.polyfit(rows[mask], seen_lat[mask], 1), rows)
    flat = np.maximum(np.abs(wrap(seen_lon - flat_lon)) * np.cos(np.radians(seen_lat)), np.abs(seen_lat - flat_lat))[mask]
    # The middle of the picture, a 9 x 9 patch
    patch = (slice(height // 2 - 4, height // 2 + 5), slice(width // 2 - 4, width // 2 + 5))
    centre_lon = float(np.median(seen_lon[patch]))
    centre_lat = float(np.median(seen_lat[patch]))
    result = {
        "file": shot["file"],
        "view": shot["view"],
        "pixels": int(mask.sum()),
        "sphere_mean_deg": round(float(error.mean()), 3),
        "sphere_p95_deg": round(float(np.percentile(error, 95)), 3),
        "flat_mean_deg": round(float(flat.mean()), 3),
        "flat_p95_deg": round(float(np.percentile(flat, 95)), 3),
        "centre_seen": [round(centre_lon, 2), round(centre_lat, 2)],
    }
    yaw, pitch, _ = shot["view"]
    result["ok"] = bool(
        mask.sum() > 0.5 * width * height
        and result["sphere_mean_deg"] < 1.5
        and result["sphere_p95_deg"] < 3.0
        and result["flat_mean_deg"] > 3 * result["sphere_mean_deg"]
        and abs(wrap(centre_lon - yaw)) < 2.0
        and abs(centre_lat - pitch) < 2.0
    )
    return result


def sample(image, x, y):
    """Bilinear samples of image at the float pixel positions x, y (inside)"""
    x0 = np.floor(x).astype(int)
    y0 = np.floor(y).astype(int)
    fx = (x - x0)[..., None]
    fy = (y - y0)[..., None]
    a = image[y0, x0]
    b = image[y0, x0 + 1]
    c = image[y0 + 1, x0]
    d = image[y0 + 1, x0 + 1]
    return (a * (1 - fx) + b * fx) * (1 - fy) + (c * (1 - fx) + d * fx) * fy


def check_pair(before, after):
    """The screenshot after a turn against the one before, warped by the sphere's rotation and slid flat"""
    a, b = before["crop"], after["crop"]
    height, width, _ = b.shape
    # Where each pixel of the later view is in the earlier one
    d = directions(after["view"], width, height)
    v = d @ rotation(*before["view"][:2])
    yaw, pitch, fov = before["view"]
    half = math.tan(math.radians(fov) / 2)
    aspect = a.shape[1] / a.shape[0]
    with np.errstate(divide="ignore", invalid="ignore"):
        tx = (v[..., 0] / v[..., 2] + half * aspect) / (2 * half * aspect)
        ty = (half - v[..., 1] / v[..., 2]) / (2 * half)
    x = tx * a.shape[1] - 0.5
    y = ty * a.shape[0] - 0.5
    inside = (v[..., 2] > 0) & (x >= 0) & (y >= 0) & (x < a.shape[1] - 1) & (y < a.shape[0] - 1)
    if inside.sum() < 0.05 * width * height:
        return None
    warped = sample(a, np.where(inside, x, 0), np.where(inside, y, 0))
    sphere = float(np.abs(warped - b)[inside].mean())
    # The best uniform shift of the earlier picture: every shift on pictures 8 times smaller, then the pixels around
    # the best one at full size; a shift must keep in common at least a quarter of what the warp keeps
    def shift_diff(first, second, sx, sy, stride):
        h, w = second.shape[:2]
        x0, x1 = max(0, sx), min(w, w + sx)
        y0, y1 = max(0, sy), min(h, h + sy)
        if (x1 - x0) * (y1 - y0) < 0.25 * inside.mean() * w * h:
            return None
        return float(np.abs(first[y0 - sy:y1 - sy:stride, x0 - sx:x1 - sx:stride] - second[y0:y1:stride, x0:x1:stride]).mean())

    factor = 8
    small_a = a[: height // factor * factor, : width // factor * factor].reshape(
        height // factor, factor, width // factor, factor, 3).mean(axis=(1, 3))
    small_b = b[: height // factor * factor, : width // factor * factor].reshape(
        height // factor, factor, width // factor, factor, 3).mean(axis=(1, 3))
    best = None
    for sy in range(-small_b.shape[0] + 1, small_b.shape[0]):
        for sx in range(-small_b.shape[1] + 1, small_b.shape[1]):
            diff = shift_diff(small_a, small_b, sx, sy, 1)
            if diff is not None and (best is None or diff < best[0]):
                best = (diff, sx * factor, sy * factor)
    if best is not None:
        coarse = best
        best = None
        for sy in range(coarse[2] - factor, coarse[2] + factor + 1):
            for sx in range(coarse[1] - factor, coarse[1] + factor + 1):
                diff = shift_diff(a, b, sx, sy, 2)
                if diff is not None and (best is None or diff < best[0]):
                    best = (diff, sx, sy)
    result = {
        "from": before["file"],
        "to": after["file"],
        "views": [before["view"], after["view"]],
        "overlap": round(float(inside.mean()), 3),
        "sphere_warp_mean_diff": round(sphere, 2),
        "best_shift_mean_diff": round(best[0], 2) if best else None,
        "best_shift": best[1:] if best else None,
    }
    result["ok"] = bool(sphere < 12 and (best is None or sphere < 0.7 * best[0]))
    return result


def contact_sheet(shots, path):
    thumbs = []
    for shot in shots:
        image = Image.fromarray(shot["crop"].astype(np.uint8))
        image.thumbnail((640, 360))
        thumbs.append((image, "%s  yaw %.0f pitch %.1f fov %.0f" % ((shot["file"],) + tuple(shot["view"]))))
    columns = 2
    rows = (len(thumbs) + columns - 1) // columns
    sheet = Image.new("RGB", (columns * 650, rows * 390), (20, 20, 20))
    draw = ImageDraw.Draw(sheet)
    for index, (image, caption) in enumerate(thumbs):
        x, y = (index % columns) * 650 + 5, (index // columns) * 390 + 5
        sheet.paste(image, (x, y + 20))
        draw.text((x, y + 4), caption, fill=(255, 255, 255))
    sheet.save(path)


def main():
    folder = Path(sys.argv[1])
    shots = parse(folder)
    report = {"directions": [], "lakeside": []}
    ok = True
    for clip in ("directions", "lakeside"):
        clip_shots = [shot for shot in shots if shot["clip"] == clip]
        if len(clip_shots) < 5:
            print(f"FAIL {clip}: {len(clip_shots)} screenshots, 5 expected")
            ok = False
            continue
        contact_sheet(clip_shots, folder / f"contact-{clip}.png")
        if clip == "directions":
            for shot in clip_shots:
                result = check_directions(shot)
                report[clip].append(result)
                ok = ok and result["ok"]
                print(("ok  " if result["ok"] else "FAIL"), json.dumps(result))
        else:
            for before, after in zip(clip_shots, clip_shots[1:]):
                result = check_pair(before, after)
                if result is None:
                    print(f"skip {before['file']} -> {after['file']}: too little in common")
                    continue
                report[clip].append(result)
                ok = ok and result["ok"]
                print(("ok  " if result["ok"] else "FAIL"), json.dumps(result))
            if not report[clip]:
                ok = False
    views = [shot["view"] for shot in shots if shot["clip"] == "directions"]
    report["views"] = views
    report["ok"] = ok
    (folder / "report.json").write_text(json.dumps(report, indent=2))
    print("all checks passed" if ok else "checks failed")
    sys.exit(0 if ok else 1)


if __name__ == "__main__":
    main()
