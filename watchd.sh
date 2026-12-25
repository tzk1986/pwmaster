#!/bin/sh
# pwmaster 常驻看护（procd 拉起）：60s 一轮；冻结时降频 300s 轮询等待解冻
# tick：页面可配探测时间（pwmaster.main.decide_times，如 "2:00 18:30"），
# 每分钟比对当前 HH:MM，命中且当日未触发过则后台跑一轮 decide（decide 自带 flock）
tick() {
	ts=$(uci -q get pwmaster.main.decide_times)
	[ -n "$ts" ] || return 0
	now=$(date +%H:%M)
	# busybox ash 无 10# 前缀，去前导零按十进制字符串比较（只一位 0，两位内安全）
	nh=${now%:*}; nh=${nh#0}; nh=${nh:-0}
	nm=${now#*:}; nm=${nm#0}; nm=${nm:-0}
	d=$(date +%m%d)
	tf=/tmp/pwmaster/tick.day
	for t in $(echo "$ts" | tr ',' ' '); do
		h=${t%%:*}; m=${t##*:}
		[ "$h:$m" = "$t" ] || continue
		case "$h$m" in ''|*[!0-9]*) continue ;; esac
		h=${h#0}; h=${h:-0}; m=${m#0}; m=${m:-0}
		[ "$h" = "$nh" ] && [ "$m" = "$nm" ] || continue
		grep -q "^$d $t$" "$tf" 2>/dev/null && continue
		echo "$d $t" >> "$tf"
		echo "$(date '+%m-%d %H:%M:%S') tick: decide_times hit $t, start decide" >> /tmp/pwmaster/pwmaster.log
		nohup sh /usr/share/pwmaster/pwmaster.sh decide >/dev/null 2>&1 &
	done
}
while :; do
	# 总开关关闭与冻结同样处理：降频空转，不 tick 不看护
	if [ -f /etc/pwmaster/frozen ] || [ "$(uci -q get pwmaster.main.enabled)" != 1 ]; then
		sleep 300
	else
		tick
		# M6 自愈：passwall2 升级覆盖模板后自动补回补丁（只回写不重启，随下次重启生效）
		sh /usr/share/pwmaster/template.sh check >/dev/null 2>&1
		sh /usr/share/pwmaster/pwmaster.sh watchcycle
		sleep 60
	fi
done
