"""上板測試：開 UART、用 xsct 下載 bitstream / ELF / 影像並執行，收 UART 輸出，最後把讀回的視差和 golden 比較

用法：python run_board.py <建置資料夾> <場景> [--com COM4] [--cable 210351BD5F15] [--runs 2]
  建置資料夾內需有：stereo_zybo.bit、sw/hw0/ps7_init.tcl、sw/stereo_test/Debug/stereo_test.elf、
  board_data/<場景>_L.bin 等（stereo_golden.py bin 產生）
"""
import argparse
import subprocess
import sys
import threading
import time
from pathlib import Path

import serial
from PIL import Image

HERE = Path(__file__).resolve().parent
FINAL = HERE.parent
XSCT = r"C:\Xilinx\SDK\2018.2\bin\xsct.bat"


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("build")
    ap.add_argument("scene")
    ap.add_argument("--com", default="COM4")
    ap.add_argument("--cable", default="210351BD5F15")
    ap.add_argument("--runs", type=int, default=2)
    a = ap.parse_args()

    b = Path(a.build)
    w, h = Image.open(FINAL / "data" / f"{a.scene}_L.pgm").size
    out = b / f"{a.scene}_board.bin"
    out.unlink(missing_ok=True)

    lines = []
    ser = serial.Serial(a.com, 115200, timeout=0.2)
    stop = threading.Event()

    def reader():
        buf = b""
        while not stop.is_set():
            buf += ser.read(256)
            while b"\n" in buf:
                ln, buf = buf.split(b"\n", 1)
                s = ln.decode(errors="replace").rstrip()
                lines.append(s)
                print("UART |", s, flush=True)

    t = threading.Thread(target=reader, daemon=True)
    t.start()

    cmd = [XSCT, str(HERE / "run_board.tcl"), a.cable,
           (b / "stereo_zybo.bit").as_posix(), (b / "sw" / "hw0" / "ps7_init.tcl").as_posix(),
           (b / "sw" / "stereo_test" / "Debug" / "stereo_test.elf").as_posix(),
           (b / "board_data").as_posix(), a.scene, str(w), str(h), str(a.runs), out.as_posix()]
    r = subprocess.run(cmd, capture_output=True, text=True, errors="replace")
    time.sleep(0.5)
    stop.set()
    t.join()
    ser.close()
    if r.returncode != 0:
        print(r.stdout[-3000:], r.stderr[-3000:])
        sys.exit("xsct 失敗")

    uart_ok = any(s.startswith("RESULT PASS") for s in lines)
    print(f"UART：{'RESULT PASS' if uart_ok else '沒有收到 RESULT PASS'}")
    rc = subprocess.run([sys.executable, str(FINAL / "model" / "stereo_golden.py"),
                         "cmpbin", a.scene, str(out), "128"]).returncode
    sys.exit(0 if uart_ok and rc == 0 else 1)


if __name__ == "__main__":
    main()
