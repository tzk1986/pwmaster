#!/bin/sh
# pwmaster M4：按站点自动绑出口。用户在 pwmaster 配 site 槽（domains），
# 工具从当轮榜单里逐个候选节点实测"该站点经此节点是否可达"，绑最快的合格节点；
# 指定节点>粘性：槽里指定了节点就绑它（可达即换/保持）；未指定时现绑仍可达则不换。
# M6：绑定改经 selector 组（pwsel_<slot>），目标节点写 selector_default；
#   组已在运行 json 且目标在成员内时走 clash_api(127.0.0.1:9097) 热切换=零瞬断，
#   新建组/成员结构变更/API 不可用则回退原重启链（site_restart/conn_max 语义不变）。
# 重启链收尾若发现组选择被 cache 带回旧节点（盖过新 selector_default），自动再热切一轮修正。
# 对账：uci 已一致但 9097 运行态缺组/选择漂移（只回写未重启、cache 带回旧选）时也视同变更，
#   组在→纯热切修正零重启；组缺→落重启链（受 site_restart/顺延门槛约束，FORCE=2 必走）。
# 默认只回写不重启，随下次重启/订阅生效；site_restart=1 变更后走 conn_max 顺延+探活回滚链；
# PW_SITE_FORCE=2（Web"立即应用站点绑定"按钮）无视 site_restart 与顺延，必重启生效。
# M7：CF IP 兜底（根治 ECH/QUIC 绕开域名分流）。手机浏览器 DoH+ECH 时 sing-box 嗅不到
#   域名，domain 规则全盲 → 落 final 轮换组撞 CF 挑战节点。shunt 段 ip_list 与 domain_list
#   编译进同一条 route 规则（sing-box 字段间 OR），嗅不到域时按 ip_cidr 兜底命中绑定组。
#   M7.2：兜底只写"站点域名 DoH 实解析出、且属 Cloudflare 官方网段"的具体 IP
#   （v4 加 /32、v6 加 /128，每轮刷新去重排序），不再写全量官方网段——全量网段会把
#   其它同为 CF 托管的站一并拖进绑定节点（12-25 marco.pilipala9919.com 误伤实锤）。
#   DoH 全失败(无从判定)时保持已挂列表不清空（防抖动）；解析成功但无 CF IP=站点不在 CF，撤段；
#   多槽同 CF 只给首槽写（route 规则先到先得）；IP 串为换行分隔（上游按 \r\n 切分）；
#   route 规则内容变化（ip_list 增删/domain_list 变更/撤段）=结构性变更，热切(clash_api)
#   只能改组选择、无法让新规则进运行配置，故置 STRUCTCHG 禁热切短路、强制走重启链。
#   关某槽兜底：uci set pwmaster.<slot>.cf_fallback=0。
. /usr/share/passwall2/utils.sh
SP=/usr/share/pwmaster
. $SP/common.sh	# log / notify（共享实现）
# 状态机：仅 Web"立即应用"链（PW_SITE_FORCE=2）写 /tmp/pwmaster/siteapply.state，
# 格式 状态|说明|epoch，状态页据此显示进度条/结果
if [ "${PW_SITE_FORCE:-}" = 2 ]; then
	sa() { echo "$1|$2|$(date +%s)" > /tmp/pwmaster/siteapply.state; }
else
	sa() { :; }
