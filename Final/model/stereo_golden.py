"""立體視覺深度估測的 golden model（位元精確，硬體輸出必須逐像素相同）

演算法定義（硬體照此實作）：
  輸入    8-bit 灰階左圖 L、右圖 R，大小 W x H
  Census  5x5 視窗，中心 c = I(y, x)；24 個鄰居依 (dy, dx) 由上到下、由左到右排列（略過中心），
          第一個鄰居 (-2, -2) 為 bit 23（MSB），最後一個 (+2, +2) 為 bit 0；鄰居 < 中心 記 1
          只在 2 <= x <= W-3、2 <= y <= H-3 計算，其餘 census = 0（無效）
  Cost    C(d) = popcount(CL(y, x) XOR CR(y, x-d))，d = 0 .. D-1
          x-d < 2（右圖 census 無效）時 C(d) = 31，大於任何有效值（最大 24）
  Aggr    （選配，--aggr）每個 d 的 cost 在 9x9 範圍加總；census 無效的像素（四周 2 像素）與影像外的 cost 視為 0，
          因此同一個像素的每個 d 加總的項數相同；x-d < 2 的 31 照樣加入。總和最大 81 x 31 = 2511（12 bit）
  Limit   （選配，--dlim N）只比較 d <= N：d > N 的 cost 一律設為 31（在聚合之前）
  WTA     取 C(d) 最小的 d；同分取較小的 d
  輸出    8-bit 視差；census 無效的像素輸出 0

用法：
  python stereo_golden.py convert <資料夾>        把 Middlebury 原檔轉成 data/ 的灰階 PGM
  python stereo_golden.py run <場景> [--aggr] [--dlim N]   計算視差並和 ground truth 比較（以下各指令也可加這兩個選項）
  python stereo_golden.py vectors <輸出資料夾>    產生 VHDL 單元測試向量
  python stereo_golden.py stream <場景> <輸出資料夾> [D] [WxH] [--aggr]   產生整張影像的串流測試向量
  python stereo_golden.py memimg <場景> <輸出資料夾> <SRC_L> <SRC_R> [WxH]
                                                  產生 AXI 記憶體模型的初始內容（左右圖放在 DDR 位址 SRC_L、SRC_R）
  python stereo_golden.py bin <場景> <輸出資料夾> [D] [--aggr]       產生上板測試用的左右圖與 golden 視差（原始 byte）
  python stereo_golden.py cmpbin <場景> <板子輸出 .bin> [D] [--aggr]  板子讀回的視差和 golden 逐像素比較
"""
import sys
from pathlib import Path

import numpy as np
from PIL import Image

DATA = Path(__file__).resolve().parent.parent / "data"
INVALID_COST = 31
DLIM = 0                                       # 搜尋上限（--dlim），0 = 不限制
UNIQ = 0                                       # 唯一性檢查（--uniq U）：(min2 - min) * 64 < min * U 時視差設為 0；0 = 關閉
TEX = 0                                        # 低紋理門檻（--tex T）：min2 - min < T 時視差設為 0；0 = 關閉
LR = False                                     # 左右一致性檢查（--lr）：同一份 cost 求右圖視差，|DR(x - d) - d| > 1 時設為 0


def file_tag(aggr):
    return (("_aggr" if aggr else "") + (f"_lim{DLIM}" if DLIM else "")
            + (f"_u{UNIQ}" if UNIQ else "") + (f"_t{TEX}" if TEX else "") + ("_lr" if LR else ""))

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


def aggregate(cost, n=9):
    """每個 d 做 n x n box sum；census 無效的像素（四周 2 像素）與影像外視為 0"""
    d, h, w = cost.shape
    r = n // 2
    pad = np.zeros((d, h + 2 * r, w + 2 * r), dtype=np.uint32)
    pad[:, r + 2:r + h - 2, r + 2:r + w - 2] = cost[:, 2:h - 2, 2:w - 2]
    out = np.zeros_like(cost)
    for dy in range(n):
        for dx in range(n):
            out += pad[:, dy:dy + h, dx:dx + w]
    return out


