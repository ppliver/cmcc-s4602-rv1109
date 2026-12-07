#!/usr/bin/env python3
"""S4602 vendor 恢复烧写器（2026-12-07）：从 Firefly 裸系统恢复 vendor 双分区
  * mtd6 (boot_b, 0x00A00000, 0x400000)  <- boot_b.img   = 工厂 vendor boot #47
      (crc32 968d03ac, 提取自 backup/snapshot/full-256M.img @0xA00000,
       与 2026-11-16 restore_vendor_b 实测成功镜像逐字节同源)
  * mtd9 (system_b, 0x03A80000, 0x2C00000) <- system_b.img = CI 构建 vendor rootfs
  * 不碰 U-Boot / devinfo / system_a / misc —— _a 槽工厂备份永远保留

安全设计（沿用 sd_upgrade_flash.py 红线）：
  * 默认 DRY-RUN：截停 U-Boot + 只读校验，绝不写 flash；显式 --go 才写。
  * 写前只读校验：SD 两个镜像存在 + fatload 字节数 + 源 crc32，任一不过即 ABORT。
  * 写后 mtd read + crc32 双向比对，不符即 ABORT（绝不继续）。
  * 全程原始字节日志 + 状态文件，任何异常都释放 COM4。

用法：
  python tools/flash_vendor_restore.py                # 截停 + 只读校验（DRY-RUN）
  python tools/flash_vendor_restore.py --go           # 写 boot_b + system_b + 回读校验 + reset
  python tools/flash_vendor_restore.py --go --duration 1800

SD 卡 FAT 根目录需要：
  boot_b.img    (4194304 B, crc 968d03ac)
  system_b.img  (46137344 B, CI build)
  s4602_upgrade/  (VERSION >= 20261207.1，bootfix 阶段0 自动同步 base)
"""
import argparse
import json
import sys
import time
import zlib
from datetime import datetime
from pathlib import Path

import serial

ROOT = Path(__file__).resolve().parents[1]
EVID = ROOT / "docs" / "evidence"
EVID.mkdir(parents=True, exist_ok=True)

ap = argparse.ArgumentParser()
ap.add_argument("--port", default="COM4")
ap.add_argument("--baud", type=int, default=1500000)
ap.add_argument("--duration", type=float, default=1800.0, help="等上电最长秒数")
ap.add_argument("--go", action="store_true", help="真正执行 mtd erase/write（默认不写）")
args = ap.parse_args()

TS = datetime.now().strftime("%Y%m%d-%H%M%S")
START_ISO = datetime.now().isoformat(timespec="seconds")
LOG = EVID / ("flash-vendor-restore-" + TS + ".log")
STATUS = EVID / "flash-vendor-restore.status.json"

BOOT_IMG = ROOT / "out" / "boot_b_factory_v47.img"
SYS_IMG = ROOT / "upgrade" / "s4602_upgrade" / "flash" / "system_b.img"
BOOT_SIZE = BOOT_IMG.stat().st_size
BOOT_CRC = f"{zlib.crc32(BOOT_IMG.read_bytes()) & 0xffffffff:08x}"
SYS_SIZE = SYS_IMG.stat().st_size
SYS_CRC = f"{zlib.crc32(SYS_IMG.read_bytes()) & 0xffffffff:08x}"

B6_OFF = "0x00A00000"
B6_LEN = "0x400000"            # 4MB = mtd6 整块
M9_OFF = "0x03A80000"
M9_LEN = "0x02C00000"          # 44MB = mtd9 整块
LOAD = "0x1000000"
RDCK = "0x3000000"

