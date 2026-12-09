"""立體視覺深度估測的 golden model（位元精確，硬體輸出必須逐像素相同）

演算法定義（硬體照此實作）：
  輸入    8-bit 灰階左圖 L、右圖 R，大小 W x H
  Census  5x5 視窗，中心 c = I(y, x)；24 個鄰居依 (dy, dx) 由上到下、由左到右排列（略過中心），
          第一個鄰居 (-2, -2) 為 bit 23（MSB），最後一個 (+2, +2) 為 bit 0；鄰居 < 中心 記 1
          只在 2 <= x <= W-3、2 <= y <= H-3 計算，其餘 census = 0（無效）
  Cost    C(d) = popcount(CL(y, x) XOR CR(y, x-d))，d = 0 .. D-1
          x-d < 2（右圖 census 無效）時 C(d) = 31，大於任何有效值（最大 24）
  Aggr    （選配，--aggr）每個 d 的 cost 在 5x5 範圍加總，邊界外視為 0
  WTA     取 C(d) 最小的 d；同分取較小的 d
  輸出    8-bit 視差；census 無效的像素輸出 0

用法：
  python stereo_golden.py convert <資料夾>        把 Middlebury 原檔轉成 data/ 的灰階 PGM
  python stereo_golden.py run <場景> [--aggr]     計算視差並和 ground truth 比較
  python stereo_golden.py vectors <輸出資料夾>    產生 VHDL 單元測試向量
  python stereo_golden.py stream <場景> <輸出資料夾> [D] [WxH]   產生整張影像的串流測試向量
  python stereo_golden.py memimg <場景> <輸出資料夾> <SRC_L> <SRC_R> [WxH]
                                                  產生 AXI 記憶體模型的初始內容（左右圖放在 DDR 位址 SRC_L、SRC_R）
  python stereo_golden.py bin <場景> <輸出資料夾> [D]       產生上板測試用的左右圖與 golden 視差（原始 byte）
  python stereo_golden.py cmpbin <場景> <板子輸出 .bin> [D]  板子讀回的視差和 golden 逐像素比較
"""
import sys
from pathlib import Path

import numpy as np
from PIL import Image

DATA = Path(__file__).resolve().parent.parent / "data"
INVALID_COST = 31

# 場景：左圖、右圖、ground truth、ground truth 縮放倍數、視差範圍 D
SCENES = {
    "tsukuba": ("scene1.row3.col3.ppm", "scene1.row3.col4.ppm", "truedisp.row3.col3.pgm", 16, 16),
    "teddy": ("teddy_im2.png", "teddy_im6.png", "teddy_disp2.png", 4, 64),
    "cones": ("cones_im2.png", "cones_im6.png", "cones_disp2.png", 4, 64),
}

# 24 個鄰居的 (dy, dx)，索引 0 對應 bit 23
NEIGHBORS = [(dy, dx) for dy in range(-2, 3) for dx in range(-2, 3) if (dy, dx) != (0, 0)]


def to_gray(img):
    """RGB → 8-bit 灰階：Y = (77R + 150G + 29B + 128) >> 8"""
    a = np.asarray(img.convert("RGB"), dtype=np.uint32)
    return ((77 * a[..., 0] + 150 * a[..., 1] + 29 * a[..., 2] + 128) >> 8).astype(np.uint8)


def read_pgm(path):
    return np.asarray(Image.open(path), dtype=np.uint8)


def write_pgm(path, a):
    Image.fromarray(np.asarray(a, dtype=np.uint8), mode="L").save(path)


def census(img):
    """5x5 census，回傳 uint32 陣列（只用低 24 bit）"""
    h, w = img.shape
    out = np.zeros((h, w), dtype=np.uint32)
    c = img[2:h - 2, 2:w - 2].astype(np.int16)
    acc = np.zeros_like(c, dtype=np.uint32)
    for i, (dy, dx) in enumerate(NEIGHBORS):
        n = img[2 + dy:h - 2 + dy, 2 + dx:w - 2 + dx].astype(np.int16)
        acc |= (n < c).astype(np.uint32) << np.uint32(23 - i)
    out[2:h - 2, 2:w - 2] = acc
    return out


