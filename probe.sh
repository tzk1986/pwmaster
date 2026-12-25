#!/bin/sh
# pwmaster L2：全节点双目标延迟榜（复用 passwall2 的 app.sh run_socks 临时代理）
. /usr/share/passwall2/utils.sh
[ -x /tmp/etc/passwall2/bin/sing-box ] || { echo "[pwmaster] sing-box not ready" >&2; exit 1; }
MAX=$(uci -q get pwmaster.main.probe_max); MAX=${MAX:-120}
BLACK=$(uci -q get pwmaster.main.keyword_blacklist)
U1=https://www.gstatic.com/generate_204
U2=https://www.youtube.com/generate_204
OUT=${1:-/tmp/pwmaster/probe.txt}
mkdir -p /tmp/pwmaster; : > "$OUT"
i=0
for id in $(uci show passwall2 2>/dev/null | tr -d "'" | sed -n 's/^passwall2\.\([A-Za-z0-9][A-Za-z0-9]*\)\.type=.*/\1/p' | sort -u); do
	[ $i -ge $MAX ] && break
	proto=$(uci -q get passwall2.$id.protocol)
	case "$proto" in _*) continue ;; esac
	[ "$(uci -q get passwall2.$id.enable)" = "0" ] && continue
	rm=$(uci -q get passwall2.$id.remarks | sed 's/^[0-9][0-9]*@[0-9]*ms-//;s/^[0-9][0-9]*@hold-//')
	for b in $BLACK; do case "$rm" in *"$b"*) continue 2 ;; esac; done
	f=pwm_$id; p=$(get_new_port 48900 tcp,udp) || continue
	NO_REC_PROCESS=1 /usr/share/passwall2/app.sh run_socks flag=$f node=$id bind=127.0.0.1 socks_port=$p config_file=$f.json >/dev/null 2>&1
	sleep 2
	r1=$(curl -m 6 -o /dev/null -sI -A 'Mozilla/5.0' -x socks5h://127.0.0.1:$p -w '%{time_pretransfer} %{http_code}' $U1 2>/dev/null)
	r2=$(curl -m 6 -o /dev/null -sI -A 'Mozilla/5.0' -x socks5h://127.0.0.1:$p -w '%{time_pretransfer} %{http_code}' $U2 2>/dev/null)
	busybox pgrep -af "pwm_${id}[._]" | grep -v probe.sh | awk '{print $1}' | xargs -r kill -9
	rm -f /tmp/etc/passwall2/pwm_${id}.*
	c1=${r1##* }; c2=${r2##* }
	case "$c1" in 204|200) : ;; *) continue ;; esac
	m1=$(echo "$r1" | awk '{printf "%d", $1*1000}')
	if [ "$c2" = 204 ] || [ "$c2" = 200 ]; then
		m2=$(echo "$r2" | awk '{printf "%d", $1*1000}')
	else
		m2=999
	fi
	echo "$id $m1 $m2 $rm" >> "$OUT"
	i=$((i+1))
done
echo "[pwmaster] probed alive=$i -> $OUT"
