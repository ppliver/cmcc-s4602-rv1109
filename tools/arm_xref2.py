#!/usr/bin/env python3
"""扫描 PC 相对字符串引用（含 base+imm 二次偏移）落点 v2.
用法: python tools/arm_xref2.py <disasm.txt> <lo_vaddr> <hi_vaddr>
先匹配指令（ldr/add），剩余 8hex 列行视为字面量池.
"""
import re, sys

disasm = sys.argv[1]
lo, hi = int(sys.argv[2], 16), int(sys.argv[3], 16)

pool = {}      # addr -> word (仅字面量池行)
ldr_pc = {}    # insn_addr -> (reg, pool_addr)

LINE = re.compile(r"^\s*([0-9a-f]+):\s*([0-9a-f]{8})\s+(.*)$")
LDR = re.compile(r"^\s*([0-9a-f]+):\s+\S+\s+ldr\s+r(\d+), \[pc, #(\d+)\]")
ADD_PC = re.compile(r"^\s*([0-9a-f]+):\s+\S+\s+add\s+r(\d+), pc, r(\d+)")
ADD_IMM = re.compile(r"^\s*([0-9a-f]+):\s+\S+\s+add\s+r(\d+), r(\d+), #(\d+)")

lines = open(disasm, errors="replace").read().splitlines()
for line in lines:
    m = LDR.match(line)
    if m:
        a, r, imm = int(m.group(1), 16), int(m.group(2)), int(m.group(3))
        ldr_pc[a] = (r, (a + 8 + imm) & ~3)
        continue
    m = ADD_PC.match(line) or ADD_IMM.match(line)
    if m:
        continue
    m = LINE.match(line)
    if m:
        pool[int(m.group(1), 16)] = int(m.group(2), 16)

recs = []  # (addr, reg, base)
add_imm_sites = []
for line in lines:
    m = ADD_PC.match(line)
    if m:
        a, rd, rs = int(m.group(1), 16), int(m.group(2)), int(m.group(3))
        for la in reversed(sorted(k for k in ldr_pc if k < a and a - k < 40)):
            if ldr_pc[la][0] == rs:
                v = pool.get(ldr_pc[la][1])
                if v is not None:
                    recs.append((a, rd, (a + 8 + v) & 0xFFFFFFFF))
                break
        continue
    m = ADD_IMM.match(line)
    if m:
        a, rd, rs, imm = int(m.group(1), 16), int(m.group(2)), int(m.group(3)), int(m.group(4))
        add_imm_sites.append((a, rd, rs, imm))

imm_lookup = sorted(add_imm_sites)
for a, reg, base in sorted(recs):
    if lo - 0x100 <= base <= hi:
        extra = 0
        for ia, rd, rs, imm in imm_lookup:
            if ia > a and ia - a < 30 and rs == reg:
                extra = imm
                break
        t = base + extra
        if lo <= t <= hi:
            print("xref @0x%x base=0x%x imm=%d -> 0x%x" % (a, base, extra, t))
print("done")
