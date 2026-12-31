#!/usr/bin/env python3
"""Check and rebuild hdr-curves.txt. Needs Python 3.9 and numpy, but no GPU.

  tools/hdr-curves.py check                How close is each curve to the colors of Plex?
  tools/hdr-curves.py fit new-curves.txt   Search new curves. Starts with the current ones,
                                           takes about a minute.

WHAT THE FILE CONTAINS

One line for each range of peak brightness: "<highest peak in nits> <test colors> <filter>".
plex-amd-check.sh sends four test colors through every filter at container start. The test
colors in the file are the 12 values (Y, Cb, Cr) that must come out, with a tolerance of 5.

HOW A FILTER WORKS

The VA-API driver of Mesa has no tone mapping. It can only convert between a few transfer
functions, primaries, matrices and ranges, and it cuts off everything above 203 nits.
"setparams" changes how the next step reads the values, without changing them. For example,
values that were written as PQ and are read as gamma 2.2 give a bent curve. Several such
steps, and one or two mixes of them ("overlay_vaapi" with alpha), come close to the curve
that Plex uses on the CPU ("hable"). The last two steps go through BGRA because of a
rounding error of the driver: https://gitlab.freedesktop.org/mesa/mesa/-/work_items/17613

HOW THIS SCRIPT WORKS

  driver()  computes a filter from the file like the card does, with 10 bit rounding
  plex()    computes the colors that Plex gives on the CPU
  error()   compares both for grays and colors from 0.02 to 4000 nits
  fit       changes one or two values of a filter at a time, and keeps what is better

IF MESA CHANGES THE COLORS

The log at container start then shows "color check failed" and the first wrong color.
 1. Find out what changed in Mesa. The code is in src/gallium/auxiliary/vl: vl_csc.c has
    the matrices and primaries, vl_compositor_cs.c the transfer functions and the 203 nits.
 2. Change the same thing in the tables below (TO_LIGHT, FROM_LIGHT, PRIMARIES, MATRIX).
    "check" must now show the wrong test color from the log.
 3. Run "fit", replace hdr-curves.txt with the new file, and build the image.
 4. The color check at container start compares the new curves with the real card. Also
    look at some films: the check only knows four colors.

The curves in the repository come from an earlier version of this search, which also used
pictures from HDR films. They were compared with Plex on 13 films and a real card. Without a
change in Mesa, "fit" gives no better curves for films. So run it only if you need it.
"""
import re
import sys
from multiprocessing import Pool
from pathlib import Path

import numpy as np

HERE = Path(__file__).resolve().parent
CURVES = HERE.parent / "hdr-curves.txt"

# ---- What the driver does. From the code of Mesa 26.3.3, compared with an RX 5600 XT. ----


def pq_to_nits(v):
    p = np.maximum(v, 0) ** (32 / 2523)
    return (np.maximum(p - 3424 / 4096, 0) / (2413 / 128 - 2392 / 128 * p)) ** (16384 / 2610) * 10000


def nits_to_pq(nits):
    y = (np.maximum(nits, 0) / 10000) ** (2610 / 16384)
    return ((3424 / 4096 + 2413 / 128 * y) / (1 + 2392 / 128 * y)) ** (2523 / 32)


WHITE = 203  # nits. The driver maps this brightness to SDR white.
TO_LIGHT = {
    "bt470m": lambda v: v**2.2,
    "bt470bg": lambda v: v**2.8,
    "bt709": lambda v: v**2.4,
    "linear": lambda v: v,
    "smpte2084": lambda v: pq_to_nits(np.minimum(v, 1.2)) / WHITE,
}
FROM_LIGHT = {
    "bt470m": lambda v: v ** (1 / 2.2),
    "bt470bg": lambda v: v ** (1 / 2.8),
    "bt709": lambda v: v ** (1 / 2.4),
    "linear": lambda v: v,
    "smpte2084": lambda v: nits_to_pq(v * WHITE),
}
PRIMARIES = {  # x and y of red, green and blue. White is always D65.
    "bt709": (0.640, 0.330, 0.300, 0.600, 0.150, 0.060),
    "smpte170m": (0.630, 0.340, 0.310, 0.595, 0.155, 0.070),
    "bt2020": (0.708, 0.292, 0.170, 0.797, 0.131, 0.046),
}
MATRIX = {  # share of red and blue in the brightness
    "bt709": (0.2126, 0.0722),
    "bt2020nc": (0.2627, 0.0593),
    "smpte170m": (0.299, 0.114),
    "smpte240m": (0.2122, 0.0865),
}
# The last step to NV12 comes out a little too dark on the card, on all films.
NV12_OFFSET = np.array([0.1, 0.16, 0.3])


