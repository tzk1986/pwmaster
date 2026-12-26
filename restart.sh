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
# 等待窗口 180s：须盖住"合并冷却(≤60s)+stop→等2001清零→start(约2min)"全程，
# 否则并发重启请求 lock busy 被 skip、目标绑定不落隧道
flock -w 180 9 || { log "restart: lock busy 180s, skip"; exit 1; }
# 重启合并冷却：距上次重启不足 60s 且隧道当前可达，才补足等待再执行（decide 收尾
# 站点步/siteapply 多触发源撞在一起时不叠加瞬断；等待期间若期望绑定又变了，本次仍按
# 最新配置重启，不丢失。12-26 三链对撞的根治）。隧道已 DOWN 属急需重启——典型如换绑
# 探活失败的回滚链第二次 restart——跳过冷却立即执行，不拉长断网窗口。
prev=$(cat /tmp/pwmaster/restart.at 2>/dev/null)
now=$(date +%s)
if [ -n "$prev" ]; then
	gap=$((now - prev))
	[ $gap -lt 0 ] && gap=0
	if [ $gap -lt 60 ]; then
		p=$(uci -q get passwall2.@global[0].node_socks_port); p=${p:-1070}
		h=$(curl -m 5 -s -o /dev/null -w '%{http_code}' -x socks5h://127.0.0.1:$p https://www.gstatic.com/generate_204 2>/dev/null)
		if [ "$h" = 204 ] || [ "$h" = 200 ]; then
			w=$((60 - gap))
			log "restart: merged with last restart, wait ${w}s"
			sleep $w
			now=$((now + w))
		else
			log "restart: tunnel down (probe=$h), skip merge"
		fi
	fi
fi
# 重启起点时间戳：_watch 据此识别"重启进行中"，不再把 stop→等待窗口里的掉线
# 误判为故障叠加 restart（12-25 10:55 双实例互相踩踏的根治锚点）
echo "$now" > /tmp/pwmaster/restart.at
down() {
	pgrep -f 'bin/[s]ing-box run' >/dev/null && return 0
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
	busybox pgrep -f 'bin/[s]ing-box run' 2>/dev/null | xargs -r kill -9 2>/dev/null
	sleep 1
	log "restart: stale sing-box/2001 lingered, force-killed"
fi
/etc/init.d/passwall2 start >/dev/null 2>&1
# M9-B0 启动分类：passwall2 上游对每份配置先跑 `sing-box check`、不过则根本不 run，
# 故"坏配置"的外在表现=start 后 35s 内实例始终不存在。此时回 rc=2 让调用方跳过
# 探活盲等直接回滚（旧配置此前在跑=必过 check，回滚必然拉得起），把断网损失
# 从 ~100s（42s health+回滚+等待）压到 ~35s；实例活着才值得花 health 窗口测节点质量
# 注意：探测模式必须带 " run"——上游启动链里的 `sing-box check -c` 子进程命令行同样含
# bin/sing-box，只写 bin/[s]ing-box 会把 check 误判成实例已起（12-26 坏配置实弹实锤）
i=0
while [ $i -lt 35 ]; do
	pgrep -f 'bin/[s]ing-box run' >/dev/null && break
	i=$((i+1)); sleep 1
done
if ! pgrep -f 'bin/[s]ing-box run' >/dev/null; then
	log "restart: sing-box not started in 35s (config rejected by check?)"
	exit 2
fi
exit 0
)
