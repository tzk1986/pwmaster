#!/bin/sh
# pwmaster L3：CF 状态探针（只判 CF 是否挑战，不打浏览器挑战，不轮换出口）
# 探测域可配 pwmaster.main.cf_hosts（空格分隔，建议 2 个以上），默认 CF 官方站；
# 经主 sing-box 的 SOCKS 口探测；≥2 站被挑战→当日 universal 早停；日配额 cf_cap
PORT=$(uci -q get passwall2.@global[0].node_socks_port); PORT=${PORT:-1070}
CAP=$(uci -q get pwmaster.main.cf_cap); CAP=${CAP:-20}
HOSTS=$(uci -q get pwmaster.main.cf_hosts); HOSTS=${HOSTS:-"www.cloudflare.com one.one.one.one"}
ST=/tmp/pwmaster/cf.state
DAY=$(date +%Y-%m-%d)
mkdir -p /tmp/pwmaster
used=$(grep -m1 '^count=' "$ST" 2>/dev/null | cut -d= -f2)
if [ "$(grep -m1 "^day=" $ST 2>/dev/null | cut -d= -f2)" != "$DAY" ]; then used=0; : > "$ST"; fi
if [ "$(grep -m1 '^status=' "$ST" 2>/dev/null | cut -d= -f2)" = "universal" ]; then
	echo "[cf] universal today, skip"; exit 0
fi
[ "${used:-0}" -ge "$CAP" ] && { echo "[cf] daily cap reached"; exit 0; }
challenge=0
for host in $HOSTS; do
	hdr=$(curl -m 8 -skI -x socks5h://127.0.0.1:$PORT "https://$host/" 2>/dev/null)
	used=$((used+1))
	if [ -z "$hdr" ]; then
		echo "[cf] $host timeout/skip"
	elif echo "$hdr" | grep -qi 'cf-mitigated\|403'; then
		challenge=$((challenge+1))
		echo "[cf] $host challenged"
	else
		echo "[cf] $host ok"
	fi
done
{
	echo "day=$DAY"
	echo "count=$used"
	if [ $challenge -ge 2 ]; then echo "status=universal"; else echo "status=partial"; fi
} > "$ST"
