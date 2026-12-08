#!/bin/sh
# per-thread CPU delta for swapp process (arg1 pid, arg2 interval sec)
PID=${1:-293}
IV=${2:-6}
snap() {
  for t in /proc/$PID/task/[0-9]*; do
    tid=${t##*/}
    comm=$(cat $t/comm 2>/dev/null)
    set -- $(cat $t/stat 2>/dev/null)
    echo "$tid $14 $15 $comm"
  done
}
snap > /tmp/t1.$$
sleep $IV
snap > /tmp/t2.$$
awk -v clk=100 'NR==FNR{a[$1]=$2;b[$1]=$3;next}{d=($2-a[$1])+($3-b[$1]);p=d/clk/iv*100}' iv=$IV /tmp/t1.$$ /tmp/t2.$$ > /dev/null 2>&1
# busybox awk 无 -v 复杂用法，改用 shell 拼接
awk 'NR==FNR{a[$1]=$2;b[$1]=$3;next}{d=($2-a[$1])+($3-b[$1]); if(d>0) printf "%5d %s\n", d, $4}' /tmp/t1.$$ /tmp/t2.$$ | sort -rn | head -14
rm -f /tmp/t1.$$ /tmp/t2.$$
