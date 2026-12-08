#!/bin/sh
# /data/www/bootfix.sh v7 -- SD-upgrade firmware core (base + optional modules).
# Launched detached by /etc/init.d/S99local.sh (read-only system_b squashfs).
#
# Layout (2026-11-18 SD upgrade firmware):
#   base     = h264out UDP streaming + webd web console + self-heal chain
#   optional = go2rtc (enhanced patch build) + easytier TUN mesh (vendor-aligned tun.ko)
#   On every boot stage 0 syncs /data/www from the SD card "s4602_upgrade" payload
#   when its VERSION differs -> firmware upgrade = swap SD, power cycle. No serial.
#
# PROVEN ORDER (do not reshuffle):
#   fast wins (shadow/dropbear/webd/tmp, no ISP) -> wait swapp -> swap EARLY
#   (sub-second gap, hw watchdog takeover) -> 35s IQ settle -> alive re-check ->
#   h264out. Early h264out = RkLumaCoreTh page fault = 17s bootloop (serial evidence).

LOG=/data/www/bootfix.log
exec >>"$LOG" 2>&1
echo "=== bootfix v7 $(date) pid $$ ==="

# /data must be up + writable (S30mountfs runs before S99local in rcS)
i=0
while [ $i -lt 20 ]; do
  [ -w /data ] && break
  sleep 1; i=$((i+1))
done

# ---- 0) SD payload sync, gated by VERSION (upgrade = swap SD + reboot) ----
UPD=""
for d in /tmp/udisk0 /mnt/mmcblk1 /tmp/sdup; do
  [ -f "$d/s4602_upgrade/VERSION" ] && UPD="$d/s4602_upgrade" && break
done
if [ -z "$UPD" ]; then
  mkdir -p /tmp/sdup
  # p1 分区卡 + 无分区表 superfloppy（2026-12-07 实测 Windows FAT32 可能整卡无 p1）
  mount -t vfat /dev/mmcblk1p1 /tmp/sdup 2>/dev/null || \
  mount -t vfat /dev/mmcblk1 /tmp/sdup 2>/dev/null
  [ -f /tmp/sdup/s4602_upgrade/VERSION ] && UPD=/tmp/sdup/s4602_upgrade
fi
if [ -z "$UPD" ]; then
  # vendor 自动挂载（/tmp/udisk0）可能晚于本脚本：后台等待最多 120s，
  # payload 出现且版本不同则重跑自身（stage-0 此时能看到 payload）
  echo "SD sync: payload not visible yet, arming 120s late-sync watcher"
  (
    n=0
    while [ $n -lt 24 ]; do
      sleep 5; n=$((n+1))
      for d in /tmp/udisk0 /mnt/mmcblk1 /tmp/sdup; do
        [ -f "$d/s4602_upgrade/VERSION" ] || continue
        SV=$(cat "$d/s4602_upgrade/VERSION" 2>/dev/null)
        IN=$(cat /data/www/.upgrade_version 2>/dev/null)
        [ "$SV" != "$IN" ] && exec /bin/sh /data/www/bootfix.sh
        exit 0
      done
    done
  ) &
