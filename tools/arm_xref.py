#!/usr/bin/env python3
"""ARM objdump 反汇编的 PC 相对寻址 xref 扫描器.

用法: python tools/arm_xref.py <disasm.txt> <target_vaddr>[,<vaddr2>...]
原理:
  pool: "<addr>: <word32> <pseudo-mnemonic>" 收集 addr->word
  引用: "ldr rN, [pc, #imm]" -> pool@(addr+8+imm)
        "add rX, pc, rX" -> target = insn+8+pool_word
  匹配 target == 指定 vaddr 时打印引用位置.
"""
import re, sys

disasm, targets_arg = sys.argv[1], sys.argv[2]
targets = set(int(x, 16) for x in targets_arg.split(","))

pool = {}          # addr -> word
ldr_pc = {}        # insn_addr -> (reg, pool_addr)
add_pc = []        # (insn_addr, reg)

LINE = re.compile(r"^\s*([0-9a-f]+):\s*([0-9a-f]{8})\s+(.*)$")
LDR = re.compile(r"^\s*([0-9a-f]+):\s+\S+\s+ldr\s+r(\d+), \[pc, #(\d+)\]")
ADD = re.compile(r"^\s*([0-9a-f]+):\s+\S+\s+add\s+r(\d+), pc, r(\d+)")

for line in open(disasm, errors="replace"):
    m = LINE.match(line)
    if m:
        pool[int(m.group(1), 16)] = int(m.group(2), 16)
        continue
    m = LDR.match(line)
    if m:
        a, r, imm = int(m.group(1), 16), int(m.group(2)), int(m.group(3))
        ldr_pc[a] = (r, (a + 8 + imm) & ~3)
        continue
    m = ADD.match(line)
    if m:
        add_pc.append((int(m.group(1), 16), int(m.group(2)), int(m.group(3))))

hits = []
for a, rd, rs in add_pc:
    # 找最近的、寄存器匹配的 ldr(反向 30 行内)
    for (la, (lr, pa)) in reversed(sorted(ldr_pc.items())):
        if la < a and a - la < 40 and lr == rs:
            v = pool.get(pa)
            if v is None:
                break
            target = (a + 8 + v) & 0xFFFFFFFF
            if target in targets:
                hits.append((a, target))
            break

for a, t in sorted(hits):
    print("xref @0x%x -> string 0x%x" % (a, t))
print("total hits:", len(hits))
