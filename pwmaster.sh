#!/bin/sh
# pwmaster 主入口：sub | subfull | probe | decide | site | siteapply | watchcycle|watch | health | thaw
SP=/usr/share/pwmaster
. $SP/common.sh	# log / notify（共享实现）

compat() {
	for f in /usr/share/passwall2/app.sh /usr/share/passwall2/subscribe.lua /usr/share/passwall2/utils.sh; do
		[ -f "$f" ] || { log "compat fail: $f"; return 1; }
	done
	grep -q run_socks /usr/share/passwall2/app.sh || { log "compat fail: run_socks"; return 1; }
	[ -x /tmp/etc/passwall2/bin/sing-box ] || { log "compat fail: sing-box bin"; return 1; }
	return 0
}

# 总开关守卫：enabled=0 或已冻结熔断时自动链(cron sub/watchd tick)一律空转；
# Web 手动按钮以 PW_MANUAL=1 旁路（冻结只挡自动，符合"解冻前先手动排查"的自救设计）。
# 注意 cron 每日 sub 不经此门槛会漏网：sub 若引发节点 ID 洗牌→_sub 尾链 PW_SITE_FORCE=2
# 跑重启链，等于冻结态下隧道仍被动；故 guard 必须查 frozen，把 sub 也纳入熔断。
guard() {
	[ "${PW_MANUAL:-}" = 1 ] && return 0
	[ -f /etc/pwmaster/frozen ] && { log "skip $1: frozen (circuit breaker)"; exit 0; }
	[ "$(uci -q get pwmaster.main.enabled)" = 1 ] || { log "skip $1: master switch off"; exit 0; }
	# 用户手动关闭 PassWall2 本体时不得动它：decide/sub 的回写+restart 链会 init.d start
	# 把用户暂停的 VPN 悄悄拉回（与 _watch 的同款护栏对齐；Web 按钮带 PW_MANUAL=1 旁路）
	[ "$(uci -q get passwall2.@global[0].enabled)" = 1 ] || { log "skip $1: passwall2 disabled by user"; exit 0; }
}

health() {
	# M9-B0 窗口加宽：12-26 观察点——restart 已确保实例活着才返回，但 sing-box
	# 起后到隧道建流可能 >42s，旧窗存在"能通却误判 fail"的误杀空间
	p=$(uci -q get passwall2.@global[0].node_socks_port); p=${p:-1070}
	i=0
	while [ $i -lt 3 ]; do
		c=$(curl -m 8 -o /dev/null -s -x socks5h://127.0.0.1:$p -w '%{http_code}' https://www.gstatic.com/generate_204 2>/dev/null)
		[ "$c" = 204 ] && return 0
		i=$((i+1)); sleep 10
	done
	return 1
}

freeze() { touch /etc/pwmaster/frozen; log "FROZEN: $1"; notify "已冻结熔断：$1"; }

case "$1" in
sub|subfull|probe|decide|site)
	guard "$1"
	flock -n /var/lock/pwmaster.lock -c "PW_MANUAL=${PW_MANUAL:-} sh $SP/pwmaster.sh _$1" \
		|| log "skip $1: another task holds the lock"
	;;
siteapply)
	# 连续切换合并：每次点都只写 want 标记，正在跑的 worker 收尾后会用最新配置再跑
	# 冻结门槛：cbi 设置页"保存并应用"钩子(不带 PW_MANUAL)也走此路，冻结态下不得被
	# 顺带打通重启链；快照页"立即应用站点绑定"按钮带 PW_MANUAL=1，仍可强制执行
	if [ -f /etc/pwmaster/frozen ] && [ "${PW_MANUAL:-}" != 1 ]; then
		echo "done|已冻结熔断，本轮跳过（解冻或用快照页按钮强制执行）|$(date +%s)" > /tmp/pwmaster/siteapply.state
		exit 0
	fi
	if [ "$(uci -q get pwmaster.main.enabled)" != 1 ] && [ "${PW_MANUAL:-}" != 1 ]; then
		echo "done|工具总开关未启用，本轮跳过|$(date +%s)" > /tmp/pwmaster/siteapply.state
		exit 0
	fi
	# 与 guard 同款：PassWall2 本体被用户关闭时自动路径(siteapply 不经 guard)不得拉起它；
	# 快照页按钮带 PW_MANUAL=1 旁路，用户显式要求生效仍可执行
	if [ "$(uci -q get passwall2.@global[0].enabled)" != 1 ] && [ "${PW_MANUAL:-}" != 1 ]; then
		echo "done|PassWall2 已关闭，本轮跳过|$(date +%s)" > /tmp/pwmaster/siteapply.state
		exit 0
	fi
	[ -f /tmp/pwmaster/siteapply.want ] || echo "running|已提交，等待后台启动|$(date +%s)" > /tmp/pwmaster/siteapply.state
	echo x > /tmp/pwmaster/siteapply.want
	flock -n /var/lock/pwmaster-apply.lock -c "sh $SP/pwmaster.sh _siteapply" >/dev/null 2>&1 &
	;;