def popcount24(v):
    v = v.astype(np.uint32)
    cnt = np.zeros(v.shape, dtype=np.uint32)
    for b in range(24):
        cnt += (v >> np.uint32(b)) & np.uint32(1)
    return cnt


def cost_volume(cl, cr, dmax):
    """回傳 shape (D, H, W) 的 cost；無效位置為 31"""
    h, w = cl.shape
    cost = np.full((dmax, h, w), INVALID_COST, dtype=np.uint32)
    for d in range(dmax):
        lo = max(2, d + 2)                     # x-d >= 2
        if lo > w - 3:
            continue
        cost[d, :, lo:w - 2] = popcount24(cl[:, lo:w - 2] ^ cr[:, lo - d:w - 2 - d])
    return cost


def aggregate(cost):
    """每個 d 做 5x5 box sum，邊界外為 0"""
    d, h, w = cost.shape
    pad = np.zeros((d, h + 4, w + 4), dtype=np.uint32)
    pad[:, 2:h + 2, 2:w + 2] = cost
    out = np.zeros_like(cost)
    for dy in range(5):
        for dx in range(5):
            out += pad[:, dy:dy + h, dx:dx + w]
    return out


def wta(cost):
    """argmin over d；np.argmin 在同分時回傳最小索引，與硬體一致"""
    return np.argmin(cost, axis=0).astype(np.uint8)


def disparity(left, right, dmax, aggr=False):
    cl, cr = census(left), census(right)
    cost = cost_volume(cl, cr, dmax)
    if aggr:
        cost = aggregate(cost)
    disp = wta(cost)
    h, w = left.shape
    valid = np.zeros((h, w), dtype=bool)
    valid[2:h - 2, 2:w - 2] = True
    disp[~valid] = 0
    return disp


def evaluate(disp, gt, scale, border=10):
    """bad pixel %：ground truth 有值的像素中，誤差 > 1 的比例（排除四周 border 像素）"""
    g = gt.astype(np.float32) / scale
    mask = gt > 0
    mask[:border, :] = mask[-border:, :] = False
    mask[:, :border] = mask[:, -border:] = False
    err = np.abs(disp.astype(np.float32) - g)
    return 100.0 * np.count_nonzero(err[mask] > 1.0) / np.count_nonzero(mask)


def cmd_convert(src):
    src = Path(src)
    DATA.mkdir(exist_ok=True)
    for name, (lf, rf, gf, _, _) in SCENES.items():
        write_pgm(DATA / f"{name}_L.pgm", to_gray(Image.open(src / lf)))
        write_pgm(DATA / f"{name}_R.pgm", to_gray(Image.open(src / rf)))
        write_pgm(DATA / f"{name}_gt.pgm", read_pgm(src / gf))
        print(f"{name}: {read_pgm(DATA / f'{name}_L.pgm').shape[::-1]}")


