-- Video to Trace Wipes (Slide)
-- 動画を読み込み、無判定の開始前トレースワイプ (type: 4, < -3500ms) と
-- jump + scroll:0 のコマ送りエフェクトでアニメーション譜面を自動生成するプラグイン。
--
-- 仕組み:
--   1. Editor:ReadVideoSelect / Editor:DecodeVideoFrames で動画フレームをグレースケール取得
--   2. 二値化または輪郭線抽出 → 前フレームとの差分が小さいコマを自動間引き (可変fps)
--   3. 各行を横ランレングス圧縮してワイプ本数を削減
--   4. 各コマを P 空間で +3000ms ずつ離し、コマ切替拍に scroll:1 + jump → 1/1920拍後に scroll:0 を配置
--      → 切替の瞬間に前のコマが P_end < P_now - 1000 を満たして即退場するため、描画負荷を抑えられる
--   5. 全ワイプを -3500ms 以前のマイナス拍へまとめて配置し、-2000ms より前に +jump / -jump ペアで相殺
--      → 本家 Malody の -2.0秒開始 1F 目に Miss なし・コンボ増なし・タッチ消費なしで自動消化される

PluginName = 'Video to Trace Wipes (video2trace)'
PluginMode = 7
PluginType = 0
PluginRequire = '5.0.1'

local W = 64                  -- 横解像度 (1セル = レーン幅 4、0..255 にマップ)
local CELL_W = 4              -- 256 / W
local FRAME_STEP_U = 3000.0   -- 1コマあたりの P 進行量 (ms 換算、最低ハイスピ 1710 & 退場距離 1000 を十分超過)
local FRAME_HEIGHT_U = 500.0  -- 画面上の動画 1 コマの縦幅 (ms 換算)
local DIFF_SKIP_RATIO = 0.015 -- 前コマとの変化率が 1.5% 未満なら間引き
local CLEAN_MIN_BLOB = 4       -- 整形: これ未満のセル数の塗りの塊 (8 近傍) を消す
local CLEAN_MAX_HOLE = 4       -- 整形: これ以下のセル数の穴 (4 近傍、枠に接しないもの) を埋める
local CLEAN_SAME_SHOT = 0.25   -- 整形: 前後コマとの変化率がこれ以下なら同じ場面とみなし、ちらつきを均す
local DEN = 1920              -- 拍の丸め分母

local function gcd(a, b)
	a = math.abs(a)
	b = math.abs(b)
	while b ~= 0 do
		a, b = b, a % b
	end
	return a == 0 and 1 or a
end

local function beat_val(b)
	if not b then return 0.0 end
	local d = b.denom or 1
	if d == 0 then d = 1 end
	return (b.beat or 0) + (b.numor or 0) / d
end

local function make_beat_from_val(v, den)
	den = den or DEN
	local ticks = math.floor(v * den + (v >= 0 and 0.5 or -0.5))
	local g = gcd(ticks, den)
	ticks = ticks // g
	local d = den // g
	local m = ticks // d
	local n = ticks - m * d
	if n < 0 then
		m = m - 1
		n = n + d
	end
	return { beat = m, numor = n, denom = d }
end

-- タイミング一覧を構築 (拍昇順・ms 連鎖)
local function load_timings()
	local tc = Editor:GetTimeCount() or 0
	local list = {}
	for i = 0, tc - 1 do
		local t = Editor:GetTimeAt(i)
		if t and t.bpm and t.bpm > 1e-6 then
			list[#list + 1] = {
				bv = beat_val(t.beat),
				bpm = t.bpm,
				rate = 60000.0 / t.bpm,
				ms = 0.0
			}
		end
	end
	if #list == 0 then
		list[1] = { bv = 0.0, bpm = 120.0, rate = 500.0, ms = 0.0 }
	end
	table.sort(list, function(a, b) return a.bv < b.bv end)
	list[1].ms = list[1].bv * list[1].rate
	for i = 2, #list do
		list[i].ms = list[i - 1].ms + list[i - 1].rate * (list[i].bv - list[i - 1].bv)
	end
	return list
end

