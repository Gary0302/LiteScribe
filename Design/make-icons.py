# Usage: python3 -m venv /tmp/ls-icon-venv && /tmp/ls-icon-venv/bin/pip install pillow numpy scikit-image && /tmp/ls-icon-venv/bin/python Design/make-icons.py
"""Regenerate LiteScribe's app icon and menu-bar icon from Design/icon-source.png.

Outputs (overwritten in place):
  OpenSuperWhisper/AppIcon.icns   macOS Big Sur-style icon: 1024 canvas, 824x824 white
                                  continuous-corner body at offset 100, subtle drop shadow,
                                  source glyph centred (by its 50% ink bounding box).
  OpenSuperWhisper/tray_icon.pdf  vector template image: the glyph traced from the source as
                                  filled polygons (even-odd), pure black, transparent page.
Previews go to $ICON_PREVIEW_DIR (default /tmp/ls-icon-preview).
Needs macOS `iconutil` and `sips`.
"""
import os
import shutil
import subprocess
import tempfile
import zlib

import numpy as np
from PIL import Image
from skimage import draw, filters, measure

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(HERE)
SRC = os.path.join(HERE, "icon-source.png")
OUT_ICNS = os.path.join(REPO, "OpenSuperWhisper", "AppIcon.icns")
OUT_TRAY = os.path.join(REPO, "OpenSuperWhisper", "tray_icon.pdf")
PREVIEW_DIR = os.environ.get("ICON_PREVIEW_DIR", "/tmp/ls-icon-preview")

# Source luminance -> glyph alpha. The background sits at ~253 with a faint halo
# around the strokes, so the ramp's white point is well below 255.
WHITE_PT, BLACK_PT = 238.0, 30.0

# App icon geometry (Apple macOS icon grid, 1024 px canvas).
CANVAS = 1024
BODY_X0, BODY_SIZE = 100, 824
BODY_RADIUS = 185.4
GLYPH_FRAC = 0.62          # glyph's larger dimension as a fraction of the body size
BODY_TOP_RGB = (255, 255, 255)
BODY_BOTTOM_RGB = (242, 242, 242)
SHADOW_DY, SHADOW_SIGMA, SHADOW_OPACITY = 10, 8.0, 0.30
SUPERSAMPLE = 4
SMALL_GLYPH_GAIN = {16: 2.0, 32: 1.4}   # px -> stroke gain for renditions where strokes are < ~1 px
ICONSET = [(16, 1), (16, 2), (32, 1), (32, 2), (128, 1), (128, 2),
           (256, 1), (256, 2), (512, 1), (512, 2)]

# Tray icon: same page size as the original tray_icon.pdf (1536 x 1536); the old glyph's
# larger dimension was ~36% of the page. The app sets the image to 48x48 pt, so the glyph
# is ~17 pt tall in the 22 pt menu bar.
TRAY_PAGE = 1536.0
TRAY_FRAC = 0.36
TRACE_TOLERANCE = 0.25     # polygon simplification, in source pixels


# ---------------------------------------------------------------- glyph extraction
def load_glyph():
    """Return (alpha mask in [0,1], contours, bbox) for the source glyph.

    Contours are closed polygons (x, y) in continuous source-pixel coordinates
    (pixel i spans [i, i+1]) along the 50% alpha iso-line. bbox = (x0, y0, x1, y1)
    of those contours, i.e. the glyph's exact ink bounding box.
    """
    g = np.asarray(Image.open(SRC).convert("L"), dtype=np.float64)
    alpha = np.clip((WHITE_PT - g) / (WHITE_PT - BLACK_PT), 0.0, 1.0)
    pad = 2
    padded = np.pad(alpha, pad)
    contours = []
    for c in measure.find_contours(padded, 0.5):
        c = measure.approximate_polygon(c, tolerance=TRACE_TOLERANCE)
        xy = np.column_stack([c[:, 1], c[:, 0]]) - pad + 0.5   # (row,col) centres -> (x,y)
        area = 0.5 * abs(np.dot(xy[:, 0], np.roll(xy[:, 1], 1)) - np.dot(xy[:, 1], np.roll(xy[:, 0], 1)))
        if area >= 20.0:                                        # drop specks, if any
            contours.append(xy)
    allpts = np.vstack(contours)
    bbox = (allpts[:, 0].min(), allpts[:, 1].min(), allpts[:, 0].max(), allpts[:, 1].max())
    return alpha, contours, bbox


def place_mask(alpha, bbox, scale, cx, cy, size):
    """Resample `alpha` so bbox centre lands on (cx, cy) at `scale`, on a size x size canvas."""
    bx0, by0, bx1, by1 = bbox
    bcx, bcy = (bx0 + bx1) / 2.0, (by0 + by1) / 2.0
    big = max(alpha.shape) * 4                                  # zero padding so the box fits
    padded = np.pad(alpha, big).astype(np.float32)
    sx0 = bcx - cx / scale + big
    sy0 = bcy - cy / scale + big
    box = (sx0, sy0, sx0 + size / scale, sy0 + size / scale)
    out = Image.fromarray(padded).resize((size, size), Image.LANCZOS, box=box)
    return np.clip(np.asarray(out, dtype=np.float64), 0.0, 1.0)


