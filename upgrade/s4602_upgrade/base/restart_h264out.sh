#!/bin/sh
# Restart h264out_v4 per /data/www/stream.conf.
# 单位约定：conf 的 pace 单位是毫秒（webd /api/stream 校验 0..20），此处 ×1000 转微秒传给 h264out。
PID=$(ps w | grep '[h]264out_v4' | grep -v 'sh -c' | awk '{print $1}')
[ -n "$PID" ] && kill $PID 2>/dev/null && sleep 2

. /data/www/stream.conf 2>/dev/null
rm -f /tmp/h264out.log
/tmp/rtlib/rtlib/ld-linux-armhf.so.3 \
  --library-path /tmp/rtlib/rtlib:/system/lib:/lib \
  /tmp/h264out_v4 --src nv12 --dev /dev/video21 \
  --ip ${ip:-192.168.6.88} --port ${port:-5600} \
  --w ${w:-1280} --h ${h:-720} --fps ${fps:-25} \
  --kbps ${kbps:-1500} --gop ${gop:-25} \
  --codec ${codec:-h264} --pace $(( (${pace:-3}) * 1000 )) --cir ${cir:-2} \
  > /tmp/h264out.log 2>&1 &
sleep 4
ps w | grep '[h]264out_v4' | grep -v 'sh -c' >/dev/null && echo RESTART_OK || echo RESTART_FAIL