fi
if [ "$(date +%Y)" -lt 2026 ]; then sa done "系统时间未同步，未执行"; exit 0; fi
[ -x /tmp/etc/passwall2/bin/sing-box ] || { sa done "sing-box 未在运行（看护会拉起），本轮跳过"; exit 0; }
if [ ! -s /tmp/pwmaster/probe.txt ]; then log "site: no ranking, skip"; sa done "无测速榜单，本轮跳过，可稍后重试"; exit 0; fi
CAND=$(uci -q get pwmaster.main.site_cand); CAND=${CAND:-5}
# CF 官方公布网段（https://www.cloudflare.com/ips-v4 / ips-v6，2026-12 实拉；官方更新频率低）
# 仅用于"域名解析结果是否属 CF"的过滤（防 DNS 污染把非 CF IP 写进兜底），不再整体写入 ip_list
CF4="173.245.48.0/20 103.21.244.0/22 103.22.200.0/22 103.31.4.0/22 141.101.64.0/18 108.162.192.0/18 190.93.240.0/20 188.114.96.0/20 197.234.240.0/22 198.41.128.0/17 162.158.0.0/15 104.16.0.0/13 104.24.0.0/14 172.64.0.0/13 131.0.72.0/22"
CF6="2400:cb00::/32 2606:4700::/32 2803:f800::/32 2405:b500::/32 2405:8100::/32 2a06:98c0::/29 2c0f:f248::/32"
SPort=$(uci -q get passwall2.@global[0].node_socks_port); SPort=${SPort:-1070}
# busybox awk 无位移内建，用整除比较网络号；d=2^(32-m)
cf4_hit() {
	for c in $CF4; do
		echo "$1 $c" | awk '{
			split($1,a,"."); split($2,b,"/"); m=b[2]+0
			ip=0; for(i=1;i<=4;i++) ip=ip*256+a[i]
			split(b[1],n,"."); bd=0; for(i=1;i<=4;i++) bd=bd*256+n[i]
			d=1; for(i=0;i<32-m;i++) d=d*2
			exit (int(ip/d)==int(bd/d)?0:1)
		}' && return 0
	done
	return 1
}
cf6_hit() {
	case "$(echo "$1" | tr 'A-F' 'a-f')" in
		2400:cb00:*|2606:4700:*|2803:f800:*|2405:b500:*|2405:8100:*|2a06:98c[0-7]*|2c0f:f248:*) return 0 ;;
	esac
	return 1
}
# cf_ips <域名列表(空格分隔)> → 输出各域名 DoH(A+AAAA) 解析结果中属 CF 官方网段的 IP，
#   v4 补 /32、v6 补 /128，去重排序、换行分隔。
#   返回 0=至少一个域名的 DoH 查询成功（输出可为空=站点不在 CF，应撤段）；
#   返回 2=全部查询失败（DoH 不可达），无从判定，调用方应保持现状。
cf_ips() {
	out=""; anyok=0
	for d in $1; do
		for t in A AAAA; do
			j=$(curl -m 8 -s -H 'accept: application/dns-json' -x "socks5h://127.0.0.1:$SPort" "https://1.1.1.1/dns-query?name=$d&type=$t" 2>/dev/null)
			[ -n "$j" ] || continue
			anyok=1
			for ip in $(echo "$j" | grep -o '"data":"[0-9][0-9a-fA-F.:]*"' | sed 's/.*:"//;s/"//'); do
				case "$ip" in
					*:*) cf6_hit "$ip" && out="$out $ip/128" ;;
					*)   cf4_hit "$ip" && out="$out $ip/32" ;;
				esac
			done
		done
	done
	[ "$anyok" = 1 ] || return 2
	printf '%s\n' $out | sed '/^$/d' | sort -u
}
# PW_SITE_FORCE=2 为 Web"立即应用站点绑定"按钮注入：等同 site_restart=1 但跳过顺延阈值
SRST=${PW_SITE_FORCE:-$(uci -q get pwmaster.main.site_restart)}; SRST=${SRST:-0}

# verify 节点id 域名：经该节点临时 socks 访问站点，有 HTTP 响应(非000)即算可达
verify() {
	f=pws_$1; p=$(get_new_port 48900 tcp,udp) || return 1
	NO_REC_PROCESS=1 /usr/share/passwall2/app.sh run_socks flag=$f node=$1 bind=127.0.0.1 socks_port=$p config_file=$f.json >/dev/null 2>&1
	sleep 2
	c=$(curl -m 8 -o /dev/null -s -A 'Mozilla/5.0' -x socks5h://127.0.0.1:$p -w '%{http_code}' "https://$2" 2>/dev/null)
	busybox pgrep -af "pws_${1}[._]" | grep -v site.sh | awk '{print $1}' | xargs -r kill -9
	rm -f /tmp/etc/passwall2/pws_${1}.*
	case "$c" in 000|"") return 1 ;; esac
	return 0
}