local function beat_to_ms(timings, bv)
	local idx = 1
	for i = 1, #timings do
		if timings[i].bv <= bv + 1e-9 then
			idx = i
		else
			break
		end
	end
	local r = timings[idx]
	return r.ms + r.rate * (bv - r.bv)
end

local function ms_to_beat(timings, ms)
	if ms <= timings[1].ms then
		return timings[1].bv + (ms - timings[1].ms) / timings[1].rate
	end
	local idx = 1
	for i = 1, #timings do
		if timings[i].ms <= ms + 1e-9 then
			idx = i
		else
			break
		end
	end
	local r = timings[idx]
	return r.bv + (ms - r.ms) / r.rate
end

local function bpm_at_beat(timings, bv)
	local idx = 1
	for i = 1, #timings do
		if timings[i].bv <= bv + 1e-9 then
			idx = i
		else
			break
		end
	end
	return timings[idx].bpm
end

-- 指定拍 targetBv における正規化スクロール位置 u = P(t) / r0 (ms 単位) と直前の scroll を計算
local function compute_u_and_scroll(timings, targetBv)
	local t0 = timings[1]
	local rate0 = t0.rate
	local bpm0 = t0.bpm

	-- イベント (タイミング変化 + エフェクト) を ms 順にまとめる
	local events = {}
	for i = 2, #timings do
		events[#events + 1] = {
			ms = timings[i].ms,
			bv = timings[i].bv,
			kind = 'time',
			bpm = timings[i].bpm,
			order = 0
		}
	end
	local ec = Editor:GetEffectCount() or 0
	for i = 0, ec - 1 do
		local e = Editor:GetEffectAt(i)
		if e and e.beat and (e.kind == 'scroll' or e.kind == 'jump') then
			local bv = beat_val(e.beat)
			events[#events + 1] = {
				ms = beat_to_ms(timings, bv),
				bv = bv,
				kind = e.kind,
				val = e.value or 0.0,
				order = i + 1
			}
		end
	end
	table.sort(events, function(a, b)
		if math.abs(a.ms - b.ms) > 1e-6 then return a.ms < b.ms end
		if a.kind == 'time' and b.kind ~= 'time' then return true end
		if a.kind ~= 'time' and b.kind == 'time' then return false end
		return a.order < b.order
	end)

	local targetMs = beat_to_ms(timings, targetBv)
	local curMs = t0.ms
	local curBpm = bpm0
	local curScroll = 1.0
	local curU = t0.ms

	for i = 1, #events do
		local ev = events[i]
		if ev.ms > targetMs + 1e-6 then break end
		if ev.ms > curMs then
			curU = curU + curScroll * (curBpm / bpm0) * (ev.ms - curMs)
			curMs = ev.ms
		elseif ev.ms < curMs and i == 1 then
			-- 先頭タイミングより前のエフェクト
			curU = curU + curScroll * (curBpm / bpm0) * (ev.ms - curMs)
			curMs = ev.ms
		end
		if ev.kind == 'time' then
			curBpm = ev.bpm
		elseif ev.kind == 'scroll' then
			curScroll = ev.val
		elseif ev.kind == 'jump' then
			curU = curU + curScroll * (curBpm / bpm0) * ev.val
		end
	end

	curU = curU + curScroll * (curBpm / bpm0) * (targetMs - curMs)
	return curU, curScroll
end

-- 既存ノーツ・エフェクトの中で最も早い時刻 (ms) を取得 (-jump 退避先の安全境界に使う)
local function find_earliest_boundary_ms(timings)
	local earliest = math.min(0.0, timings[1].ms)
	local ec = Editor:GetEffectCount() or 0
	for i = 0, ec - 1 do
		local e = Editor:GetEffectAt(i)
		if e and e.beat then
			local ms = beat_to_ms(timings, beat_val(e.beat))
			if ms < earliest then earliest = ms end
		end
	end
	local nc = Editor:GetNoteCount() or 0
	for i = 0, nc - 1 do
		local h = Editor:GetNoteAt(i)
		if h then
			local b = Editor:GetNoteBeat(h)
			if b then
				local ms = beat_to_ms(timings, beat_val(b))
				if ms < earliest then earliest = ms end
			end
		end
	end
	return earliest
end