watchcycle|watch)
	# procd watchd 每60s调一次；独立锁，不与 decide 抢
	flock -n /var/lock/pwmaster-watch.lock -c "sh $SP/pwmaster.sh _watch" 2>/dev/null
	;;
health) health && echo UP || echo DOWN ;;
thaw) rm -f /etc/pwmaster/frozen /tmp/pwmaster/failcnt; log "unfrozen by user"; notify "已解冻，恢复自动运行" ;;
_subfull)
	# 快照页"更新订阅并测速回写"按钮：sub→decide 一把锁内连跑（原两按钮分点会撞
	# flock -n skip，12-26 实例）。sub 节点无变化则其尾链自然不跑，decide 仍照跑一轮
	# 刷榜单+回写——榜单新鲜正是用户点此按钮的目的
	sh $SP/pwmaster.sh _sub; log "subfull: sub done (rc=$?), chained decide"
	sh $SP/pwmaster.sh _decide
	;;
_sub)
	# 订阅会重排节点 ID：凡按 ID 持久化的引用（pwsel_ 组成员/selector_default 等）
	# 会集体悬空、站点分流静默失效（12-25 实锤）。sub 前后比对节段 ID 集合，
	# 变了就当场重测并重建站点组，不留 20h 悬空窗口
	ids=$(uci show passwall2 2>/dev/null | sed -n "s/^passwall2\.\([^.]*\)=nodes$/\1/p" | sort | sha256sum)
	lua /usr/share/passwall2/subscribe.lua start all cron
	log "sub done"
	[ "$(uci show passwall2 2>/dev/null | sed -n "s/^passwall2\.\([^.]*\)=nodes$/\1/p" | sort | sha256sum)" = "$ids" ] && exit 0
	log "sub: node ids churned, rebuild probe+site"
	# M9-C：增量探测——实体指纹(md5(proto|transport|addr|port|uuid))命中未过期缓存直接
	# 沿用分数，订阅换血后只真测新增/过期节点，全量风暴→几十秒；每日定时 decide 仍全量校准
	flock /var/lock/pwmaster-probe.lock -c "sh $SP/probe.sh /tmp/pwmaster/probe.txt --inc" || { log "sub: probe fail, defer to next decide"; exit 0; }
	sh $SP/cfprobe.sh
	# 顶层已持主锁，此处直接调 site；PW_SITE_FORCE=2=悬空组必重建且走重启链生效
	PW_SITE_FORCE=2 sh $SP/site.sh
	;;
_site) sh $SP/site.sh ;;
_siteapply)
	# 420s"无响应"误报根治：全量 probe(2-4min)+主锁等待(≤600s)+多槽实测可达 7min+，
	# 期间 running 行的 epoch 原本只在阶段切换时刷新，页面按"时间戳年龄"判定必然越线。
	# 心跳线程每 45s 仅刷新 running 行 epoch（消息内容不动，done 终态不碰）：
	# 页面"无响应"自此回归本义=任务真的停更了，而非"合法长任务还在跑"
	st=/tmp/pwmaster/siteapply.state
	while [ -f /tmp/pwmaster/siteapply.want ]; do
		rm -f /tmp/pwmaster/siteapply.want
		if [ "$(date +%Y)" -lt 2026 ]; then
			log "siteapply: clock not synced, skip"
			echo "done|系统时间未同步，本轮跳过|$(date +%s)" > $st
			break
		fi
		touch /tmp/pwmaster/siteapply.hb
		( while [ -f /tmp/pwmaster/siteapply.hb ]; do
			m=$(awk -F'|' '$1=="running"{print $2}' $st 2>/dev/null)
			[ -n "$m" ] && echo "running|$m|$(date +%s)" > $st
			sleep 45
		done ) &
		hbp=$!
		[ -s /tmp/pwmaster/probe.txt ] || {
			echo "running|榜单缺失，先全节点测速（约3-5分钟，勿关页面）|$(date +%s)" > $st
			flock /var/lock/pwmaster-probe.lock -c "sh $SP/probe.sh"
		}
		log "siteapply: manual apply requested, force restart chain"
		echo "running|正在实测节点对站点可达性（约1-3分钟，含隧道重启瞬断）|$(date +%s)" > $st
		# 与 decide/sub 互斥：站点写入+重启链必须串行于主锁内
		if ! flock -w 600 /var/lock/pwmaster.lock -c "PW_SITE_FORCE=2 sh $SP/site.sh"; then
			log "siteapply: waited 600s for main lock, give up this round"
			echo "done|等待其他任务超时(600s)，本轮放弃，可稍后再试|$(date +%s)" > $st
		fi
		rm -f /tmp/pwmaster/siteapply.hb; kill $hbp 2>/dev/null
		# site.sh 未写终态（被中断等）则兜底，防状态页永远转圈
		[ "$(cut -d'|' -f1 $st 2>/dev/null)" = "running" ] && \
			echo "done|本轮站点任务中断，详见日志页|$(date +%s)" > $st
	done
	;;