def yuv_to_rgb(name):
    r, b = MATRIX[name]
    g = 1 - r - b
    return np.array([[1, 0, 2 * (1 - r)], [1, -2 * b * (1 - b) / g, -2 * r * (1 - r) / g], [1, 2 * (1 - b), 0]])


def rgb_to_xyz(name):
    x, y = np.array(PRIMARIES[name]).reshape(3, 2).T
    columns = np.array([x / y, np.ones(3), (1 - x - y) / y])
    white = np.array([0.3127 / 0.3290, 1, (1 - 0.3127 - 0.3290) / 0.3290])
    return columns * np.linalg.solve(columns, white)


TO_RGB = {m: yuv_to_rgb(m) for m in MATRIX}
TO_YUV = {m: np.linalg.inv(TO_RGB[m]) for m in MATRIX}
GAMUT = {(a, b): np.linalg.solve(rgb_to_xyz(b), rgb_to_xyz(a)) for a in PRIMARIES for b in PRIMARIES}


def read(codes, matrix, wide):
    """Stored values to R'G'B'. All pictures are kept as 10 bit codes, BGRA as 0 to 1."""
    if matrix == "gbr":
        return codes
    if wide == "pc":
        yuv = (codes - [0, 511.5, 511.5]) / 1023
    else:
        yuv = (codes - [64, 512, 512]) / [876, 896, 896]
    return yuv @ TO_RGB[matrix].T


def write(rgb, form, matrix, wide):
    if form == "bgra":
        return np.round(np.clip(rgb, 0, 1) * 255) / 255
    yuv = rgb @ TO_YUV[matrix].T
    if form == "nv12":
        return np.round(np.clip(yuv, [0, -0.5, -0.5], [1, 0.5, 0.5]) * [219, 224, 224] + [16, 128, 128] - NV12_OFFSET)
    codes = yuv * 1023 + [0, 511.5, 511.5] if wide == "pc" else yuv * [876, 896, 896] + [64, 512, 512]
    return np.clip(np.round(codes), 0, 1023)


def driver(text, codes):
    """Send HDR10 colors (10 bit codes) through a filter of the file. Gives NV12 codes."""
    pictures = {}
    picture = codes, dict(color_primaries="bt2020", color_trc="smpte2084", colorspace="bt2020nc", range="tv")
    for chain in ("scale_vaapi=" + text).split(";"):
        inputs, body, outputs = re.fullmatch(r"((?:\[\w+\])*)(.*?)((?:\[\w+\])*)", chain).groups()
        inputs = [pictures.pop(label) for label in re.findall(r"\w+", inputs)]
        picture = inputs[0] if inputs else picture
        for step in body.split(","):
            name, _, options = step.partition("=")
            options = dict(o.split("=") for o in options.split(":") if "=" in o)
            values, tags = picture
            if name == "setparams":
                picture = values, {**tags, **options}
            elif name == "scale_vaapi":
                rgb = np.maximum(read(values, tags["colorspace"], tags["range"]), 0)
                new = {t: options["out_" + o] for t, o in (("color_primaries", "color_primaries"), ("color_trc", "color_transfer"), ("colorspace", "color_matrix"), ("range", "range"))}
                if (tags["color_primaries"], tags["color_trc"]) != (new["color_primaries"], new["color_trc"]):
                    light = TO_LIGHT[tags["color_trc"]](rgb) @ GAMUT[tags["color_primaries"], new["color_primaries"]].T
                    rgb = FROM_LIGHT[new["color_trc"]](np.maximum(light, 0))
                picture = write(rgb, options["format"], new["colorspace"], new["range"]), new
            elif name == "overlay_vaapi":
                alpha = float(options["alpha"])
                picture = np.round((1 - alpha) * values + alpha * inputs[1][0]), tags
            elif name != "split":
                raise ValueError(f"unknown filter {name}")
        for label in re.findall(r"\w+", outputs):
            pictures[label] = picture
    return picture[0]