-- 1フレームのグレースケール文字列 (W*H バイト) を二値マスク (1..W*H, 0 or 1) に変換
local function frame_to_mask(gray, w, h, threshold, mode)
	local byte = string.byte
	local mask = {}
	local total = w * h
	if mode == 1 then
		-- 簡易勾配エッジ抽出 (Sobel 相当の 4 近傍差分)
		for y = 0, h - 1 do
			local row = y * w
			local ym = (y > 0) and (row - w) or row
			local yp = (y < h - 1) and (row + w) or row
			for x = 0, w - 1 do
				local idx = row + x + 1
				local xm = (x > 0) and (x - 1) or x
				local xp = (x < w - 1) and (x + 1) or x
				local gx = math.abs(byte(gray, row + xp + 1) - byte(gray, row + xm + 1))
				local gy = math.abs(byte(gray, yp + x + 1) - byte(gray, ym + x + 1))
				mask[idx] = ((gx + gy) >= threshold) and 1 or 0
			end
		end
	elseif mode == 3 then
		-- 割合塗りつぶし (コマごとに暗い方から threshold% の画素をワイプ化)
		-- 固定しきい値だと、明るさがコマごとに大きく変わる動画で暗いコマの背景まで塗られる。割合で切ると塗る量が揃う
		local hist = {}
		for v = 0, 255 do hist[v] = 0 end
		for i = 1, total do
			local v = byte(gray, i)
			hist[v] = hist[v] + 1
		end
		local want = total * threshold / 100
		local acc, cut = 0, 0
		for v = 0, 255 do
			if acc + hist[v] > want then break end
			acc = acc + hist[v]
			cut = v + 1
		end
		for i = 1, total do
			mask[i] = (byte(gray, i) < cut) and 1 or 0
		end
	elseif mode == 2 then
		-- 反転塗りつぶし (明るい部分をワイプ化)
		for i = 1, total do
			mask[i] = (byte(gray, i) >= threshold) and 1 or 0
		end
	else
		-- 通常塗りつぶし (暗い部分をワイプ化)
		for i = 1, total do
			mask[i] = (byte(gray, i) < threshold) and 1 or 0
		end
	end
	return mask
end

local function mask_diff_ratio(a, b, total)
	if not a then return 1.0 end
	local diff = 0
	for i = 1, total do
		if a[i] ~= b[i] then diff = diff + 1 end
	end
	return diff / total
end

-- ---- 整形 (映像の内容によらない後処理) ----
-- 小さな塗りの塊を消す (8 近傍の連結成分が minSize 未満)。mask を直接書き換える
local function remove_specks(mask, w, h, minSize)
	local total = w * h
	local seen = {}
	local stack, comp = {}, {}
	for start = 1, total do
		if mask[start] == 1 and not seen[start] then
			local sp, n = 1, 0
			stack[1] = start
			seen[start] = true
			while sp > 0 do
				local i = stack[sp]
				sp = sp - 1
				n = n + 1
				comp[n] = i
				local x = (i - 1) % w
				local y = (i - 1 - x) // w
				for dy = -1, 1 do
					local yy = y + dy
					if yy >= 0 and yy < h then
						for dx = -1, 1 do
							local xx = x + dx
							if xx >= 0 and xx < w then
								local j = yy * w + xx + 1
								if mask[j] == 1 and not seen[j] then
									seen[j] = true
									sp = sp + 1
									stack[sp] = j
								end
							end
						end
					end
				end
			end
			if n < minSize then
				for k = 1, n do mask[comp[k]] = 0 end
			end
		end
	end
	return mask
end