# group_live 槽 节点id：9097 实测运行态——组存在、目标在成员内、now 已指向目标才算已生效。
# 缺组/选择漂移返回 1（触发重建）；API 整体无响应返回 0（无从判定，按已生效跳过，防重启风暴）
group_live() {
	j=$(curl -m 4 -s "http://127.0.0.1:9097/proxies/selector-pwsel_$1")
	# API 整体不可达(9097 未监听/隧道没起)时 curl 空返回：无从判定，按已生效跳过——
	# 否则每轮都误判"运行态过期"→空重写+site_restart=1 下 decide 反复重启成风暴。
	# 隧道真缺组时 sing-box 会回错误 JSON(非空)，走下面 grep 不命中→return 1，仍能区分
	[ -z "$j" ] && return 0
	# 成员/now 的 tag 为 "ut-<id>:备注" 或(无备注时)恰 "ut-<id>"：用 [":] 锚定引号/冒号边界，
	# 既兼容无冒号形态、又防某节点 id 恰为另一更长 id 前缀时的误命中
	echo "$j" | grep -Eq "\"ut-$2[\":]" || return 1
	now=$(echo "$j" | grep -o '"now": *"[^"]*"' | sed 's/.*"ut-//;s/"$//')
	case "$now" in "$2"|"$2:"*) return 0 ;; esac
	return 1
}

