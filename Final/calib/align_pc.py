"""
align_pc.py - 在電腦上即時檢查兩台攝影機的相對角度是否和校正時一致

兩台攝影機的 Hub 暫時改接電腦。程式用校正結果 rect.bin 把左右影像校正（rectify）後並排顯示，
並畫上水平線。拿棋盤格在相機前，畫面下方會顯示：
  dy    左右同一個角點的垂直差（像素）：相機上下傾斜（pitch）不一致時會偏離 0
  roll  dy 隨水平位置的變化（像素 / 100 像素）：相機左右歪斜（roll）不一致時會偏離 0
  Z     由視差算出的距離，與由格子大小算出的距離；兩者差很多時代表相機左右轉向（yaw）變了
目標：|dy| < 1、|roll| < 0.5，文字會變綠色。

按鍵（先用滑鼠點一下預覽視窗）：s 左右交換　q 結束
用法：python align_pc.py [-m calib_out/rect.bin] [--left 0] [--right 1]
"""
import argparse
import struct

import cv2
import numpy as np

BOARD = (8, 5)
SQUARE_M = 0.03


def load_map(path):
    """SRM1（最近鄰序號）或 SRM2（雙線性：bit 0~23 序號、24~27 / 28~31 為 x、y 小數 × 16）"""
    raw = open(path, "rb").read()
    if raw[:4] not in (b"SRM1", b"SRM2"):
        raise SystemExit(f"{path}: not an SRM1/SRM2 map")
    bil = raw[:4] == b"SRM2"
    w, h = struct.unpack("<II", raw[4:12])
    f, B = struct.unpack("<ff", raw[12:20])
    n = w * h
    maps = []
    for k in range(2):
        m = np.frombuffer(raw, "<u4", n, 20 + 4 * n * k)
        ok = m != 0xFFFFFFFF
        if bil:
            maps.append((m & 0xFFFFFF, ok, ((m >> 24) & 15).astype(np.int32), (m >> 28).astype(np.int32)))
        else:
            maps.append((m, ok, None, None))
    return w, h, f, B, maps


def remap(gray, m, w, h):
    mm, ok, fx, fy = m
    g = gray.reshape(-1).astype(np.int32)
    out = np.zeros(w * h, np.uint8)
    i = mm[ok]
    if fx is None:
        out[ok] = g[i]
    else:
        ax, ay = fx[ok], fy[ok]
        top = g[i] * (16 - ax) + g[i + 1] * ax
        bot = g[i + w] * (16 - ax) + g[i + w + 1] * ax
        out[ok] = (top * (16 - ay) + bot * ay + 128) >> 8
    return out.reshape(h, w)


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
    # SB 版對手指遮住邊角、模糊較不敏感，且本身已是次像素精度
    ok, c = cv2.findChessboardCornersSB(gray, BOARD, cv2.CALIB_CB_NORMALIZE_IMAGE)
    return c.reshape(-1, 2) if ok else None


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("-m", "--map", default="calib_out/rect.bin")
    ap.add_argument("--left", type=int, default=0)
    ap.add_argument("--right", type=int, default=1)
    a = ap.parse_args()

    w, h, f, B, maps = load_map(a.map)
    cams = [open_cam(a.left, w, h), open_cam(a.right, w, h)]
    S = 2                                  # 顯示放大倍率
    hist = []                              # 最近幾次的 (dy, roll)，平滑顯示用
    while True:
        frames = []
        for c in cams:
            ok, img = c.read()
            if not ok or img.shape[1] != w or img.shape[0] != h:
                raise SystemExit("camera read failed or wrong size")
            frames.append(cv2.cvtColor(img, cv2.COLOR_BGR2GRAY))
        L = remap(frames[0], maps[0], w, h)
        R = remap(frames[1], maps[1], w, h)

        view = cv2.cvtColor(np.hstack([L, R]), cv2.COLOR_GRAY2BGR)
        view = cv2.resize(view, None, fx=S, fy=S, interpolation=cv2.INTER_NEAREST)
        for y in range(0, h, 20):
            cv2.line(view, (0, y * S), (2 * w * S, y * S), (0, 160, 0), 1)
        cv2.line(view, (w * S, 0), (w * S, h * S), (255, 255, 255), 1)

        cl, cr = find(L), find(R)
        lines = []
        color = (0, 200, 255)
        if cl is not None and cr is not None:
            if np.dot(cl[-1] - cl[0], cr[-1] - cr[0]) < 0:
                cr = cr[::-1]
            dy = cl[:, 1] - cr[:, 1]
            roll = np.polyfit(cl[:, 0], dy, 1)[0] * 100
            hist = (hist + [(dy.mean(), roll)])[-8:]
            dym, rollm = np.mean(hist, axis=0)
            d = (cl[:, 0] - cr[:, 0]).mean()
            sq = np.median(np.hypot(*np.diff(cl.reshape(BOARD[1], BOARD[0], 2), axis=1)
                                     .reshape(-1, 2).T))
            z_size = f * SQUARE_M / sq
            for p in cl:
                cv2.circle(view, (int(p[0] * S), int(p[1] * S)), 3, (0, 0, 255), -1)
            for p in cr:
                cv2.circle(view, (int((p[0] + w) * S), int(p[1] * S)), 3, (0, 0, 255), -1)
            good = abs(dym) < 1 and abs(rollm) < 0.5
            color = (0, 220, 0) if good else (0, 0, 255)
            hint_dy = "" if abs(dym) < 1 else ("  (R image too LOW: tilt R up / L down)" if dym < 0
                                                else "  (R image too HIGH: tilt R down / L up)")
            lines.append(f"dy {dym:+.2f} px{hint_dy}")
            lines.append(f"roll {rollm:+.2f} px/100px" + ("" if abs(rollm) < 0.5 else "  (one camera is twisted)"))
            if d > 0:
                lines.append(f"d {d:.1f} px  Z(disparity) {f * B / d:.3f} m  Z(square size) {z_size:.3f} m")
            else:
                lines.append(f"d {d:.1f} px  <= 0: left/right swapped? press s")
            lines.append("OK - angle matches calibration" if good else "adjust until text turns green")
        else:
            hist = []
            lines.append(f"corners found: L {'yes' if cl is not None else 'NO'}   "
                         f"R {'yes' if cr is not None else 'NO'}")
            lines.append("both must be yes: keep fingers off the squares, hold flat, 50-80 cm")

        bar = np.zeros((26 * len(lines) + 10, view.shape[1], 3), np.uint8)
        for i, t in enumerate(lines):
            cv2.putText(bar, t, (10, 24 + 26 * i), cv2.FONT_HERSHEY_SIMPLEX, 0.65, color, 2)
        cv2.imshow("stereo alignment check (q quit, s swap)", np.vstack([view, bar]))
        key = cv2.waitKey(1) & 0xFF
        if key == ord("q"):
            break
        if key == ord("s"):
            cams.reverse()
            hist = []
    for c in cams:
        c.release()
    cv2.destroyAllWindows()


if __name__ == "__main__":
    main()
