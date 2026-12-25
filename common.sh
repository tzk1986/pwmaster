#!/bin/sh
# pwmaster 共享函数：log（tmpfs 日志+超限截断治理）/ notify（Bark 推送，key 空则静默）
LOGF=/tmp/pwmaster/pwmaster.log
mkdir -p /tmp/pwmaster
log() {
	# 日志治理：超64KB截留最近16KB（LOGF在tmpfs，本就重启即清，双保险）
	if [ -f "$LOGF" ] && [ "$(wc -c < "$LOGF")" -gt 65536 ]; then
		tail -c 16384 "$LOGF" > "$LOGF.t" && mv "$LOGF.t" "$LOGF"
	fi
	echo "$(date '+%m-%d %H:%M:%S') $*" >> "$LOGF"
}
notify() {
	k=$(uci -q get pwmaster.main.bark_key)
	[ -n "$k" ] || return 0
	s=$(uci -q get pwmaster.main.bark_server); s=${s:-https://api.day.app}
	curl -m 8 -sk -o /dev/null -X POST "$s" -d "key=$k" -d "title=pwmaster" --data-urlencode "body=$1" 2>/dev/null
}