fi
if [ -n "$UPD" ]; then
  SDV=$(cat "$UPD/VERSION" 2>/dev/null)
  INS=$(cat /data/www/.upgrade_version 2>/dev/null)
  if [ -n "$SDV" ] && [ "$SDV" != "$INS" ]; then
    echo "SD sync: found version $SDV (installed: ${INS:-none})"
    OK=1
    if [ -f "$UPD/MANIFEST.sizes" ]; then
      while read -r f sz; do
        [ -z "$f" ] && continue
        a=$(wc -c < "$UPD/$f" 2>/dev/null)
        [ "$a" != "$sz" ] && { echo "SD sync: size mismatch $f ($a != $sz)"; OK=0; }
      done < "$UPD/MANIFEST.sizes"
    else
      echo "SD sync: MANIFEST.sizes missing"; OK=0
    fi
    if [ "$OK" = "1" ]; then
      REPLACED=0
      while read -r f sz; do
        [ -z "$f" ] && continue
        d=${f%%/*}; n=${f#*/}
        [ "$d" = "base" ] || [ "$d" = "optional" ] || continue
        # easytier-mini (4.4MB) lives on data_bk, NOT on tight /data - handled below
        [ "$f" = "optional/easytier-mini" ] && continue
        # safe replace: temp copy + rename (running script keeps old inode)
        if cp -f "$UPD/$f" "/data/www/.new.$n" 2>/dev/null; then
          mv -f "/data/www/.new.$n" "/data/www/$n" 2>/dev/null
          echo "SD sync: installed $f"
          [ "$n" = "bootfix.sh" ] && REPLACED=1
        else
          echo "SD sync: copy failed $f"
        fi
      done < "$UPD/MANIFEST.sizes"
      # easytier-mini prefers data_bk (20.7MB, factory-empty) over tight /data
      mkdir -p /tmp/bk
      mount -t ubifs /dev/ubi13_0 /tmp/bk 2>/dev/null
      if [ -w /tmp/bk ] && [ -f "$UPD/optional/easytier-mini" ]; then
        cp -f "$UPD/optional/easytier-mini" /tmp/bk/.new.easytier-mini 2>/dev/null
        chmod +x /tmp/bk/.new.easytier-mini 2>/dev/null
        mv -f /tmp/bk/.new.easytier-mini /tmp/bk/easytier-mini 2>/dev/null
        echo "SD sync: easytier-mini -> data_bk"
      fi
      chmod +x /data/www/bootfix.sh /data/www/webd /data/www/h264out_v4 \
              /data/www/rtp2pipe /data/www/np_resetpasswd.sh 2>/dev/null
      echo "$SDV" > /data/www/.upgrade_version
      sync
      echo "SD sync: version $SDV installed"
      # 晚同步场景（watcher 重跑）：webd 可能已用旧 inode 在跑 -> 重启用新二进制
      if ps w | grep '[w]ebd' >/dev/null 2>&1; then
        for P in $(ps w | grep '[w]ebd' | grep -v grep | awk '{print $1}'); do
          kill "$P" 2>/dev/null
        done
        sleep 1
        /data/www/webd >/tmp/webd.log 2>&1 &
        echo "SD sync: webd restarted (was already running)"
      fi
      [ "$REPLACED" = "1" ] && exec /bin/sh /data/www/bootfix.sh
    else
      echo "SD sync: ABORTED (size gate failed), keeping installed $INS"
    fi
  fi
else
  echo "SD sync: no s4602_upgrade payload on SD, skip"
fi

