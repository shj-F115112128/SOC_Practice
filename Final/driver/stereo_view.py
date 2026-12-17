"""
stereo_view.py - 在電腦上顯示板子 stereo_cam -T 傳來的畫面（左右圖、硬體視差、濾波後視差、距離）

電腦端先執行（等待板子連線），板子再執行 stereo_cam ... -T <電腦IP>:5002。封包格式見 driver/net_view.h。
畫面排版與 HDMI 相同：左上左圖、右上右圖、左下 FPGA 視差、右下濾波後視差（有 -C 時為左右一致性檢查 + 有效值中值）。
視差以 jet 色表顯示：遠（d 小）藍、近（d 大）紅，0（無效）為黑。
用法：
  python stereo_view.py [--port 5002] [--scale 2]
  視窗內按 q 結束、s 存目前畫面成 PNG
"""
import argparse
import socket
import struct
import time

import cv2
import numpy as np

HDR = struct.Struct("<4sIII6fI")


def recv_exact(conn, n):
    buf = bytearray(n)
    view = memoryview(buf)
    got = 0
    while got < n:
        r = conn.recv_into(view[got:], n - got)
        if r == 0:
            raise ConnectionError("board closed the connection")
        got += r
    return bytes(buf)


def jet(d):
    c = cv2.applyColorMap(np.clip(d.astype(np.int32) * 2, 0, 255).astype(np.uint8), cv2.COLORMAP_JET)
    c[d == 0] = 0
    return c


def median_valid(d):
    """3x3 內有效值（非 0）的中位數，少於 3 個有效值維持 0（與 hdmi_out.c 相同）"""
    h, w = d.shape
    p = np.pad(d, 1)
    st = np.stack([p[dy:dy + h, dx:dx + w] for dy in range(3) for dx in range(3)]).astype(np.int16)
    n = (st > 0).sum(0)
    st = np.sort(st, axis=0)                          # 0 排在前面，有效值在第 9-n ~ 8 個
    k = np.clip(9 - n + n // 2, 0, 8)
    out = np.take_along_axis(st, k[None], 0)[0]
    out[n < 3] = 0
    return out.astype(np.uint8)


def label(img, text, scale):
    cv2.rectangle(img, (0, 0), (int(len(text) * 9 * scale) + 8, int(18 * scale)), (20, 20, 20), -1)
    cv2.putText(img, text, (4, int(14 * scale)), cv2.FONT_HERSHEY_SIMPLEX, 0.45 * scale, (255, 255, 255), 1,
                cv2.LINE_AA)
    return img


def render(hdr, planes, scale):
    _, w, h, flags, z, d, inl, lr, fps, hw, _ = hdr
    L, R, D = planes[:3]
    C = planes[3] if flags & 1 else None
    big = lambda im: cv2.resize(im, (w * scale, h * scale), interpolation=cv2.INTER_NEAREST)
    g = lambda im: cv2.cvtColor(im, cv2.COLOR_GRAY2BGR)
    if C is not None:
        filt, ftitle = median_valid(C), "LR CHECK + MEDIAN"
    else:
        filt, ftitle = cv2.medianBlur(D, 3), "MEDIAN 3X3"
    rw, rh = w // 4, h // 4
    x0, y0 = (w - rw) // 2 * scale, (h - rh) // 2 * scale
    tiles = [label(big(g(L)), "LEFT", scale), label(big(g(R)), "RIGHT", scale),
             label(big(jet(D)), "DISPARITY FPGA", scale), label(big(jet(filt)), ftitle, scale)]
    for i, t in enumerate(tiles):
        cv2.rectangle(t, (x0, y0), (x0 + rw * scale - 1, y0 + rh * scale - 1),
                      (60, 200, 255) if i == 0 else (255, 255, 255), 1)
    grid = np.vstack([np.hstack(tiles[:2]), np.hstack(tiles[2:])])
    top = np.full((int(70 * scale / 2) + 40, grid.shape[1], 3), 20, np.uint8)
    zt = f"Z {z:.2f} m" if z > 0 else "Z --"
    cv2.putText(top, zt, (10, top.shape[0] - 14), cv2.FONT_HERSHEY_SIMPLEX, 1.6, (60, 200, 255), 3, cv2.LINE_AA)
    info = f"d {d:.1f} px  in {100 * inl:.0f}%" + (f"  LR {100 * lr:.0f}%" if C is not None else "")
    cv2.putText(top, info, (grid.shape[1] // 2 - 40, top.shape[0] // 2 - 6), cv2.FONT_HERSHEY_SIMPLEX, 0.7,
                (255, 255, 255), 1, cv2.LINE_AA)
    cv2.putText(top, f"{fps:.1f} fps  hw {hw:.2f} ms", (grid.shape[1] // 2 - 40, top.shape[0] - 14),
                cv2.FONT_HERSHEY_SIMPLEX, 0.7, (255, 255, 255), 1, cv2.LINE_AA)
    cv2.putText(top, "STEREO DEPTH  Zybo Z7-20  Census 5x5  D=128", (10, 22), cv2.FONT_HERSHEY_SIMPLEX, 0.55,
                (170, 170, 170), 1, cv2.LINE_AA)
    return np.vstack([top, grid])


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--port", type=int, default=5002)
    ap.add_argument("--scale", type=int, default=2, help="每個像素放大倍數，預設 2")
    a = ap.parse_args()

    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind(("0.0.0.0", a.port))
    srv.listen(1)
    cv2.namedWindow("stereo_view", cv2.WINDOW_AUTOSIZE)
    print(f"waiting for the board on port {a.port} (stereo_cam ... -T <this PC's IP>:{a.port})")
    while True:
        srv.settimeout(0.1)
        try:
            conn, peer = srv.accept()
        except socket.timeout:
            if (cv2.waitKey(30) & 0xFF) == ord("q"):
                return
            continue
        conn.settimeout(None)
        print("connected:", peer)
        n, t0, rate = 0, time.time(), 0.0
        try:
            while True:
                hdr = HDR.unpack(recv_exact(conn, HDR.size))
                if hdr[0] != b"SVF1":
                    raise ConnectionError("bad packet")
                w, h, flags = hdr[1], hdr[2], hdr[3]
                k = 4 if flags & 1 else 3
                raw = recv_exact(conn, w * h * k)
                planes = [np.frombuffer(raw, np.uint8, w * h, i * w * h).reshape(h, w) for i in range(k)]
                img = render(hdr, planes, a.scale)
                n += 1
                if time.time() - t0 >= 1:
                    rate, n, t0 = n / (time.time() - t0), 0, time.time()
                cv2.putText(img, f"PC {rate:.1f} fps", (img.shape[1] - 150, 22), cv2.FONT_HERSHEY_SIMPLEX, 0.55,
                            (170, 170, 170), 1, cv2.LINE_AA)
                cv2.imshow("stereo_view", img)
                key = cv2.waitKey(1) & 0xFF
                if key == ord("q"):
                    return
                if key == ord("s"):
                    name = time.strftime("stereo_view_%H%M%S.png")
                    cv2.imwrite(name, img)
                    print("saved", name)
        except (ConnectionError, OSError) as e:
            print("disconnected:", e)
        finally:
            conn.close()


if __name__ == "__main__":
    main()