def wta(cost):
    """argmin over d；np.argmin 在同分時回傳最小索引，與硬體一致"""
    return np.argmin(cost, axis=0).astype(np.uint8)


def second_min(cost, disp, ones=4095):
    """|d - disp| >= 2 的 cost 中的最小值（排除最佳值與左右相鄰兩個）；沒有時為 ones（硬體 cost 全 1）"""
    d = np.arange(cost.shape[0]).reshape((-1,) + (1,) * (cost.ndim - 1))
    far = np.abs(d - disp.astype(np.int64)) >= 2
    return np.where(far, cost, ones).min(axis=0)


def reject(cost, disp, uniq, tex):
    """唯一性檢查與低紋理門檻：回傳要設為 0（無效）的位置"""
    c1 = np.take_along_axis(cost, disp[None].astype(np.int64), axis=0)[0].astype(np.int64)
    gap = second_min(cost, disp).astype(np.int64) - c1
    return (gap * 64 < c1 * uniq) | (gap < tex)


def right_disp(cost):
    """右圖視差 DR(xr) = argmin_d C(xr + d, d)，只取內部左像素 2 <= xr + d <= W - 3；同分取小 d（只有內部 xr 有意義）"""
    d, h, w = cost.shape
    big = np.iinfo(np.int64).max
    diag = np.full((d, h, w), big, dtype=np.int64)
    for k in range(d):
        if w - 2 - k > 0:
            diag[k, :, :w - 2 - k] = cost[k, :, k:w - 2]
    return np.argmin(diag, axis=0)


def lr_check(disp, dr):
    """d = 0、xr = x - d < 2 或 |DR(xr) - d| > 1 時設為 0"""
    h, w = disp.shape
    x = np.arange(w)[None, :].repeat(h, 0)
    xr = x - disp.astype(np.int64)
    ok = (disp > 0) & (xr >= 2)
    drv = np.take_along_axis(dr, np.clip(xr, 0, w - 1), axis=1)
    ok &= np.abs(drv - disp.astype(np.int64)) <= 1
    return np.where(ok, disp, 0).astype(np.uint8)


def disparity(left, right, dmax, aggr=False, dlim=None):
    cl, cr = census(left), census(right)
    cost = cost_volume(cl, cr, dmax)
    dlim = DLIM if dlim is None else dlim
    if dlim:
        cost[dlim + 1:] = INVALID_COST
    if aggr:
        cost = aggregate(cost)
    disp = wta(cost)
    if UNIQ or TEX:
        disp[reject(cost, disp, UNIQ, TEX)] = 0
    if LR:
        disp = lr_check(disp, right_disp(cost))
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
    tag = file_tag(aggr)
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
                i1 = int(np.argmin(v))
                m2 = int(second_min(v, np.int64(i1), ones=31))
                f.write(" ".join(str(int(c)) for c in v) + f" {i1} {m2}\n")
    print(f"vectors → {out}")


def cmd_stream(name, outdir, dmax=None, crop=None, aggr=False):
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
    disp = disparity(left, right, dmax, aggr)
    with open(out / f"{name}_in.txt", "w", newline="\n") as f:
        f.write(f"{w} {h}\n")
        for l, r in zip(left.reshape(-1), right.reshape(-1)):
            f.write(f"{l} {r}\n")
    tag = file_tag(aggr)
    with open(out / f"{name}_d{dmax}{tag}_exp.txt", "w", newline="\n") as f:
        f.write("\n".join(str(int(v)) for v in disp.reshape(-1)) + "\n")
    print(f"{name}: {w}x{h}, D={dmax}, aggr={aggr} → {out}")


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


