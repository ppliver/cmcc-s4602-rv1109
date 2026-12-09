#!/bin/sh
# swapp_ctl.sh - swapp AI 功能开关控制（bootfix 与 webd 共用单一入口）
#
# modules.conf 开关（缺省=1 全开；置 0 表示停用该功能）：
#   easymd=0  移动侦测 EASY_MD（libmd_share.so, ~11% CPU）
#   iva=0     人形检测 IVA（librockiva.so, ~14% CPU）
#   motion=0  ANR 运动估计 motionDetectThread（librkaiq.so, ~26% CPU）
#   kg=0      NR 增益参数 kgThread（librkaiq.so, ~16% CPU）
#   mic=0     音频/对讲（swapp mic_enable 调用, alsa ~5-9% CPU）——见下
#   go2rtc=1  预览服务（另一开关，见 webd /api/modules）
#
# mic 开关（2026-12-09）：payload 保持 vendor stock 的 bl mic_enable 调用（音频正常）；
# mic=0 时在 xz 解压后对 /tmp/swapp_patched @0xDAEE4 打 NOP（mov r0,r0），
# 掐掉 hemu_dev_config_callback 里的 mic enable —— 云 SDK 每轮开机回放强制
# mic_status=1 拉起源流 alsa 线程（~9% CPU），NOP 后 para 的 mic_status=0 生效。
# 代价：APP 听音 + 对讲（同一套 vendor 音频引擎）一起失效。默认 mic=1。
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
easymd=1; iva=1; motion=1; kg=1; mic=1
[ -f $CONF ] && . $CONF 2>/dev/null

# kg 补丁锁定（2026-12-07/08 两次串口实锤）：kg=0 时 xc:kgThread 在 ~6s 段错误
# （do_translation_fault oops）→ 无人喂狗 → 13.5s 复位循环。ret0 语义不安全，
# 壳函数仅 ldr+bl 无安全 NOP 点，深挖 kg_proc_loop 体内前 kg 强制为 1。
# iva 补丁锁定（2026-12-08 决定性实验）：ROCKIVA_PushFrame ret0 破坏帧队列背压，
# swapp pushFrameproc 线程转为内核态空转 ~18%（utime≈0/stime 爆炸）——比 iva
# 管线本身（~7%）还贵，iva=off 是净负收益。真库 PushFrame 正常入队阻塞时
# pushFrameproc 彻底消失。iva 强制为 1。
# kg v2 补丁（2026-12-08 攻坚）：旧锁定的 649380 是打错函数（get_mirror_flip 中段）。
# 新弹点 notify_yg_cmd/notify_yg2_cmd 入口 ret0（生产端提交+握手整体跳过），实验性解锁。
# 若再次段错误/复位循环 → 恢复此锁。
if [ "$kg" = "0" ]; then
  echo "kg=0 v2 enabled (notify_yg ret0 x2)"