# ---- What Plex does on the CPU: tonemap=hable, then BT.709 for a screen with gamma 2.4 ----


def hable(x):
    return (x * (x * 0.15 + 0.05) + 0.004) / (x * (x * 0.15 + 0.5) + 0.06) - 1 / 15


def plex(codes, peak):
    light = pq_to_nits(np.clip(read(codes, "bt2020nc", "tv"), 0, 1)) / 100
    brightest = np.maximum(light.max(-1, keepdims=True), 1e-6)
    light = light * hable(np.minimum(brightest, peak / 100)) / hable(peak / 100) / brightest
    return np.clip(light @ GAMUT["bt2020", "bt709"].T, 0, 1) ** (1 / 2.4)


def peak_for(low, high):
    """The peak in the middle of a range, measured by the brightness that Plex gives."""
    look = lambda nits: hable(nits / 100) ** (1 / 2.4)
    peaks = np.geomspace(100, 7000, 20000)
    middle = (look(low) * look(min(high, 1e4))) ** 0.5
    return float(peaks[np.abs(look(peaks) - middle).argmin()])


# ---- Test colors and the comparison ----


def hdr_codes(light_nits):
    return np.round(nits_to_pq(light_nits) @ TO_YUV["bt2020nc"].T * [876, 896, 896] + [64, 512, 512])


def test_colors():
    """Grays, then muted colors as in films, then strong colors. Gives (codes, nits, kind)."""
    grays = np.concatenate([np.geomspace(0.02, 3, 14), np.geomspace(3.5, 30, 14), np.geomspace(35, 4000, 26)])
    random = np.random.default_rng(1)
    # Films are mostly dark and muted: the share of the weaker channels is high.
    level = np.exp(random.normal(np.log(12), 1.7, 700)).clip(0.05, 3000)
    share = random.beta(4, 1.6, (700, 3))
    share /= share.max(1, keepdims=True)
    muted = share * level[:, None] @ GAMUT["bt709", "bt2020"].T
    hues = np.array([(1, 0.02, 0.02), (0.63, 0.07, 0.02), (0.33, 0.92, 0.09), (0.04, 0.01, 0.9), (1, 0.62, 0.42), (1, 0.9, 0.05), (0.1, 0.8, 1), (1, 0.8, 0.6), (0.6, 0.8, 1)])
    steps = np.geomspace(1, 1000, 10)
    strong = (hues[:, None] * steps[None, :, None]).reshape(-1, 3)
    light = np.concatenate([np.repeat(grays[:, None], 3, 1), muted, strong])
    kind = np.repeat([0, 1, 2], [len(grays), len(muted), len(strong)])
    return hdr_codes(light), light.max(1), kind


def lab(rgb):
    xyz = np.clip(rgb, 0, 1) ** 2.4 @ rgb_to_xyz("bt709").T / rgb_to_xyz("bt709").sum(1)
    f = np.where(xyz > 0.008856, np.cbrt(xyz), 7.787 * xyz + 16 / 116)
    return np.stack([116 * f[:, 1] - 16, 500 * (f[:, 0] - f[:, 1]), 200 * (f[:, 1] - f[:, 2])], -1)