-- 小さな穴を埋める (4 近傍の空き領域で、枠に接さず maxSize 以下)。mask を直接書き換える
local function fill_holes(mask, w, h, maxSize)
	local total = w * h
	local seen = {}
	local stack, comp = {}, {}
	for start = 1, total do
		if mask[start] == 0 and not seen[start] then
			local sp, n, border = 1, 0, false
			stack[1] = start
			seen[start] = true
			while sp > 0 do
				local i = stack[sp]
				sp = sp - 1
				n = n + 1
				comp[n] = i
				local x = (i - 1) % w
				local y = (i - 1 - x) // w
				if x == 0 or y == 0 or x == w - 1 or y == h - 1 then border = true end
				if x > 0 and mask[i - 1] == 0 and not seen[i - 1] then seen[i - 1] = true; sp = sp + 1; stack[sp] = i - 1 end
				if x < w - 1 and mask[i + 1] == 0 and not seen[i + 1] then seen[i + 1] = true; sp = sp + 1; stack[sp] = i + 1 end
				if y > 0 and mask[i - w] == 0 and not seen[i - w] then seen[i - w] = true; sp = sp + 1; stack[sp] = i - w end
				if y < h - 1 and mask[i + w] == 0 and not seen[i + w] then seen[i + w] = true; sp = sp + 1; stack[sp] = i + w end
			end
			if not border and n <= maxSize then
				for k = 1, n do mask[comp[k]] = 1 end
			end
		end
	end
	return mask
end

-- ちらつきを均す: 同じ場面 (前後コマとの変化が小さい) で、前後のコマが一致し今のコマだけ違う画素を前後に合わせる
local function smooth_flicker(prev, cur, nxt, total)
	if mask_diff_ratio(prev, cur, total) > CLEAN_SAME_SHOT or mask_diff_ratio(nxt, cur, total) > CLEAN_SAME_SHOT then
		return cur
	end
	local out = {}
	for i = 1, total do
		local a = prev[i]
		out[i] = (a == nxt[i]) and a or cur[i]
	end
	return out
end

