"""一次執行全部 RTL 模擬，列出每個測試的 PASS / FAIL（Vivado 2018.2 xsim）

  python run_all.py            全部（含整張影像，時間較長）
  python run_all.py --quick    只跑單元測試與 40 x 24 小影像
  python run_all.py core ip    只跑指定項目：units pingpong regs reader writer core aggr ip rect

每項呼叫對應的 run_*.bat，testbench 自行與期待值比對並印出 PASS / FAIL；完整輸出存在 log/<項目>.log。
判定為 PASS 需同時符合：模擬正常結束、印出的 PASS 數等於應有的模擬次數、沒有任何 FAIL 或 Error。
"""
import argparse
import re
import subprocess
import sys
import time
from pathlib import Path

HERE = Path(__file__).resolve().parent
# 項目：(說明, 模擬次數, --quick 時的模擬次數)
TESTS = {
    "units": ("census5x5、hamming24、wta：參考模型向量", 5, 5),
    "pingpong": ("pingpong_buf：隨機停頓，BANK = 1 / 2 / 16 / 64", 4, 4),
    "regs": ("stereo_regs：AXI4-Lite 讀寫、W1C、中斷、錯誤設定", 1, 1),
    "reader": ("ddr_reader：burst 8 ~ 64、讀取空拍", 5, 5),
    "writer": ("ddr_writer：burst 8 ~ 64、寫入空拍、WSTRB", 4, 4),
    "core": ("stereo_core：整張影像，逐像素比對", 5, 1),
    "aggr": ("stereo_core + 9x9 聚合、可信度、左右一致性：整張影像，逐像素比對", 8, 1),
    "ip": ("stereo_ip：AXI 記憶體 → 視差 → AXI 記憶體", 6, 1),
    "rect": ("stereo_ip 校正模式：未校正影像 → 校正影像與視差", 3, 1),
}


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("tests", nargs="*", help=" ".join(TESTS))
    ap.add_argument("--quick", action="store_true")
    a = ap.parse_args()
    bad = [t for t in a.tests if t not in TESTS]
    if bad:
        ap.error(f"未知項目：{' '.join(bad)}")
    log = HERE / "log"
    log.mkdir(exist_ok=True)
    subprocess.run([sys.executable, "-I", str(HERE.parent / "model" / "stereo_golden.py"), "vectors", str(HERE / "vectors")],
                   check=True, stdout=subprocess.DEVNULL)
    failed = 0
    for name in a.tests or TESTS:
        desc, full, quick = TESTS[name]
        need = quick if a.quick else full
        t0 = time.time()
        r = subprocess.run(["cmd", "/c", str(HERE / f"run_{name}.bat")] + (["small"] if a.quick else []), cwd=HERE,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, stdin=subprocess.DEVNULL)
        text = r.stdout.decode("utf-8", "replace")
        (log / f"{name}.log").write_text(text, encoding="utf-8")
        n_pass = len(re.findall(r"^(?:Note: )?.*\bPASS\b", text, re.M))
        n_bad = len(re.findall(r"\bFAIL(?:ED)?\b|^Error:|^ERROR:", text, re.M))
        ok = r.returncode == 0 and n_pass == need and n_bad == 0
        failed += not ok
        print(f"{'PASS' if ok else 'FAIL'}  {name:<9}{n_pass}/{need} 次模擬  {time.time() - t0:6.0f} s  {desc}", flush=True)
    print("RESULT", "FAIL" if failed else "PASS", f"（{failed} 項失敗）" if failed else "")
    return failed != 0


if __name__ == "__main__":
    sys.exit(main())
