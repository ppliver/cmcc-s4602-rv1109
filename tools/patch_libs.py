#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""patch_libs.py - vendor 库功能开关补丁（确定性，字节级验证）

对 out/factory_rootfs/ 下的 vendor 库打功能开关补丁，与设备端
swapp_ctl.sh 的 dd runtime patch 使用完全相同的偏移与字节。
输出到 out/patched_libs/，供 CI 验证与人工检查；设备端实际运行时
由 swapp_ctl.sh 用 busybox printf/dd 原地打补丁（避免占用 /data 空间）。

补丁语义（均为 ARM 指令，4/8 字节）：
  A  libmd_share.so  0x0068b8  move_detection_async_send 入口
       -> mov r0,#0; bx lr   (no-op 返回 0：不喂图，线程 cond_wait 休眠)
       移动侦测 EASY_MD 线程 ~11% CPU
  B  librockiva.so   0x0108bc  ROCKIVA_PushFrame 入口
       -> mov r0,#0; bx lr   (no-op 返回 0：不分配不入队，无堆积泄漏)
       IVA 人形检测 iva_main_loop 线程 ~14% CPU
  C1 librkaiq.so     0x009d8e8 Isp20SpThread::loop 内 bl motion_detect@plt
       -> NOP (mov r0,r0)    外科手术：线程保留 buffer/wr-flag 职责，仅跳过
       运动估计计算。motionDetectThread ~26% CPU
  C2 librkaiq.so     0x009e8a4 KgProcThread::loop 入口
       -> mov r0,#0; bx lr   (返回 false：XCam::Thread 循环干净退出)
       kgThread ~16% CPU

每个点位带"期望原始字节"校验：不一致即 FATAL（防止基线库版本漂移）。
"""
import hashlib
import os
import struct
import sys

SRC = {
    'libmd_share.so':  'upgrade/factory_libs/libmd_share.so',
    'librockiva.so':   'upgrade/factory_libs/librockiva.so',
    'librkaiq.so':     'upgrade/factory_libs/librkaiq.so',
}

# 基线库 md5 门控：vendor 库随固件更新漂移时第一时间 FATAL
# （swapp_ctl.sh 的 dd 偏移依赖这些确切版本）
EXPECTED_MD5 = {
    'libmd_share.so':  'e821a021884f2c0f5bd189c5f8b5f0d7',
    'librockiva.so':   '1e3c92c6aaf59965c68acb41b9bcd0ce',
    'librkaiq.so':     '36c566d0e4e794048eb7b34013fe55fa',
}

NOP      = 0xE1A00000  # mov r0, r0
RET0     = [0xE3A00000, 0xE12FFF1E]  # mov r0,#0 ; bx lr

# (file offset, expected original word(s), replacement words, 描述)
PATCHES = {
    'libmd_share.so': [
        (0x0068b8, None, RET0, 'A move_detection_async_send -> ret 0'),
    ],
    'librockiva.so': [
        (0x0108bc, None, RET0, 'B ROCKIVA_PushFrame -> ret 0'),
    ],
    'librkaiq.so': [
        (0x009d8e8, None, [NOP], 'C1 bl motion_detect@plt -> NOP'),
        (0x009e8a4, None, RET0, 'C2 KgProcThread::loop -> ret false'),
    ],
}

# 已知期望首指令（来自反汇编，作为原始字节校验；None=运行时读取并记录）
EXPECT_PROLOGUE = {
    ('libmd_share.so', 0x0068b8): 0xE16F3F11,  # clz r3, r1 (入口首指令)
    ('librockiva.so', 0x0108bc): 0xE92D4FF0,
    ('librkaiq.so',   0x009d8e8): 0xEBFF5419,  # bl motion_detect@plt
    ('librkaiq.so',   0x009e8a4): 0xE92D4010,  # push {r4,lr}
}


def main():
    outdir = 'out/patched_libs'
    os.makedirs(outdir, exist_ok=True)
    fails = 0
    for lib, plist in PATCHES.items():
        src = SRC[lib]
        data = bytearray(open(src, 'rb').read())
        md5 = hashlib.md5(bytes(data)).hexdigest()
        print('== %s (%d bytes, md5 %s) ==' % (lib, len(data), md5))
        if md5 != EXPECTED_MD5.get(lib):
            print('  FATAL: baseline md5 drift (expected %s)'
                  % EXPECTED_MD5.get(lib))
            fails += 1
            continue
        for off, _exp, repl, desc in plist:
            exp = EXPECT_PROLOGUE.get((lib, off))
            cur = struct.unpack_from('<I', data, off)[0]
            if exp is not None and cur != exp:
                print('  FATAL %s @0x%06x: expected 0x%08x, got 0x%08x'
                      % (desc, off, exp, cur))
                fails += 1
                continue
            for i, w in enumerate(repl):
                struct.pack_into('<I', data, off + 4 * i, w)
            print('  %s @0x%06x: 0x%08x -> %s'
                  % (desc, off, cur, ' '.join('%08x' % w for w in repl)))
        dst = os.path.join(outdir, lib)
        open(dst, 'wb').write(bytes(data))
        print('  -> %s md5 %s (原 %s)'
              % (dst, hashlib.md5(bytes(data)).hexdigest(),
                 hashlib.md5(open(src, 'rb').read()).hexdigest()))
    if fails:
        sys.exit('FAILED: %d patch site(s) mismatch' % fails)
    print('ALL PATCH SITES OK')


if __name__ == '__main__':
    main()
