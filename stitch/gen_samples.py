#!/usr/bin/env python3
"""Deterministic offline scroll-frame samples for the Blood stitch core.

Container BST1: magic, u32le width/height/frame_count/flags/ignore_right_px,
i32le hint per frame (shift from previous frame, -1 = unknown), then RGBA8
frames, row-major, top-down. Truth JSON sits next to each .bin.
"""
import hashlib, json, os, struct, sys

OUT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "samples")


def row_bytes(w, kind, y):
    """One RGBA row. kind: 'page' rows are unique per y unless y in a band."""
    px = bytearray(w * 4)
    if kind == "blank":
        for i in range(w):
            px[i * 4:i * 4 + 4] = b"\xff\xff\xff\xff"
        return bytes(px)
    if kind == "top":
        base = (32, 48, 96)
    elif kind == "bottom":
        base = (24, 72, 56)
    else:
        base = (200 + (y * 37) % 40, 205 + (y * 91) % 35, 210 + (y * 53) % 30)
    for i in range(w):
        px[i * 4:i * 4 + 4] = bytes((base[0], base[1], base[2], 255))
    # index blocks: encode y in binary, 18 blocks of 8px starting x=8
    for b in range(18):
        if (y >> b) & 1:
            for x in range(8 + b * 10, 8 + b * 10 + 8):
                if x < w:
                    px[x * 4:x * 4 + 4] = b"\x10\x10\x10\xff"
    # text-like bars, pseudo-random from y
    s = (y * 2654435761) & 0xFFFFFFFF
    x = 200
    while x < w - 60:
        s = (s * 1103515245 + 12345) & 0xFFFFFFFF
        ln = 20 + s % 90
        if y % 3 != 2:  # every third row is a gap row, still unique via blocks
            for xx in range(x, min(x + ln, w - 20)):
                px[xx * 4:xx * 4 + 4] = b"\x50\x50\x60\xff"
        x += ln + 18
    return bytes(px)


def line_row_bytes(w, y, cache):
    """Text-like page row: 24px lines, glyph runs per line, vertical
    profile (gap/ascender/body/descender). Unlike row_bytes, adjacent
    rows are correlated, so sub-pixel phase blending behaves like a
    re-rasterized browser frame instead of destroying every row."""
    line, ly = y // 24, y % 24
    if line not in cache:
        import random
        rng = random.Random(1000 + line)
        runs, x = [], 40
        while x < w - 80:
            ln = rng.randint(18, 110)
            runs.append((x, min(x + ln, w - 40)))
            x += ln + rng.randint(10, 28)
        cache[line] = (runs, rng.choice([245, 245, 245, 238, 250]))
    runs, bg = cache[line]
    px = bytearray(bytes((bg, bg, bg, 255)) * w)
    if 6 <= ly <= 21:
        density = {6: 0.35, 7: 0.6, 8: 0.85, 9: 0.95}.get(ly, 1.0)
        if ly >= 20:
            density = 0.3
        for x0, x1 in runs:
            for x in range(x0, x1):
                hh = ((line * 2654435761) ^ (x * 40503)) & 0xFFFFFFFF
                if (hh % 100) / 100.0 < density * 0.75:
                    v = 40 + (hh >> 8) % 50
                    px[x * 4:x * 4 + 4] = bytes((v, v, v + 8, 255))
    return bytes(px)