def cmd_bin(name, outdir, dmax, aggr=False):
    """上板測試用原始二進位檔：<場景>_L.bin、<場景>_R.bin（W*H byte，raster 順序）、
    <場景>_d<D>_exp.bin（golden 視差）"""
    out = Path(outdir)
    out.mkdir(parents=True, exist_ok=True)
    left, right = read_pgm(DATA / f"{name}_L.pgm"), read_pgm(DATA / f"{name}_R.pgm")
    h, w = left.shape
    (out / f"{name}_L.bin").write_bytes(left.astype(np.uint8).tobytes())
    (out / f"{name}_R.bin").write_bytes(right.astype(np.uint8).tobytes())
    tag = file_tag(aggr)
    (out / f"{name}_d{dmax}{tag}_exp.bin").write_bytes(disparity(left, right, dmax, aggr).astype(np.uint8).tobytes())
    print(f"{name}: {w}x{h}, D={dmax}, aggr={aggr} → {out}")


def cmd_cmpbin(name, path, dmax, aggr=False):
    """把板子讀回的視差 .bin 和 golden 逐像素比較；全部相同回傳 0"""
    left, right = read_pgm(DATA / f"{name}_L.pgm"), read_pgm(DATA / f"{name}_R.pgm")
    h, w = left.shape
    exp = disparity(left, right, dmax, aggr).astype(np.uint8).reshape(-1)
    got = np.frombuffer(Path(path).read_bytes(), dtype=np.uint8)[:w * h]
    if got.size != exp.size:
        print(f"{name}: 檔案只有 {got.size} byte，應為 {exp.size}")
        return 1
    bad = np.flatnonzero(got != exp)
    print(f"{name}: {w}x{h}, D={dmax}, aggr={aggr}，不同像素 {bad.size} / {exp.size}")
    for i in bad[:10]:
        print(f"  (x={i % w}, y={i // w}) got {got[i]} exp {exp[i]}")
    return 0 if bad.size == 0 else 1


if __name__ == "__main__":
    AGGR = "--aggr" in sys.argv
    sys.argv = [a for a in sys.argv if a != "--aggr"]
    if "--dlim" in sys.argv:
        k = sys.argv.index("--dlim")
        DLIM = int(sys.argv[k + 1])
        del sys.argv[k:k + 2]
    if "--uniq" in sys.argv:
        k = sys.argv.index("--uniq")
        UNIQ = int(sys.argv[k + 1])
        del sys.argv[k:k + 2]
    if "--lr" in sys.argv:
        LR = True
        sys.argv.remove("--lr")
    if "--tex" in sys.argv:
        k = sys.argv.index("--tex")
        TEX = int(sys.argv[k + 1])
        del sys.argv[k:k + 2]
    if len(sys.argv) < 3:
        sys.exit(__doc__)
    if sys.argv[1] == "convert":
        cmd_convert(sys.argv[2])
    elif sys.argv[1] == "run":
        cmd_run(sys.argv[2], AGGR)
    elif sys.argv[1] == "vectors":
        cmd_vectors(sys.argv[2])
    elif sys.argv[1] == "stream":      # stream <場景> <輸出資料夾> [D] [WxH]
        dm = int(sys.argv[4]) if len(sys.argv) > 4 else None
        cr = tuple(int(v) for v in sys.argv[5].split("x")) if len(sys.argv) > 5 else None
        cmd_stream(sys.argv[2], sys.argv[3], dm, cr, AGGR)
    elif sys.argv[1] == "memimg":      # memimg <場景> <輸出資料夾> <SRC_L> <SRC_R> [WxH]
        cr = tuple(int(v) for v in sys.argv[6].split("x")) if len(sys.argv) > 6 else None
        cmd_memimg(sys.argv[2], sys.argv[3], int(sys.argv[4], 0), int(sys.argv[5], 0), cr)
    elif sys.argv[1] == "bin":         # bin <場景> <輸出資料夾> [D]
        cmd_bin(sys.argv[2], sys.argv[3], int(sys.argv[4]) if len(sys.argv) > 4 else 128, AGGR)
    elif sys.argv[1] == "cmpbin":      # cmpbin <場景> <板子輸出 .bin> [D]
        sys.exit(cmd_cmpbin(sys.argv[2], sys.argv[3], int(sys.argv[4]) if len(sys.argv) > 4 else 128, AGGR))
    else:
        sys.exit(__doc__)
