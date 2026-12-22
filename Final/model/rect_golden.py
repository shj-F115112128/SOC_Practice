"""影像校正（rectification）的 golden model 與 rect_unit 測試向量（位元精確，硬體輸出必須逐像素相同）

演算法（與 ARM 軟體 stereo_cam.c 的 to_gray、硬體 rect_unit.vhd 相同）：
  查表每個輸出像素給原圖左上鄰點 (x0, y0) 與小數 fx、fy（× 16，0 ~ 15），或「影像外」
  I = [(a(16 − fx) + b·fx)(16 − fy) + (c(16 − fx) + d·fx)fy + 128] >> 8，影像外輸出 0
  a、b、c、d = 原圖 (x0, y0)、(x0 + 1, y0)、(x0, y0 + 1)、(x0 + 1, y0 + 1)，x0 <= W − 2、y0 <= H − 2

硬體查表格式（DDR，64 bit word，little-endian）：每一輸出列 = 列標頭 + W/2 個像素 word
  列標頭  bit 10:0 = YMIN、bit 26:16 = NEED
          YMIN = 本列及之後各列用到的最小 y0（後綴最小值，非遞減）；NEED = 本列及之前各列用到的最大 y0 + 2（前綴最大值）
          rect_unit 的原圖列快取只有 K 列，必須 NEED − YMIN <= K
  像素    低 32 bit = 偶數 x、高 32 bit = 奇數 x；bit 10:0 = x0、21:11 = y0、25:22 = fx、29:26 = fy、31 = 影像外

用法：
  python rect_golden.py memimg <輸出資料夾> <W> <H> [--map rect.bin]
      產生 tb_stereo_rect 的記憶體初始內容 rect_<W>x<H>_mem.txt 與期望值 rect_<W>x<H>_exp.txt
      原圖 = Teddy 左右圖中央裁切；查表預設為模擬的校正（小角度旋轉、縮放、垂直位移、徑向畸變），
      --map 可改用 calib/stereo_calib.py 產生的 SRM2 查表
"""
import struct
import sys
from pathlib import Path

import numpy as np

sys.path.insert(0, str(Path(__file__).resolve().parent))
import stereo_golden as sg                     # noqa: E402

K = 64                                         # rect_unit 原圖列快取列數（RECT_K）
D = 128

# tb_stereo_rect 的 DDR 位址（byte）
SRC_L, SRC_R, DST = 0x000000, 0x020000, 0x040000
RAW_L, RAW_R = 0x060000, 0x080000
MAP_L, MAP_R = 0x0A0000, 0x100000


class Map:
    """校正查表：x0、y0、fx、fy（int 陣列，H × W）與 inv（bool，影像外）"""

    def __init__(self, x0, y0, fx, fy, inv):
        self.x0, self.y0, self.fx, self.fy, self.inv = x0, y0, fx, fy, inv
        for a in (x0, y0, fx, fy):
            a[inv] = 0


def synth_map(w, h, side):
    """模擬一顆相機的校正：校正後像素 → 旋轉、縮放、位移、徑向畸變 → 原圖座標"""
    rot, scale, dy, k1 = ((5.0, 1.03, 3.5, -0.08), (-4.0, 0.98, -2.0, 0.05))[side]
    th = np.deg2rad(rot)
    f = 0.9 * w
    ys, xs = np.mgrid[0:h, 0:w].astype(np.float64)
    u, v = (xs - w / 2) / f, (ys - h / 2) / f
    ur = scale * (np.cos(th) * u - np.sin(th) * v)
    vr = scale * (np.sin(th) * u + np.cos(th) * v)
    r2 = ur * ur + vr * vr
    sx = (ur * (1 + k1 * r2)) * f + w / 2
    sy = (vr * (1 + k1 * r2)) * f + h / 2 + dy
    return quantize(sx, sy, w, h)


def quantize(sx, sy, w, h):
    """原圖浮點座標 → x0、y0、fx、fy（小數四捨五入到 1/16，進位到下一個像素）"""
    qx, qy = np.round(sx * 16).astype(np.int64), np.round(sy * 16).astype(np.int64)
    x0, y0 = qx >> 4, qy >> 4
    inv = (x0 < 0) | (y0 < 0) | (x0 > w - 2) | (y0 > h - 2)
    return Map(x0, y0, qx & 15, qy & 15, inv)


