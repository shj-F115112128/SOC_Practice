"""
capture_pc.py - 在電腦上即時預覽兩台攝影機並自動拍攝校正照片

兩台攝影機的 Hub 暫時改接電腦（相機彼此的位置不變，校正結果可直接用在板子上）。
畫面：左右影像並排、找到的棋盤格角點、估計距離，以及已拍位置的覆蓋圖。
自動拍攝：兩台都看到整張棋盤格、且棋盤格靜止約 0.7 秒、且和已拍的位置不同時，自動存一組。
存成 L_xxxxx.pgm / R_xxxxx.pgm（灰階，與板子上 stereo_cam -N 的格式相同），交給 stereo_calib.py。

按鍵：s 左右交換　space 強制存一組　q 結束
用法：python capture_pc.py [--left 0] [--right 1] [-o calib_photos] [--size 320x240]
"""
import argparse
import glob
import os
import time

import cv2
import numpy as np

BOARD = (8, 5)
SQUARE_M = 0.03
F_GUESS = 352.0          # 320x240 時的概略焦距（校正前只用來估距離）


def open_cam(idx, w, h):
    cap = cv2.VideoCapture(idx, cv2.CAP_DSHOW)
    cap.set(cv2.CAP_PROP_FOURCC, cv2.VideoWriter_fourcc(*"YUY2"))
    cap.set(cv2.CAP_PROP_FRAME_WIDTH, w)
    cap.set(cv2.CAP_PROP_FRAME_HEIGHT, h)
    cap.set(cv2.CAP_PROP_FPS, 30)
    if not cap.isOpened():
        raise SystemExit(f"camera {idx} cannot be opened")
    return cap


def find(gray):
    ok, c = cv2.findChessboardCorners(gray, BOARD, cv2.CALIB_CB_ADAPTIVE_THRESH |
                                      cv2.CALIB_CB_NORMALIZE_IMAGE | cv2.CALIB_CB_FAST_CHECK)
    if not ok:
        return None
    term = (cv2.TERM_CRITERIA_EPS + cv2.TERM_CRITERIA_MAX_ITER, 30, 0.01)
    c = cv2.cornerSubPix(gray, c, (5, 5), (-1, -1), term)
    return c.reshape(-1, 1, 2).astype(np.float32)   # OpenCV 5 可能回傳 (N, 2)


def describe(c):
    p = c.reshape(BOARD[1], BOARD[0], 2)
    sx = np.linalg.norm(p[:, 1:] - p[:, :-1], axis=2).mean()
    sy = np.linalg.norm(p[1:] - p[:-1], axis=2).mean()
    return F_GUESS * SQUARE_M / max(sx, sy), p.reshape(-1, 2).mean(0), sx / sy


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--left", type=int, default=0)
    ap.add_argument("--right", type=int, default=1)
    ap.add_argument("-o", "--out", default="calib_photos")
    ap.add_argument("--size", default="320x240")
    a = ap.parse_args()
    w, h = map(int, a.size.split("x"))
    os.makedirs(a.out, exist_ok=True)
    n = len(glob.glob(os.path.join(a.out, "L_*.pgm")))

    caps = [open_cam(a.left, w, h), open_cam(a.right, w, h)]
    saved = []                       # (centre x, centre y, distance, ratio) of saved poses
    still_since, last_c = None, None
    cover = np.zeros((h, w), np.uint8)
    flash = 0

    while True:
        grays = []
        for cap in caps:
            ok, frame = cap.read()
            if not ok:
                raise SystemExit("camera read failed")
            if frame.shape[1] != w or frame.shape[0] != h:
                frame = cv2.resize(frame, (w, h))
            grays.append(cv2.cvtColor(frame, cv2.COLOR_BGR2GRAY))
        cs = [find(g) for g in grays]
        view = cv2.cvtColor(np.hstack(grays), cv2.COLOR_GRAY2BGR)
        view = cv2.resize(view, None, fx=2, fy=2)
        msg, col = "board not seen by both cameras", (0, 0, 255)

        for i, c in enumerate(cs):
            if c is not None:
                cc = c * 2
                cc[:, 0, 0] += i * 2 * w
                cv2.drawChessboardCorners(view, BOARD, cc, True)

        if cs[0] is not None and cs[1] is not None:
            dist, cen, ratio = describe(cs[0])
            moving = last_c is None or np.abs(cs[0] - last_c).max() > 1.0
            last_c = cs[0]
            now = time.time()
            if moving:
                still_since = now
            novel = all(np.hypot(*(cen - np.array(s[:2]))) > 35 or abs(dist - s[2]) > 0.15 * s[2]
                        or abs(ratio - s[3]) > 0.12 for s in saved)
            msg = f"distance ~{dist:.2f} m   "
            if not novel:
                msg += "already have this pose: move / tilt"
                col = (0, 200, 255)
            elif now - still_since < 0.7:
                msg += "hold still..."
                col = (0, 255, 255)
            else:
                msg += "SAVED"
                col = (0, 255, 0)
        else:
            last_c = None

        key = cv2.waitKey(1) & 0xFF
        force = key == ord(" ") and cs[0] is not None and cs[1] is not None
        if (msg.endswith("SAVED") or force):
            cv2.imwrite(os.path.join(a.out, f"L_{n:05d}.pgm"), grays[0])
            cv2.imwrite(os.path.join(a.out, f"R_{n:05d}.pgm"), grays[1])
            dist, cen, ratio = describe(cs[0])
            saved.append((cen[0], cen[1], dist, ratio))
            hull = cv2.convexHull(cs[0].astype(np.int32))
            cv2.fillConvexPoly(cover, hull, 255)
            n += 1
            flash = 6
            still_since = time.time() + 1e9   # wait for movement before next auto save
        if key == ord("s"):
            caps.reverse()
        if key == ord("q"):
            break

        # 覆蓋圖：左相機畫面中已被棋盤格涵蓋的區域（越完整校正越準）
        cov = cv2.resize(cv2.cvtColor(cover, cv2.COLOR_GRAY2BGR), (w // 2, h // 2))
        cov[cov[:, :, 0] > 0] = (0, 160, 0)
        cv2.rectangle(cov, (0, 0), (w // 2 - 1, h // 2 - 1), (255, 255, 255), 1)
        view[8:8 + h // 2, 8:8 + w // 2] = cov
        if flash:
            cv2.rectangle(view, (0, 0), (view.shape[1] - 1, view.shape[0] - 1), (0, 255, 0), 12)
            flash -= 1
        bar = np.zeros((70, view.shape[1], 3), np.uint8)
        cv2.putText(bar, msg, (12, 30), cv2.FONT_HERSHEY_SIMPLEX, 0.9, col, 2)
        cv2.putText(bar, f"saved {n}   coverage {100 * (cover > 0).mean():.0f}%   "
                    f"[s] swap L/R  [space] save  [q] quit   LEFT | RIGHT",
                    (12, 60), cv2.FONT_HERSHEY_SIMPLEX, 0.6, (255, 255, 255), 1)
        cv2.imshow("stereo calibration capture", np.vstack([view, bar]))

    for cap in caps:
        cap.release()
    cv2.destroyAllWindows()
    print(f"{n} pairs in {a.out}")


if __name__ == "__main__":
    main()
