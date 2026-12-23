#!/bin/bash
# AutoDL 空闲自动关机（在实例里运行，不依赖本机）。
# ComfyUI 队列连续 IDLE_MIN 分钟为空（或服务连不上），或开机满 MAX_HOURS 小时，就执行 AutoDL 自带的
# /usr/bin/shutdown：实例关机、停止 GPU 计费（实例和数据盘保留，以后照常 power-on）。
# 用法：放到共享存储 /root/autodl-fs/idle_watchdog.sh，在 --start-command 里加
#   [ -f /root/autodl-fs/idle_watchdog.sh ] && IDLE_MIN=30 MAX_HOURS=4 bash /root/autodl-fs/idle_watchdog.sh;
# 它自己转到后台运行（setsid，开机命令结束也不会被带走）；重复启动无害（按 pid 文件判断，已经在跑就直接退出）。日志：/root/autodl-tmp/idle_watchdog.log
# 不要在第一次部署（setup_autodl_h3.sh 下载模型）时启动：下载期间队列是空的，会被当成空闲关机。
IDLE_MIN=${IDLE_MIN:-30}; MAX_HOURS=${MAX_HOURS:-4}
LOG=/root/autodl-tmp/idle_watchdog.log; PIDF=/root/autodl-tmp/idle_watchdog.pid
if [ "$1" != loop ]; then
  # 关机再开机后 pid 文件还在，同一个号可能已经是别的进程，所以要核对命令行
  [ -f $PIDF ] && tr '\0' ' ' 2>/dev/null < "/proc/$(cat $PIDF)/cmdline" | grep -q 'idle_watchdog.sh loop' && { echo "watchdog already running (pid $(cat $PIDF))"; exit 0; }
  IDLE_MIN=$IDLE_MIN MAX_HOURS=$MAX_HOURS setsid nohup bash "$0" loop > /dev/null 2>&1 < /dev/null &
  echo "watchdog started (idle ${IDLE_MIN}min, max ${MAX_HOURS}h)"; exit 0
fi
echo $$ > $PIDF
start=$(date +%s); last_busy=$start
echo "[$(date +%F' '%T)] watchdog start idle=${IDLE_MIN}min max=${MAX_HOURS}h" >> $LOG
while true; do
  sleep 60; now=$(date +%s)
  q=$(curl -s -m 10 http://127.0.0.1:8188/queue)
  # 有任务在跑或在排队就算忙（ComfyUI 返回 {"queue_running": [...], "queue_pending": [...]}）
  if echo "$q" | grep -q '"queue_running"' && ! echo "$q" | grep -q '"queue_running": \[\], "queue_pending": \[\]'; then last_busy=$now; fi
  idle=$(( (now-last_busy)/60 ))
  if [ $idle -ge $IDLE_MIN ] || [ $(( now-start )) -ge $(( MAX_HOURS*3600 )) ]; then
    echo "[$(date +%F' '%T)] shutdown: idle ${idle}min, up $(( (now-start)/60 ))min" >> $LOG
    /usr/bin/shutdown; exit 0
  fi
done