order=$(awk '{print $1, $2+$3}' /tmp/pwmaster/probe.txt | sort -k2 -n | cut -d' ' -f1)
changed=0
SUM=""
FAIL=""
KEEP=""
HOTPENDING=""
CF_TAKEN=""	# 本轮由哪个槽持有 CF 兜底 IP（route 规则先到先得，只给首槽写）
STRUCTCHG=""	# route 规则结构性变化（ip_list 增删/domain_list 变更/撤段）：热切无法生效，必须走重启链
# 反向清理：站点槽已被删除的，撤掉其残留分流与出口组（支持 Web 页自由增删槽位）
for ps in $(uci show passwall2 2>/dev/null | sed -n "s/^passwall2\.\(pwsite_[^.]*\)=.*/\1/p" | tr -d "'"); do
	slot=${ps#pwsite_}
	uci -q get pwmaster.$slot >/dev/null && continue
	uci -q delete passwall2.rulenode.$ps
	uci -q delete passwall2.$ps
	uci -q delete passwall2.pwsel_$slot
	changed=1; STRUCTCHG=1
	log "site $slot: section removed, shunt cleaned"
done
for slot in $(uci show pwmaster 2>/dev/null | tr -d "'" | sed -n 's/^pwmaster\.\([^.= ]*\)=site$/\1/p'); do
	ps=pwsite_$slot
	selp=pwsel_$slot
	en=$(uci -q get pwmaster.$slot.enabled)
	doms=$(uci -q get pwmaster.$slot.domains)
	if [ "$en" != "1" ] || [ -z "$doms" ]; then
		# 关闭/清空：撤销本站点留下的分流与出口组（只删自己的 pwsite_*/pwsel_*）
		uci -q get passwall2.$ps >/dev/null || { uci -q delete passwall2.$selp; continue; }
		uci -q delete passwall2.rulenode.$ps
		uci -q delete passwall2.$ps
		uci -q delete passwall2.$selp
		changed=1; STRUCTCHG=1
		log "site $slot: disabled, shunt removed"
		continue
	fi
	dl=$(echo "$doms" | tr ',;' '\n\n' | sed 's/^[.[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' | sed 's/^/domain:/')
	dl=$(printf '%s' "$dl")
	firstdom=$(echo "$doms" | tr ',;' '\n\n' | sed 's/^[.[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' | head -1)
	[ -n "$firstdom" ] || continue
	# 现绑：rulenode 指组则看组的 selector_default（旧版直绑节点 ID 也兼容显示/迁移）
	selcur=$(uci -q get passwall2.rulenode.$ps)
	cur=$selcur
	[ "$selcur" = "$selp" ] && cur=$(uci -q get passwall2.$selp.selector_default)
	fixed=$(uci -q get pwmaster.$slot.node)
	# 订阅洗牌防护：指定 ID 节段已死时，按绑定时登记的 node_name 在当轮榜单
	# 找同名节点（榜单序=综合最优先）迁移过去；订阅重导入会让所有旧 ID 悬空（12-25 实锤）
	if [ -n "$fixed" ] && ! uci -q get passwall2.$fixed.type >/dev/null; then
		pn=$(uci -q get pwmaster.$slot.node_name)
		if [ -n "$pn" ]; then
			for c in $order; do
				cn2=$(uci -q get passwall2.$c.remarks 2>/dev/null | sed 's/^[0-9][0-9]*@[0-9]*ms-//;s/^[0-9][0-9]*@hold-//')
				[ "$cn2" = "$pn" ] && { log "site $slot: pinned $fixed churned, migrate by name to $c ($pn)"; fixed=$c; uci -q set pwmaster.$slot.node=$c; uci -q commit pwmaster; break; }
			done
		fi
	fi
	# M7.2：CF IP 兜底计算提前到选路前——兜底列表刷新不应受"本轮是否找到可达节点"牵制，
	# 否则站点被 CF 封锁期间（正是最需纠错时）误伤的全量网段永远撤不掉（12-25 marco 教训）
	cfsw=$(uci -q get pwmaster.$slot.cf_fallback); cfsw=${cfsw:-1}
	ipl_cur=$(uci -q get passwall2.$ps.ip_list)
	old_dl=$(uci -q get passwall2.$ps.domain_list)
	want_cf=""
	if [ -z "$CF_TAKEN" ] && [ "$cfsw" = 1 ]; then
		domlist=$(echo "$doms" | tr ',;' '\n\n' | sed 's/^[.[:space:]]*//;s/[[:space:]]*$//' | grep -v '^$' | tr '\n' ' ')
		want_cf=$(cf_ips "$domlist"); rcf=$?
		if [ "$rcf" = 2 ] && [ -n "$ipl_cur" ]; then
			want_cf="$ipl_cur"; CF_TAKEN=$slot	# DoH 无从判定：保持已挂 IP，不清空（防抖动引发重启churn）
		elif [ -n "$want_cf" ]; then
			CF_TAKEN=$slot
		fi
	fi
	target=""
	if [ -n "$fixed" ] && verify "$fixed" "$firstdom"; then
		target=$fixed	# 用户指定节点最高优先（改绑即换，可达就绑它）
	elif [ -n "$cur" ] && [ -z "$fixed" ] && verify "$cur" "$firstdom"; then
		target="$cur"	# 未指定才谈粘性：自动择优的现绑仍可达就不换
	else
		[ -n "$fixed" ] && log "site $slot: pinned node $fixed not reachable, fall back to auto"
		n=0
		for id in $order; do
			[ $n -ge $CAND ] && break
			n=$((n+1))
			[ "$id" = "$cur" ] && continue
			[ "$id" = "$fixed" ] && continue
			if verify "$id" "$firstdom"; then target=$id; break; fi
		done
	fi
	if [ -z "$target" ]; then
		[ -z "$cur" ] && log "site $slot($firstdom): no reachable candidate, untouched" || log "site $slot($firstdom): rebind failed, keep old $cur"
		FAIL="$FAIL $slot"
		old=${cur:-无绑}
		onm=$(uci -q get passwall2.$old.remarks 2>/dev/null); [ -n "$onm" ] || onm=$old
		KEEP="$KEEP $slot→$onm"
		# M7.2：绑定失败也照常刷新 CF 兜底列表——误伤面纠错不能等站点恢复
		if [ "$ipl_cur" != "$want_cf" ] && uci -q get passwall2.$ps >/dev/null; then
			if [ -n "$want_cf" ]; then uci -q set passwall2.$ps.ip_list="$want_cf"
			else uci -q delete passwall2.$ps.ip_list >/dev/null 2>&1; fi
			changed=1; STRUCTCHG=1
			log "site $slot: cf fallback refreshed despite site unreachable"
		fi
		continue
	fi
	# 指定节点绑定成功→登记剥前缀备注名，供下次订阅洗牌后按名迁移；立即 commit pwmaster
	# 防残留 delta 点亮 LuCI"未保存配置"角标（M5.3 教训）
	if [ -n "$fixed" ] && [ "$target" = "$fixed" ]; then
		fname=$(uci -q get passwall2.$fixed.remarks 2>/dev/null | sed 's/^[0-9][0-9]*@[0-9]*ms-//;s/^[0-9][0-9]*@hold-//')
		[ -n "$fname" ] && [ "$(uci -q get pwmaster.$slot.node_name)" != "$fname" ] && \
			{ uci -q set pwmaster.$slot.node_name="$fname"; uci -q commit pwmaster; log "site $slot: node_name=$fname recorded"; }
	fi
	# 组会员=榜单全部+指定+现绑+目标（去重保序），保证 API 可切集合覆盖后续候选
	members=$(echo "$order $fixed $cur $target" | tr ' ' '\n' | awk 'NF && !seen[$0]++' | tr '\n' ' ' | sed 's/ $//')
	[ "$old_dl" != "$dl" ] && STRUCTCHG=1
	[ "$ipl_cur" != "$want_cf" ] && STRUCTCHG=1
	same=1
	[ "$selcur" = "$selp" ] || same=0
	[ "$(uci -q get passwall2.$selp.selector_default)" = "$target" ] || same=0
	[ "$(uci -q get passwall2.$selp.urltest_node)" = "$members" ] || same=0
	[ "$old_dl" = "$dl" ] || same=0
	[ "$ipl_cur" = "$want_cf" ] || same=0
	# 运行态对账：uci 一致≠已生效——订阅洗牌后仅回写未重启、或 cache 把选择带回旧节点时，
	# 运行配置缺组/now≠目标；若照常跳过，"立即应用"永远判"无变更"再也不会激活它（12-25 实锤）
	if [ "$same" = 1 ] && ! group_live "$slot" "$target"; then
		log "site $slot: uci same but running group stale, force reapply"
		same=0
	fi
	[ "$same" = 1 ] && continue
	uci -q set passwall2.$ps=shunt_rules
	uci set passwall2.$ps.remarks="pwmaster-$slot"
	uci set passwall2.$ps.network='tcp,udp'
	# passwall2 模型：规则段靠 group= 挂进 shunt_group 指定的组才参与编译；
	# 出口按段名查 rulenode.<段名>。组名取当前生效值（首个词），勿改 shunt_group 本身
	grp=$(uci -q get passwall2.rulenode.shunt_group); grp=${grp%% *}
	uci set passwall2.$ps.group="${grp:-CN}"
	uci set passwall2.$ps.domain_list="$dl"
	# M7：ip_list 与 domain_list 编译进同一条 route 规则（字段间 OR）：ECH 嗅不到域名时按 CF 实解析 IP 兜底
	if [ -n "$want_cf" ]; then uci set passwall2.$ps.ip_list="$want_cf"
	else uci -q delete passwall2.$ps.ip_list >/dev/null 2>&1; fi
	# M6：出口经 selector 组间接（rulenode 固定指组名，换绑=改 selector_default）
	uci -q get passwall2.$selp >/dev/null || uci -q set passwall2.$selp=nodes
	uci set passwall2.$selp.type='sing-box'
	uci set passwall2.$selp.protocol='_selector'
	uci set passwall2.$selp.remarks="pwmaster-${slot}出口组"
	uci set passwall2.$selp.enabled='1'
	uci -q delete passwall2.$selp.urltest_node
	for m in $members; do uci add_list passwall2.$selp.urltest_node="$m"; done
	uci set passwall2.$selp.selector_default="$target"
	uci set passwall2.rulenode.$ps="$selp"
	nm=$(uci -q get passwall2.$target.remarks); nm=${nm:-$target}
	log "site $slot($firstdom): bind -> $nm [$target] via $selp"
	SUM="$SUM $slot→$nm"
	HOTPENDING="$HOTPENDING $slot:$target"
	changed=1
done

# hottry：本轮变更槽若均"组在运行(9097 能查到)且目标在其成员内"且 API 切换后 selected 一致 → 0=可热切
# 注意：selector 成员真实 tag 常带备注后缀(ut-<id>:备注)，PUT/比对必须用完整 tag，短名会 400
hottry() {
	local hp hslot hid px ft code now
	[ -n "$HOTPENDING" ] || return 1
	for hp in $HOTPENDING; do
		hslot=${hp%%:*}; hid=${hp#*:}
		px="http://127.0.0.1:9097/proxies/selector-pwsel_$hslot"
		ft=$(curl -m 3 -s "$px" | grep -o "ut-$hid[^,\"]*" | head -1)
		[ -n "$ft" ] || return 1
		# 防前缀误命中：若 hid 恰是某更长 id 的前缀，grep 会先抓到那个错 tag→切错节点。
		# 要求 ft 恰为 "ut-<hid>" 或 "ut-<hid>:..."，否则判不可热切(退回重启链,保守安全)
		case "$ft" in "ut-$hid:"*|"ut-$hid") ;; *) return 1 ;; esac
		code=$(curl -m 5 -s -o /dev/null -w '%{http_code}' -X PUT -d "{\"name\":\"$ft\"}" "$px")
		now=$(curl -m 4 -s "$px" | grep -o '"now": *"[^"]*"' | sed 's/.*"now": *"//;s/"$//')
		[ "$code" = 204 ] && [ "$now" = "$ft" ] || return 1
	done
	return 0
}

