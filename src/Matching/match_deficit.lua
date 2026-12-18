local pool_key = KEYS[1]
local now_dow = tonumber(ARGV[1])
local now_min = tonumber(ARGV[2])
local utc_ts = tonumber(ARGV[3])
local daily_ttl = tonumber(ARGV[4])
local alpha = tonumber(ARGV[5])
local key_prefix = ARGV[6] or ''
local dry_run = tonumber(ARGV[7]) or 0
local force_partner_id = ARGV[8] or ''
local pool_model = string.match(pool_key, 'orders_pool:(%a+)$') or ''
local excluded_connections = {}
for pair in string.gmatch(ARGV[9] or '', '[^,]+') do
    excluded_connections[pair] = true
end
local lead_country = ARGV[10] or ''
local lead_language = ARGV[11] or ''
local equal_shares = ARGV[12] == '1'
local preset_id = string.match(pool_key, 'preset:(%d+):orders_pool') or ''
local history_key = key_prefix .. 'preset:' .. preset_id .. ':history'
-- Ephemeral exclusive platform (e.g. "lm"); empty = no filter. Set by API with TTL.
local force_platform = ''
if preset_id ~= '' then
    local fp = redis.call('GET', key_prefix .. 'preset:' .. preset_id .. ':force_platform')
    if fp ~= false and fp ~= nil then
        force_platform = tostring(fp)
    end
end

local UNLIMITED = 1000000000
local HISTORY_MAX = 500

local function order_data_key(order_id)
    return key_prefix .. 'order:' .. order_id .. ':data'
end

local function resolve_local_day(tz_offset)
    return math.floor((utc_ts + (tonumber(tz_offset) or 0)) / 86400)
end

-- Civil Y-m-d from Unix day index (Howard Hinnant). Redis Lua has no os.date.
local function ymd_from_epoch_day(z)
    z = z + 719468
    local era = math.floor((z >= 0 and z or z - 146096) / 146097)
    local doe = z - era * 146097
    local yoe = math.floor((doe - math.floor(doe / 1460) + math.floor(doe / 36524) - math.floor(doe / 146096)) / 365)
    local y = yoe + era * 400
    local doy = doe - (365 * yoe + math.floor(yoe / 4) - math.floor(yoe / 100))
    local mp = math.floor((5 * doy + 2) / 153)
    local d = doy - math.floor((153 * mp + 2) / 5) + 1
    local m = mp + (mp < 10 and 3 or -9)
    y = y + (m <= 2 and 1 or 0)
    return string.format('%04d-%02d-%02d', y, m, d)
end

-- Wall-clock Y-m-d for order TZ offset (same instant model as resolve_local_day).
local function resolve_local_ymd(tz_offset)
    return ymd_from_epoch_day(resolve_local_day(tz_offset))
end

local function order_sold_key(order_id, tz_offset)
    local day = tostring(resolve_local_day(tz_offset))
    if dry_run == 1 then
        return key_prefix .. 'order:' .. order_id .. ':sold_dry:' .. day
    end
    return key_prefix .. 'order:' .. order_id .. ':sold:' .. day
end

local function is_available(availability_utc)
    if availability_utc == nil or availability_utc == false or availability_utc == '' then
        return true
    end

    for segment in string.gmatch(availability_utc, '([^,]+)') do
        local dow, start_min, end_min = string.match(segment, '^(%d+):(%d+)-(%d+)$')
        if dow ~= nil and tonumber(dow) == now_dow then
            start_min = tonumber(start_min)
            end_min = tonumber(end_min)
            if now_min >= start_min and now_min < end_min then
                return true
            end
        end
    end

    return false
end

local function get_sold(order_id, tz_offset)
    return tonumber(redis.call('GET', order_sold_key(order_id, tz_offset)) or '0')
end

local function inc_sold(order_id, tz_offset)
    local key = order_sold_key(order_id, tz_offset)
    local count = redis.call('INCR', key)
    if count == 1 then
        redis.call('EXPIRE', key, daily_ttl)
    end
    return count
end

local function history(candidates, totalSold, winnerOrderId)
    local N = totalSold + 1
    local body

    if winnerOrderId == nil then
        body = string.format('N=%d | STOCK;', N)
    else
        local parts = {}
        for i = 1, #candidates do
            local candidate = candidates[i]
            local shortId
            if candidate.kind == 'irev' then
                local tail = string.match(candidate.orderId, '([^%-]+)$') or candidate.orderId
                shortId = #tail >= 5 and string.sub(tail, -5) or tail
            else
                shortId = tostring(candidate.orderId)
            end
            local capLabel = candidate.cap >= 999999999 and 'unlim' or tostring(math.floor(candidate.cap))
            local kindLabel = candidate.kind == 'irev' and 'IREV' or 'LM'
            local status = candidate.orderId == winnerOrderId and 'WINNER' or 'FAIL'
            local prefix = candidate.orderId == winnerOrderId and '*' or ''
            table.insert(parts, string.format(
                '%s%s %s %d$ %s %s',
                prefix,
                shortId,
                kindLabel,
                math.floor(candidate.rate),
                capLabel,
                status
            ))
        end
        body = string.format('N=%d | %s', N, table.concat(parts, '; ') .. ';')
    end

    local line = string.format('preset=%s | %s', preset_id, body)
    redis.call('RPUSH', history_key, line)
    redis.call('LTRIM', history_key, -HISTORY_MAX, -1)
    redis.call('EXPIRE', history_key, 86400)
end

