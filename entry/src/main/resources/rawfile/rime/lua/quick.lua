--[[
quick_translator: 快捷输入（星期 / 日期时间 / 人民币大写）

与 date.lua、time.lua 并存：日期 date 与时间 time 仍由那两个脚本提供，
本脚本只补 week / datetime / rmb<数字>，避免同一输入产出重复候选。

挂载方式由宿主的部署期注入器完成（SchemeImport.syncFuzzyPatches），
引擎 schema 里看到的是 `lua_translator@*quick`；开关是设置键 hmrime/quick_input。
脚本本身不做开关判断——关闭时注入器会把 translator 摘掉，避免每次按键都进 lua。
--]]

local DIGITS = { '零', '壹', '贰', '叁', '肆', '伍', '陆', '柒', '捌', '玖' }
-- 组内权位（下标的 0 位是空串）
local UNITS = { '', '拾', '佰', '仟' }
-- 每 4 位一组的组权（含 0 组）
local BIG_UNITS = { '', '万', '亿', '万亿' }

local function trim_leading_zeros(s)
   local trimmed = s:gsub('^0+', '')
   if trimmed == '' then
      return '0'
   end
   return trimmed
end

-- 整数部分转人民币大写；超过 12 位（千亿以上）返回 nil（非法输入不产出候选）
local function upper_int(s)
   s = trim_leading_zeros(s)
   if #s > 12 then
      return nil
   end
   local out = ''
   local started = false
   local need_zero = false
   local len = #s
   for i = 1, len do
      local d = tonumber(s:sub(i, i))
      local pos_from_right = len - i
      local within = pos_from_right % 4
      local group = math.floor(pos_from_right / 4)
      if d == 0 then
         if started then
            -- 只有后面还有非零数字时才补「零」（壹万零壹 vs 壹万）
            local rest = s:sub(i + 1):gsub('0', '')
            if #rest > 0 then
               need_zero = true
            end
         end
      else
         if need_zero and out:sub(-#DIGITS[1]) ~= DIGITS[1] then
            out = out .. DIGITS[1]
         end
         need_zero = false
         out = out .. DIGITS[d + 1] .. UNITS[within + 1]
         if within == 0 and group > 0 and group + 1 <= #BIG_UNITS then
            out = out .. BIG_UNITS[group + 1]
         end
         started = true
      end
   end
   if out == '' then
      return '零'
   end
   return out
end

-- 人民币大写：只接受「整数」或「整数.1~2 位小数」；非法返回 nil
local function rmb_upper(raw)
   if raw == '' then
      return nil
   end
   local int_part = raw:match('^(%d+)%.?%d*$')
   if int_part == nil then
      return nil
   end
   local dot = raw:find('%.', 1, true)
   local frac = ''
   if dot ~= nil then
      frac = raw:sub(dot + 1)
      if #frac == 0 or #frac > 2 then
         return nil
      end
   end
   local jiao = 0
   local fen = 0
   if #frac >= 1 then
      jiao = tonumber(frac:sub(1, 1))
   end
   if #frac >= 2 then
      fen = tonumber(frac:sub(2, 2))
   end
   local upper = upper_int(int_part)
   if upper == nil then
      return nil
   end
   local out = upper .. '元'
   if jiao == 0 and fen == 0 then
      return out .. '整'
   end
   if jiao == 0 then
      return out .. '零' .. DIGITS[fen + 1] .. '分'
   end
   out = out .. DIGITS[jiao + 1] .. '角'
   if fen == 0 then
      return out .. '整'
   end
   return out .. DIGITS[fen + 1] .. '分'
end

local WEEK_NAMES = { '星期日', '星期一', '星期二', '星期三', '星期四', '星期五', '星期六' }

local function translator(input, seg)
   if input == 'week' then
      local wd = tonumber(os.date('%w')) or 0
      yield(Candidate('quick', seg.start, seg._end, WEEK_NAMES[wd + 1], '星期'))
      return
   end
   if input == 'datetime' then
      local text = os.date('%Y年%m月%d日 %H:%M:%S')
      yield(Candidate('quick', seg.start, seg._end, text, '日期时间'))
      return
   end
   local num = input:match('^rmb(%d+%.?%d*)$')
   if num ~= nil then
      local text = rmb_upper(num)
      if text ~= nil then
         yield(Candidate('quick', seg.start, seg._end, text, '人民币大写'))
      end
   end
end

return translator
