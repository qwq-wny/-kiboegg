-- kibo.egg.panel v0.16.2
-- 奇波蛋全范围显示 · 按 V 触发版（低干扰扫描：分批小、延迟启动、默认不查活跃状态）
--
-- 平时：不扫描、不绘制、不占用屏幕（与玩游戏本身完全一样）。
-- 按 V：立刻做一次全图快照扫描 → 列出最近的蛋 → 显示 pulse_sec 秒后自动收起。
-- 显示期间屏幕标记和列表距离会按当前镜头位置实时更新（不重新扫描）。
--
-- 扫描内核沿用 0.4.0：MapService.GetObjectsIdByTypeFromRebornPos + TDPetEggTable。

local mod = { manages_status = true }

local GOLD = 'FFD34D'
local ROW_H = 24
local HEADER_H = 30
local PAD = 12
local PANEL_W = 440
local INFO_W = 128
local SCREEN_MARGIN = 56

local g, ctx, world
local root, panel, panelRect, panelImage, headerText, rows, markerPool, font, bgSprite
local built_scale = nil
local render
local layout_panel
local objectClass, cameraClass, textClass, imageClass, colorClass, vec2Class, screenClass
local mapService, sceneId, list, cursor, found, shown, markers
local total_eggs
local filter_note = ''
local all_ids, scan_types
local dropped, raw_count
local typeCache = {}
local uiFailed, lastError = false, nil
local phase = 'idle' -- idle | pending | scan | show
local pending_timer = 0
local show_timer = 0
local drawElapsed, cfgElapsed, renderElapsed = 0, 0, 0
local cfg = { max_rows = 6, max_range = 0, shiny_only = false, sort = 'distance',
  scale = 1, bg_alpha = 0.62, marker_limit = 6, show_markers = true,
  panel_x = 24, panel_y = 120, anchor = 'top_right', pulse_sec = 5, always_on = false,
  scan_vk = 86, scan_ctrl = false, scan_alt = false, scan_shift = false,
  scan_batch = 8, scan_delay = 0.3, active_check = true, hide_unknown = false,
  rare_first = true, normal_fill = 5, rare_min = 4, rare_list = { '光滑', '闪耀' },
  object_type = 31, strict_mapid = false, active_mode = 'scene_id' }

local function call(o, n, s, ...)
  if not o then error('Missing object for ' .. n) end
  return g.invoke(o, n, s or {}, ...)
end

local function maybe(o, n, s, ...)
  if not o then return nil end
  local ok, v = pcall(g.invoke, o, n, s or {}, ...)
  if ok then return v end
end

local function field(o, n)
  if not o then return nil end
  local ok, v = pcall(g.get, o, n)
  if ok then return v end
end

local function vec(v)
  local x, y, z = field(v, 'x'), field(v, 'y'), field(v, 'z')
  if type(x) == 'number' and type(y) == 'number' and type(z) == 'number' then
    return { x = x, y = y, z = z }
  end
end

local function v2(x, y)
  return g.new(vec2Class, { 'System.Single', 'System.Single' }, x, y)
end

local function rgb(r, gg, b, a)
  return g.new(colorClass, { 'System.Single', 'System.Single', 'System.Single',
    'System.Single' }, r, gg, b, a or 1)
end

local function set_text(obj, text)
  if not obj then return end
  pcall(g.invoke, obj, 'set_text', { 'System.String' }, text)
end

local function set_active(obj, on)
  if not obj then return end
  pcall(g.invoke, obj, 'SetActive', { 'System.Boolean' }, on and true or false)
end

local function str_width(s)
  local ok, w = pcall(function()
    local n = 0
    for _, c in utf8.codes(s) do
      n = n + (c < 128 and 1 or 2)
    end
    return n
  end)
  if ok and type(w) == 'number' then return w end
  return #s
end

