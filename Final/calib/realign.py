"""
realign.py - 相機被碰動後，用場景特徵點重新對齊上下方向，不需棋盤格

輸入：目前的校正查表（SRM2）與一對已校正的左右影像（stereo_cam -m rect.bin -o 資料夾 存的 L_xxxxx.pgm / R_xxxxx.pgm）
步驟：
  1. SIFT 特徵點配對（Lowe ratio test），得到同一個點在左右影像中的座標
  2. 校正正確時同一個點在同一列；以 RANSAC 擬合列差 dy = a·x + b·y + c（a：相對旋轉、b：垂直縮放、c：上下平移）
  3. 右圖查表改為取原本 (x, y + dy(x, y)) 的位置，使右圖每一列對齊左圖
只修正上下方向（影響匹配品質）；左右方向的偏差會使距離有固定誤差，量測距離前仍應以 stereo_calib.py 重新校正。
用法：
  python realign.py rect.bin L_00002.pgm R_00002.pgm [L_00003.pgm R_00003.pgm ...] -o rect_new.bin
  多給幾對影像（相機不動）可以平均掉特徵點座標的誤差
"""
import argparse
import struct

import cv2
import numpy as np


def load_srm2(path):
    raw = open(path, "rb").read()
    if raw[:4] != b"SRM2":
        raise SystemExit(f"{path}: not an SRM2 map")
    w, h = struct.unpack("<II", raw[4:12])
    n = w * h
    maps = [np.frombuffer(raw, "<u4", n, 20 + 4 * n * k).copy() for k in range(2)]
    return raw[:20], w, h, maps


def srm2_to_float(m, w, h):
    """SRM2 項目 → 原始影像的浮點座標（1/16 像素），影像外為 NaN"""
    idx = (m & 0xFFFFFF).astype(np.int64)
    x = (idx % w) + ((m >> 24) & 15) / 16.0
    y = (idx // w) + (m >> 28) / 16.0
    bad = m == 0xFFFFFFFF
    x[bad] = np.nan
    y[bad] = np.nan
    return x.reshape(h, w).astype(np.float32), y.reshape(h, w).astype(np.float32)


def float_to_srm2(mx, my, w, h):
    """與 stereo_calib.py 的 to_bilinear_map 相同"""
    inside = (mx >= -0.5) & (mx <= w - 0.5) & (my >= -0.5) & (my <= h - 0.5)
    fields = []
    for m, n in ((mx, w), (my, h)):
        m = np.clip(np.nan_to_num(m, nan=0), 0, n - 1)
        q = np.rint(m * 16).astype(np.int64)
        i0 = np.minimum(q // 16, n - 2)
        fr = np.minimum(q - 16 * i0, 15)
        fields.append((i0, fr))
    (x0, fx), (y0, fy) = fields
    e = (y0 * w + x0) | (fx << 24) | (fy << 28)
    return np.where(inside, e, 0xFFFFFFFF).astype("<u4").ravel()


def row_error(L, R):
    """SIFT 配對，回傳左圖座標 p 與列差 dy = yR − yL"""
    sift = cv2.SIFT_create(4000)
    kl, dl = sift.detectAndCompute(L, None)
    kr, dr = sift.detectAndCompute(R, None)
    good = [a for a, b in cv2.BFMatcher().knnMatch(dl, dr, k=2) if a.distance < 0.7 * b.distance]
    p = np.array([kl[a.queryIdx].pt for a in good])
    q = np.array([kr[a.trainIdx].pt for a in good])
    return p, q[:, 1] - p[:, 1]


def fit_ransac(p, dy, iters=2000, tol=1.0, seed=0):
    rng = np.random.default_rng(seed)
    A = np.c_[p[:, 0], p[:, 1], np.ones(len(p))]
    best = None
    for _ in range(iters):
        s = rng.choice(len(p), 3, replace=False)
        try:
            c = np.linalg.solve(A[s], dy[s])
        except np.linalg.LinAlgError:
            continue
        inl = np.abs(A @ c - dy) < tol
        if best is None or inl.sum() > best.sum():
            best = inl
    # 逐步縮小容許誤差重新擬合：1 像素的門檻會混入偏差較大的配對，殘留不到 1 像素的列差
    for t in (tol, tol / 2, tol / 2):
        c = np.linalg.lstsq(A[best], dy[best], rcond=None)[0]
        best = np.abs(A @ c - dy) < t
    return np.linalg.lstsq(A[best], dy[best], rcond=None)[0], best


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("map")
    ap.add_argument("images", nargs="+", help="L1 R1 [L2 R2 ...]")
    ap.add_argument("-o", "--out", required=True)
    a = ap.parse_args()

    head, w, h, maps = load_srm2(a.map)
    if len(a.images) % 2:
        raise SystemExit("images must come in left / right pairs")
    ims = [cv2.imread(f, cv2.IMREAD_GRAYSCALE) for f in a.images]
    pairs = list(zip(ims[0::2], ims[1::2]))
    p, dy = (np.concatenate(v) for v in zip(*(row_error(L, R) for L, R in pairs)))
    if len(p) < 20:
        raise SystemExit(f"only {len(p)} matches: point the cameras at a textured scene")
    c, inl = fit_ransac(p, dy)
    print(f"{len(p)} matches, {inl.sum()} inliers; before: row error median {np.median(dy):+.2f} px")
    print(f"dy = {c[0]:+.5f} x {c[1]:+.5f} y {c[2]:+.2f}  "
          f"(rotation {np.degrees(np.arctan(c[0])):+.2f} deg, vertical scale {c[1] * 100:+.2f} %)")

    # 右圖新查表：校正後 (x, y) 取原本右圖校正後的 (x, y + dy(x, y))
    rx, ry = srm2_to_float(maps[1], w, h)
    gx, gy = np.meshgrid(np.arange(w, dtype=np.float32), np.arange(h, dtype=np.float32))
    sy = gy + (c[0] * gx + c[1] * gy + c[2]).astype(np.float32)
    nx = cv2.remap(rx, gx, sy, cv2.INTER_LINEAR, borderValue=np.nan)
    ny = cv2.remap(ry, gx, sy, cv2.INTER_LINEAR, borderValue=np.nan)
    new_r = float_to_srm2(nx, ny, w, h)
    with open(a.out, "wb") as fp:
        fp.write(head)
        fp.write(maps[0].tobytes())
        fp.write(new_r.tobytes())

    # 檢查：用新查表重新校正同一張右圖的效果（以右圖本身重取樣近似）
    p2, dy2 = (np.concatenate(v) for v in
               zip(*(row_error(L, cv2.remap(R, gx, sy, cv2.INTER_LINEAR)) for L, R in pairs)))
    print(f"after (resampled check): row error median {np.median(dy2):+.2f} px, "
          f"|dy| < 1 px: {100 * (np.abs(dy2) < 1).mean():.0f} % of {len(p2)} matches")
    print(f"wrote {a.out}")


if __name__ == "__main__":
    main()
