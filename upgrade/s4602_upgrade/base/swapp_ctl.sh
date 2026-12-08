#!/bin/sh
# swapp_ctl.sh - swapp AI 功能开关控制（bootfix 与 webd 共用单一入口）
#
# modules.conf 开关（缺省=1 全开；置 0 表示停用该功能）：
#   easymd=0  移动侦测 EASY_MD（libmd_share.so, ~11% CPU）
#   iva=0     人形检测 IVA（librockiva.so, ~14% CPU）
#   motion=0  ANR 运动估计 motionDetectThread（librkaiq.so, ~26% CPU）
#   kg=0      NR 增益参数 kgThread（librkaiq.so, ~16% CPU）
#   go2rtc=1  预览服务（另一开关，见 webd /api/modules）
#
# 机制：把 vendor 库复制到 /tmp/libpatch 并打字节补丁，swapp 启动时用
# LD_LIBRARY_PATH=/tmp/libpatch:... 让补丁版优先加载。vendor /system 库
# 只读不动，开关=删补丁库+重启 swapp，随时可逆。
# 补丁点/字节与 tools/patch_libs.py 完全一致（字节级验证过）。
#
# 用法：
#   swapp_ctl.sh prep      # 按 modules.conf 重建 /tmp/libpatch（幂等，快）
#   swapp_ctl.sh start     # prep + 启动 swapp_patched（喂狗接管，不等待）
#   swapp_ctl.sh restart   # 杀 h264out+swapp -> prep -> start -> IQ settle 30s
#                          #   -> 重建 h264out（webd 开关切换走这条，后台执行）

CONF=/data/www/modules.conf

# 默认值（modules.conf 缺失或键缺失时）
easymd=1; iva=1; motion=1; kg=1
[ -f $CONF ] && . $CONF 2>/dev/null

# kg 补丁锁定（2026-12-07/08 两次串口实锤）：kg=0 时 xc:kgThread 在 ~6s 段错误
# （do_translation_fault oops）→ 无人喂狗 → 13.5s 复位循环。ret0 语义不安全，
# 壳函数仅 ldr+bl 无安全 NOP 点，深挖 kg_proc_loop 体内前 kg 强制为 1。
# iva 补丁锁定（2026-12-08 决定性实验）：ROCKIVA_PushFrame ret0 破坏帧队列背压，
# swapp pushFrameproc 线程转为内核态空转 ~18%（utime≈0/stime 爆炸）——比 iva
# 管线本身（~7%）还贵，iva=off 是净负收益。真库 PushFrame 正常入队阻塞时
# pushFrameproc 彻底消失。iva 强制为 1。
if [ "$kg" = "0" ]; then
  echo "kg=0 REJECTED (patch unstable, see bootfix.log 2026-12-08); forcing kg=1"
  kg=1
  sed -i 's/^kg=0/kg=1/' $CONF 2>/dev/null
fi
if [ "$iva" = "0" ]; then
  echo "iva=0 REJECTED (PushFrame ret0 breaks backpressure, pushFrameproc spins +18%); forcing iva=1"
  iva=1
  sed -i 's/^iva=0/iva=1/' $CONF 2>/dev/null
fi
# easymd 补丁锁定（2026-12-08 实测）：move_detection_async_send ret0 同样破坏
# 队列背压——easymd=0 + motion=0 时 swapp 两个未命名线程各空转 ~58%（总 +115%）、
# load 12+，约 3.5 分钟后崩溃 → 看门狗复位循环（两次 boot 复现，均死于 ~220s）。
# 恢复 easymd=on 后立即稳定。easymd 强制为 1。
if [ "$easymd" = "0" ]; then
  echo "easymd=0 REJECTED (async_send ret0 breaks backpressure, swapp spins +115% then resets); forcing easymd=1"
  easymd=1
  sed -i 's/^easymd=0/easymd=1/' $CONF 2>/dev/null
fi

# ---- 补丁字节（ARM 指令，八进制转义，busybox printf 实测支持）----
# RET0 = mov r0,#0; bx lr  = e3a00000 e12fff1e
# NOP  = mov r0,r0         = e1a00000
RET0='\343\240\000\000\341\057\377\036'
NOP='\341\240\000\000'

