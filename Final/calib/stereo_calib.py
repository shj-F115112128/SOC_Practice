"""
stereo_calib.py - 雙相機棋盤格校正，產生 stereo_cam 用的校正查表檔（SRM2，雙線性內插）

輸入：stereo_cam -N -o <dir> -s 15 拍到的 L_xxxxx.pgm / R_xxxxx.pgm（同編號為同一對）
步驟：
  1. 每對影像找棋盤格內角點，左右都找到才採用
  2. 左右相機各自校正（calibrateCamera）：焦距、主點、鏡頭畸變
  3. 雙相機校正（stereoCalibrate，固定步驟 2 的內部參數）：右相機相對左相機的旋轉 R、平移 T
  4. 校正轉換（stereoRectify，CALIB_ZERO_DISPARITY）：左右影像轉到同一列、光軸平行、主點相同，
     此時 Z = f × B / d，f = P1[0,0]、B = |T|（沿 x）
     校正後焦距 f 預設取兩台相機焦距中較大的一個：焦距較大的相機不放大，另一台放大到同樣比例
     （stereoRectify 為了切掉黑邊會再放大，兩台都放大後細節變少，Census 比對變差）
  5. initUndistortRectifyMap 得到每個校正後像素對應的原始座標（小數），
     存左上角鄰點序號與 1/16 像素的小數部分，stereo_cam 以雙線性內插取樣，寫成 SRM2 查表檔
輸出（-o 資料夾）：
  rect.bin       SRM2 查表檔（格式見 driver/stereo_cam.c）
  calib.json     內部參數、畸變、R、T、f、B、重投影誤差、每對誤差
  rectified.png  校正後的左右影像並排，加水平線檢查同一點是否在同一列
用法：
  python stereo_calib.py <影像資料夾> [--cols 8] [--rows 5] [--square 30] [-o out] [--alpha 0]
                         [--intrinsics 已有的 calib.json]   相機被碰動時只重算 R、T
                         [--rect-f 焦距像素]              指定校正後焦距（預設：兩台相機焦距較大者）
"""
import argparse
import glob
import json
import os
import struct
import sys

import cv2
import numpy as np


def find_corners(img, size):
    """回傳 (N, 1, 2) float32 角點，找不到回傳 None。"""
    flags = cv2.CALIB_CB_EXHAUSTIVE | cv2.CALIB_CB_ACCURACY
    ok, c = cv2.findChessboardCornersSB(img, size, flags)
    if ok:
        return c.reshape(-1, 1, 2).astype(np.float32)
    ok, c = cv2.findChessboardCorners(img, size, cv2.CALIB_CB_ADAPTIVE_THRESH | cv2.CALIB_CB_NORMALIZE_IMAGE)
    if not ok:
        return None
    term = (cv2.TERM_CRITERIA_EPS + cv2.TERM_CRITERIA_MAX_ITER, 50, 0.01)
    return cv2.cornerSubPix(img, c, (5, 5), (-1, -1), term).reshape(-1, 1, 2)