local function weight_pow(rate)
    if rate == nil or rate == false then
        return 0.0
    end
    local r = tonumber(rate)
    if r == nil or r <= 0 then
        return 0.0
    end
    if alpha == nil or alpha <= 0 then
        return r
    end
    return r ^ alpha
end

local function effective_capacity(capacity_str, sold)
    if capacity_str == nil or capacity_str == false or capacity_str == '' then
        return UNLIMITED
    end
    local limit = tonumber(capacity_str)
    if limit == nil or limit <= 0 then
        return 0
    end
    return limit - sold
end

local function takes_language(languages)
    if not languages or not string.find(languages, ',' .. lead_country .. ',', 1, true) then
        return true
    end
    return string.find(languages, ',' .. lead_country .. ':' .. lead_language .. ',', 1, true) ~= nil
end

local function try_candidate(orderId)
    local d = redis.call(
        'HMGET',
        order_data_key(orderId),
        'source',
        'rate',
        'availability_utc',
        'capacity',
        'partner_id',
        'daily_tz_offset',
        'date',
        'has_daily_limit',
        'payment_model',
        'fill_first',
        'manual_share',
        'languages'
    )

    local kind = d[1]
    local rate = d[2]
    local availability_utc = d[3]
    local capacity_str = d[4]
    local partner_id = d[5]
    local daily_tz_offset = d[6]
    local order_date = d[7]
    local has_daily_limit = d[8]
    local payment_model = d[9]
    local fill_first = d[10]
    local manual_share = tonumber(d[11] or '')

    if kind == false or rate == false or partner_id == false or not is_available(availability_utc) then
        return nil
    end

    if force_partner_id ~= '' and tostring(partner_id) ~= force_partner_id then
        return nil
    end

    if kind ~= 'irev' and excluded_connections[tostring(partner_id) .. ':' .. pool_model] then
        return nil
    end

    if force_platform ~= '' and tostring(kind) ~= force_platform then
        return nil
    end

    if not takes_language(d[12]) then
        return nil
    end

    -- Dated LM orders: only match on their calendar day in schedule TZ.
    -- Empty/missing date = infinity (or IREV) — always eligible by date.
    if order_date ~= nil and order_date ~= false and order_date ~= '' then
        if order_date ~= resolve_local_ymd(daily_tz_offset) then
            return nil
        end
    end

    local sold = get_sold(orderId, daily_tz_offset)
    local cap = effective_capacity(capacity_str, sold)
    if cap <= 0 then
        return nil
    end

    local weight = cap * weight_pow(rate)
    if weight <= 0 then
        return nil
    end

    return {
        kind = kind,
        orderId = orderId,
        partner_id = partner_id,
        rate = tonumber(rate) or 0,
        daily_tz_offset = daily_tz_offset,
        capacity_str = capacity_str,
        has_daily_limit = has_daily_limit,
        payment_model = payment_model,
        sold = sold,
        cap = cap,
        weight = equal_shares and 1.0 or weight,
        fill_first = fill_first == '1',
        manual_share = (manual_share ~= nil and manual_share > 0) and manual_share or nil,
    }
end

local exists = redis.call('EXISTS', pool_key)
if exists == 0 then
    return "POOL_NOT_FOUND"
end

local order_ids = redis.call('SMEMBERS', pool_key)
if order_ids == nil or #order_ids == 0 then
    return nil
end

local candidates = {}
local sumWeight = 0.0
local totalSold = 0

for i = 1, #order_ids do
    local candidate = try_candidate(order_ids[i])
    if candidate ~= nil then
        totalSold = totalSold + candidate.sold
        sumWeight = sumWeight + candidate.weight
        table.insert(candidates, candidate)
    end
end

if #candidates == 0 or sumWeight <= 0 then
    history(candidates, totalSold, nil)
    return nil
end

local competing = {}
for i = 1, #candidates do
    if candidates[i].fill_first then
        table.insert(competing, candidates[i])
    end
end
if #competing == 0 then
    competing = candidates
end

local manualShare = 0.0
local autoWeight = 0.0
local competingSold = 0
for i = 1, #competing do
    local candidate = competing[i]
    competingSold = competingSold + candidate.sold
    if candidate.manual_share ~= nil then
        manualShare = manualShare + candidate.manual_share
    else
        autoWeight = autoWeight + candidate.weight
    end
end

local autoShare = math.max(100 - manualShare, 0)
local sumShare = 0.0
for i = 1, #competing do
    local candidate = competing[i]
    if candidate.manual_share ~= nil then
        candidate.share = candidate.manual_share
    else
        candidate.share = autoShare * candidate.weight / autoWeight
    end
    sumShare = sumShare + candidate.share
end

local best
local bestDeficit = -1e18
local N = competingSold + 1

for i = 1, #competing do
    local candidate = competing[i]
    local fair = N * (candidate.share / sumShare)
    local deficit = fair - candidate.sold
    if deficit > bestDeficit then
        bestDeficit = deficit
        best = candidate
    end
end

if best == nil then
    return nil
end

history(candidates, totalSold, best.orderId)
inc_sold(best.orderId, best.daily_tz_offset)

local local_day = tostring(resolve_local_day(best.daily_tz_offset))
-- Explicit flag from sync (not inferred from capacity — capacity is also limit_total for dated).
local has_daily_limit = (best.has_daily_limit == '1') and '1' or '0'
local payment_model = (best.payment_model ~= nil and best.payment_model ~= false and best.payment_model ~= '')
    and best.payment_model
    or 'cpl'

return {
    best.kind,
    best.kind == 'irev' and best.partner_id or best.orderId,
    best.partner_id,
    tostring(best.rate),
    local_day,
    has_daily_limit,
    payment_model,
}