prep() {
  STAMP="$easymd$iva$motion$kg"
  mkdir -p /tmp/libpatch
  if [ "$(cat /tmp/libpatch/.stamp 2>/dev/null)" = "$STAMP" ]; then
    return 0
  fi
  rm -f /tmp/libpatch/lib*.so* /tmp/libpatch/.stamp 2>/dev/null
  if [ "$easymd" = "0" ]; then
    # A: move_detection_async_send @0x68b8(26808) -> ret 0
    cp -L /system/lib/libmd_share.so /tmp/libpatch/libmd_share.so 2>/dev/null && \
    printf "$RET0" | dd of=/tmp/libpatch/libmd_share.so bs=1 seek=26808 conv=notrunc 2>/dev/null
    echo "libpatch: libmd_share patched (easymd off)"
  fi
  if [ "$iva" = "0" ]; then
    # B: ROCKIVA_PushFrame @0x108bc(67772) -> ret 0
    cp -L /system/lib/algorithms/librockiva.so /tmp/libpatch/librockiva.so 2>/dev/null && \
    printf "$RET0" | dd of=/tmp/libpatch/librockiva.so bs=1 seek=67772 conv=notrunc 2>/dev/null
    echo "libpatch: librockiva patched (iva off)"
  fi
  if [ "$motion" = "0" ] || [ "$kg" = "0" ]; then
    cp -L /system/lib/librkaiq.so /tmp/libpatch/librkaiq.so 2>/dev/null && \
    { [ "$motion" = "0" ] && printf "$NOP" | dd of=/tmp/libpatch/librkaiq.so bs=1 seek=645352 conv=notrunc 2>/dev/null
      [ "$kg" = "0" ] && printf "$RET0" | dd of=/tmp/libpatch/librkaiq.so bs=1 seek=649380 conv=notrunc 2>/dev/null
      true; }
    echo "libpatch: librkaiq patched (motion=$motion kg=$kg)"
  fi
  # 2026-12-08 教训：cp 静默失败 + stamp 照写 -> 幂等短路掩盖缺库（swapp 裸库启动，
  # motionDetect 13% 照跑）。所有需要的补丁库都存在才写 stamp，否则下次 prep 重试。
  NEED=""
  [ "$easymd" = "0" ] && NEED="$NEED /tmp/libpatch/libmd_share.so"
  [ "$iva" = "0" ] && NEED="$NEED /tmp/libpatch/librockiva.so"
  { [ "$motion" = "0" ] || [ "$kg" = "0" ]; } && NEED="$NEED /tmp/libpatch/librkaiq.so"
  OK=1
  for f in $NEED; do [ -f "$f" ] || OK=0; done
  if [ "$OK" = "1" ]; then
    echo "$STAMP" > /tmp/libpatch/.stamp
  else
    echo "libpatch: WARN missing libs ($NEED), stamp NOT written"
  fi
  sync
}

start_swapp() {
  # bootfix 已换血过；此处幂等：已在跑则不动
  if ps w | grep '[s]wapp_patched' >/dev/null 2>&1; then
    echo "swapp_patched already running"
    return 0
  fi
  if [ ! -x /tmp/swapp_patched ]; then
    if [ -f /data/www/swapp_patched.xz ]; then
      xz -dkc /data/www/swapp_patched.xz > /tmp/swapp_patched
      chmod +x /tmp/swapp_patched
    else
      echo "WARN: swapp_patched missing"; return 1
    fi
  fi
  # rkaiq_runtime_dbg_en=0：显式关闭 IQ 调试 dump 通道（官方 env 机制）
  RKFPS=25 \
  LIBRNNN_RUNTIME_PATH=/system/lib/librknn_runtime.so \
  rkaiq_runtime_dbg_en=0 \
  LD_LIBRARY_PATH=/tmp/libpatch:/system/lib/algorithms:/system/lib:/system/lib \
  /tmp/swapp_patched > /tmp/swapp.log 2>&1 &
  echo "swapp_patched started (libpatch: easymd=$easymd iva=$iva motion=$motion kg=$kg)"
}

start_h264out() {
  # 与 bootfix ---- 6) 段一致
  if ps w | grep '[h]264out' >/dev/null 2>&1; then
    echo "h264out already running"; return 0
  fi
  . /data/www/stream.conf 2>/dev/null
  if [ "$w" = "1920" ]; then CAPW="--capw 2560 --caph 1440"; else CAPW=""; fi
  rm -f /tmp/h264out.log
  /tmp/rtlib/rtlib/ld-linux-armhf.so.3 \
    --library-path /tmp/rtlib/rtlib:/system/lib:/lib \
    /tmp/h264out_v4 --src nv12 --dev /dev/video21 \
    --ip ${ip:-192.168.6.88} --port ${port:-5600} \
    --w ${w:-1280} --h ${h:-720} --fps ${fps:-25} \
    --kbps ${kbps:-1500} --gop ${gop:-25} \
    --codec ${codec:-h264} --pace ${pace:-3} --cir ${cir:-2} $CAPW \
    --mirror 127.0.0.1:5602 \
    > /tmp/h264out.log 2>&1 &
  echo "h264out restarted (conf: ${w:-1280}x${h:-720} ${codec:-h264})"
}

kill_proc() {  # kill_proc <grep-pattern>  排除自身 PID（2026-12-07 教训：
  #             restart 用 '[s]wapp' 模式时把 "sh /data/www/swapp_ctl.sh restart"
  #             也杀了 -> prep/start 不执行 -> 无人喂狗 -> ~3min 后看门狗复位）
  for P in $(ps w | grep "$1" | grep -v grep | awk -v me="$$" '$1 != me {print $1}'); do
    kill -9 "$P" 2>/dev/null
  done
}

case "$1" in
  prep)
    prep
    ;;
  start)
    prep
    start_swapp
    ;;
  restart)
    # 2026-12-07 实测终审：本平台 /dev/watchdog 为 nowayout + 死锁语义 ——
    # swapp（唯一喂狗者，fd5 持 /dev/watchdog）被杀后内核 EBUSY 永锁，
    # 任何进程都无法再 open（magic-close 'V' 无效），唯一出路是受控重启。
    # 因此 restart = 持久化配置（webd 已写）+ prep + 受控 reboot，
    # bootfix 开机路径重新打补丁库并拉起 swapp（已多次实测）。
    prep
    sync
    echo "restart -> controlled reboot (nowayout watchdog: live swap impossible)"
    sleep 2
    /sbin/reboot
    ;;
  *)
    echo "usage: swapp_ctl.sh prep|start|restart"
    ;;
esac