def delta_e(a, b):
    """CIEDE2000: about 1 is the smallest difference that the eye sees."""
    c7 = ((np.hypot(a[:, 1], a[:, 2]) + np.hypot(b[:, 1], b[:, 2])) / 2) ** 7
    stretch = [1, 1, 1] + (0.5 * (1 - np.sqrt(c7 / (c7 + 25.0**7))))[:, None] * [0, 1, 0]
    a, b = a * stretch, b * stretch
    c1, c2 = np.hypot(a[:, 1], a[:, 2]), np.hypot(b[:, 1], b[:, 2])
    h1, h2 = np.degrees(np.arctan2(a[:, 2], a[:, 1])) % 360, np.degrees(np.arctan2(b[:, 2], b[:, 1])) % 360
    turn = np.where(c1 * c2 == 0, 0, (h2 - h1 + 180) % 360 - 180)
    h = np.where(c1 * c2 == 0, h1 + h2, (h1 + turn / 2) % 360)
    light, c = (a[:, 0] + b[:, 0]) / 2, (c1 + c2) / 2
    cos = lambda degrees: np.cos(np.radians(degrees))
    t = 1 - 0.17 * cos(h - 30) + 0.24 * cos(2 * h) + 0.32 * cos(3 * h + 6) - 0.2 * cos(4 * h - 63)
    dl = (b[:, 0] - a[:, 0]) / (1 + 0.015 * (light - 50) ** 2 / np.sqrt(20 + (light - 50) ** 2))
    dc = (c2 - c1) / (1 + 0.045 * c)
    dh = 2 * np.sqrt(c1 * c2) * np.sin(np.radians(turn / 2)) / (1 + 0.015 * c * t)
    rotate = -2 * np.sqrt(c**7 / (c**7 + 25.0**7)) * np.sin(np.radians(60 * np.exp(-(((h - 275) / 25) ** 2))))
    return np.sqrt(np.maximum(dl**2 + dc**2 + dh**2 + rotate * dc * dh, 0))


COLORS, NITS, KIND = test_colors()
RAMP = hdr_codes(np.repeat(pq_to_nits(np.linspace(0, 0.95, 220))[:, None], 3, 1))
RAMP_NITS = pq_to_nits(np.linspace(0, 0.95, 220))


def sdr(codes):
    return np.clip((codes - [16, 128, 128]) / [219, 224, 224] @ TO_RGB["bt709"].T, 0, 1)


def measure(text, peak):
    want, got = lab(plex(COLORS, peak)), lab(sdr(driver(text, COLORS)))
    seen = NITS <= peak
    diff = delta_e(want, got)
    ramp = driver(text, RAMP)
    want_gray = plex(RAMP, peak)[:, 0] * 219 + 16
    in_film = RAMP_NITS <= peak
    # The eye notices a tint of a whole area. So look at the average shift in dark, middle
    # and bright muted colors.
    shifts = []
    for low, high in ((0.4, 5), (5, 15), (15, 40), (40, 62), (62, 101)):
        area = (KIND == 1) & (want[:, 0] >= low) & (want[:, 0] < high)
        if area.sum() >= 8:
            shifts.append(np.abs((got - want)[area].mean(0)) @ [0.8, 1, 1])
    return dict(
        muted=diff[(KIND == 1) & seen].mean(),
        strong=diff[(KIND == 2) & seen].mean(),
        shift=max(shifts),
        gray=np.abs(ramp[:, 0] - want_gray)[in_film].mean(),
        worst_gray=np.abs(ramp[:, 0] - want_gray)[in_film].max(),
        tint=np.abs(ramp[in_film][:, 1:] - 128).max(),
        black=ramp[0, 0],
        white=ramp[-1, 0],
        back=int((np.diff(ramp[:, 0]) < 0).sum()),
    )


def error(text, peak):
    m = measure(text, peak)
    return (
        4 * m["muted"] + 1.5 * m["strong"] + 2 * m["shift"] + 2 * m["gray"] + 0.4 * m["worst_gray"]
        + max(0, m["tint"] - 1) + 2.5 * abs(m["black"] - 16) + 0.12 * max(0, 232 - m["white"]) + 3 * m["back"]
    )


# ---- The file ----


def load(path):
    """(highest peak, peak to compare with, test colors, filter) for each line."""
    curves, low = [], None
    for line in Path(path).read_text().splitlines():
        limit, colors, text = line.split(" ", 2)
        if text != "cpu":
            curves.append((int(limit), peak_for(low, int(limit)), colors, text))
        low = int(limit)
    return curves


# The four test colors of plex-amd-check.sh, as the transcoder sends them to the card (P010).
CHECK = np.array([(395, 514, 514), (560, 514, 514), (754, 514, 514), (443, 486, 438)])


def check_colors(text):
    return driver(text, CHECK).astype(int).reshape(-1)