# 只读校验：SD 镜像加载 + 源 CRC；另读当前 boot_b CRC 留档（不比对，仅记录现场）
VERIFY = [
    ("fatls mmc 1", 25, [str(BOOT_SIZE), str(SYS_SIZE)]),
    (f"fatload mmc 1 {LOAD} boot_b.img", 40, [f"{BOOT_SIZE} bytes read"]),
    (f"crc32 {LOAD} {B6_LEN}", 40, [BOOT_CRC]),
    (f"mtd read  spi-nand0 {RDCK} {B6_OFF} {B6_LEN}", 60, []),
    (f"crc32 {RDCK} {B6_LEN}", 40, []),
    (f"fatload mmc 1 {LOAD} system_b.img", 60, [f"{SYS_SIZE} bytes read"]),
    (f"crc32 {LOAD} {M9_LEN}", 60, [SYS_CRC]),
]
# 写阶段：每个分区写之前必须重新 fatload 对应镜像！
# （VERIFY 的最后一步会把 44MB system_b.img 加载到 LOAD，冲掉先前加载的
#   boot_b.img —— 不重载就会把 system_b 前 4MB 写进 boot_b，教训 2026-12-07）
WRITE = [
    (f"fatload mmc 1 {LOAD} boot_b.img", 40, [f"{BOOT_SIZE} bytes read"]),
    (f"crc32 {LOAD} {B6_LEN}", 40, [BOOT_CRC]),
    (f"mtd erase spi-nand0 {B6_OFF} {B6_LEN}", 120, []),
    (f"mtd write spi-nand0 {LOAD} {B6_OFF} {B6_LEN}", 120, []),
    (f"mtd read  spi-nand0 {RDCK} {B6_OFF} {B6_LEN}", 60, []),
    (f"crc32 {RDCK} {B6_LEN}", 40, [BOOT_CRC]),
    (f"fatload mmc 1 {LOAD} system_b.img", 60, [f"{SYS_SIZE} bytes read"]),
    (f"crc32 {LOAD} {M9_LEN}", 60, [SYS_CRC]),
    (f"mtd erase spi-nand0 {M9_OFF} {M9_LEN}", 240, []),
    (f"mtd write spi-nand0 {LOAD} {M9_OFF} {M9_LEN}", 240, []),
    (f"mtd read  spi-nand0 {RDCK} {M9_OFF} {M9_LEN}", 240, []),
    (f"crc32 {RDCK} {M9_LEN}", 40, [SYS_CRC]),
]

BOOT_KEYS = ("Linux version", "sc5338", "start swapp", "bootfix", "SD sync",
             "Welcome", "login:", "Kernel panic", "Unable to mount root")

S = {"phase": "INIT", "step": "", "bytes": 0, "checks": [], "boots": [],
     "result": "", "note": "",
     "img": {"boot_b": {"size": BOOT_SIZE, "crc": BOOT_CRC, "src": str(BOOT_IMG)},
             "system_b": {"size": SYS_SIZE, "crc": SYS_CRC, "src": str(SYS_IMG)}}}


def status(**kw):
    d = dict(S)
    d.update({"started_at": START_ISO, "updated_at": datetime.now().isoformat(timespec="seconds"),
              "go": args.go, "log": str(LOG)})
    d.update(kw)
    tmp = STATUS.with_suffix(".json.tmp")
    tmp.write_text(json.dumps(d, ensure_ascii=False, indent=2), encoding="utf-8")
    tmp.replace(STATUS)


def phase(p, note=""):
    S["phase"] = p
    S["note"] = note
    status()
    print(f"[restore] === {p} {note} ===", flush=True)


try:
    ser = serial.Serial(args.port, args.baud, bytesize=8, parity="N", stopbits=1,
                        timeout=0.02, write_timeout=1.0, xonxoff=False, rtscts=False, dsrdtr=False)
except Exception as e:
    phase("PORT_ERROR", repr(e))
    S["result"] = "cannot open " + args.port
    status(); sys.exit(3)

ser.reset_input_buffer()
logf = LOG.open("wb")


def rx(b):
    if b:
        logf.write(b); logf.flush(); S["bytes"] += len(b)


def run(cmd, timeout):
    S["step"] = cmd
    status()
    print(f"[restore] $ {cmd}", flush=True)
    ser.reset_input_buffer()
    ser.write((cmd + "\r").encode())
    buf = bytearray(); t0 = time.time()
    while time.time() - t0 < timeout:
        b = ser.read(4096)
        if b:
            buf.extend(b); rx(b)
            if b"=>" in bytes(buf[-200:]) and time.time() - t0 > 0.3:
                break
        else:
            time.sleep(0.02)
    return buf.decode("utf-8", errors="replace"), time.time() - t0


def check(cmd, timeout, expects, expect_words=False):
    text, secs = run(cmd, timeout)
    low = text.lower(); ok = True; reasons = []
    for e in expects:
        if e.lower() not in low:
            ok = False; reasons.append("missing: " + e)
    if "=>" not in text:
        ok = False; reasons.append("no U-Boot prompt")
    for bad in ("usage:", "error"):
        if bad in low:
            ok = False; reasons.append("error word: " + bad)
    if expect_words and not any(w in low for w in ("crc32 for", "reading", "erasing", "writing")):
        ok = False; reasons.append("no command echo output")
    S["checks"].append({"cmd": cmd, "ok": ok, "secs": round(secs, 2), "reasons": reasons, "out": text[-300:]})
    print(f"[restore]    -> {'OK' if ok else 'FAIL'} ({secs:.2f}s) {reasons}", flush=True)
    status()
    return ok