if [ "$changed" = 1 ]; then
	if ! uci commit passwall2; then
		log "site: commit fail"
		sa done "配置写入失败(uci commit)，未生效"
		exit 1
	fi
	log "site: shunt config updated"
	# M6：热切换不触隧道无中断风险，优先于 site_restart 判定尝试。
	# M7：但 clash_api 只能改组选择，route 规则内容（ip_list/domain_list/撤段）不进
	# 运行配置——有结构性变化时禁止热切短路，必须走重启链才真正生效
	if [ -z "$STRUCTCHG" ] && hottry; then
		log "site: hot-swapped via clash_api (no restart)"
		sa done "已热切换生效：${SUM:-站点分流已更新}（无隧道中断）"
		exit 0
	fi
	log "site: hot-swap not applicable (new group/members/API), restart chain per config"
	if [ "$SRST" = 1 ] || [ "$SRST" = 2 ]; then
		if [ "$SRST" = 1 ]; then
			# 自动链：受顺延阈值保护；手动按钮(2)=用户明确要求立即生效，不设闸
			cm=$(uci -q get pwmaster.main.conn_max); cm=${cm:-25}
			cn=$(netstat -tn 2>/dev/null | grep -c ESTABLISHED)
			if [ "$cn" -gt "$cm" ]; then
				log "site: defer restart ($cn conns > $cm)"
				sa done "活跃连接 $cn 超阈值 $cm，本轮顺延未重启"
				exit 0
			fi
		fi
		sa running "绑定已写入，正在重启隧道…"
		sh $SP/snapshot.sh save pre-site >/dev/null || { log "site: snapshot fail, no restart"; sa done "快照失败，未重启隧道（绑定随下次重启/订阅生效）"; exit 1; }
		sh $SP/restart.sh
		rrc=$?
		hc=000
		# M9-B0：rc=2 实例根本没起=新配置被 check 拒，直接回滚不探活；实例活着
		# 则改循环探活（6×8s，通了即断）——旧版 sleep 6 单发 10s 对建流慢必误判
		if [ "$rrc" != 2 ]; then
			i=0
			while [ $i -lt 6 ]; do
				hc=$(curl -m 8 -s -o /dev/null -w '%{http_code}' -x socks5h://127.0.0.1:1070 https://www.gstatic.com/generate_204)
				[ "$hc" = 204 ] || [ "$hc" = 200 ] && break
				i=$((i+1)); sleep 8
			done
		else
			log "site: config rejected (instance not started), skip health"
		fi
		if [ "$hc" != 204 ] && [ "$hc" != 200 ]; then
			log "site: health $hc after restart (rc=$rrc), rollback"
			sh $SP/snapshot.sh restore pre-site >/dev/null
			sh $SP/restart.sh
			sa done "隧道重启后探活失败，已回滚原配置"
			exit 1
		fi
		# 重启后核实组选择：cache_file 持久化会把选择带回旧节点、盖过新写的 selector_default（19:43 实锤）。
		# 此时组成员已随重启刷新，直接复用 hottry 再走一轮 API 热切修正=零再重启；修正仍失败才维持现绑报告
		drift=""
		for hp in $HOTPENDING; do
			hslot=${hp%%:*}; hid=${hp#*:}
			now=$(curl -m 4 -s "http://127.0.0.1:9097/proxies/selector-pwsel_$hslot" | grep -o '"now": *"[^"]*"' | sed 's/.*ut-//;s/:.*//;s/"$//')
			[ -n "$now" ] && [ "$now" != "$hid" ] && { log "site $hslot: after restart selected=$now != target=$hid, hot-fix via clash_api"; drift=1; }
		done
		if [ -n "$drift" ]; then
			if hottry; then
				log "site: post-restart selection hot-fixed (no extra restart)"
			else
				sa done "隧道已重启但组内选择被缓存带回旧节点，API热切修正失败，维持现绑"
				exit 0
			fi
		fi
		sa done "已生效：$SUM（隧道已重启）"
	else
		sa done "绑定已写入，随下次隧道重启/订阅生效（未开自动重启）"
	fi
elif [ -n "$FAIL" ]; then
	sa done "候选不可达，维持原绑：$KEEP"
else
	sa done "无变更：现绑定已与页面指定一致，无需切换，未动隧道"
fi
exit 0