# ---- 1) fast wins: shadow, faillock, dropbear, webd, DNS (no ISP involvement) ----
# log hygiene: /data is a 17.5MB UBIFS partition - runaway logs fill it 100%,
# then EVERY write (incl. the shadow restore below) fails and files truncate
# to 0 bytes (seen 2026-11-18: easytier_ltecar.log grew to 18MB -> root/admin888
# "wrong" because /data/.shadow was an un-writeable empty file). Rotate old logs.
for lf in /data/www/*.log; do
  [ -f "$lf" ] || continue
  [ "$(wc -c < "$lf")" -gt 262144 ] && : > "$lf"
done
cp -f /data/.shadow /data/.shadow.factory 2>/dev/null
# bind-mount FIRST: neutralize vendor resetPasswd.sh before any swapp call
mount -o bind /data/www/np_resetpasswd.sh /etc/init.d/resetPasswd.sh 2>/dev/null
# shadow write with VERIFY + retry (2026-11-19 fix): early boot may run while
# /data is not yet writable -> the plain write left an EMPTY shadow and dropbear
# served wrong creds -> first SSH auth failed until the 30s guard healed it.
# rcS may also fire S99local twice (both runs write the SAME bytes, harmless and
# historically the 2nd run rescued a failed 1st) -> do NOT add a single-instance
# lock, it would block the rescue run. Verify before starting dropbear.
i=0
while [ $i -lt 30 ]; do
  printf '%s\n' \
    'root:$1$s4602ab$BvWIoXqRYt0y6IxsQvccW/::0:99999:7:::' \
    'sshd:*::0:99999:7:::' \
    'admin:$1$s4602ab$BvWIoXqRYt0y6IxsQvccW/::0:99999:7:::' > /data/.shadow 2>/dev/null
  sync
  grep -q 's4602ab' /data/.shadow 2>/dev/null && break
  sleep 2; i=$((i+1))
done
echo "shadow -> $(grep -c 's4602ab' /data/.shadow 2>/dev/null) md5 lines (tries $((i+1)))"
rm -f /var/run/faillock/* 2>/dev/null
mkdir -p /data/dropbear
[ -f /data/dropbear/dropbear_rsa_host_key ] || \
  cp /etc/dropbear/dropbear_rsa_host_key /data/dropbear/ 2>/dev/null
if ! ps w | grep '[d]ropbear' >/dev/null 2>&1; then
  # -F 前台模式 + & 后台：2026-12-07 实测 daemonize 模式在本环境几分钟内
  # 静默退出；但 bootfix 直接拉起的 -F 实例也会死（2026-12-08 两次复现，
  # 死因未明，-E 日志留存），dev_exec(webd 子进程)拉起的实例能活。
  # 无论死因如何，常驻守护循环兜底 respawn（-E 日志可查死亡时刻）。
  /usr/sbin/dropbear -F -E -r /data/dropbear/dropbear_rsa_host_key -p 22 \
    >/tmp/dropbear.log 2>&1 &
  echo "dropbear started (-F)"
fi
(while true; do
  sleep 15
  if ! ps w | grep '[d]ropbear' >/dev/null 2>&1; then
    /usr/sbin/dropbear -F -E -r /data/dropbear/dropbear_rsa_host_key -p 22 \
      >/tmp/dropbear.log 2>&1 &
    echo "$(date) dropbear respawned by guard" >> /data/www/bootfix.log
  fi
done) &
echo "dropbear guard started"
if ! ps w | grep '[w]ebd' >/dev/null 2>&1; then
  /data/www/webd >/tmp/webd.log 2>&1 &
  echo "webd started"
fi
# /etc/resolv.conf -> /tmp/resolv.conf (tmpfs, lost on reboot); easytier peers need DNS
if [ ! -s /tmp/resolv.conf ]; then
  printf 'nameserver 223.5.5.5\nnameserver 114.114.114.114\n' > /tmp/resolv.conf 2>/dev/null
  echo "DNS nameservers written"
fi

# ---- module switches (optional layer) ----
go2rtc=1
easytier=1
cloud=1
[ -f /data/www/modules.conf ] && . /data/www/modules.conf 2>/dev/null

# ---- 1a) cloud off: block cloud control channel (2026-12-08 v2) ----
# 旧法 route del default 会被 vendor 网络服务/easytier 加回（2026-12-08 实测云全
# 程在线，平台经 GAT1400 下发 mic/motion/invasion 开关 → kg/iva 满载）。改用
# host reject 精准封锁 GAT1400/HEMU 服务器，保留默认路由（easytier 对端需外网）。
# vendor 内核无 netfilter，route reject 是唯一手段。
if [ "$cloud" = "0" ]; then
  # 36.213.184.74:50661 = HEMU/closeli 云（ini serverAddr）
  # 36.150.175.117:1400 = GAT1400 视频结构化平台（para gat1400_address，AI 布防通道）
  route add -host 36.213.184.74 reject 2>/dev/null \
    && echo "cloud off: hemu server rejected" || echo "cloud off: reject exists"
  route add -host 36.150.175.117 reject 2>/dev/null \
    && echo "cloud off: gat1400 server rejected" || echo "cloud off: reject exists"
fi

# ---- 1b) easytier mesh VPN TUN mode ----
# tun.ko = vendor-ABI-aligned rebuild (CONFIG_IPV6=y, net_device mtu@0x140).
# Verified stable 2026-11-18: TUNSETIFF/SIOCSIFMTU/write OK, 7 peers, no hardlock.
if [ "$easytier" = "1" ]; then
  mkdir -p /dev/net /tmp/bk
  [ -c /dev/net/tun ] || mknod /dev/net/tun c 10 200
  if ! grep -q '^tun ' /proc/modules 2>/dev/null; then
    if [ -f /data/www/tun.ko ] && [ ! -f /data/www/.tun_insmod_failed ]; then
      touch /data/www/.tun_insmod_failed
      if insmod /data/www/tun.ko 2>/dev/null; then
        rm -f /data/www/.tun_insmod_failed
        echo "tun.ko (vendor-aligned) insmod ok"
      else
        echo "tun.ko insmod FAILED (flag set, skip next boots)"
      fi
    elif [ -f /data/www/.tun_insmod_failed ]; then
      echo "tun.ko skipped: stale .tun_insmod_failed flag (rm it if tun is actually loadable)"
    fi
  fi
  mount -t ubifs /dev/ubi13_0 /tmp/bk 2>/dev/null
  ETBIN=""
  for p in /tmp/bk/easytier-mini /data/.swdb_bk/easytier-mini /data/www/easytier-mini; do
    [ -x "$p" ] && ETBIN="$p" && break
  done
  if grep -q '^tun ' /proc/modules 2>/dev/null && [ -n "$ETBIN" ] && \
     [ -f /data/www/easytier_ltecar.toml ]; then
    if ! ps w | grep '[e]asytier-mini' >/dev/null 2>&1; then
      cd /data/www
      # RUST_LOG=off: easytier-mini has no --log-level flag; without this it
      # writes INFO/WARN reconnect spam (~400B/s when a peer is dead) which
      # filled the 17.5MB /data partition to 100% on 2026-11-18 and silently
      # broke every write (shadow truncated -> root/admin888 auth failure).
      RUST_LOG=off "$ETBIN" -c /data/www/easytier_ltecar.toml >> /tmp/easytier_ltecar.log 2>&1 &
      echo $! > /tmp/easytier.pid
      echo "easytier-mini TUN started (LTE_CAR) from $ETBIN (RUST_LOG=off)"
    else
      echo "easytier-mini already running, skip"
    fi
    # hard stop: cap the log at 512K WITHOUT restarting easytier. The launch
    # redirect below uses >> (O_APPEND), so after ": > log" writes restart at
    # offset 0 and wc -c stays accurate. Rotate: keep one 512K backup log.1.
    (while true; do
      sleep 60
      if [ "$(wc -c < /tmp/easytier_ltecar.log 2>/dev/null || echo 0)" -gt 524288 ]; then
        echo "$(date) easytier log >512K, rotate" >> /data/www/bootfix.log
        cp -f /tmp/easytier_ltecar.log /tmp/easytier_ltecar.log.1
        : > /tmp/easytier_ltecar.log
      fi
    done) &
  else
    echo "SKIP easytier: tun module or mini/config unavailable"
  fi
else
  echo "easytier disabled by modules.conf"
fi

# ---- crash fail-safe (2026-12-08): patched swapp must survive 30s, else
# revert ALL AI switches to on — any bad patch combo becomes a one-time
# bad boot instead of a 13.5s watchdog reboot loop ----
(sleep 30
  if ! ps w | grep '[s]wapp_patched' >/dev/null 2>&1; then
    for k in easymd iva motion kg; do
      sed -i "s/^$k=0/$k=1/" /data/www/modules.conf 2>/dev/null
    done
    sync
    echo "$(date) FAILSAFE: patched swapp died <30s, AI switches reverted all-on" >> /data/www/bootfix.log
  fi) &

# ---- 2) rebuild /tmp runtime assets (lost on power-off, tmpfs) ----
if [ ! -x /tmp/rtlib/rtlib/ld-linux-armhf.so.3 ]; then
  mkdir -p /tmp/rtlib && tar xzf /data/www/rtlib.tar.gz -C /tmp/rtlib 2>/dev/null
fi
mkdir -p /tmp/factory/lib
ln -sf /system/lib/librockchip_mpp.so.1 /tmp/factory/lib/librockchip_mpp.so.1
cp /data/www/h264out_v4 /tmp/h264out_v4 2>/dev/null
chmod +x /tmp/h264out_v4 2>/dev/null
if [ -f /data/www/swapp_patched.xz ] && [ ! -x /tmp/swapp_patched ]; then
  xz -dkc /data/www/swapp_patched.xz > /tmp/swapp_patched
  chmod +x /tmp/swapp_patched
fi
# ---- 2b) AI feature switches: build /tmp/libpatch per modules.conf EARLY ----
# (prep is idempotent + fast; doing it here keeps the swap window sub-second:
#  vendor swapp keeps feeding the watchdog while we prepare patched libs)
sh /data/www/swapp_ctl.sh prep > /tmp/swapp_ctl_prep.log 2>&1

# ---- 3) wait for factory chain: any swapp process (original or patched) ----
i=0
while [ $i -lt 45 ]; do
  ps w | grep '[s]wapp' >/dev/null 2>&1 && break
  sleep 2; i=$((i+1))
done
echo "swapp seen after ~$((i*2))s of waiting"

# ---- 4) swap EARLY: original -> patched (sub-second gap, watchdog takeover) ----
if [ -x /tmp/swapp_patched ]; then
  if ps w | grep '[s]wapp' | grep -v 'swapp_patched' | grep -v grep >/dev/null 2>&1; then
    P=$(ps w | grep '[s]wapp' | grep -v 'swapp_patched' | grep -v grep | head -1 | awk '{print $1}')
    kill -9 "$P" 2>/dev/null
    RKFPS=25 LIBRNNN_RUNTIME_PATH=/system/lib/librknn_runtime.so \
    rkaiq_runtime_dbg_en=0 \
    LD_LIBRARY_PATH=/tmp/libpatch:/system/lib/algorithms:/system/lib:/system/lib \
    /tmp/swapp_patched > /tmp/swapp.log 2>&1 &
    echo "swapped original(pid $P) -> patched(pid $!)"
  else
    echo "patched-only (or none); no swap needed"
  fi
else
  echo "WARN: /tmp/swapp_patched missing; h264out will be skipped"
fi

# ---- 5) IQ settle window: deploy-proven 30s (+5s margin over deploy's flow) ----
sleep 35
if ! ps w | grep '[s]wapp_patched' >/dev/null 2>&1; then
  echo "SKIP h264out: swapp_patched died during IQ settle window"
  echo "=== bootfix done (degraded) ==="
  exit 0
fi
echo "IQ settle done, swapp_patched alive"

# ---- 6) h264out per /data/www/stream.conf (only if not already running) ----
if ! ps w | grep '[h]264out_v4' >/dev/null 2>&1; then
  . /data/www/stream.conf 2>/dev/null
  if [ "$w" = "1920" ]; then CAPW="--capw 2560 --caph 1440"; else CAPW=""; fi
  # mirror 只在 go2rtc 启用时挂上（无消费者的 localhost UDP 是无效流量）
  if [ "$go2rtc" = "1" ]; then MIRROR="--mirror 127.0.0.1:5602"; else MIRROR=""; fi
  rm -f /tmp/h264out.log
  /tmp/rtlib/rtlib/ld-linux-armhf.so.3 \
    --library-path /tmp/rtlib/rtlib:/system/lib:/lib \
    /tmp/h264out_v4 --src nv12 --dev /dev/video21 \
    --ip ${ip:-192.168.6.88} --port ${port:-5600} \
    --w ${w:-1280} --h ${h:-720} --fps ${fps:-25} \
    --kbps ${kbps:-1500} --gop ${gop:-25} \
    --codec ${codec:-h264} --pace $(( (${pace:-3}) * 1000 )) --cir ${cir:-2} $CAPW \
    $MIRROR \
    > /tmp/h264out.log 2>&1 &
  echo "h264out started (conf: ${w:-1280}x${h:-720} ${codec:-h264} ${kbps:-1500}k)"
else
  echo "h264out already running, skip"
fi

# ---- 7) go2rtc optional module (run from /tmp; xz source if present) ----
if [ "$go2rtc" = "1" ]; then
  if [ ! -x /tmp/go2rtc_linux_arm ]; then
    if [ -f /data/www/go2rtc.xz ]; then
      xz -dkc /data/www/go2rtc.xz > /tmp/go2rtc_linux_arm
      chmod +x /tmp/go2rtc_linux_arm
    elif [ -f /data/www/go2rtc_linux_arm ]; then
      cp /data/www/go2rtc_linux_arm /tmp/go2rtc_linux_arm
      chmod +x /tmp/go2rtc_linux_arm
    fi
  fi
  if [ -x /tmp/go2rtc_linux_arm ] && ! ps w | grep '[g]o2rtc' >/dev/null 2>&1; then
    cd /data/www
    /tmp/go2rtc_linux_arm > /tmp/go2rtc.log 2>&1 &
    echo "go2rtc started"
  fi
  # go2rtc watchdog (leftover from 2026-11-18 mp4 panic saga): probe every 20s,
  # restart on silent death, max 10 restarts per boot (counter in /tmp).
  (while true; do
    sleep 20
    g=1
    [ -f /data/www/modules.conf ] && . /data/www/modules.conf 2>/dev/null
    [ "${go2rtc:-1}" = "1" ] || continue
    [ -x /tmp/go2rtc_linux_arm ] || continue
    if ! ps w | grep '[g]o2rtc' >/dev/null 2>&1; then
      R=$(cat /tmp/.go2rtc_restarts 2>/dev/null); R=${R:-0}
      if [ "$R" -lt 10 ]; then
        echo $((R+1)) > /tmp/.go2rtc_restarts
        echo "$(date) go2rtc watchdog: restart #$((R+1))" >> /data/www/go2rtc_watchdog.log
        cd /data/www
        /tmp/go2rtc_linux_arm > /tmp/go2rtc.log 2>&1 &
      fi
    fi
  done) &
  echo "go2rtc watchdog armed"
else
  echo "go2rtc disabled by modules.conf"
fi

echo "=== bootfix v7 done ==="

# ---- v4 guard: restore shadow if reverted (safety net) ----
# 2026-11-19 fix: the old check `grep -q '^root:$1$'` NEVER matched the real
# format `root:$1$s4602ab$...` (busybox grep anchors the mid-pattern `$`) ->
# it logged a false "reverted" and rewrote the file every 30s forever.
# Use an exact byte compare against the master copy instead (busybox has cmp).
(while true; do
  if ! cmp -s /data/.shadow /data/www/shadow.md5 2>/dev/null; then
    echo "$(date) shadow reverted -> restore" >> /data/www/shadow_guard.log
    cp /data/www/shadow.md5 /data/.shadow 2>/dev/null
  fi
  sleep 30
done) &