fi
if [ "$iva" = "0" ]; then
  echo "iva=0 v2 enabled (adapter push+log NOP)"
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
  # ---- ALSA 采集设备物理开关（mic=0 = 关麦克风，2026-12-09）----
  # NOP mic_enable 只挡云 SDK 配置回调，easymedia 仍无条件建 SourceFlow:alsa
  # （card1 pcmC1D0c = ES7202 麦克风 ADC）。
  # 坑：chmod 000 对 root 无效（CAP_DAC_OVERRIDE 照样 open，已实测 fd 154 仍在）。
  # 正解：bind /dev/null 盖住节点 —— open 成功但 ALSA ioctl 全 ENOTTY ->
  #      AlsaCaptureStream::Open() 失败，音频源建不出来（库自带该失败分支）。
  # devtmpfs 重启重建节点，所以必须在 swapp 启动前（本 prep）做，且幂等。
  NODE=/dev/snd/pcmC1D0c
  if [ -e "$NODE" ]; then
    if [ "$mic" = "0" ]; then
      if mount 2>/dev/null | grep -q "on $NODE "; then
        echo "alsa: capture node already masked (mic=0)"
      else
        mount --bind /dev/null "$NODE" 2>/dev/null && \
          echo "alsa: capture node MASKED by /dev/null (mic=0, audio off)"
      fi
    else
      if mount 2>/dev/null | grep -q "on $NODE "; then
        umount "$NODE" 2>/dev/null && echo "alsa: capture node unmasked (mic=1)"
      else
        echo "alsa: capture node normal (mic=1)"
      fi
    fi
  fi
  # ---- swapp 二进制：mic 开关（payload 含 stock mic_enable 调用）----
  # mic=0 -> NOP @file 0xDAEE4(896740) 原 41dbfceb = bl mic_enable(0x21bf0)
  # mic=1 -> 保持 stock 字节（音频/对讲正常）
  # stamp 含 mic 位：切换开关后 xz 重新解压 + 按需重打，幂等。
  SWSTAMP="$easymd$iva$motion$kg$mic"
  if [ "$(cat /tmp/.swapp_stamp 2>/dev/null)" != "$SWSTAMP" ] || [ ! -x /tmp/swapp_patched ]; then
    if [ -f /data/www/swapp_patched.xz ]; then
      xz -dkc /data/www/swapp_patched.xz > /tmp/swapp_patched
      chmod +x /tmp/swapp_patched
      if [ "$mic" = "0" ]; then
        printf "$NOP" | dd of=/tmp/swapp_patched bs=1 seek=896740 conv=notrunc 2>/dev/null
        echo "swapp binary: mic DISABLED (NOP @0xDAEE4, audio/talkback off)"
      else
        echo "swapp binary: mic enabled (stock call, audio/talkback OK)"
      fi
      echo "$SWSTAMP" > /tmp/.swapp_stamp
    else
      echo "WARN: /data/www/swapp_patched.xz missing, cannot (re)build swapp_patched"
    fi
  fi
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
    # iva v2 (2026-12-08 攻坚)：旧法 ret0 librockiva PushFrame 破坏背压（pushFrameproc
    # 内核态空转 +18%）已证伪。新法：libswrockchip_adapter.so 的 aiadp_image_analyze
    # 内 bl ROCKIVA_PushFrame@0x39c0(14848) NOP——走 push 失败路径：adapter 自行释放帧
    # （3720 调用点）+ 返回，无泄漏无死锁。同函数 bl sw_log@0x3aac(15020) NOP 防 25fps
    # 日志刷盘。非 0 返回值语义与 PushFrame 失败一致，调用者按失败处理。
    cp -L /system/lib/libswrockchip_adapter.so /tmp/libpatch/libswrockchip_adapter.so 2>/dev/null && \
    { printf "$NOP" | dd of=/tmp/libpatch/libswrockchip_adapter.so bs=1 seek=14784 conv=notrunc 2>/dev/null
      printf "$NOP" | dd of=/tmp/libpatch/libswrockchip_adapter.so bs=1 seek=15020 conv=notrunc 2>/dev/null
      true; }
    # swapp 以 ALG_PATH 绝对路径 dlopen（绕过 LD_LIBRARY_PATH/env），用 bind mount 盖写
    if ! mount 2>/dev/null | grep -q 'on /system/lib/libswrockchip_adapter.so'; then
      mount --bind /tmp/libpatch/libswrockchip_adapter.so /system/lib/libswrockchip_adapter.so 2>/dev/null \
        && echo "bind mount: adapter redirected" || echo "WARN: adapter bind mount failed"
    else
      echo "bind mount: adapter already redirected"
    fi
    echo "libpatch: adapter patched (iva v2: push+log NOP)"
  fi
  if [ "$motion" = "0" ] || [ "$kg" = "0" ]; then
    cp -L /system/lib/librkaiq.so /tmp/libpatch/librkaiq.so 2>/dev/null && \
    { [ "$motion" = "0" ] && printf "$NOP" | dd of=/tmp/libpatch/librkaiq.so bs=1 seek=645352 conv=notrunc 2>/dev/null
      # kg v2 (2026-12-08)：notify_yg_cmd@0x9b710(636688) / notify_yg2_cmd@0x9b814(636948)
      # 入口 ret0。旧点 649380 实为 SensorHw::get_mirror_flip 中段（打错函数，段错误根因）。
      # notify_yg* 是 Isp20SpThread 向 kgThread SafeList 提交命令的生产端（push+cond_wait
      # 握手），入口 ret0 = 调用者立即返回、无 push 无等待，无背压死锁。
      [ "$kg" = "0" ] && printf "$RET0" | dd of=/tmp/libpatch/librkaiq.so bs=1 seek=636688 conv=notrunc 2>/dev/null
      [ "$kg" = "0" ] && printf "$RET0" | dd of=/tmp/libpatch/librkaiq.so bs=1 seek=636948 conv=notrunc 2>/dev/null
      true; }
    echo "libpatch: librkaiq patched (motion=$motion kg=$kg)"
  fi
  # 2026-12-08 教训：cp 静默失败 + stamp 照写 -> 幂等短路掩盖缺库（swapp 裸库启动，
  # motionDetect 13% 照跑）。所有需要的补丁库都存在才写 stamp，否则下次 prep 重试。
  NEED=""
  [ "$easymd" = "0" ] && NEED="$NEED /tmp/libpatch/libmd_share.so"
  [ "$iva" = "0" ] && NEED="$NEED /tmp/libpatch/libswrockchip_adapter.so"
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
  # ALG_PATH=/tmp/libpatch/：swapp 以 ALG_PATH+绝对路径 dlopen libswrockchip_adapter.so
  # （绕过 LD_LIBRARY_PATH），指向补丁目录让 iva v2 补丁生效
  RKFPS=25 \
  LIBRNNN_RUNTIME_PATH=/system/lib/librknn_runtime.so \
  rkaiq_runtime_dbg_en=0 \
  ALG_PATH=/tmp/libpatch/ \
  LD_LIBRARY_PATH=/tmp/libpatch:/system/lib/algorithms:/system/lib:/system/lib \
  /tmp/swapp_patched > /tmp/swapp.log 2>&1 &
  echo "swapp_patched started (libpatch: easymd=$easymd iva=$iva motion=$motion kg=$kg mic=$mic)"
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
