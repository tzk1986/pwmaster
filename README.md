# pwmaster — PassWall2 路由器端自动测速择优工具

运行在 OpenWrt/iStoreOS 路由器上的命令行 + LuCI Web 工具，围绕 [PassWall2](https://github.com/xiaorouji/openwrt-passwall) (sing-box) 做**自动测速 → 择优 → 回写 → 探活 → 失败自动回滚**闭环，并支持按站点绑定出口节点。

## 功能一览

| 能力 | 说明 |
|---|---|
| 自动测速榜单 | 批量探测节点延迟/可用率，生成榜单归档（`/etc/pwmaster/reports/`） |
| 自动组回写 | 榜单前 N 名写入 PassWall2 自动组（默认组名 `pwautog`），可选保留手动指定节点（追加组末，不接管） |
| 健康回滚 | 回写重启后探活失败 → 自动回滚上一快照 → 基线，并熔断停止后续自动动作 |
| 看护进程 | procd 常驻 watchd，60s 一轮：按页面配置的时间点触发探测、异常自愈 |
| 按站点绑出口 | 站点槽（域名→节点）：每轮实测节点对站点的可达性自动择优绑定；下拉指定节点则优先绑它 |
| CF IP 兜底 | 站点域名解析命中 Cloudflare 网段时，分流规则追加其**实际解析到的 CF IP**（每轮刷新），防 DoH/ECH+QUIC 嗅不到域名绕过分流；只写实解析 IP 而非全量 CF 网段，避免误伤其它 Cloudflare 站 |
| 热切换 | 利用 sing-box clash_api（M6 模板注入）换绑节点零瞬断；不可热切时自动回退重启链 |
| CF 状态探针 | 经 SOCKS 口探测可配域名是否被 Cloudflare 挑战（≥2 站命中判全局），当日短路后续探测、省图床流量；有日配额 |
| Bark 通知 | 冻结/回滚/看护拉起等事件推送（可自建服务器） |
| LuCI Web | 服务 → pwmaster：设置 / 状态 / 日志 / 快照（手动探测、立即应用站点绑定、一键回滚） |

## 环境要求

- OpenWrt / iStoreOS（开发验证于 GL-MT3000）
- 已部署 PassWall2，节点后端为 sing-box，`uci get passwall2.@global[0].node_socks_port` 可用（默认 1070）
- LuCI（可选，仅 Web 页面需要；无 LuCI 可纯命令行使用）
- 依赖：`uci` `lua`（含 luci.model.uci）`curl` `procd`

## 安装

```sh
# 将整个目录上传到路由器（如 /root/pwmaster），然后：
sh install.sh
```

或从本仓库 Release 下载 tar.gz 解压后安装。**国内网络访问 GitHub 不稳定**时，可改用 jsDelivr 镜像逐文件下载，或先在电脑上下载 Release 再传入路由器。

安装脚本是增量的：只添加自己的目录（`/usr/share/pwmaster`、`/etc/pwmaster`）、一条 cron、procd 服务与 LuCI 页面，**不改动 PassWall2 现有配置**（除非你在页面上启用自动接管）。

默认以**观察模式**运行（`dry_run=1`：只测速出榜，不修改任何配置）。确认榜单合理后，在页面取消勾选“观察模式”或：

```sh
uci set pwmaster.main.dry_run='0'; uci commit pwmaster
```

## 卸载

```sh
sh /usr/share/pwmaster/uninstall.sh
```

清除本工具添加的 cron/服务/LuCI 页面/目录（`/etc/pwmaster` 快照与归档保留，可手动删除）。

## 配置项（`/etc/config/pwmaster` → `main`）

| 键 | 默认 | 说明 |
|---|---|---|
| `enabled` | 1 | 总开关；关闭后自动链降频空转，手动按钮不受影响 |
| `keep_pinned` | 1 | 保留手动选定的节点（追加组末），取消 = 全自动接管 |
| `dry_run` | 1 | 观察模式：只测速出榜，不回写配置 |
| `auto_rollback` | 1 | 回写后探活失败自动回滚并熔断 |
| `top_n` | 30 | 自动组成员上限 |
| `probe_max` | 120 | 单轮探测节点上限 |
| `cf_cap` | 20 | CF 状态探针日配额（防图床流量限制） |
| `cf_hosts` | www.cloudflare.com one.one.one.one | CF 探针实际访问的域名（空格分隔，建议 ≥2 个；若关心特定图床站可改成其域名） |
| `decide_times` | 6:30 18:30 | 自动探测时间点（watchd 每分钟核对，改这里即可，无需动 crontab） |
| `force_apply` | 0 | 勾选 = 到点必回写并重启隧道，忽略连接数顺延 |
| `conn_max` | 25 | 需重启隧道时活跃 TCP 连接数超过此值则本轮顺延 |
| `site_restart` | 0 | 站点绑定变更：0 = 只回写随下次重启生效；1 = 立即重启（受顺延保护） |
| `site_cand` | 5 | 站点择优时每轮实测候选节点数 |
| `bark_key` / `bark_server` | 空 / https://api.day.app | Bark 推送；留空不通知 |

站点槽（`config site`）：`enabled` / `domains`（逗号分隔，自动覆盖子域）/ `node`（留空 = 自动择优）/ `cf_fallback`（默认 1）。

## 使用建议

- 新装先开观察模式跑几天，看“状态/日志”页确认榜单与回写逻辑符合预期再放开。
- 探测时间点建议放在低峰（如凌晨 2:00）并配合“强制生效”。
- 手动改完站点绑定想立即生效：到“快照”页点“立即应用站点绑定”（探活失败自动回滚）。
- 冻结是安全阀：回滚失败或异常会冻结自动链，页面可手动解冻。

## 免责声明

本工具会按配置修改本机 PassWall2 分流与节点组配置。请在备份好配置的前提下使用；作者不对因使用本工具造成的网络中断负责。