def to_bilinear_map(mx, my, w, h):
    """浮點對應座標 → SRM2 項目：bit 0~23 左上角鄰點序號 y0 × w + x0，bit 24~27 / 28~31 為
    x、y 小數部分 × 16（0 ~ 15）。四個鄰點 (x0, y0)、(x0 + 1, y0)、(x0, y0 + 1)、(x0 + 1, y0 + 1)
    一定都在影像內。落在影像外（超過半個像素）為 0xFFFFFFFF。"""
    inside = (mx >= -0.5) & (mx <= w - 0.5) & (my >= -0.5) & (my <= h - 0.5)
    fields = []
    for m, n in ((mx, w), (my, h)):
        m = np.clip(m, 0, n - 1)
        q = np.rint(m * 16).astype(np.int64)          # 1/16 像素
        i0 = np.minimum(q // 16, n - 2)
        fr = np.minimum(q - 16 * i0, 15)              # 只在最後一行／列會截到 15/16
        fields.append((i0, fr))
    (x0, fx), (y0, fy) = fields
    e = (y0 * w + x0) | (fx << 24) | (fy << 28)
    return np.where(inside, e, 0xFFFFFFFF).astype("<u4"), inside.mean()


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("dir", help="L_*.pgm / R_*.pgm 所在資料夾")
    ap.add_argument("--cols", type=int, default=8, help="內角點數（橫），預設 8")
    ap.add_argument("--rows", type=int, default=5, help="內角點數（直），預設 5")
    ap.add_argument("--square", type=float, default=30.0, help="每格邊長 mm（以實際量到的為準），預設 30")
    ap.add_argument("--alpha", type=float, default=0.0,
                    help="stereoRectify alpha：0 = 只保留有效像素（放大），1 = 保留全部原始像素（有黑邊）")
    ap.add_argument("-o", "--out", default="calib_out", help="輸出資料夾")
    ap.add_argument("--rect-f", type=float, default=0,
                    help="校正後焦距（像素），預設取兩台相機焦距較大者")
    ap.add_argument("--intrinsics", metavar="calib.json",
                    help="沿用先前校正的各相機內部參數（相機被碰動、只需重算 R、T 時用；5 組以上即可）")
    a = ap.parse_args()

    size = (a.cols, a.rows)
    obj = np.zeros((a.cols * a.rows, 3), np.float32)
    obj[:, :2] = np.mgrid[0:a.cols, 0:a.rows].T.reshape(-1, 2) * (a.square / 1000.0)  # 公尺

    pairs = []
    for lp in sorted(glob.glob(os.path.join(a.dir, "L_*.pgm"))):
        rp = os.path.join(a.dir, "R_" + os.path.basename(lp)[2:])
        if os.path.exists(rp):
            pairs.append((lp, rp))
    if not pairs:
        sys.exit(f"{a.dir}: no L_*.pgm / R_*.pgm pairs")

    objs, ptsL, ptsR, used = [], [], [], []
    w = h = None
    for lp, rp in pairs:
        L = cv2.imread(lp, cv2.IMREAD_GRAYSCALE)
        R = cv2.imread(rp, cv2.IMREAD_GRAYSCALE)
        if w is None:
            h, w = L.shape
        cl, cr = find_corners(L, size), find_corners(R, size)
        tag = os.path.basename(lp)[2:-4]
        print(f"  {tag}: L {'ok' if cl is not None else '--'}  R {'ok' if cr is not None else '--'}")
        if cl is not None and cr is not None:
            # 棋盤格是 180° 對稱時，左右可能把角點排成相反順序：第一點→最後一點的方向相反就翻轉右圖
            vl, vr = cl[-1, 0] - cl[0, 0], cr[-1, 0] - cr[0, 0]
            if float(np.dot(vl, vr)) < 0:
                cr = cr[::-1].copy()
                print(f"  {tag}: right corner order reversed")
            objs.append(obj)
            ptsL.append(cl)
            ptsR.append(cr)
            used.append(tag)
    print(f"{len(used)} / {len(pairs)} pairs with the board found in both images, image {w}x{h}")
    min_pairs = 5 if a.intrinsics else 8
    if len(used) < min_pairs:
        sys.exit(f"need at least {min_pairs} usable pairs")

    # 2. 各自校正（k3 固定為 0：320x240 鏡頭小，高階畸變估不準）；或沿用先前的結果
    flags1 = cv2.CALIB_FIX_K3
    if a.intrinsics:
        old = json.load(open(a.intrinsics, encoding="utf-8"))
        if old["image"] != [w, h]:
            sys.exit(f"{a.intrinsics}: image size {old['image']} != {w}x{h}")
        KL, DL = np.array(old["K_left"]), np.array(old["dist_left"])
        KR, DR = np.array(old["K_right"]), np.array(old["dist_right"])
        eL, eR = old["rms_px"]["left"], old["rms_px"]["right"]
        print(f"intrinsics from {a.intrinsics}")
    else:
        eL, KL, DL, _, _ = cv2.calibrateCamera(objs, ptsL, (w, h), None, None, flags=flags1)
        eR, KR, DR, _, _ = cv2.calibrateCamera(objs, ptsR, (w, h), None, None, flags=flags1)

    # 3. 雙相機校正；誤差特別大的組數（角點錯配、模糊）剔除後重算
    term = (cv2.TERM_CRITERIA_EPS + cv2.TERM_CRITERIA_MAX_ITER, 200, 1e-7)
    while True:
        eS, KL, DL, KR, DR, Rm, T, E, F, _, _, perView = cv2.stereoCalibrateExtended(
            objs, ptsL, ptsR, KL, DL, KR, DR, (w, h), None, None,
            flags=cv2.CALIB_FIX_INTRINSIC, criteria=term)
        worst = int(np.argmax(perView.max(axis=1)))
        limit = max(1.0, 3 * float(np.median(perView.max(axis=1))))
        if perView[worst].max() <= limit or len(used) <= min_pairs:
            break
        print(f"  drop pair {used[worst]}: {perView[worst, 0]:.2f}/{perView[worst, 1]:.2f} px (limit {limit:.2f})")
        for lst in (objs, ptsL, ptsR, used):
            del lst[worst]
    # 剔除後各自的內部參數也用剩下的組數重算一次
    if not a.intrinsics:
        eL, KL, DL, _, _ = cv2.calibrateCamera(objs, ptsL, (w, h), None, None, flags=flags1)
        eR, KR, DR, _, _ = cv2.calibrateCamera(objs, ptsR, (w, h), None, None, flags=flags1)
    eS, KL, DL, KR, DR, Rm, T, E, F, _, _, perView = cv2.stereoCalibrateExtended(
        objs, ptsL, ptsR, KL, DL, KR, DR, (w, h), None, None,
        flags=cv2.CALIB_FIX_INTRINSIC, criteria=term)
    print(f"{len(used)} pairs used")

    # 4. 校正轉換
    R1, R2, P1, P2, Q, roi1, roi2 = cv2.stereoRectify(
        KL, DL, KR, DR, (w, h), Rm, T, flags=cv2.CALIB_ZERO_DISPARITY, alpha=a.alpha)
    # 校正後焦距：主點不動，焦距（與 P2 的 f × B 項）等比例縮放
    f_new = a.rect_f if a.rect_f > 0 else max(KL[0, 0], KR[0, 0])
    s = f_new / P1[0, 0]
    for P in (P1, P2):
        P[0, 0] *= s
        P[1, 1] *= s
        P[0, 3] *= s
    f = float(P1[0, 0])
    B = float(-P2[0, 3] / P2[0, 0])
    print(f"rectified f {f:.1f} px: left x{f / KL[0, 0]:.2f}, right x{f / KR[0, 0]:.2f}")          # 公尺；左相機在左時為正
    if B <= 0:
        print("WARNING: baseline is negative: left/right cameras are swapped (use -l/-r of stereo_cam)")

    # 5. 查表
    m1x, m1y = cv2.initUndistortRectifyMap(KL, DL, R1, P1, (w, h), cv2.CV_32FC1)
    m2x, m2y = cv2.initUndistortRectifyMap(KR, DR, R2, P2, (w, h), cv2.CV_32FC1)
    idxL, inL = to_bilinear_map(m1x, m1y, w, h)
    idxR, inR = to_bilinear_map(m2x, m2y, w, h)

    os.makedirs(a.out, exist_ok=True)
    with open(os.path.join(a.out, "rect.bin"), "wb") as fp:
        fp.write(b"SRM2" + struct.pack("<IIff", w, h, f, abs(B)))
        fp.write(idxL.tobytes())
        fp.write(idxR.tobytes())

    # 校正品質：校正後左右對應角點的列差（應 < 0.5 像素）
    dy = []
    for cl, cr in zip(ptsL, ptsR):
        ul = cv2.undistortPoints(cl, KL, DL, R=R1, P=P1)
        ur = cv2.undistortPoints(cr, KR, DR, R=R2, P=P2)
        dy.append(np.abs(ul[:, 0, 1] - ur[:, 0, 1]))
    dy = np.concatenate(dy)

    res = {
        "image": [w, h], "board_inner_corners": [a.cols, a.rows], "square_mm": a.square,
        "pairs_used": used,
        "rms_px": {"left": eL, "right": eR, "stereo": eS},
        "per_pair_rms_px": {t: [float(v[0]), float(v[1])] for t, v in zip(used, perView)},
        "K_left": KL.tolist(), "dist_left": DL.ravel().tolist(),
        "K_right": KR.tolist(), "dist_right": DR.ravel().tolist(),
        "R": Rm.tolist(), "T_m": T.ravel().tolist(),
        "rect_f_px": f, "baseline_m": abs(B),
        "Z_min_m (d=127)": f * abs(B) / 127,
        "rectified_row_error_px": {"mean": float(dy.mean()), "max": float(dy.max())},
        "valid_pixels": {"left": float(inL), "right": float(inR)},
    }
    with open(os.path.join(a.out, "calib.json"), "w", encoding="utf-8") as fp:
        json.dump(res, fp, indent=2)

    # 預覽：第一對校正後並排 + 水平線
    L = cv2.imread(pairs[0][0], cv2.IMREAD_GRAYSCALE)
    R = cv2.imread(pairs[0][1], cv2.IMREAD_GRAYSCALE)
    rl = cv2.remap(L, m1x, m1y, cv2.INTER_LINEAR)
    rr = cv2.remap(R, m2x, m2y, cv2.INTER_LINEAR)
    view = cv2.cvtColor(np.hstack([rl, rr]), cv2.COLOR_GRAY2BGR)
    for y in range(10, h, 20):
        cv2.line(view, (0, y), (2 * w - 1, y), (0, 200, 0), 1)
    cv2.imwrite(os.path.join(a.out, "rectified.png"), cv2.resize(view, None, fx=2, fy=2,
                                                                 interpolation=cv2.INTER_NEAREST))

    worst = sorted(res["per_pair_rms_px"].items(), key=lambda kv: -max(kv[1]))[:3]
    print(f"RMS reprojection error: left {eL:.3f}  right {eR:.3f}  stereo {eS:.3f} px")
    print(f"worst pairs (L, R px): " + ", ".join(f"{t} {v[0]:.2f}/{v[1]:.2f}" for t, v in worst))
    print(f"rectified f = {f:.1f} px, baseline B = {abs(B) * 100:.2f} cm, "
          f"Z_min (d = 127) = {res['Z_min_m (d=127)']:.3f} m")
    print(f"row error after rectification: mean {dy.mean():.3f}  max {dy.max():.3f} px")
    print(f"valid pixels: left {inL * 100:.1f} %  right {inR * 100:.1f} %")
    print(f"wrote {a.out}/rect.bin, calib.json, rectified.png")


if __name__ == "__main__":
    main()