def load_srm(path, w, h):
    """calib/stereo_calib.py 的 SRM2 檔 → (左, 右) 查表"""
    b = Path(path).read_bytes()
    if b[:4] != b"SRM2":
        raise SystemExit(f"{path}: only SRM2 (bilinear) maps are supported")
    mw, mh = struct.unpack("<II", b[4:12])
    if (mw, mh) != (w, h):
        raise SystemExit(f"{path}: map is {mw}x{mh}, asked for {w}x{h}")
    m = np.frombuffer(b[20:], dtype="<u4").reshape(2, h, w).astype(np.int64)
    out = []
    for k in range(2):
        inv = m[k] == 0xFFFFFFFF
        idx = m[k] & 0xFFFFFF
        out.append(Map(idx % w, idx // w, (m[k] >> 24) & 15, (m[k] >> 28) & 15, inv))
    return out


def rectify(raw, m):
    r = raw.astype(np.int64)
    a = r[m.y0, m.x0]
    b = r[m.y0, m.x0 + 1]
    c = r[m.y0 + 1, m.x0]
    d = r[m.y0 + 1, m.x0 + 1]
    top = a * (16 - m.fx) + b * m.fx
    bot = c * (16 - m.fx) + d * m.fx
    out = (top * (16 - m.fy) + bot * m.fy + 128) >> 8
    out[m.inv] = 0
    return out.astype(np.uint8)


def row_headers(m, h):
    """每列的 (YMIN, NEED)；回傳兩個 list 與最大 NEED − YMIN"""
    big = 1 << 20
    rmin = np.where(m.inv, big, m.y0).min(axis=1)
    rmax = np.where(m.inv, -1, m.y0).max(axis=1)
    ymin = np.minimum.accumulate(rmin[::-1])[::-1]
    ymin = np.minimum(ymin, h - 1)              # 之後都是影像外：不限制
    need = np.maximum(np.maximum.accumulate(rmax) + 2, 0)
    return ymin, need, int((need - ymin).max())


def hw_words(m, w, h):
    """硬體查表 → uint64 陣列（H × (1 + W/2) 個 word）"""
    ymin, need, span = row_headers(m, h)
    if span > K:
        raise SystemExit(f"map needs {span} source rows at once, rect_unit holds K = {K}")
    e = (m.x0 | (m.y0 << 11) | (m.fx << 22) | (m.fy << 26) | (m.inv.astype(np.int64) << 31)).astype(np.uint64)
    words = np.zeros((h, 1 + w // 2), dtype=np.uint64)
    words[:, 0] = (ymin.astype(np.uint64)) | (need.astype(np.uint64) << np.uint64(16))
    words[:, 1:] = e[:, 0::2] | (e[:, 1::2] << np.uint64(32))
    return words.reshape(-1), span


def image_words(img):
    flat = img.reshape(-1).astype(np.uint64)
    flat = np.concatenate([flat, np.zeros((-len(flat)) % 8, dtype=np.uint64)]).reshape(-1, 8)
    return (flat << (np.arange(8, dtype=np.uint64) * np.uint64(8))).sum(axis=1, dtype=np.uint64)


def cmd_memimg(outdir, w, h, map_path=None):
    out = Path(outdir)
    out.mkdir(parents=True, exist_ok=True)
    tl, tr = sg.read_pgm(sg.DATA / "teddy_L.pgm"), sg.read_pgm(sg.DATA / "teddy_R.pgm")
    th, tw = tl.shape
    if w > tw or h > th:
        raise SystemExit(f"{w}x{h} larger than Teddy {tw}x{th}")
    oy, ox = (th - h) // 2, (tw - w) // 2
    raw = [tl[oy:oy + h, ox:ox + w], tr[oy:oy + h, ox:ox + w]]
    maps = load_srm(map_path, w, h) if map_path else [synth_map(w, h, 0), synth_map(w, h, 1)]

    rect = [rectify(raw[k], maps[k]) for k in range(2)]
    words, spans = [], []
    for k in range(2):
        wd, sp = hw_words(maps[k], w, h)
        words.append(wd)
        spans.append(sp)

    tag = f"rect_{w}x{h}"
    with open(out / f"{tag}_mem.txt", "w", newline="\n") as f:
        for base, wd in ((RAW_L, image_words(raw[0])), (RAW_R, image_words(raw[1])),
                         (MAP_L, words[0]), (MAP_R, words[1])):
            for i, v in enumerate(wd):
                f.write(f"{base // 8 + i} {int(v):016X}\n")
    # 期望值：一般（SRC_L = 校正左圖、SRC_R = 校正右圖、DST = 視差），
    #         MIRROR（SRC_L = 校正右圖翻轉、SRC_R = 校正左圖翻轉、DST = 右基準視差（翻轉座標））
    sets = []
    for mirror in (False, True):
        l, r = (rect[1][:, ::-1], rect[0][:, ::-1]) if mirror else (rect[0], rect[1])
        sets.append((l, r, sg.disparity(l, r, D, aggr=True)))
    with open(out / f"{tag}_exp.txt", "w", newline="\n") as f:
        for s in sets:
            for img in s:
                f.write("\n".join(str(int(v)) for v in img.reshape(-1)) + "\n")
    print(f"{tag}: maps {'from ' + str(map_path) if map_path else 'synthetic'}, "
          f"valid {100 * (1 - maps[0].inv.mean()):.1f} / {100 * (1 - maps[1].inv.mean()):.1f} %, "
          f"row span {spans[0]} / {spans[1]} (K = {K}), map {len(words[0])} words each → {out}")


if __name__ == "__main__":
    args = sys.argv[1:]
    mp = None
    if "--map" in args:
        k = args.index("--map")
        mp = args[k + 1]
        del args[k:k + 2]
    if len(args) == 4 and args[0] == "memimg":
        cmd_memimg(args[1], int(args[2]), int(args[3]), mp)
    else:
        raise SystemExit(__doc__)