def build_case(name, w, h, top, bottom, shifts, hints=True, ignore_right=0,
               band=None, blank=None, scrollbar=False, anim=False, clock=False,
               clean=True, style="rows", phases=None, noise=0,
               hover_bands=None, manual=False, pixel_tol=0):
    ch = h - top - bottom
    offsets = [0]
    for s in shifts:
        offsets.append(offsets[-1] + s)
    page_h = offsets[-1] + ch

    line_cache = {}

    def page_row(y):
        if style == "lines":
            return line_row_bytes(w, y, line_cache)
        if blank and blank[0] <= y < blank[1]:
            return row_bytes(w, "blank", 0)
        if band and band[0] <= y < band[1]:
            return row_bytes(w, "page", y % band[2])
        return row_bytes(w, "page", y)

    frames = []
    for fi, off in enumerate(offsets):
        rows = []
        for r in range(top):
            row = bytearray(row_bytes(w, "top", r))
            if clock and r >= top - 12:  # changing clock digits in top bar
                for x in range(w - 90, w - 90 + (fi % 3) * 6 + 6):
                    row[x * 4:x * 4 + 4] = b"\xff\xff\x00\xff"
            rows.append(bytes(row))
        for r in range(ch):
            row = bytearray(page_row(off + r))
            if phases and phases[fi]:
                p = phases[fi]
                nxt = page_row(off + r + 1)
                for i in range(w * 4):
                    if i % 4 != 3:
                        row[i] = int(row[i] * (1 - p) + nxt[i] * p)
            if hover_bands and hover_bands[fi] and hover_bands[fi][0] <= r < hover_bands[fi][1]:
                for x in range(60, min(520, w)):
                    row[x * 4] = min(255, int(row[x * 4] * 0.82) + 28)
                    row[x * 4 + 1] = min(255, int(row[x * 4 + 1] * 0.82) + 34)
                    row[x * 4 + 2] = min(255, int(row[x * 4 + 2] * 0.82) + 48)
            if noise:
                for x in range(w):
                    n = ((fi * 10000019 + r * 1009 + x * 9176) * 2654435761 & 0xFFFFFFFF) % (2 * noise + 1) - noise
                    for c in range(3):
                        row[x * 4 + c] = max(0, min(255, row[x * 4 + c] + n))
            if anim and 20 <= r < 44:  # floating widget, changes every frame
                c = bytes(((fi * 67) % 256, (fi * 131) % 256, 200, 255))
                for x in range(w - 120, w - 80):
                    row[x * 4:x * 4 + 4] = c
            rows.append(bytes(row))
        for r in range(bottom):
            rows.append(row_bytes(w, "bottom", r))
        if scrollbar:  # right 12px track + thumb moving with offset
            thumb_h = max(30, ch * ch // max(page_h, 1))
            thumb_y = top + (ch - thumb_h) * off // max(page_h - ch, 1)
            for r in range(h):
                row = bytearray(rows[r])
                col = b"\x90\x90\x90\xff" if thumb_y <= r < thumb_y + thumb_h else b"\xd8\xd8\xd8\xff"
                for x in range(w - 12, w):
                    row[x * 4:x * 4 + 4] = col
                rows[r] = bytes(row)
        frames.append(b"".join(rows))

    hw = max(offsets)
    if manual:
        # Rollback/small-step semantics: output is the page slice up to
        # the high-water offset; appended rows sum to hw.
        page = b"".join(page_row(y) for y in range(hw + ch))
        exp = bytearray(frames[0][:top * w * 4] + page + frames[-1][(top + ch) * w * 4:])
        exp_h = top + ch + hw + bottom
        assert len(exp) == exp_h * w * 4
        clean_sha = hashlib.sha256(bytes(exp)).hexdigest()
        hint_vals = [0] + [-1] * len(shifts)
        blob = bytearray(b"BST1")
        blob += struct.pack("<IIIII", w, h, len(frames), 0, ignore_right)
        blob += struct.pack("<%di" % len(hint_vals), *hint_vals)
        for f in frames:
            blob += f
        os.makedirs(OUT, exist_ok=True)
        with open(os.path.join(OUT, name + ".bin"), "wb") as fh:
            fh.write(blob)
        truth = dict(case=name, width=w, height=h, frames=len(frames), top=top,
                     bottom=bottom, shifts=shifts, offsets=offsets, mode="manual",
                     appended_sum=hw, expected_height=exp_h,
                     expected_sha256=clean_sha, clean_sha256=clean_sha,
                     ignore_right=ignore_right, hints=False, bin_bytes=len(blob))
        with open(os.path.join(OUT, name + ".json"), "w") as fh:
            json.dump(truth, fh, indent=1)
        print(name, "frames", len(frames), "exp_h", exp_h, "bin", len(blob))
        return truth

    # expected output by the append rule with true shifts (assembly truth)
    exp = bytearray()
    exp += frames[0][:top * w * 4]
    exp += frames[0][top * w * 4:(top + ch) * w * 4]
    for fi, s in enumerate(shifts, 1):
        if s:
            exp += frames[fi][(top + ch - s) * w * 4:(top + ch) * w * 4]
    exp += frames[-1][(top + ch) * w * 4:]
    exp_h = top + ch + sum(shifts) + bottom
    assert len(exp) == exp_h * w * 4

    # independent page truth for clean cases: top + page slice + bottom
    clean_sha = None
    if clean:
        page = b"".join(page_row(y) for y in range(page_h))
        full = frames[0][:top * w * 4] + page + frames[-1][(top + ch) * w * 4:]
        clean_sha = hashlib.sha256(full).hexdigest()

    hint_vals = [0] + (list(shifts) if hints else [-1] * len(shifts))
    flags = 1 if hints else 0
    blob = bytearray(b"BST1")
    blob += struct.pack("<IIIII", w, h, len(frames), flags, ignore_right)
    blob += struct.pack("<%di" % len(hint_vals), *hint_vals)
    for f in frames:
        blob += f
    os.makedirs(OUT, exist_ok=True)
    with open(os.path.join(OUT, name + ".bin"), "wb") as fh:
        fh.write(blob)
    truth = dict(case=name, width=w, height=h, frames=len(frames), top=top,
                 bottom=bottom, shifts=shifts, offsets=offsets,
                 expected_height=exp_h,
                 expected_sha256=hashlib.sha256(bytes(exp)).hexdigest(),
                 clean_sha256=clean_sha, ignore_right=ignore_right,
                 hints=hints, bin_bytes=len(blob), pixel_tol=pixel_tol,
                 expected_row_sha256=(
                     [hashlib.sha256(bytes(exp[i * w * 4:(i + 1) * w * 4])).hexdigest()
                      for i in range(exp_h)] if pixel_tol else None))
    with open(os.path.join(OUT, name + ".json"), "w") as fh:
        json.dump(truth, fh, indent=1)
    print(name, "frames", len(frames), "exp_h", exp_h, "bin", len(blob))
    return truth


def main():
    only = sys.argv[1:] or None
    cases = [
        ("basic_const", dict(w=640, h=480, top=48, bottom=36, shifts=[120] * 11)),
        ("variable_speed", dict(w=640, h=480, top=48, bottom=36,
                                shifts=[40, 200, 75, 310, 20, 150, 260, 55, 180, 90])),
        ("repeated_rows", dict(w=640, h=480, top=48, bottom=36,
                               shifts=[120, 120, 96, 96, 96, 120, 120, 120],
                               band=(360, 900, 24))),
        ("scrollbar_anim_clock", dict(w=640, h=480, top=48, bottom=36,
                                      shifts=[140] * 8, ignore_right=16,
                                      scrollbar=True, anim=True, clock=True,
                                      clean=False)),
        ("end_of_scroll", dict(w=640, h=480, top=48, bottom=36,
                               shifts=[150, 150, 150, 0, 0])),
        ("tiny_scroll", dict(w=480, h=360, top=32, bottom=24, shifts=[24, 24])),
        ("blank_gap", dict(w=640, h=480, top=48, bottom=36,
                           shifts=[130] * 9, blank=(500, 800))),
        ("no_hints", dict(w=640, h=480, top=48, bottom=36,
                          shifts=[90, 170, 60, 220, 110], hints=False)),
        ("large_perf", dict(w=1024, h=640, top=56, bottom=40,
                            shifts=[260, 240, 280, 250, 270, 230, 290, 255] * 3)),
        # Tolerant-alignment cases: browser-like frames, no hints.
        ("subpixel_phase", dict(w=900, h=664, top=48, bottom=36,
                                shifts=[132, 87, 64, 150, 33, 96], hints=False,
                                style="lines", clean=False, pixel_tol=10,
                                phases=[0, 0.45, 0.3, 0.6, 0.2, 0.55, 0.4])),
        ("quant_noise", dict(w=900, h=664, top=48, bottom=36,
                             shifts=[110, 75, 160, 52, 130], hints=False,
                             style="lines", clean=False, noise=14)),
        ("hover_anim_rows", dict(w=900, h=664, top=48, bottom=36,
                                 shifts=[132, 90, 140, 70], hints=False,
                                 style="lines", clean=False, anim=True, clock=True,
                                 pixel_tol=10,
                                 hover_bands=[(100, 140), (300, 340), (180, 220),
                                              (420, 460), (240, 280)])),
        # Manual follow: small steps, rollbacks, below-high-water
        # recovery; appended rows must sum to the high-water offset.
        # Fast scroll: 40-80% of frame height per frame, variable
        # speed. No hints = manual follow at high velocity; the
        # 85% shift cap + small-overlap acceptance must recover
        # exact shifts/pixels. Bars are thin so 80% steps still
        # leave >=70 overlap rows.
        ("fast_no_hints", dict(w=640, h=800, top=40, bottom=32,
                               shifts=[320, 480, 640, 400, 560, 640, 360, 520],
                               hints=False)),
        ("fast_variable", dict(w=900, h=800, top=48, bottom=36,
                               shifts=[320, 480, 640, 400, 560, 640],
                               hints=False, style="lines", clean=False,
                               pixel_tol=10,
                               phases=[0, 0.4, 0.25, 0.55, 0.35, 0.5, 0.3])),
        ("manual_follow", dict(w=640, h=480, top=48, bottom=36,
                               shifts=[60, 45, -35, 20, 5, 80, -60, 110, 8, -20, 40],
                               hints=False, manual=True)),
    ]
    for name, kw in cases:
        if only and name not in only:
            continue
        build_case(name, **kw)


if __name__ == "__main__":
    main()