def check(path):
    print("Difference to Plex. 1 is about the smallest that the eye sees.")
    print("up to nits | muted strong  gray worst | black white | test colors: file and computed")
    for limit, peak, colors, text in load(path):
        m = measure(text, peak)
        far = np.abs(check_colors(text) - np.array(colors.split(","), int)).max()
        print(f"{limit:10} | {m['muted']:5.2f} {m['strong']:6.2f} {m['gray']:5.2f} {m['worst_gray']:5.1f} | {m['black']:5.0f} {m['white']:5.0f} | " + ("the same" if far == 0 else f"up to {far} apart" + (", TOO MUCH" if far > 5 else "")))


# ---- The search ----

VALUES = {
    "color_primaries": list(PRIMARIES),
    "color_trc": list(TO_LIGHT),
    "colorspace": list(MATRIX),
    "range": ["tv", "pc"],
}
VALUES |= {"out_color_primaries": VALUES["color_primaries"], "out_color_transfer": VALUES["color_trc"], "out_color_matrix": VALUES["colorspace"], "out_range": VALUES["range"]}
OPTION = re.compile(r"\b(" + "|".join(sorted(VALUES, key=len, reverse=True)) + r"|alpha)=([\w.]+)")


def changes(text):
    """Every value of a filter that the search can change: (start, end, other values)."""
    end = text.rindex("scale_vaapi=format=bgra")  # the last two steps stay
    places = []
    for match in OPTION.finditer(text, 0, end):
        name, value = match.groups()
        if name == "alpha":
            other = {f"{min(max(float(value) + d, 0.004), 0.97):.3f}".rstrip("0") for d in (-0.1, -0.03, -0.01, -0.003, 0.003, 0.01, 0.03, 0.1)}
        else:
            other = set(VALUES[name])
        places.append((match.start(2), match.end(2), sorted(other - {value})))
    return places


def replace(text, *edits):
    for start, end, value in sorted(edits, reverse=True):
        text = text[:start] + value + text[end:]
    return text


def search(job):
    limit, peak, seeds, rounds = job
    random = np.random.default_rng(limit)
    known = {}

    def cost(text):
        if text not in known:
            known[text] = error(text, peak)
        return known[text]

    def descend(text):  # change one value at a time, as long as it helps
        while True:
            best = min((replace(text, (s, e, v)) for s, e, other in changes(text) for v in other), key=cost)
            if cost(best) >= cost(text) - 0.01:
                return text
            text = best

    best = min((descend(t) for t in sorted(seeds, key=cost)[:4]), key=cost)
    for _ in range(rounds):  # leave a dead end: two or three random changes, then again
        places = changes(best)
        jumps = []
        for _ in range(260):
            picks = random.choice(len(places), random.integers(2, 4), replace=False)
            jumps.append(replace(best, *((*places[p][:2], str(random.choice(places[p][2]))) for p in picks)))
        best = min(best, descend(min(jumps, key=cost)), key=cost)
    return limit, cost(best), best


def fit(new, path, rounds=6):
    curves, lines = load(path), Path(path).read_text().splitlines()
    seeds = [text for *_, text in curves]
    found = {}
    with Pool() as pool:
        for limit, cost, text in pool.imap_unordered(search, [(limit, peak, seeds, rounds) for limit, peak, *_ in curves]):
            peak, old = next((p, t) for l, p, _, t in curves if l == limit)
            found[limit] = text
            print(f"up to {limit} nits: error {error(old, peak):.1f}, now {cost:.1f}", flush=True)
    for i, line in enumerate(lines):
        limit, _, text = line.split(" ", 2)
        if text != "cpu":
            text = found[int(limit)]
            lines[i] = f"{limit} {','.join(map(str, check_colors(text)))} {text}"
    Path(new).write_text("\n".join(lines) + "\n")


if __name__ == "__main__":
    np.seterr(all="ignore")
    command = sys.argv[1:]
    if command[:1] == ["check"] and len(command) <= 2:
        check(command[1] if len(command) == 2 else CURVES)
    elif command[:1] == ["fit"] and len(command) in (2, 3):
        fit(command[1], command[2] if len(command) == 3 else CURVES)
    else:
        sys.exit(__doc__.split("\nWHAT")[0])