local function trunc(s, maxw)
  s = tostring(s)
  if str_width(s) <= maxw then return s end
  local ok, out = pcall(function()
    local w, acc = 0, {}
    for _, c in utf8.codes(s) do
      local cw = c < 128 and 1 or 2
      if w + cw > maxw - 1 then
        acc[#acc + 1] = '…'
        break
      end
      w = w + cw
      acc[#acc + 1] = utf8.char(c)
    end
    return table.concat(acc)
  end)
  if ok and type(out) == 'string' then return out end
  return s:sub(1, maxw)
end

local ARROWS = { '→', '↗', '↑', '↖', '←', '↙', '↓', '↘' }
local function arrow_of(dx, dy)
  if dx == 0 and dy == 0 then return '·' end
  local ang = math.deg(math.atan(dy, dx))
  local idx = math.floor(((ang + 22.5) % 360) / 45) + 1
  return ARROWS[idx] or '·'
end

local function num(key, default, lo, hi)
  local v = tonumber(ctx.setting(key, default))
  if not v or v ~= v then v = default end
  return math.max(lo, math.min(hi, v))
end

local function load_cfg()
  cfg.max_rows = math.floor(num('max_rows', 10, 1, 20))
  cfg.max_range = math.floor(num('max_range', 0, 0, 20000))
  cfg.marker_limit = math.floor(num('marker_limit', 6, 0, 40))
  cfg.panel_x = math.floor(num('panel_x', 24, 0, 4000))
  cfg.panel_y = math.floor(num('panel_y', 120, 0, 3000))
  cfg.pulse_sec = num('pulse_sec', 5, 2, 60)
  cfg.scale = num('scale', 1, 0.7, 2.2)
  cfg.bg_alpha = num('bg_alpha', 0.62, 0, 1)
  cfg.shiny_only = ctx.setting('shiny_only', false) == true
  cfg.show_markers = ctx.setting('show_markers', true) == true
  cfg.always_on = ctx.setting('always_on', false) == true
  cfg.sort = tostring(ctx.setting('sort', 'distance'))
  local anchor = tostring(ctx.setting('anchor', 'top_right'))
  if anchor ~= 'top_left' and anchor ~= 'top_right'
    and anchor ~= 'bottom_left' and anchor ~= 'bottom_right' then
    anchor = 'top_right'
  end
  cfg.anchor = anchor
  cfg.scan_vk = math.floor(num('scan_key_vk', 86, 1, 255))
  cfg.scan_ctrl = ctx.setting('scan_key_ctrl', false) == true
  cfg.scan_alt = ctx.setting('scan_key_alt', false) == true
  cfg.scan_shift = ctx.setting('scan_key_shift', false) == true
  -- 低干扰参数：默认每帧只读 8 条、按键后延迟 0.3 秒再读；活跃状态过滤默认开启（排除已拾取的蛋）
  cfg.scan_batch = math.floor(num('scan_batch', 8, 1, 50))
  cfg.scan_delay = num('scan_delay', 0.3, 0, 3)
  local mode = tostring(ctx.setting('active_mode', 'scene_id'))
  if mode ~= 'off' and mode ~= 'scene_id' and mode ~= 'id_scene' then
    mode = 'scene_id'
  end
  -- 兼容旧配置：active_check=true 等价于 scene_id
  if ctx.setting('active_check', false) == true and mode == 'off' then
    mode = 'scene_id'
  end
  cfg.active_mode = mode
  cfg.active_check = (mode ~= 'off')
  cfg.hide_unknown = ctx.setting('hide_unknown', false) == true
  cfg.rare_first = ctx.setting('rare_first', true) == true
  cfg.normal_fill = math.floor(num('normal_fill', 5, 0, 20))
  cfg.rare_min = math.floor(num('rare_min', 4, 0, 10))
  cfg.object_type = math.floor(num('object_type', 31, 1, 200))
  cfg.strict_mapid = ctx.setting('strict_mapid', false) == true
  cfg.rare_list = {}
  local words = tostring(ctx.setting('rare_words', '光滑,闪耀'))
  for w in words:gmatch('[^,，%s]+') do
    if w ~= '' then cfg.rare_list[#cfg.rare_list + 1] = w end
  end
end

-- ---------- UI 构建 ----------

local function make_bg_sprite()
  local ok, sprite = pcall(function()
    local texClass = g.find('UnityEngine', 'Texture2D')
    local spriteClass = g.find('UnityEngine', 'Sprite')
    local rectClass = g.find('UnityEngine', 'Rect')
    assert(texClass and spriteClass and rectClass, 'sprite types unavailable')
    local tex = g.new(texClass, { 'System.Int32', 'System.Int32' }, 4, 4)
    local white = rgb(1, 1, 1, 1)
    for x = 0, 3 do
      for y = 0, 3 do
        pcall(g.invoke, tex, 'SetPixel', { 'System.Int32', 'System.Int32',
          'UnityEngine.Color' }, x, y, white)
      end
    end
    pcall(g.invoke, tex, 'Apply', {})
    local rect = g.new(rectClass, { 'System.Single', 'System.Single',
      'System.Single', 'System.Single' }, 0, 0, 4, 4)
    return g.invoke(spriteClass, 'Create', { 'UnityEngine.Texture2D', 'UnityEngine.Rect',
      'UnityEngine.Vector2' }, tex, rect, v2(0.5, 0.5))
  end)
  if ok then return sprite end
  return nil
end

local function add_shadow(text, size)
  pcall(function()
    local shadowClass = g.find('UnityEngine.UI', 'Shadow')
    assert(shadowClass, 'Shadow unavailable')
    local shadow = call(text, 'AddComponent', { 'System.Type' }, g.reflection_type(shadowClass))
    call(shadow, 'set_effectColor', { 'UnityEngine.Color' }, rgb(0, 0, 0, 0.85))
    call(shadow, 'set_effectDistance', { 'UnityEngine.Vector2' }, v2(size, -size))
  end)
end

local function create_label(name, size, align, color)
  local obj = g.new(g.find('UnityEngine', 'GameObject'), { 'System.String' }, name)
  local text = call(obj, 'AddComponent', { 'System.Type' }, g.reflection_type(textClass))
  call(text, 'set_font', { 'UnityEngine.Font' }, font)
  call(text, 'set_fontSize', { 'System.Int32' }, size)
  call(text, 'set_alignment', { 'UnityEngine.TextAnchor' }, align or 0)
  call(text, 'set_raycastTarget', { 'System.Boolean' }, false)
  call(text, 'set_supportRichText', { 'System.Boolean' }, true)
  pcall(g.invoke, text, 'set_horizontalOverflow', { 'UnityEngine.HorizontalWrapMode' }, 1)
  pcall(g.invoke, text, 'set_verticalOverflow', { 'UnityEngine.VerticalWrapMode' }, 1)
  if color then call(text, 'set_color', { 'UnityEngine.Color' }, color) end
  local rect = call(text, 'get_rectTransform', {})
  call(rect, 'set_anchorMin', { 'UnityEngine.Vector2' }, v2(0, 1))
  call(rect, 'set_anchorMax', { 'UnityEngine.Vector2' }, v2(0, 1))
  call(rect, 'set_pivot', { 'UnityEngine.Vector2' }, v2(0, 1))
  add_shadow(text, 1)
  return { obj = obj, text = text, rect = rect }
end

local function setup_ui()
  local goClass = g.find('UnityEngine', 'GameObject')
  objectClass = g.find('UnityEngine', 'Object')
  local canvasClass = g.find('UnityEngine', 'Canvas')
  textClass = g.find('UnityEngine.UI', 'Text')
  imageClass = g.find('UnityEngine.UI', 'Image')
  local fontClass = g.find('UnityEngine', 'Font')
  local resources = g.find('UnityEngine', 'Resources')
  vec2Class = g.find('UnityEngine', 'Vector2')
  colorClass = g.find('UnityEngine', 'Color')
  screenClass = g.find('UnityEngine', 'Screen')
  assert(goClass and canvasClass and textClass and fontClass and resources
    and vec2Class and colorClass, 'Unity UI types unavailable')

  font = nil
  for _, name in ipairs({ 'Microsoft YaHei', 'SimHei', 'Microsoft JhengHei' }) do
    font = font or maybe(fontClass, 'CreateDynamicFontFromOSFont',
      { 'System.String', 'System.Int32' }, name, 22)
  end
  if not font then
    for _, name in ipairs({ 'LegacyRuntime.ttf', 'Arial.ttf' }) do
      font = maybe(resources, 'GetBuiltinResource', { 'System.Type', 'System.String' },
        g.reflection_type(fontClass), name)
      if font then break end
    end
  end
  assert(font, 'No UI font available')

  root = g.new(goClass, { 'System.String' }, 'AzurLua_KiboEggPanel')
  local canvas = call(root, 'AddComponent', { 'System.Type' }, g.reflection_type(canvasClass))
  call(canvas, 'set_renderMode', { 'UnityEngine.RenderMode' }, 0)
  call(canvas, 'set_sortingOrder', { 'System.Int32' }, 30000)
  call(canvas, 'set_overrideSorting', { 'System.Boolean' }, true)

  panel = g.new(goClass, { 'System.String' }, 'Panel')
  call(call(panel, 'get_transform', {}), 'SetParent', { 'UnityEngine.Transform',
    'System.Boolean' }, call(root, 'get_transform', {}), false)
  pcall(function()
    if imageClass then
      panelImage = call(panel, 'AddComponent', { 'System.Type' }, g.reflection_type(imageClass))
    end
  end)
  pcall(call, panel, 'AddComponent', { 'System.Type' },
    g.reflection_type(g.find('UnityEngine', 'RectTransform')))
  panelRect = call(panel, 'get_transform', {})
  call(panelRect, 'set_anchorMin', { 'UnityEngine.Vector2' }, v2(0, 1))
  call(panelRect, 'set_anchorMax', { 'UnityEngine.Vector2' }, v2(0, 1))
  call(panelRect, 'set_pivot', { 'UnityEngine.Vector2' }, v2(0, 1))
  call(panelRect, 'set_anchoredPosition', { 'UnityEngine.Vector2' }, v2(cfg.panel_x, -cfg.panel_y))
  call(panelRect, 'set_sizeDelta', { 'UnityEngine.Vector2' }, v2(PANEL_W, HEADER_H))

  bgSprite = make_bg_sprite()
  if panelImage then
    pcall(function()
      if bgSprite then
        call(panelImage, 'set_sprite', { 'UnityEngine.Sprite' }, bgSprite)
        call(panelImage, 'set_color', { 'UnityEngine.Color' }, rgb(0.04, 0.05, 0.07, cfg.bg_alpha))
      else
        call(panelImage, 'set_color', { 'UnityEngine.Color' }, rgb(0, 0, 0, 0))
      end
      call(panelImage, 'set_raycastTarget', { 'System.Boolean' }, false)
    end)
  end

  headerText = create_label('EggHeader', math.floor(17 * cfg.scale), 0, rgb(1, 0.85, 0.35, 1))
  call(call(headerText.obj, 'get_transform', {}), 'SetParent',
    { 'UnityEngine.Transform', 'System.Boolean' }, call(panel, 'get_transform', {}), false)
  call(headerText.rect, 'set_anchoredPosition', { 'UnityEngine.Vector2' }, v2(PAD, -6))
  call(headerText.rect, 'set_sizeDelta', { 'UnityEngine.Vector2' },
    v2(PANEL_W - PAD * 2, HEADER_H - 6))

  rows = {}
  markerPool = {}
  built_scale = cfg.scale
  set_text(headerText.text, '奇波蛋')
  layout_panel(0)
  set_active(root, false)
end

local function ensure_row(i)
  local row = rows[i]
  if row then return row end
  local size = math.floor(16 * cfg.scale)
  local nameLabel = create_label('EggRow' .. i .. 'Name', size, 0, rgb(0.94, 0.96, 1, 1))
  local infoLabel = create_label('EggRow' .. i .. 'Info', size, 2, rgb(0.72, 0.80, 0.88, 1))
  local panelTransform = call(panel, 'get_transform', {})
  call(call(nameLabel.obj, 'get_transform', {}), 'SetParent',
    { 'UnityEngine.Transform', 'System.Boolean' }, panelTransform, false)
  call(call(infoLabel.obj, 'get_transform', {}), 'SetParent',
    { 'UnityEngine.Transform', 'System.Boolean' }, panelTransform, false)
  local y = -(HEADER_H + (i - 1) * ROW_H * cfg.scale)
  local nameW = PANEL_W - PAD * 2 - INFO_W
  call(nameLabel.rect, 'set_anchoredPosition', { 'UnityEngine.Vector2' }, v2(PAD, y))
  call(nameLabel.rect, 'set_sizeDelta', { 'UnityEngine.Vector2' }, v2(nameW, ROW_H * cfg.scale))
  call(infoLabel.rect, 'set_anchoredPosition', { 'UnityEngine.Vector2' }, v2(PAD + nameW, y))
  call(infoLabel.rect, 'set_sizeDelta', { 'UnityEngine.Vector2' },
    v2(INFO_W, ROW_H * cfg.scale))
  row = { name = nameLabel, info = infoLabel }
  rows[i] = row
  return row
end

-- 面板四角定位：返回 anchor、pivot、偏移方向
local function anchor_values(mode)
  if mode == 'top_left' then return 0, 1, 0, 1, 1, -1 end
  if mode == 'bottom_left' then return 0, 0, 0, 0, 1, 1 end
  if mode == 'bottom_right' then return 1, 0, 1, 0, -1, 1 end
  return 1, 1, 1, 1, -1, -1 -- top_right（默认，避开左侧小地图和任务栏）
end

layout_panel = function(line_count)
  if not panel or not panelRect then return end
  local h = HEADER_H + line_count * ROW_H * cfg.scale + PAD * 0.6
  local ax, ay, px, py, sx, sy = anchor_values(cfg.anchor)
  pcall(function()
    call(panelRect, 'set_anchorMin', { 'UnityEngine.Vector2' }, v2(ax, ay))
    call(panelRect, 'set_anchorMax', { 'UnityEngine.Vector2' }, v2(ax, ay))
    call(panelRect, 'set_pivot', { 'UnityEngine.Vector2' }, v2(px, py))
    call(panelRect, 'set_anchoredPosition', { 'UnityEngine.Vector2' },
      v2(sx * cfg.panel_x, sy * cfg.panel_y))
    call(panelRect, 'set_sizeDelta', { 'UnityEngine.Vector2' }, v2(PANEL_W, h))
  end)
end

local function cleanup()
  if root and objectClass then
    pcall(g.invoke, objectClass, 'Destroy', { 'UnityEngine.Object' }, root)
  end
  root, panel, panelRect, panelImage = nil, nil, nil, nil
  headerText = nil
  rows, markerPool = {}, {}
  bgSprite = nil
  built_scale = nil
end

-- ---------- 扫描（沿用 0.4.0 内核） ----------

local function egg_type(spawner)
  -- 手工摆放的固定蛋没有 spawner（nil）：直接给占位，绝不能拿 nil 当表键
  if spawner == nil then
    return { name = '固定奇波蛋', status = 'no-spawner', mapped = false, spawner = nil }
  end
  if typeCache[spawner] then return typeCache[spawner] end
  -- 名字优先级：蛋表名字（= 拾取/背包里看到的名字）→ spawner 表名字（丰壤这类只在 spawner 表）
  -- rare 字段实测：2=基础种蛋，3=普通元素/物种蛋，4=稀有（光滑/恒光系列）
  local result = { name = '奇波蛋·未知', status = 'unresolved', mapped = false, spawner = spawner }
  local ok, err = pcall(function()
    local spawners = g.find('Azur.Gameplay.Table', 'TDWorldSpawnerTable')
    local eggs = g.find('Azur.Gameplay.Table', 'TDPetEggTable')

    local tpl = maybe(spawners, 'GetData', { 'System.Int32', 'System.Boolean' }, spawner, false)
    local item = nil
    if tpl then item = maybe(tpl, 'get_resourceId') end
    local key = item or spawner

    local egg_name = nil
    if eggs then
      local egg = maybe(eggs, 'GetDataByWorldItemId', { 'System.Int32' }, key)
      if egg then
        local wid = maybe(egg, 'get_worldItemId')
        local id = maybe(egg, 'get_id')
        if type(id) == 'number' and id > 0 and wid == key then
          result.id = id
          result.item = key
          result.rare = maybe(egg, 'get_rare')
          result.element = maybe(egg, 'get_element')
          egg_name = maybe(maybe(egg, 'get_name'), 'get_value')
        end
      end
    end

    local spawner_name = nil
    if tpl then spawner_name = maybe(maybe(tpl, 'get_name'), 'get_value') end

    if type(egg_name) == 'string' and egg_name ~= '' then
      result.name = egg_name
      result.status = 'egg'
      result.mapped = true
    elseif type(spawner_name) == 'string' and spawner_name ~= '' then
      result.name = spawner_name
      result.status = 'spawner'
      result.mapped = true
    end

    if not result.mapped then
      result.status = 'unresolved'
      result.error = 'no name: spawner=' .. tostring(spawner) .. ' item=' .. tostring(item)
    end
  end)
  if not ok then result.error = tostring(err) end
  typeCache[spawner] = result
  return result
end
local function begin_scan()
  local service = call(world, 'get_service', {})
  mapService = field(service, 'map')
  assert(mapService, 'SceneService.map unavailable')
  local instance = call(world, 'get_Instance', {})
  sceneId = call(instance, 'get_CurWorldId', {})
  local sig
  for _, m in ipairs(g.methods(mapService)) do
    if m.name == 'GetObjectsIdByTypeFromRebornPos' and #m.params == 1 then
      sig = m.params
      break
    end
  end
  assert(sig, 'MapService egg-list signature unavailable')

  -- 类型列表：默认 "31"，可在配置里写 "31,53" 这类多类型合并
  scan_types = {}
  local raw = tostring(ctx.setting('object_types', '31'))
  for w in raw:gmatch('[^,，%s]+') do
    local n = tonumber(w)
    if n then scan_types[#scan_types + 1] = math.floor(n) end
  end
  if #scan_types == 0 then scan_types = { cfg.object_type or 31 } end

  local ids, seen = {}, {}
  for _, ty in ipairs(scan_types) do
    local l = call(mapService, 'GetObjectsIdByTypeFromRebornPos', sig, ty)
    local n = l and call(l, 'get_Count', {}) or 0
    if type(n) == 'number' then
      for i = 0, n - 1 do
        local id = call(l, 'get_Item', { 'System.Int32' }, i)
        if id and not seen[id] then
          seen[id] = true
          ids[#ids + 1] = id
        end
      end
    end
  end
  all_ids = ids
  cursor = 0
  found = {}
  dropped = {}
  raw_count = 0
  phase = 'scan'
end

-- 兼容不同数据对象的坐标字段名
local function pos_of(data)
  for _, name in ipairs({ 'pos', 'position', 'worldPos', 'worldPosition', 'm_pos' }) do
    local v = field(data, name)
    local p = vec(v)
    if p then return p, v end
  end
  return nil, nil
end

local function fields_hint(data)
  local ok, list = pcall(g.fields, data)
  if not ok or type(list) ~= 'table' then return '' end
  local names = {}
  for i = 1, math.min(#list, 14) do
    local f = list[i]
    if type(f) == 'table' and type(f.name) == 'string' then names[#names + 1] = f.name end
  end
  return table.concat(names, ',')
end

local function camera_origin()
  local cam = maybe(cameraClass, 'get_main')
  if not cam then return nil end
  return vec(maybe(maybe(cam, 'get_transform'), 'get_position'))
end

local function entry_name(r)
  return tostring(r.name or 'EGG')
end

local function is_shiny(r)
  return tostring(r.name or ''):find('闪耀', 1, true) ~= nil
end

-- 「未知蛋」判定：mapped=false，或者名字仍然是占位名
local function is_unknown(r)
  if r.typeinfo and r.typeinfo.mapped == false then return true end
  local nm = tostring(r.name or '')
  return nm == '' or nm == '奇波蛋·未知' or nm == '固定奇波蛋'
end

-- 「稀有蛋」判定：优先用蛋表 rare 字段（实测 4=光滑/恒光系列，3=普通，2=特殊个体蛋），
-- 字段缺失时退回名称关键词。
local function is_rare(r)
  if type(r.rare) == 'number' then
    return r.rare >= (cfg.rare_min or 4)
  end
  local nm = tostring(r.name or '')
  for _, w in ipairs(cfg.rare_list or {}) do
    if nm:find(w, 1, true) then return true end
  end
  return false
end

local function finish_scan()
  local origin = camera_origin()
  local total = #found
  local all = {}
  for _, r in ipairs(found) do
    if origin then
      r.distance = math.sqrt((r.x - origin.x) ^ 2 + (r.y - origin.y) ^ 2
        + (r.z - origin.z) ^ 2)
    end
    local skip = nil
    if cfg.hide_unknown and is_unknown(r) then
      skip = 'unknown-name'
    elseif cfg.shiny_only and not is_shiny(r) then
      skip = 'not-shiny'
    elseif cfg.max_range > 0 and (not r.distance or r.distance > cfg.max_range) then
      skip = 'out-of-range'
    end
    if skip then
      if #dropped < 400 then
        dropped[#dropped + 1] = {
          reason = skip, id = r.id, x = r.x, y = r.y, z = r.z,
          spawner = r.spawner, name = entry_name(r), distance = r.distance,
          detail = r.typeinfo and r.typeinfo.error or '',
        }
      end
    else
      all[#all + 1] = r
    end
  end

  if cfg.sort == 'name' then
    table.sort(all, function(a, b) return entry_name(a) < entry_name(b) end)
  else
    table.sort(all, function(a, b)
      return (a.distance or 1e12) < (b.distance or 1e12)
    end)
  end

  -- 稀有优先：稀有蛋排在前面，后面用最近的非稀有蛋补 normal_fill 个
  local ordered = all
  if cfg.rare_first then
    local rares, normals = {}, {}
    for _, r in ipairs(all) do
      if is_rare(r) then rares[#rares + 1] = r else normals[#normals + 1] = r end
    end
    ordered = {}
    for _, r in ipairs(rares) do ordered[#ordered + 1] = r end
    for i = 1, math.min(#normals, cfg.normal_fill) do ordered[#ordered + 1] = normals[i] end
  end

  shown = {}
  for i = 1, math.min(#ordered, cfg.max_rows) do shown[i] = ordered[i] end
  markers = {}
  if cfg.show_markers then
    for i = 1, math.min(#ordered, cfg.marker_limit) do markers[i] = ordered[i] end
  end

  local dump = { 'world_map_id\tscene_id\tspawner_id\tx\ty\tz\tegg_id\tworld_item_id\trare\telement\tname\tstatus\tlookup_error' }
  for _, r in ipairs(all) do
    dump[#dump + 1] = string.format('%s\t%s\t%s\t%.3f\t%.3f\t%.3f',
      tostring(r.id), tostring(r.map), tostring(r.spawner), r.x, r.y, r.z)
    local t = r.typeinfo or {}
    for _, k in ipairs({ 'id', 'item', 'rare', 'element', 'name', 'status', 'error' }) do
      dump[#dump] = dump[#dump] .. '\t' .. tostring(t[k] or ''):gsub('[\r\n\t]', ' ')
    end
  end
  ctx.write_state('eggs.tsv', table.concat(dump, '\n'))

  -- 被过滤掉的蛋：原因 + 位置，便于排查「明明有蛋却扫不到」
  local drop_rows = { 'reason\tspawner\tx\ty\tz\tdistance\tname\tobject_id\tdetail' }
  local reasons = {}
  for _, d in ipairs(dropped or {}) do
    reasons[d.reason] = (reasons[d.reason] or 0) + 1
    drop_rows[#drop_rows + 1] = string.format('%s\t%s\t%.1f\t%.1f\t%.1f\t%s\t%s\t%s\t%s',
      tostring(d.reason), tostring(d.spawner), d.x or 0, d.y or 0, d.z or 0,
      d.distance and string.format('%.0f', d.distance) or '',
      tostring(d.name or ''), tostring(d.id), tostring(d.detail or ''))
  end
  ctx.write_state('filtered.tsv', table.concat(drop_rows, '\n'))

  local reason_text = {}
  for k, v in pairs(reasons) do reason_text[#reason_text + 1] = k .. '=' .. tostring(v) end
  ctx.write_state('diagnostic.txt', 'version=0.6.4\nsource=MapService.GetObjectsIdByTypeFromRebornPos\nscene='
    .. tostring(sceneId) .. '\nids=' .. tostring(cursor) .. '\nraw=' .. tostring(raw_count or 0)
    .. '\npositions=' .. #found .. '\nmatching=' .. #all
    .. '\nfiltered=' .. tostring(#(dropped or {})) .. ' ' .. table.concat(reason_text, ' ')
    .. '\nobject_type=' .. tostring(cfg.object_type)
    .. ' strict_mapid=' .. tostring(cfg.strict_mapid)
    .. '\nbatch=' .. tostring(cfg.scan_batch)
    .. '\nactive_check=' .. tostring(cfg.active_check)
    .. '\nhide_unknown=' .. tostring(cfg.hide_unknown)
    .. '\nui=' .. tostring(not uiFailed) .. '\n')

  total_eggs = total

  local SHORT = {
    ['inactive'] = '失效', ['unknown-name'] = '未知', ['no-pos'] = '无坐标',
    ['out-of-range'] = '超距', ['not-shiny'] = '非闪耀', ['mapid-mismatch'] = 'ID不符',
  }
  local rc = {}
  for _, d in ipairs(dropped or {}) do rc[d.reason] = (rc[d.reason] or 0) + 1 end
  local parts = {}
  for _, k in ipairs({ 'inactive', 'unknown-name', 'no-pos', 'out-of-range', 'not-shiny', 'mapid-mismatch' }) do
    if rc[k] then parts[#parts + 1] = (SHORT[k] or k) .. tostring(rc[k]) end
  end
  filter_note = table.concat(parts, ' ')
  list, found = nil, nil
  phase = 'show'
  show_timer = cfg.pulse_sec
  render()
end

local function hide()
  phase = 'idle'
  show_timer = 0
  shown, markers = {}, {}
  for _, m in ipairs(markerPool or {}) do set_active(m.obj, false) end
  set_active(root, false)
end

-- ---------- 渲染 ----------

render = function()
  if not root or uiFailed or phase ~= 'show' then return end
  local ok = pcall(function()
    set_active(root, true)
    local n = shown and #shown or 0
    local head = string.format('奇波蛋  ·  %d / %d', n, total_eggs or n)
    if cfg.always_on then
      head = head .. '  ·  常驻'
    else
      head = head .. string.format('  ·  %.0fs', math.max(0, show_timer))
    end
    set_text(headerText.text, head)

    local origin = camera_origin()
    for i = 1, cfg.max_rows do
      local row = ensure_row(i)
      local r = shown and shown[i]
      if r then
        set_active(row.name.obj, true)
        set_active(row.info.obj, true)
        local rare = is_rare(r)
        local color = (rare or is_shiny(r)) and GOLD or 'E8EDF6'
        local label = (rare and '★ ' or '') .. entry_name(r)
        set_text(row.name.text, '<color=#' .. color .. '>' .. trunc(label, 20) .. '</color>')
        local d = r.distance
        if origin then
          d = math.sqrt((r.x - origin.x) ^ 2 + (r.y - origin.y) ^ 2 + (r.z - origin.z) ^ 2)
        end
        set_text(row.info.text, d and string.format('%.0fm', d) or '?m')
      else
        set_active(row.name.obj, false)
        set_active(row.info.obj, false)
      end
    end
    for i = cfg.max_rows + 1, #rows do
      set_active(rows[i].name.obj, false)
      set_active(rows[i].info.obj, false)
    end
    layout_panel(n)
  end)
  if not ok then
    uiFailed = true
    pcall(ctx.write_state, 'error.txt', 'render failed')
  end
end

local function screen_size()
  local w = maybe(screenClass, 'get_width')
  local h = maybe(screenClass, 'get_height')
  if type(w) ~= 'number' or type(h) ~= 'number' then return 1920, 1080 end
  return w, h
end

local function draw_markers()
  if not root or uiFailed or phase ~= 'show' or not cfg.show_markers then
    for _, m in ipairs(markerPool or {}) do set_active(m.obj, false) end
    return
  end
  local cam = maybe(cameraClass, 'get_main')
  if not cam then return end
  local sw, sh = screen_size()
  local origin = vec(maybe(maybe(cam, 'get_transform'), 'get_position'))

  local used = 0
  for _, r in ipairs(markers or {}) do
    local screen = vec(maybe(cam, 'WorldToScreenPoint', { 'UnityEngine.Vector3' }, r.worldvec))
    if screen then
      local sx, sy = screen.x, screen.y
      if screen.z <= 0 then sx, sy = sw - sx, sh - sy end
      local clamped = false
      if sx < SCREEN_MARGIN then sx, clamped = SCREEN_MARGIN, true end
      if sx > sw - SCREEN_MARGIN then sx, clamped = sw - SCREEN_MARGIN, true end
      if sy < SCREEN_MARGIN then sy, clamped = SCREEN_MARGIN, true end
      if sy > sh - SCREEN_MARGIN then sy, clamped = sh - SCREEN_MARGIN, true end

      used = used + 1
      local marker = markerPool[used]
      if not marker then
        marker = create_label('EggMarker' .. used, math.floor(15 * cfg.scale), 4, nil)
        call(call(marker.obj, 'get_transform', {}), 'SetParent',
          { 'UnityEngine.Transform', 'System.Boolean' }, call(root, 'get_transform', {}), false)
        call(marker.rect, 'set_anchorMin', { 'UnityEngine.Vector2' }, v2(0, 0))
        call(marker.rect, 'set_anchorMax', { 'UnityEngine.Vector2' }, v2(0, 0))
        call(marker.rect, 'set_pivot', { 'UnityEngine.Vector2' }, v2(0.5, 0.5))
        call(marker.rect, 'set_sizeDelta', { 'UnityEngine.Vector2' }, v2(260, 24))
        markerPool[used] = marker
      end
      set_active(marker.obj, true)
      call(marker.rect, 'set_anchoredPosition', { 'UnityEngine.Vector2' }, v2(sx, sy))
      local d = r.distance
      if origin then
        d = math.sqrt((r.x - origin.x) ^ 2 + (r.y - origin.y) ^ 2 + (r.z - origin.z) ^ 2)
      end
      local rare = is_rare(r)
      local color = (rare or is_shiny(r)) and GOLD or 'E8EDF6'
      local dist = d and string.format('%.0fm', d) or '?m'
      local arrow = arrow_of(sx - sw / 2, sy - sh / 2)
      local text
      if clamped then
        -- 贴边时不写名字，只留「方向 + 距离」，尽量少挡游戏 HUD
        text = string.format('<color=#%s>%s %s</color>', color, arrow, dist)
      else
        text = string.format('<color=#%s>%s</color>  %s', color,
          trunc((rare and '★ ' or '') .. entry_name(r), 12), dist)
      end
      set_text(marker.text, text)
    end
  end
  for i = used + 1, #(markerPool or {}) do
    set_active(markerPool[i].obj, false)
  end
end

-- ---------- 生命周期 ----------

local function key_down(vk)
  local ok, v = pcall(ctx.key_down, vk)
  return ok and v and true or false
end

local function hotkey_pressed()
  if type(cfg.scan_vk) ~= 'number' or cfg.scan_vk <= 0 then return false end
  if not key_down(cfg.scan_vk) then return false end
  if key_down(0x11) ~= cfg.scan_ctrl then return false end
  if key_down(0x12) ~= cfg.scan_alt then return false end
  if key_down(0x10) ~= cfg.scan_shift then return false end
  return true
end

local prev_hot = false

function mod.on_start(c)
  ctx = c
  g = c.game
  typeCache = {}
  uiFailed, lastError = false, nil
  phase, show_timer = 'idle', 0
  drawElapsed, cfgElapsed, renderElapsed = 0, 0, 0
  prev_hot = false
  world, list, found, shown, markers = nil, nil, nil, nil, nil
  dropped, raw_count = {}, 0
  root, panel, panelRect, panelImage, headerText = nil, nil, nil, nil, nil
  rows, markerPool, built_scale = {}, {}, nil
  load_cfg()
  c.log('egg panel v0.16.2 STARTED (press V to scan)')
  c.report('waiting', '奇波蛋：按 V 扫描')
end

function mod.on_tick(c, dt)
  local step = math.min(math.max(dt or 0, 0), 0.5)

  if not c.world_ready() then
    if phase ~= 'idle' then hide() end
    return
  end

  local ok, err = pcall(function()
    world = world or g.find('Lens.Gameplay.Modules.Azur', 'AzurWorld')
    assert(world, 'AzurWorld unavailable')
    cameraClass = cameraClass or g.find('UnityEngine', 'Camera')

    cfgElapsed = cfgElapsed + step
    if cfgElapsed >= 1 then
      cfgElapsed = 0
      load_cfg()
      if panelImage and bgSprite then
        pcall(g.invoke, panelImage, 'set_color', { 'UnityEngine.Color' },
          rgb(0.04, 0.05, 0.07, cfg.bg_alpha))
      end
      if root and not uiFailed and built_scale and built_scale ~= cfg.scale then
        cleanup()
        local okRebuild = pcall(setup_ui)
        if not okRebuild then
          cleanup()
          uiFailed = true
        end
      end
    end

    if not root and not uiFailed and (hotkey_pressed() or phase ~= 'idle') then
      local success, why = pcall(setup_ui)
      if not success then
        cleanup()
        uiFailed = true
        c.log('egg panel UI unavailable: ' .. tostring(why))
        c.write_state('error.txt', 'ui: ' .. tostring(why))
      end
    end

    local hot = hotkey_pressed()
    if hot and not prev_hot then
      if phase == 'scan' then
        -- 扫描中再按一次：忽略，等这次扫完
      elseif phase == 'pending' then
        -- 延迟中再按：忽略
      else
        phase = 'pending'
        pending_timer = cfg.scan_delay
      end
    end
    prev_hot = hot

    if phase == 'pending' then
      pending_timer = pending_timer - step
      if pending_timer <= 0 then
        begin_scan()
      end
      return
    end

    if phase == 'scan' then
      if not all_ids or not found then
        phase = 'idle'
        return
      end
      local count = all_ids and #all_ids or 0
      local stop = math.min(count, cursor + cfg.scan_batch)
      while cursor < stop do
        local id = all_ids[cursor + 1]
        cursor = cursor + 1
        local data = call(mapService, 'GetDynamicData', { 'System.Int32' }, id)
        if data then
          local pos, worldvec = pos_of(data)
          local ok_active = true
          if cfg.active_mode == 'scene_id' then
            ok_active = call(mapService, 'IsDynamicObjectActive',
              { 'System.Int32', 'System.Int32' }, sceneId, id) and true or false
          elseif cfg.active_mode == 'id_scene' then
            ok_active = call(mapService, 'IsDynamicObjectActive',
              { 'System.Int32', 'System.Int32' }, id, sceneId) and true or false
          end
          raw_count = raw_count + 1
          local wmid = field(data, 'worldMapId')
          local reason = nil
          if not pos then
            reason = 'no-pos'
          elseif not ok_active then
            reason = 'inactive'
          elseif cfg.strict_mapid and wmid ~= id then
            reason = 'mapid-mismatch'
          end
          if reason then
            if #dropped < 400 then
              local detail = string.format('worldMapId=%s spawnerId=%s',
                tostring(wmid), tostring(field(data, 'spawnerId')))
              if reason == 'no-pos' then
                detail = detail .. ' fields=' .. fields_hint(data)
              end
              dropped[#dropped + 1] = {
                reason = reason, id = id,
                x = pos and pos.x or 0, y = pos and pos.y or 0, z = pos and pos.z or 0,
                spawner = field(data, 'spawnerId'),
                detail = detail,
              }
            end
          else
            pos.id = id
            pos.map = sceneId
            pos.spawner = field(data, 'spawnerId')
            pos.worldvec = worldvec
            local t = egg_type(pos.spawner)
            pos.typeinfo = t
            pos.name = t.name
            pos.rare = t.rare
            pos.element = t.element
            found[#found + 1] = pos
          end
        end
      end

      if root and headerText then
        set_active(root, true)
        set_text(headerText.text, string.format('奇波蛋  ·  扫描中 %d / %d', cursor, count))
      end

      if cursor >= count then
        finish_scan()
        c.report('active', string.format('奇波蛋：显示 %d 个', #(shown or {})))
      end
      return
    end

    if phase == 'show' then
      if not cfg.always_on then
        show_timer = show_timer - step
        if show_timer <= 0 then
          hide()
          c.report('active', '奇波蛋：已收起（按 V 重新扫描）')
          return
        end
      end

      renderElapsed = renderElapsed + step
      if renderElapsed >= 0.25 then
        renderElapsed = 0
        render()
      end

      drawElapsed = drawElapsed + step
      if drawElapsed >= 0.1 then
        drawElapsed = 0
        draw_markers()
      end
      return
    end

    -- idle：什么都不做
  end)

  if not ok then
    local message = tostring(err)
    hide()
    list, found = nil, nil
    if message ~= lastError then
      c.log('egg panel: ' .. message)
      c.write_state('error.txt', message)
      lastError = message
    end
    c.report('error', '奇波蛋扫描失败：' .. message)
  end
end

function mod.on_stop(c)
  cleanup()
  list, found, world, shown, markers = nil, nil, nil, {}, {}
  phase = 'idle'
  return true
end

return mod