def cmd_run(name, aggr):
    _, _, _, scale, dmax = SCENES[name]
    left, right = read_pgm(DATA / f"{name}_L.pgm"), read_pgm(DATA / f"{name}_R.pgm")
    gt = read_pgm(DATA / f"{name}_gt.pgm")
    disp = disparity(left, right, dmax, aggr)
    tag = "_aggr" if aggr else ""
    write_pgm(DATA / f"{name}_disp{tag}.pgm", disp)
    vis = (disp.astype(np.uint32) * 255 // (dmax - 1)).astype(np.uint8)
    write_pgm(DATA / f"{name}_disp{tag}_vis.pgm", vis)
    print(f"{name}  D={dmax}  aggr={aggr}  bad pixel = {evaluate(disp, gt, scale):.2f} %")


def cmd_vectors(outdir, n=2000, seed=1):
    """census / hamming / WTA 的單元測試向量（整數，空白分隔）"""
    out = Path(outdir)
    out.mkdir(parents=True, exist_ok=True)
    rng = np.random.default_rng(seed)
    left, right = read_pgm(DATA / "tsukuba_L.pgm"), read_pgm(DATA / "tsukuba_R.pgm")
    h, w = left.shape
    cl, cr = census(left), census(right)

    # census：25 個像素（列優先，索引 0 = (-2,-2)）→ 24-bit census
    with open(out / "census.txt", "w", newline="\n") as f:
        for k in range(n):
            if k < 4:                          # 特例：全平、全亮鄰居、全暗鄰居、交錯
                win = [np.full(25, 128), np.r_[np.full(12, 255), 128, np.full(12, 255)],
                       np.r_[np.full(12, 0), 128, np.full(12, 0)], np.arange(25) * 10][k]
                win = np.asarray(win, dtype=np.int64)
                c = int(win[12])
                exp = sum(1 << (23 - i) for i, v in enumerate(np.r_[win[:12], win[13:]]) if v < c)
            else:
                y, x = rng.integers(2, h - 2), rng.integers(2, w - 2)
                win = left[y - 2:y + 3, x - 2:x + 3].reshape(-1)
                exp = int(cl[y, x])
            f.write(" ".join(str(int(v)) for v in win) + f" {exp}\n")

    # hamming：兩個 census → popcount(XOR)
    with open(out / "hamming.txt", "w", newline="\n") as f:
        special = [(0, 0), (0xFFFFFF, 0), (0xAAAAAA, 0x555555), (0x800001, 0x000000)]
        for k in range(n):
            if k < len(special):
                a, b = special[k]
            else:
                y, x = rng.integers(2, h - 2), rng.integers(2, w - 2)
                d = rng.integers(0, min(16, x - 1))
                a, b = int(cl[y, x]), int(cr[y, x - d])
            f.write(f"{a} {b} {bin(a ^ b).count('1')}\n")

    # WTA：D 個 cost → argmin（同分取小）。D = 16、64、128 各一份
    for dmax in (16, 64, 128):
        cost = cost_volume(cl, cr, dmax)
        with open(out / f"wta_d{dmax}.txt", "w", newline="\n") as f:
            for k in range(n):
                if k < 3:                      # 全同分、最後一個最小、多個同分最小
                    v = [np.full(dmax, 7), np.r_[np.full(dmax - 1, 9), 3],
                         np.r_[np.full(dmax // 2, 5), np.full(dmax // 2, 2)]][k]
                elif k < 200:                  # 小值域強迫大量同分
                    v = rng.integers(0, 4, dmax)
                else:
                    y, x = rng.integers(2, h - 2), rng.integers(2, w - 2)
                    v = cost[:, y, x]
                v = np.asarray(v, dtype=np.int64)
                f.write(" ".join(str(int(c)) for c in v) + f" {int(np.argmin(v))}\n")
    print(f"vectors → {out}")


def cmd_stream(name, outdir, dmax=None, crop=None):
    """整張影像的串流向量：<場景>_in.txt（第一行 W H，之後每行 L R）、<場景>_d<D>_exp.txt（W*H 個視差）
    crop = (W, H) 時取左上角子影像，給快速測試用"""
    out = Path(outdir)
    out.mkdir(parents=True, exist_ok=True)
    left, right = read_pgm(DATA / f"{name}_L.pgm"), read_pgm(DATA / f"{name}_R.pgm")
    if crop:
        left, right = left[:crop[1], :crop[0]], right[:crop[1], :crop[0]]
        name = f"{name}_{crop[0]}x{crop[1]}"
    dmax = dmax or SCENES[name.split("_")[0]][4]
    h, w = left.shape
    disp = disparity(left, right, dmax)
    with open(out / f"{name}_in.txt", "w", newline="\n") as f:
        f.write(f"{w} {h}\n")
        for l, r in zip(left.reshape(-1), right.reshape(-1)):
            f.write(f"{l} {r}\n")
    with open(out / f"{name}_d{dmax}_exp.txt", "w", newline="\n") as f:
        f.write("\n".join(str(int(v)) for v in disp.reshape(-1)) + "\n")
    print(f"{name}: {w}x{h}, D={dmax} → {out}")


def cmd_memimg(name, outdir, src_l, src_r, crop=None):
    """AXI 記憶體模型初始內容 <場景>_mem.txt：每行「word index、16 位十六進位值」
    影像以 raster 順序連續存放，1 word = 8 個像素，第一個像素在最低 byte（little-endian）；最後一個 word 不足 8 像素補 0"""
    out = Path(outdir)
    out.mkdir(parents=True, exist_ok=True)
    left, right = read_pgm(DATA / f"{name}_L.pgm"), read_pgm(DATA / f"{name}_R.pgm")
    if crop:
        left, right = left[:crop[1], :crop[0]], right[:crop[1], :crop[0]]
        name = f"{name}_{crop[0]}x{crop[1]}"
    with open(out / f"{name}_mem.txt", "w", newline="\n") as f:
        for base, img in ((src_l, left), (src_r, right)):
            flat = img.reshape(-1).astype(np.uint8)
            flat = np.concatenate([flat, np.zeros((-len(flat)) % 8, dtype=np.uint8)])
            for k in range(len(flat) // 8):
                f.write(f"{base // 8 + k} " + "".join(f"{int(v):02X}" for v in flat[8 * k:8 * k + 8][::-1]) + "\n")
    h, w = left.shape
    print(f"{name}: {w}x{h} → {out / (name + '_mem.txt')}（SRC_L 0x{src_l:X}、SRC_R 0x{src_r:X}）")


def cmd_bin(name, outdir, dmax):
    """上板測試用原始二進位檔：<場景>_L.bin、<場景>_R.bin（W*H byte，raster 順序）、
    <場景>_d<D>_exp.bin（golden 視差）"""
    out = Path(outdir)
    out.mkdir(parents=True, exist_ok=True)
    left, right = read_pgm(DATA / f"{name}_L.pgm"), read_pgm(DATA / f"{name}_R.pgm")
    h, w = left.shape
    (out / f"{name}_L.bin").write_bytes(left.astype(np.uint8).tobytes())
    (out / f"{name}_R.bin").write_bytes(right.astype(np.uint8).tobytes())
    (out / f"{name}_d{dmax}_exp.bin").write_bytes(disparity(left, right, dmax).astype(np.uint8).tobytes())
    print(f"{name}: {w}x{h}, D={dmax} → {out}")


def cmd_cmpbin(name, path, dmax):
    """把板子讀回的視差 .bin 和 golden 逐像素比較；全部相同回傳 0"""
    left, right = read_pgm(DATA / f"{name}_L.pgm"), read_pgm(DATA / f"{name}_R.pgm")
    h, w = left.shape
    exp = disparity(left, right, dmax).astype(np.uint8).reshape(-1)
    got = np.frombuffer(Path(path).read_bytes(), dtype=np.uint8)[:w * h]
    if got.size != exp.size:
        print(f"{name}: 檔案只有 {got.size} byte，應為 {exp.size}")
        return 1
    bad = np.flatnonzero(got != exp)
    print(f"{name}: {w}x{h}, D={dmax}，不同像素 {bad.size} / {exp.size}")
    for i in bad[:10]:
        print(f"  (x={i % w}, y={i // w}) got {got[i]} exp {exp[i]}")
    return 0 if bad.size == 0 else 1


if __name__ == "__main__":
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    if sys.argv[1] == "convert":
        cmd_convert(sys.argv[2])
    elif sys.argv[1] == "run":
        cmd_run(sys.argv[2], "--aggr" in sys.argv)
    elif sys.argv[1] == "vectors":
        cmd_vectors(sys.argv[2])
    elif sys.argv[1] == "stream":      # stream <場景> <輸出資料夾> [D] [WxH]
        dm = int(sys.argv[4]) if len(sys.argv) > 4 else None
        cr = tuple(int(v) for v in sys.argv[5].split("x")) if len(sys.argv) > 5 else None
        cmd_stream(sys.argv[2], sys.argv[3], dm, cr)
    elif sys.argv[1] == "memimg":      # memimg <場景> <輸出資料夾> <SRC_L> <SRC_R> [WxH]
        cr = tuple(int(v) for v in sys.argv[6].split("x")) if len(sys.argv) > 6 else None
        cmd_memimg(sys.argv[2], sys.argv[3], int(sys.argv[4], 0), int(sys.argv[5], 0), cr)
    elif sys.argv[1] == "bin":         # bin <場景> <輸出資料夾> [D]
        cmd_bin(sys.argv[2], sys.argv[3], int(sys.argv[4]) if len(sys.argv) > 4 else 128)
    elif sys.argv[1] == "cmpbin":      # cmpbin <場景> <板子輸出 .bin> [D]
        sys.exit(cmd_cmpbin(sys.argv[2], sys.argv[3], int(sys.argv[4]) if len(sys.argv) > 4 else 128))
    else:
        sys.exit(__doc__)