# ---------------------------------------------------------------- app icon
# Apple "continuous" corner (iOS 7+/Big Sur squircle), as cubic Beziers. Each point is
# (p, q): p*r back along the incoming edge, q*r along the outgoing edge from the corner.
_CORNER = [((1.52866483, 0.0),),
           ((1.08849323, 0.0), (0.86840689, 0.0), (0.66993427, 0.06549600)),
           ((0.36745339, 0.17552050), (0.17552050, 0.36745339), (0.06549600, 0.66993427)),
           ((0.0, 0.86840689), (0.0, 1.08849323), (0.0, 1.52866483))]


def squircle_polygon(x0, y0, x1, y1, r, steps=64):
    corners = [((x1, y0), (-1, 0), (0, 1)),    # top-right
               ((x1, y1), (0, -1), (-1, 0)),   # bottom-right
               ((x0, y1), (1, 0), (0, -1)),    # bottom-left
               ((x0, y0), (0, 1), (1, 0))]     # top-left
    pts = []
    t = np.linspace(0, 1, steps)[1:, None]
    for (kx, ky), ein, eout in corners:
        def P(pq):
            return np.array([kx + r * (pq[0] * ein[0] + pq[1] * eout[0]),
                             ky + r * (pq[0] * ein[1] + pq[1] * eout[1])])
        cur = P(_CORNER[0][0])
        pts.append(cur)
        for seg in _CORNER[1:]:
            c1, c2, end = (P(s) for s in seg)
            b = ((1 - t) ** 3) * cur + 3 * ((1 - t) ** 2) * t * c1 + 3 * (1 - t) * t ** 2 * c2 + t ** 3 * end
            pts.extend(b)
            cur = end
    return np.array(pts)


def body_mask():
    s = SUPERSAMPLE
    poly = squircle_polygon(BODY_X0, BODY_X0, BODY_X0 + BODY_SIZE, BODY_X0 + BODY_SIZE, BODY_RADIUS) * s
    # skimage uses pixel-centre coordinates; shift so pixel i covers [i, i+1].
    m = draw.polygon2mask((CANVAS * s, CANVAS * s), np.column_stack([poly[:, 1], poly[:, 0]]) - 0.5)
    return m.reshape(CANVAS, s, CANVAS, s).mean(axis=(1, 3))


def gaussian_blur(a, sigma):
    return filters.gaussian(a, sigma=sigma, mode="constant", preserve_range=True)


def render_layers(alpha, bbox):
    """Return the 1024 px layers: shadow alpha, body coverage, premultiplied body RGB, glyph coverage."""
    body = body_mask()
    shadow = np.zeros_like(body)
    shadow[SHADOW_DY:, :] = body[:-SHADOW_DY, :]
    shadow = np.clip(gaussian_blur(shadow, SHADOW_SIGMA), 0, 1) * SHADOW_OPACITY

    bw, bh = bbox[2] - bbox[0], bbox[3] - bbox[1]
    scale = GLYPH_FRAC * BODY_SIZE / max(bw, bh)
    centre = BODY_X0 + BODY_SIZE / 2.0
    glyph = place_mask(alpha, bbox, scale, centre, centre, CANVAS) * body

    ramp = np.clip((np.arange(CANVAS) - BODY_X0) / BODY_SIZE, 0, 1)[:, None, None]
    top, bot = np.array(BODY_TOP_RGB) / 255.0, np.array(BODY_BOTTOM_RGB) / 255.0
    body_rgb = (top * (1 - ramp) + bot * ramp) * body[..., None]   # premultiplied
    return {"shadow": shadow, "body": body, "body_rgb": body_rgb, "glyph": glyph}


def composite(layers, glyph_gain=1.0):
    """Premultiplied RGBA: shadow (black) <- body <- glyph (black).

    glyph_gain > 1 thickens faint anti-aliased strokes (coverage g -> 1-(1-g)^gain);
    used only for the tiny renditions where the stroke is under ~1 px wide.
    """
    s, b, g = layers["shadow"], layers["body"], layers["glyph"]
    if glyph_gain != 1.0:
        g = 1.0 - (1.0 - g) ** glyph_gain
    a = b + s * (1 - b)
    rgb = layers["body_rgb"] * (1 - g[..., None])
    a = g + a * (1 - g)
    return np.dstack([rgb, a])


def premul_to_image(pm):
    a = pm[..., 3:4]
    rgb = np.where(a > 1e-6, pm[..., :3] / np.maximum(a, 1e-6), 0.0)
    out = np.dstack([rgb, a])
    return Image.fromarray(np.round(np.clip(out, 0, 1) * 255).astype(np.uint8))