def abort(why):
    S["phase"] = "ABORT"; S["result"] = why
    S["note"] = ("已中止。若已写 mtd6/mtd9，可用全片备份恢复："
                 "U-Boot 下 mtd write spi-nand0 <addr> 0x00A00000 0x400000 (boot_b, 968d03ac)"
                 " / 0x03A80000 0x2C00000 (system_b, 原厂 38df701f)")
    status(); print("[restore] ABORT:", why, flush=True)


# ---------------------------------------------------------------- 1. 截停
phase("INTERCEPT", "waiting for a FRESH power cycle (SPL/DDR banner)")
ser.write(b"\r"); time.sleep(0.3)
pre = ser.read(4096); rx(pre)
banner_seen = any(k in pre.decode("utf-8", "replace").lower()
                  for k in ("ddr version", "u-boot spl", "bootrom", "maskrom", "verified-boot"))
at_prompt = False; t0 = time.time(); last_send = 0.0; toggle = 0
if banner_seen:
    print("[restore] boot banner already on wire", flush=True)
else:
    print(f"[restore] armed for {args.duration:.0f}s; POWER-CYCLE the device now", flush=True)
while not at_prompt and time.time() - t0 < args.duration:
    b = ser.read(4096)
    if b:
        rx(b)
        low = b.decode("utf-8", errors="replace").lower()
        if any(k in low for k in ("ddr version", "u-boot spl", "bootrom", "maskrom", "verified-boot")):
            if not banner_seen:
                banner_seen = True
                phase("CAPTURING", "boot banner seen, hammering stop keys")
        if banner_seen and b"=>" in b:
            at_prompt = True; break
    now = time.time()
    if now - last_send > 0.035:
        ser.write(b"\x03" if toggle % 3 == 0 else b" "); toggle += 1; last_send = now
    time.sleep(0.005)

if not at_prompt:
    logf.close(); ser.close()
    abort("TIMEOUT: 没等到 U-Boot 提示符，未执行任何校验或写操作")
    sys.exit(2)

time.sleep(0.3); ser.write(b"\r"); time.sleep(0.4); rx(ser.read(4096))
phase("INTERCEPTED", "stopped at U-Boot '=>'")

# ---------------------------------------------------------------- 2. 只读校验
phase("VERIFY", "read-only checks (SD images / crc / current boot_b snapshot)")
for cmd, to, exp in VERIFY:
    if not check(cmd, to, exp):
        logf.close(); ser.close()
        abort("只读校验未通过，未执行任何 mtd erase/write")
        sys.exit(4)

if not args.go:
    logf.close(); ser.close()
    S["phase"] = "DRY_RUN_OK"
    S["result"] = "截停 + 只读校验全部通过；未写 flash（加 --go 才刷）"
    status(); print("[restore] DRY_RUN_OK, COM released", flush=True)
    sys.exit(0)

# ---------------------------------------------------------------- 3. 写 boot_b + system_b
phase("WRITE", "writing mtd6 (boot_b, factory #47) + mtd9 (system_b, CI build)")
for cmd, to, exp in WRITE:
    if not check(cmd, to, exp):
        logf.close(); ser.close()
        abort("mtd 写/回读校验未通过，停止")
        sys.exit(5)
S["result"] = f"boot_b(968d03ac) + system_b({SYS_CRC}) 写入完成，源/回读 crc32 双向一致"
phase("WRITTEN", S["result"])

# ---------------------------------------------------------------- 4. reset + 抓启动日志
phase("RESET", "reboot, capturing 150s boot log (vendor + bootfix + SD sync)")
ser.write(b"reset\r")
boot = bytearray(); t0 = time.time()
while time.time() - t0 < 150:
    b = ser.read(4096)
    if b:
        boot.extend(b); rx(b)
    else:
        time.sleep(0.02)
text = boot.decode("utf-8", errors="replace")
for line in text.splitlines():
    if any(k.lower() in line.lower() for k in BOOT_KEYS):
        S["boots"].append(line.strip()[:220])

logf.close(); ser.close()
S["phase"] = "DONE"
S["note"] = "COM 已释放。webd:8080 / SSH:22 (root/admin888) 恢复即 S99local 钩子生效"
status()
print(f"[restore] DONE bytes={S['bytes']}", flush=True)
for l in S["boots"][:60]:
    print("   ", l, flush=True)
sys.exit(0)