local function build_video_trace(info, fps, rows, threshold, mode, startSec, durSec, clean)
	local H = math.max(4, math.min(48, math.floor(rows)))
	fps = math.max(1.0, math.min(30.0, fps))
	mode = math.max(0, math.min(3, math.floor(mode)))
	if mode == 3 then
		threshold = math.max(1, math.min(99, math.floor(threshold)))   -- モード 3 は % 指定
	else
		threshold = math.max(1, math.min(255, math.floor(threshold)))
	end
	startSec = math.max(0.0, startSec)
	durSec = math.max(0.1, math.min(info.duration - startSec, durSec))
	if durSec <= 0.05 then
		Editor:ShowMessage('動画の開始位置が長さを超えています')
		return
	end

	Editor:ShowTip('動画フレームを抽出中...')
	local frames = Editor:DecodeVideoFrames(info, W, H, fps, startSec, durSec)
	if not frames or #frames == 0 then
		Editor:ShowMessage('動画フレームの読み込みに失敗しました')
		return
	end

	local timings = load_timings()
	local t0 = timings[1]
	local bpm0 = t0.bpm
	local rate0 = t0.rate

	local cb = Editor:GetCurrentBeat()
	local startBv = math.max(0.0, beat_val(cb))
	local startMs = beat_to_ms(timings, startBv)
	local uStart, prevScroll = compute_u_and_scroll(timings, startBv)
	local earliestBoundaryMs = find_earliest_boundary_ms(timings)

	-- 各フレームをマスク化し、差分が小さいコマを間引く
	local totalPx = W * H
	local prevMask = nil
	local keyframes = {}
	local skipped = 0

	-- 整形 0: なし / 1: 点と穴 / 2: 点と穴 + ちらつき。前後コマを使うので 3 コマ分だけ持つ
	clean = math.max(0, math.min(2, math.floor(clean or 0)))
	local cache = {}
	local function base_mask(i)
		local m = cache[i]
		if not m then
			m = frame_to_mask(frames[i], W, H, threshold, mode)
			if clean >= 1 then
				m = remove_specks(m, W, H, CLEAN_MIN_BLOB)
				-- 輪郭モードは線に囲まれた小さな隙間も絵の一部なので埋めない
				if mode ~= 1 then m = fill_holes(m, W, H, CLEAN_MAX_HOLE) end
			end
			cache[i] = m
			cache[i - 3] = nil
		end
		return m
	end

	for f = 1, #frames do
		local mask = base_mask(f)
		if clean >= 2 and f > 1 and f < #frames then
			mask = remove_specks(smooth_flicker(base_mask(f - 1), mask, base_mask(f + 1), totalPx), W, H, CLEAN_MIN_BLOB)
		end
		if f == 1 or mask_diff_ratio(prevMask, mask, totalPx) >= DIFF_SKIP_RATIO then
			keyframes[#keyframes + 1] = {
				frameIndex = f - 1,
				mask = mask
			}
			prevMask = mask
		else
			skipped = skipped + 1
		end
	end

	-- コマ送りエフェクトを配置しつつ、各ワイプの目標 u 座標と (cx, pw) を収集
	local rawWipes = {} -- { u, cx, pw }
	local maxU = -1e18
	local curU = uStart
	local epsBeat = 1.0 / DEN

	for k = 1, #keyframes do
		local kf = keyframes[k]
		local frameMs = startMs + (kf.frameIndex / fps) * 1000.0
		local bv = ms_to_beat(timings, frameMs)
		local bStep = make_beat_from_val(bv, DEN)
		local bFreeze = make_beat_from_val(beat_val(bStep) + epsBeat, DEN)
		local bpmK = bpm_at_beat(timings, beat_val(bStep))

		-- scroll:1 + jump (同一拍) → 1/1920拍後に scroll:0 で静止
		local jumpVal = FRAME_STEP_U * (bpm0 / bpmK)
		Editor:AddEffect(bStep, 'scroll', 1.0)
		Editor:AddEffect(bStep, 'jump', jumpVal)
		Editor:AddEffect(bFreeze, 'scroll', 0.0)

		curU = curU + FRAME_STEP_U
		-- bStep -> bFreeze の微小移動分 (約0.26ms) も反映
		local freezeDt = beat_to_ms(timings, beat_val(bFreeze)) - beat_to_ms(timings, beat_val(bStep))
		local frameBaseU = curU + (bpmK / bpm0) * freezeDt
		curU = frameBaseU

		-- 横ランレングス圧縮でワイプ生成
		local mask = kf.mask
		for y = 0, H - 1 do
			local yNorm = (H == 1) and 0.5 or ((H - 1 - y) / (H - 1))
			local wipeU = frameBaseU + yNorm * FRAME_HEIGHT_U
			local row = y * W
			local x = 0
			while x < W do
				if mask[row + x + 1] == 1 then
					local x0 = x
					while x < W and mask[row + x + 1] == 1 do
						x = x + 1
					end
					local x1 = x - 1
					local leftPx = x0 * CELL_W
					local rightPx = math.min(255, (x1 + 1) * CELL_W)
					local cx = math.floor((leftPx + rightPx) * 0.5)
					local pw = math.max(2, rightPx - leftPx)
					rawWipes[#rawWipes + 1] = { wipeU, cx, pw }
					if wipeU > maxU then maxU = wipeU end
				else
					x = x + 1
				end
			end
		end
	end

	if #rawWipes == 0 then
		Editor:ShowMessage('条件に合うピクセルがありませんでした（しきい値やモードを変えてください）')
		return
	end

	-- 動画終了時刻に最後のコマを退場させて元の scroll に戻す
	local endMs = startMs + (#frames / fps) * 1000.0
	local endBv = ms_to_beat(timings, endMs)
	local bEnd = make_beat_from_val(endBv, DEN)
	local bpmEnd = bpm_at_beat(timings, beat_val(bEnd))
	Editor:AddEffect(bEnd, 'scroll', 1.0)
	Editor:AddEffect(bEnd, 'jump', FRAME_STEP_U * (bpm0 / bpmEnd))
	if math.abs(prevScroll - 1.0) > 1e-6 then
		Editor:AddEffect(make_beat_from_val(beat_val(bEnd) + epsBeat, DEN), 'scroll', prevScroll)
	end

	-- 全ワイプを -3500ms 以前のマイナス拍に退避し、-2000ms より前で +jump / -jump 相殺
	local safeJumpBackMs = math.min(-3000.0, earliestBoundaryMs - 500.0)
	local safeLatestNoteMs = math.min(-3500.0, safeJumpBackMs - 500.0)
	local rawJ = math.max(1000.0, maxU - safeLatestNoteMs)
	local jBeats = math.max(1, math.ceil(rawJ / rate0))
	local jumpBaseMs = math.floor(jBeats * rate0 * 1000.0 + 0.5) / 1000.0

	local wipesBulk = {}
	local nOut = 0
	local minTraceMs = 1e18
	local maxTraceMs = -1e18

	for i = 1, #rawWipes do
		local rw = rawWipes[i]
		local traceMs = rw[1] - jumpBaseMs
		local traceBv = t0.bv + (traceMs - t0.ms) / rate0
		local tb = make_beat_from_val(traceBv, DEN)
		local placedMs = beat_to_ms(timings, beat_val(tb))
		if placedMs < minTraceMs then minTraceMs = placedMs end
		if placedMs > maxTraceMs then maxTraceMs = placedMs end
		wipesBulk[nOut + 1] = tb.beat
		wipesBulk[nOut + 2] = tb.numor
		wipesBulk[nOut + 3] = tb.denom
		wipesBulk[nOut + 4] = rw[2]
		wipesBulk[nOut + 5] = rw[3]
		nOut = nOut + 5
	end

	local plusMs = minTraceMs - 500.0
	local plusBv = t0.bv + (plusMs - t0.ms) / rate0
	local bPlus = make_beat_from_val(math.floor(plusBv), 1)
	if beat_to_ms(timings, beat_val(bPlus)) >= minTraceMs - 1.0 then
		bPlus = make_beat_from_val(plusBv - 0.5, 16)
	end

	local upperMs = math.min(-2000.0, earliestBoundaryMs)
	local minusMs = math.min(safeJumpBackMs, math.max(maxTraceMs + 250.0, (maxTraceMs + upperMs) * 0.5))
	local minusBv = t0.bv + (minusMs - t0.ms) / rate0
	local bMinus = make_beat_from_val(minusBv, 192)

	Editor:AddEffect(bPlus, 'jump', jumpBaseMs)
	Editor:AddEffect(bMinus, 'jump', -jumpBaseMs)

	local placed = Editor:AddWipesBulk(wipesBulk) or 0
	Editor:ShowMessage(string.format(
		'トレースワイプ %d 個を配置 (%d/%d コマ使用, 静止 %d コマ間引き)',
		placed, #keyframes, #frames, skipped
	))
end

local function ask_params(info)
	local defDur = math.min(info.duration, 8.0)
	local defStr = string.format('10 20 128 1 0 %.1f 2', defDur)
	local prompt = string.format(
		'動画: %.1f秒 (%dx%d)\nfps 縦段数 しきい値 モード(0:塗/1:輪郭/2:反転/3:割合) 開始秒 長さ秒 [整形]\n(モード3: しきい値 = 暗い方から塗る %% (1〜99))\n(整形: 0=なし 1=点と穴を除去 2=さらにちらつきを抑える。省略時 0。輪郭モードは穴埋めなし)',
		info.duration, info.width, info.height
	)
	Editor:GetUserInput(prompt, defStr, function(s)
		if not s then return end
		local a, b, c, d, e, f = s:match('^%s*([%d%.]+)%s+(%d+)%s+(%d+)%s+(%d+)%s+([%d%.]+)%s+([%d%.]+)')
		local fps, rows, th, mode, st, len = tonumber(a), tonumber(b), tonumber(c), tonumber(d), tonumber(e), tonumber(f)
		if not fps or not rows or not th or not mode or not st or not len then
			Editor:ShowMessage('入力形式が正しくありません (例: 10 20 128 1 0 5.0)')
			return
		end
		local g = s:match('^%s*[%d%.]+%s+%d+%s+%d+%s+%d+%s+[%d%.]+%s+[%d%.]+%s+(%d+)')
		build_video_trace(info, fps, rows, th, mode, st, len, tonumber(g) or 0)
	end)
end

local function pick_video(source)
	Editor:ReadVideoSelect('動画を選択', function(info)
		if not info then return end
		ask_params(info)
	end, source)
end

function Run()
	Editor:GetUserOption('video2trace', {
		'動画からトレースワイプ作成 - 写真 (Photos)',
		'動画からトレースワイプ作成 - ファイル (Files)'
	}, function(sel)
		if sel == 0 then
			pick_video('photo')
		elseif sel == 1 then
			pick_video('file')
		end
	end)
end
