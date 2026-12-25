#!/bin/sh
# pwmaster 统一隧道重启：flock 串行化（watch/decide/site 共锁），先 stop 并等旧
# sing-box 退净、2001 释放后再 start，避免双源竞态导致 bind "address already in use"
L=/var/lock/pwmaster-restart.lock
. /usr/share/pwmaster/common.sh	# log（共享实现，含日志截断治理）
# 防锁泄漏：关闭继承自外层 flock/脚本的 pwmaster 锁 fd（外层 flock 父进程仍持锁，
# 语义不变）。否则 passwall2 起的守护进程会继承 fd，flock 锁永不释放，后续
# decide/siteapply 全部被 600s 超时挡住。
for l in /proc/self/fd/*; do
	n=${l##*/}
	case "$n" in 0|1|2) continue ;; esac
	case "$(readlink "$l" 2>/dev/null)" in
		*/pwmaster*.lock) eval "exec $n>&-" ;;
	esac
done
exec 9>"$L"
flock -w 90 9 || { log "restart: lock busy 90s, skip"; exit 1; }
# 重启起点时间戳：_watch 据此识别"重启进行中"，不再把 stop→等待窗口里的掉线
# 误判为故障叠加 restart（12-25 10:55 双实例互相踩踏的根治锚点）
echo "$(date +%s)" > /tmp/pwmaster/restart.at
down() {
	pgrep -f 'bin/[s]ing-box' >/dev/null && return 0
	# 真根因：2001 上的 TIME_WAIT 残留套接字也会让 sing-box bind 报 address already
	# in use（其 redirect inbound 未设 SO_REUSEADDR），必须等它自然过期（约60s）
	netstat -tan 2>/dev/null | grep -q ':2001 ' && return 0
	return 1
}
# 子 shell 里关掉 fd9 再跑守护链：本进程仍持锁串行，但 passwall2 拉起的
# 进程不再继承 restart 锁 fd
(
exec 9>&-
/etc/init.d/passwall2 stop >/dev/null 2>&1
i=0
while down; do
	[ $i -ge 70 ] && break
	i=$((i+1)); sleep 1
done
if down; then
	busybox pgrep -f 'bin/[s]ing-box' 2>/dev/null | xargs -r kill -9 2>/dev/null
	sleep 1
	log "restart: stale sing-box/2001 lingered, force-killed"
fi
/etc/init.d/passwall2 start >/dev/null 2>&1
)