def resize_layers(layers, px):
    if px == CANVAS:
        return layers
    def rs(a):
        return np.clip(np.asarray(Image.fromarray(a.astype(np.float32)).resize((px, px), Image.LANCZOS),
                                  dtype=np.float64), 0, 1)
    out = {k: rs(v) for k, v in layers.items() if v.ndim == 2}
    out["body_rgb"] = np.minimum(np.dstack([rs(layers["body_rgb"][..., i]) for i in range(3)]),
                                 out["body"][..., None])
    return out


def build_icns(layers):
    work = tempfile.mkdtemp(prefix="ls-iconset-")
    iconset = os.path.join(work, "AppIcon.iconset")
    os.makedirs(iconset)
    renditions = {}
    for pt, scale in ICONSET:
        px = pt * scale
        if px not in renditions:
            pm = composite(resize_layers(layers, px), SMALL_GLYPH_GAIN.get(px, 1.0))
            renditions[px] = premul_to_image(pm)
        name = f"icon_{pt}x{pt}{'@2x' if scale == 2 else ''}.png"
        renditions[px].save(os.path.join(iconset, name))
    subprocess.run(["iconutil", "-c", "icns", iconset, "-o", OUT_ICNS], check=True)
    shutil.rmtree(work)
    return renditions


# ---------------------------------------------------------------- tray icon (vector PDF)
def write_tray_pdf(contours, bbox):
    bx0, by0, bx1, by1 = bbox
    bcx, bcy = (bx0 + bx1) / 2.0, (by0 + by1) / 2.0
    scale = TRAY_FRAC * TRAY_PAGE / max(bx1 - bx0, by1 - by0)
    c = TRAY_PAGE / 2.0
    ops = ["0 0 0 rg"]
    for xy in contours:
        px = c + (xy[:, 0] - bcx) * scale
        py = c - (xy[:, 1] - bcy) * scale                       # PDF origin is bottom-left
        ops.append(f"{px[0]:.3f} {py[0]:.3f} m")
        ops.extend(f"{x:.3f} {y:.3f} l" for x, y in zip(px[1:], py[1:]))
        ops.append("h")
    ops.append("f*")                                             # even-odd: holes stay open
    stream = zlib.compress(("\n".join(ops) + "\n").encode("ascii"), 9)

    objs = [b"<< /Type /Catalog /Pages 2 0 R >>",
            b"<< /Type /Pages /Kids [3 0 R] /Count 1 >>",
            (f"<< /Type /Page /Parent 2 0 R /MediaBox [0 0 {TRAY_PAGE:g} {TRAY_PAGE:g}] "
             f"/Resources << >> /Contents 4 0 R >>").encode(),
            f"<< /Length {len(stream)} /Filter /FlateDecode >>\nstream\n".encode() + stream + b"\nendstream"]
    out = bytearray(b"%PDF-1.4\n%\xe2\xe3\xcf\xd3\n")
    offsets = []
    for i, body in enumerate(objs, 1):
        offsets.append(len(out))
        out += f"{i} 0 obj\n".encode() + body + b"\nendobj\n"
    xref = len(out)
    out += f"xref\n0 {len(objs) + 1}\n0000000000 65535 f \n".encode()
    out += b"".join(f"{o:010d} 00000 n \n".encode() for o in offsets)
    out += f"trailer\n<< /Size {len(objs) + 1} /Root 1 0 R >>\nstartxref\n{xref}\n%%EOF\n".encode()
    with open(OUT_TRAY, "wb") as f:
        f.write(out)


def tray_preview(path, px=96, gray=(128, 128, 128)):
    """Rasterise the tray PDF with sips at `px` (96 = 48 pt @2x) over mid-gray."""
    tmp = tempfile.mkdtemp(prefix="ls-tray-")
    png = os.path.join(tmp, "tray.png")
    subprocess.run(["sips", "-s", "format", "png", "-z", str(px), str(px), OUT_TRAY, "--out", png],
                   check=True, stdout=subprocess.DEVNULL)
    im = Image.open(png).convert("RGBA")
    bg = Image.new("RGBA", im.size, gray + (255,))
    bg.alpha_composite(im)
    bg.convert("RGB").save(path)
    shutil.rmtree(tmp)


def main():
    alpha, contours, bbox = load_glyph()
    print(f"glyph: {len(contours)} contours, ink bbox x {bbox[0]:.1f}-{bbox[2]:.1f} "
          f"y {bbox[1]:.1f}-{bbox[3]:.1f} ({bbox[2] - bbox[0]:.1f} x {bbox[3] - bbox[1]:.1f})")

    renditions = build_icns(render_layers(alpha, bbox))
    print(f"wrote {OUT_ICNS} ({', '.join(str(p) for p in sorted(renditions))} px)")

    write_tray_pdf(contours, bbox)
    print(f"wrote {OUT_TRAY}")

    os.makedirs(PREVIEW_DIR, exist_ok=True)
    renditions[1024].save(os.path.join(PREVIEW_DIR, "app-1024.png"))
    renditions[32].save(os.path.join(PREVIEW_DIR, "app-32.png"))
    tray_preview(os.path.join(PREVIEW_DIR, "tray.png"))
    print(f"previews in {PREVIEW_DIR}")


if __name__ == "__main__":
    main()
