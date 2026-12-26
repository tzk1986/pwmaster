#!/bin/sh
# pwmaster L2：全节点双目标延迟榜（复用 passwall2 的 app.sh run_socks 临时代理）
# M9-C：probe.sh [输出] [--inc] 指纹化增量探测。实体指纹=md5(protocol|transport|
# address|port|uuid)，独立于 uci 节段 ID——订阅洗牌后"ID 变实体不变"直接继承分数。
# 缓存 /etc/pwmaster/scores.db（fp⇥ms1⇥ms2⇥epoch⇥alive|fail）：alive 条目 TTL=
# probe_ttl 小时（默认 48，0=禁用增量回退全量）；fail 条目固定 6h（死节点最快复测）。
# 每日定时 decide 仍走全量=缓存失真的最终校准；decision.lua 无感知，榜单行格式不变。
. /usr/share/passwall2/utils.sh
[ -x /tmp/etc/passwall2/bin/sing-box ] || { echo "[pwmaster] sing-box not ready" >&2; exit 1; }
MAX=$(uci -q get pwmaster.main.probe_max); MAX=${MAX:-120}
BLACK=$(uci -q get pwmaster.main.keyword_blacklist)
U1=https://www.gstatic.com/generate_204
U2=https://www.youtube.com/generate_204
OUT=${1:-/tmp/pwmaster/probe.txt}
INC=0; [ "$2" = "--inc" ] && INC=1
TTL=$(uci -q get pwmaster.main.probe_ttl); TTL=${TTL:-48}
[ "$TTL" = 0 ] && INC=0
DB=/etc/pwmaster/scores.db
NOW=$(date +%s)
mkdir -p /tmp/pwmaster /etc/pwmaster; : > "$OUT"
RES=/tmp/pwmaster/scores.add	# 本轮实测结果（含 fail），收尾统一归并进 DB
: > "$RES"
i=0; inh=0
for id in $(uci show passwall2 2>/dev/null | tr -d "'" | sed -n 's/^passwall2\.\([A-Za-z0-9][A-Za-z0-9]*\)\.type=.*/\1/p' | sort -u); do
	[ $i -ge $MAX ] && break
	proto=$(uci -q get passwall2.$id.protocol)
	case "$proto" in _*) continue ;; esac
	[ "$(uci -q get passwall2.$id.enable)" = "0" ] && continue
	rm=$(uci -q get passwall2.$id.remarks | sed 's/^[0-9][0-9]*@[0-9]*ms-//;s/^[0-9][0-9]*@hold-//')
	for b in $BLACK; do case "$rm" in *"$b"*) continue 2 ;; esac; done
	trans=$(uci -q get passwall2.$id.transport)
	addr=$(uci -q get passwall2.$id.address)
	port=$(uci -q get passwall2.$id.port)
	uuid=$(uci -q get passwall2.$id.uuid)
	fp=$(printf '%s|%s|%s|%s|%s' "$proto" "$trans" "$addr" "$port" "$uuid" | md5sum | cut -d' ' -f1)
	if [ $INC = 1 ]; then
		hit=$(awk -F'\t' -v f="$fp" '$1==f{print $2" "$3" "$4" "$5; exit}' "$DB" 2>/dev/null)
		if [ -n "$hit" ]; then
			set -- $hit
			age=$((NOW - $3))
			if [ "$4" = alive ] && [ $age -le $((TTL * 3600)) ]; then
				echo "$id $1 $2 $rm" >> "$OUT"; inh=$((inh+1)); i=$((i+1)); continue
			fi
			[ "$4" = fail ] && [ $age -le 21600 ] && continue
		fi
	fi
	f=pwm_$id; p=$(get_new_port 48900 tcp,udp) || continue
	NO_REC_PROCESS=1 /usr/share/passwall2/app.sh run_socks flag=$f node=$id bind=127.0.0.1 socks_port=$p config_file=$f.json >/dev/null 2>&1
	sleep 2
	r1=$(curl -m 6 -o /dev/null -sI -A 'Mozilla/5.0' -x socks5h://127.0.0.1:$p -w '%{time_pretransfer} %{http_code}' $U1 2>/dev/null)
	r2=$(curl -m 6 -o /dev/null -sI -A 'Mozilla/5.0' -x socks5h://127.0.0.1:$p -w '%{time_pretransfer} %{http_code}' $U2 2>/dev/null)
	busybox pgrep -af "pwm_${id}[._]" | grep -v probe.sh | awk '{print $1}' | xargs -r kill -9
	rm -f /tmp/etc/passwall2/pwm_${id}.*
	c1=${r1##* }; c2=${r2##* }
	case "$c1" in 204|200) : ;; *) printf '%s\t0\t0\t%s\tfail\n' "$fp" "$NOW" >> "$RES"; continue ;; esac
	m1=$(echo "$r1" | awk '{printf "%d", $1*1000}')
	if [ "$c2" = 204 ] || [ "$c2" = 200 ]; then
		m2=$(echo "$r2" | awk '{printf "%d", $1*1000}')
	else
		m2=999
	fi
	printf '%s\t%s\t%s\t%s\talive\n' "$fp" "$m1" "$m2" "$NOW" >> "$RES"
	echo "$id $m1 $m2 $rm" >> "$OUT"
	i=$((i+1))
done
# 归并：每 fp 只保最新一条（epoch 大者胜），>30 天条目清理；百级节点×~70B=KB 级
{ cat "$DB" 2>/dev/null; cat "$RES"; } | awk -F'\t' -v now="$NOW" '
	NF==5 && $4 >= now - 2592000 {
		if (!($1 in ep) || $4 >= ep[$1]) { ep[$1]=$4; line[$1]=$0 }
	}
	END { for (f in ep) print line[f] }
' > "$DB.tmp" && mv "$DB.tmp" "$DB"
rm -f "$RES"
echo "[pwmaster] probed alive=$i inherited=$inh -> $OUT"
