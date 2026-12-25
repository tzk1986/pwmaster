-- pwmaster M6：向 passwall2 util_sing-box.lua 模板注入 clash_api 与 _selector 支持
-- 纯文本锚点替换（锚点不唯一/缺失则整体放弃），幂等；语法与回滚由 template.sh 负责
local T = "/usr/lib/lua/luci/passwall2/util_sing-box.lua"
local f = io.open(T)
if not f then print("no template") os.exit(1) end
local s = f:read("*a")
f:close()
if s:find("pwmaster%-m6", 1) then print("already patched") os.exit(0) end

local function rep(src, from, to)
	local i, j = src:find(from, 1, true)
	if not i then return nil end
	return src:sub(1, i - 1) .. to .. src:sub(j + 1)
end

-- ① experimental 注入 clash_api（loopback only；仅主 acl 实例：flag=acl_default）
-- 关键：passwall2 临时 socks 实例（site verify 用）同模板编译，无条件注入会抢 9097
-- bind 冲突 FATAL 秒死 → verify 全灭；条件注入后临时实例 experimental=nil，行为同旧版
-- cache_file 兜底随①注入：fakeip 关闭时模板不建 cache_file，热切选择无法持久化（重启回落 default）；
-- fakeip 开启时模板 L2204 整体覆盖 cache_file，其 enabled=true 同样自动持久化选择，两态兼容
-- 勿加 store_selected 字段：1.8.0 起废弃、本机 1.14.6 已移除（unknown field FATAL），cache_file 开启即自动持久化
local a1 = [[local experimental = nil]]
local r1 = rep(s, a1,
	[[local experimental = nil
	if flag == "acl_default" then experimental = { clash_api = { external_controller = "127.0.0.1:9097" }, cache_file = { enabled = true, path = "/tmp/singbox-pwmaster.db" } } end -- pwmaster-m6]])
if not r1 then print("anchor1 missing") os.exit(1) end

-- ② gen_selector_outbound 函数（仿 gen_urltest_outbound：成员 ut- 前缀复用、tag 去重）
local fn = [[
		function gen_selector_outbound(_node)	-- pwmaster-m6
			local sel_id = _node[".name"]
			local sel_tag = "selector-" .. sel_id
			for _, v in ipairs(outbounds) do
				if v.tag == sel_tag then
					return v, true
				end
			end
			local sel_nodes = _node.urltest_node
			local valid_nodes = {}
			local valid_node_tags = {}
			for i = 1, #(sel_nodes or {}) do
				local sel_node_id = sel_nodes[i]
				local sel_node_tag = "ut-" .. sel_node_id
				local outboundTag
				for _, outbound in ipairs(outbounds) do
					if string.sub(outbound.tag, 1, #sel_node_tag) == sel_node_tag then
						outboundTag = outbound.tag
						break
					end
				end
				if not outboundTag then
					outboundTag = gen_outbound_get_tag(flag, sel_node_id, sel_node_tag, { })
				end
				if outboundTag and not valid_node_tags[outboundTag] then
					valid_node_tags[outboundTag] = true
					valid_nodes[#valid_nodes + 1] = outboundTag
				end
			end
			if #valid_nodes == 0 then return nil end
			local outbound = {
				type = "selector",
				tag = sel_tag,
				outbounds = valid_nodes
			}
			if _node.selector_default then
				local want = "ut-" .. _node.selector_default
				for _, t in ipairs(valid_nodes) do
					if t == want or string.sub(t, 1, #want) == want then
						outbound.default = t
						break
					end
				end
			end
			return outbound
		end

]]
local a2 = [[function set_outbound_detour(node, outbound, outbounds_table)]]
local r2 = rep(r1, a2, fn .. a2)
if not r2 then print("anchor2 missing") os.exit(1) end

-- ③ 节点生成分支加 _selector（插在 _iface 分支前）
local a3 = [[elseif node.protocol == "_iface" then]]
local r3 = rep(r2, a3,
	[[elseif node.protocol == "_selector" then					-- pwmaster-m6
					outbound, exist = gen_selector_outbound(node)
					if exist then
						return outbound.tag
					end
				]] .. a3)
if not r3 then print("anchor3 missing") os.exit(1) end

local w = io.open(T, "w")
w:write(r3)
w:close()
print("patched")