_probe) compat && { flock /var/lock/pwmaster-probe.lock -c "sh $SP/probe.sh"; sh $SP/cfprobe.sh; } ;;
_watch)
	[ "$(date +%Y)" -ge 2026 ] || exit 0
	# 用户手动关闭 PassWall2 全局开关时不得拉起（否则与用户意愿打架+误计熔断）
	[ "$(uci -q get passwall2.@global[0].enabled)" = 1 ] || exit 0
	ok=1
	pgrep -f 'bin/[s]ing-box run' >/dev/null || ok=0	# 带 run：只认服务实例，别把上游 check 子进程当活体
	netstat -ltn 2>/dev/null | grep -q ':1070 ' || ok=0
	if [ $ok = 1 ]; then
		# M9-A 保鲜兜底：隧道活着时每轮顺带测 gstatic 全链路延迟；连续 5 轮(≈5min)
		# >3s=当前选路劣化，提前触发一轮 decide（主锁忙则放弃，不占 watch 锁、不加熔断）
		[ "$(uci -q get pwmaster.main.enabled)" = 1 ] || exit 0
		p=$(uci -q get passwall2.@global[0].node_socks_port); p=${p:-1070}
		l=$(curl -m 5 -s -o /dev/null -w '%{time_total}' -x socks5h://127.0.0.1:$p https://www.gstatic.com/generate_204 2>/dev/null)
		ms=$(awk -v t="${l:-9}" 'BEGIN{printf "%d", t*1000}'); ms=${ms:-99999}
		n=$(cat /tmp/pwmaster/lat.n 2>/dev/null); n=${n:-0}
		if [ "$ms" -gt 3000 ]; then n=$((n+1)); else n=0; fi
		echo $n > /tmp/pwmaster/lat.n
		if [ $n -ge 5 ] && [ ! -f /etc/pwmaster/frozen ]; then
			echo 0 > /tmp/pwmaster/lat.n
			log "watch: latency ${ms}ms x5 > 3000, early decide"
			notify "保鲜：隧道延迟持续偏高(${ms}ms)，已提前触发一轮优化"
			flock -n /var/lock/pwmaster.lock -c "sh $SP/pwmaster.sh _decide" >/dev/null 2>&1 &
		fi
		exit 0
	fi
	# 掉线≠故障：restart.sh 的 stop→等2001清零→start 窗口合法长达~2分钟，
	# 期间 watch 若照常计数重启会形成多实例叠罗汉互相踩踏（12-25 实锤）。
	# 180s 冷却内有重启痕迹（时间戳/siteapply 在跑）一律静默等待
	r=$(cat /tmp/pwmaster/restart.at 2>/dev/null)
	[ -n "$r" ] && [ $(( $(date +%s) - r )) -lt 180 ] && exit 0
	grep -q "siteapply" /proc/[0-9]*/cmdline 2>/dev/null && exit 0
	h=$(date +%H)
	[ "$(cat /tmp/pwmaster/watch.h 2>/dev/null)" != "$h" ] && { echo 0 > /tmp/pwmaster/watch.n; echo "$h" > /tmp/pwmaster/watch.h; }
	n=$(cat /tmp/pwmaster/watch.n 2>/dev/null); n=$(( ${n:-0} + 1 )); echo $n > /tmp/pwmaster/watch.n
	if [ $n -gt 3 ]; then freeze "watch: sing-box restarts >3/hr"; exit 1; fi
	log "watch: sing-box/port down, restart passwall2 (n=$n)"
	sh $SP/restart.sh
	notify "看护：sing-box 掉线已拉起（本小时第 $n 次）"
	;;
_decide)
	[ "$(date +%Y)" -ge 2026 ] || { log "clock not synced (year<2026), skip decide"; exit 0; }
	compat || exit 1
	flock /var/lock/pwmaster-probe.lock -c "sh $SP/probe.sh" || exit 1
	sh $SP/cfprobe.sh
	[ -s /tmp/pwmaster/probe.txt ] || { log "decide: no alive nodes, keep as is"; exit 0; }
	mkdir -p /etc/pwmaster/reports
	lua $SP/decision.lua "$(uci -q get pwmaster.main.top_n)" > /tmp/pwmaster/apply-gen.sh \
		|| { log "decision fail"; exit 1; }
	cp /tmp/pwmaster/probe.txt "/etc/pwmaster/reports/probe-$(date +%m%d-%H%M).txt"
	cp /tmp/pwmaster/report.txt "/etc/pwmaster/reports/top-$(date +%m%d-%H%M).txt" 2>/dev/null
	# 存储治理：overlay 上的报告只留 14 天
	find /etc/pwmaster/reports -type f -mtime +14 -delete 2>/dev/null
	du -sk /etc/pwmaster 2>/dev/null | { read k d; [ "${k:-0}" -gt 2048 ] && log "warn: /etc/pwmaster size ${k}KB"; }
	if [ "$(uci -q get pwmaster.main.dry_run)" = 1 ]; then
		log "dry-run: ranking saved, config untouched"
		exit 0
	fi
	kp=$(uci -q get pwmaster.main.keep_pinned); kp=${kp:-1}
	pin=$(uci -q get passwall2.rulenode.default_node)
	if [ "$kp" = 1 ] && [ "$pin" != "pwautog" ]; then
		sh $SP/snapshot.sh save pre-decide >/dev/null || { log "snapshot fail, abort"; exit 1; }
		if sh /tmp/pwmaster/apply-gen.sh; then uci commit passwall2
		else uci -q revert passwall2; log "apply-gen fail (keep_pinned), reverted staged"; fi
		log "keep_pinned=1: manual pin ($pin) kept, group/ranking updated, default_node untouched, no restart"
		sh $SP/site.sh
		exit 0
	fi
	# 全接管要 restart：活跃连接过多则顺延，避免打断下载/通话；force_apply=1 则无视阈值强制回写
	cm=$(uci -q get pwmaster.main.conn_max); cm=${cm:-25}
	cn=$(netstat -tn 2>/dev/null | grep -c ESTABLISHED)
	if [ "$(uci -q get pwmaster.main.force_apply)" != 1 ] && [ "$cn" -gt "$cm" ]; then
		log "defer: $cn established conns > $cm, skip this round"
		exit 0
	fi
	sh $SP/snapshot.sh save pre-decide >/dev/null || { log "snapshot fail, abort"; exit 1; }
	if sh /tmp/pwmaster/apply-gen.sh; then uci commit passwall2 && log "uci applied"
	else uci -q revert passwall2; rm -f /tmp/pwmaster/changed.flag; log "apply-gen fail, reverted staged"; fi
	# M9-A：decision.lua 判组稳定(churn<门槛且top3未剧变)→apply-gen 只刷备注未动
	# urltest_node，跳过重启链（无瞬断，连接顺延阈值不适用）；实时性由组内 urltest 兜底
	if [ "$(cat /tmp/pwmaster/changed.flag 2>/dev/null)" = 0 ]; then
		rm -f /tmp/pwmaster/failcnt
		log "decide: members stable, remarks refreshed, no restart"
		sh $SP/site.sh
		exit 0
	fi
	sh $SP/restart.sh
	rrc=$?
	# M9-B0：实例 35s 没起来=新配置被 sing-box check 拒，探活无意义直接进回滚链
	# （旧版 if/elif 写法让 rc=2 分支只记日志就溜出链条——12-26 实弹揪出，勿再犯）
	if [ "$rrc" = 2 ]; then
		log "decide: config rejected (instance not started), skip health"
		hfail=1
	else
		hfail=0
		sleep 10
		health || hfail=1
	fi
	if [ "$hfail" = 0 ]; then
		log "decide ok, health pass"; rm -f /tmp/pwmaster/failcnt
	elif [ "$(uci -q get pwmaster.main.auto_rollback)" != 0 ]; then
		log "health fail -> rollback latest snapshot"
		sh $SP/snapshot.sh rollback
		sh $SP/restart.sh
		sleep 10
		if health; then
			log "rollback ok"; notify "回写探活失败，已自动回滚到上一快照"
		else
			b=$(ls /etc/pwmaster/baseline-*.cfg 2>/dev/null | tail -1)
			[ -n "$b" ] && sh $SP/snapshot.sh restore "$b" && sh $SP/restart.sh
			freeze "rollback chain failed, restored baseline"
		fi
		n=$(cat /tmp/pwmaster/failcnt 2>/dev/null); n=$(( ${n:-0} + 1 )); echo $n > /tmp/pwmaster/failcnt
		[ $n -ge 2 ] && freeze "decide failed ${n} consecutive rounds"
	else
		freeze "health fail, auto_rollback off"
	fi
	sh $SP/site.sh
	;;
*) echo "usage: pwmaster.sh sub|subfull|probe|decide|site|siteapply|watchcycle|watch|health|thaw" >&2 ;;
esac
