--[[
  枝分かれ敷  (editor.html の「枝分かれ敷」をプラグイン化)

  「本体(幹)」に、ほかのスライドを「枝(装飾)」として、一筆書きで結合する。
  枝は、幹の上のその枝の終点にあたる位置から、枝を逆走して始点へ → 枝を順行して終点へ → 幹へ戻る、とたどる。
  枝を差し込む位置は、幹の seg の通り道の上で自動で計算される。ほかのスライドは消える。

  使い方 (どれか):
    ・「順番に選択」(Order ボタン) でスライドを2本以上選ぶ → 始点がいちばん早いスライドが幹、残りが枝
      (同じ beat のときは、選んだ順の早いほうが幹)
    ・「順番に選択」で本体を1本選んで、LASSO などで装飾にするスライドも選ぶ → 選んだ本体が幹、装飾は始点 beat の早い順
      (装飾の始点が本体より早くてもよい。その部分はマイナス beat の seg になる)
    ・「順番に選択」を使わず、LASSO などでスライドを2本以上選ぶ → 始点がいちばん早いスライドが幹
  境目の beat が重複しても、そのまま残す (バグスライドを許す)。

  速さ (seg が何万個もあるとき):
    ・Editor の呼び出しを seg ごとにやると、往復が多すぎて遅い (30分かかることもあった)。
      このエディタ独自の GetNoteSlideBodyAll / ReplaceNoteSlideBody / DeleteNotes があれば、スライド1本につき1回の往復で済ませる。
      (本物の Malody V などでは、これらが無いので、従来どおり seg を1個ずつ読み書きする)
    ・seg ごとに Lua の表を作ると重いので、seg は「整数部, 分子, 分母, x」を4つずつ並べた平らな配列で持つ
      (seg の k 番目 (1 始まり) は、添字 4*(k-1)+1 〜 4*(k-1)+4)。

  すでに枝分かれ敷を使ったスライドも、幹にも枝にもできる。
    ・幹: いま付いている枝の周回はそのまま残して、新しい枝を幹の通り道の正しい位置へ差し込む
      (幹の通り道 = beat が前の seg より先へ進む seg だけを拾った折れ線。beat が戻る周回は通り道に入れない)
    ・枝: 枝の中の周回ごと、逆走 → 順行でたどる
]]
PluginName='枝分かれ敷'
PluginMode=7
PluginType=0
PluginRequire='6.4.2'

local SLIDE_JOIN_ALLOW_NEGATIVE_DIFF = true
-- @include _common/slide_join.lua

-- ---- 幹の通り道 ----

-- 幹の「通り道(骨格)」: beat が、それまでの最大より先へ進む seg だけを拾った、時系列順の折れ線。
-- head は point 0 / relX 0。idx = 元の seg の番号 (head は 0)。n = 点の数。
-- すでに枝が付いている幹でも、枝の周回(beat が戻る部分)は通り道に入らない。
-- 点ごとに表を作らず、point / relX / idx を別々の配列で持つ
local function buildSkeleton(flat, cnt)
  local sp, sx, si = { 0 }, { 0 }, { 0 }
  local n = 1
  local frontier = 0
  local o = 0
  for i = 1, cnt do
    local p = flat[o + 1] + flat[o + 2] / flat[o + 3]
    if p > frontier + EPS then
      n = n + 1
      sp[n] = p
      sx[n] = flat[o + 4]
      si[n] = i
      frontier = p
    end
    o = o + 4
  end
  return { point = sp, relX = sx, idx = si, n = n }
end

-- 幹の相対 x を、任意の point (相対 beat) で補間して求める
-- (通り道の point は先へ進む一方なので、target 以上になる最初の点を二分探索で探す)
local function getRelXAt(sk, target)
  local n = sk.n
  local sp, sx = sk.point, sk.relX
  if n == 1 then return sx[1] end
  if target <= sp[1] then return sx[1] end
  if target >= sp[n] then return sx[n] end
  local lo, hi = 2, n
  while lo < hi do
    local mid = math.floor((lo + hi) / 2)
    if sp[mid] >= target then hi = mid else lo = mid + 1 end
  end
  local p1, p2 = sp[lo - 1], sp[lo]
  if math.abs(p2 - p1) < EPS then return sx[lo] end
  local t = (target - p1) / (p2 - p1)
  return sx[lo - 1] + (sx[lo] - sx[lo - 1]) * t
end

-- 枝の周回を差し込む位置。「元の seg の slot 番目の直前」に入れる (segCount + 1 なら末尾)。
--   ・幹の途中            : その point を含む区間の、次に進む seg の直前
--                           (その手前に付いている既存の周回のあと)
--   ・幹の終点ちょうど    : 終点の seg の直後 (終点にぶら下がっている既存の周回の前)
--   ・幹の終点より未来    : 末尾 (既存の周回のあと)
local function findSlot(sk, point, segCount)
  local sp = sk.point
  -- point + EPS 以下の、いちばん後ろの点 (二分探索。無ければ 1)
  local k = 1
  local lo, hi = 1, sk.n
  local limit = point + EPS
  while lo <= hi do
    local mid = math.floor((lo + hi) / 2)
    if sp[mid] <= limit then
      k = mid
      lo = mid + 1
    else
      hi = mid - 1
    end
  end
  if k < sk.n then
    return sk.idx[k + 1]
  end
  if point > sp[k] + EPS then
    return segCount + 1
  end
  return sk.idx[k] + 1
end

-- 枝 1 本ぶんの周回を作る
local function makeLoop(main, br, sk, segCount)
  local flat, cnt = br.flat, br.cnt
  local offsetX = br.x - main.x
  local offsetBeat = beatDiff(br.beat, main.beat)   -- マイナスになることもある

  local lastBeat = { 0, 0, 1 }
  local endX = 0
  if cnt > 0 then
    local g = (cnt - 1) * 4
    lastBeat = { flat[g + 1], flat[g + 2], flat[g + 3] }
    endX = flat[g + 4]
  end

  -- 枝の中でいちばん遅い beat。ふつうは終点と同じ。
  -- すでに枝分かれ敷を使った枝は、終点より先まで周回していることがある。
  -- そのときは、いちばん遅い beat を幹との接続点にして、周回が幹の「未来」にはみ出さないようにする
  local topBeat = lastBeat
  local topPoint = beatPoint(lastBeat)
  local o = 0
  for j = 1, cnt do
    local p = flat[o + 1] + flat[o + 2] / flat[o + 3]
    if p > topPoint + EPS then
      topBeat = { flat[o + 1], flat[o + 2], flat[o + 3] }
      topPoint = p
    end
    o = o + 4
  end
  if topPoint < -EPS then
    topBeat = { 0, 0, 1 }
    topPoint = 0
  end
  local stub = topPoint > beatPoint(lastBeat) + EPS

  local attachBeat = beatAdd(offsetBeat, topBeat)
  local point = beatPoint(attachBeat)
  return {
    br = br,
    offsetX = offsetX,
    offsetBeat = offsetBeat,
    endX = offsetX + endX,
    attachBeat = attachBeat,
    point = point,
    trunkX = math.floor(getRelXAt(sk, point)),
    stub = stub,
    slot = findSlot(sk, point, segCount)
  }
end

-- 周回を out の o+1 以降に書き出して、書き終えた位置を返す (out は平らな配列。tmp は作業用の平らな配列)
-- 幹の上の枝の終点へ → 枝を逆走 → 枝の始点 → 枝を順行 → 幹へ戻る
local function emitLoop(out, o, lp, tmp)
  local br = lp.br
  local flat, cnt = br.flat, br.cnt
  local ob, ox = lp.offsetBeat, lp.offsetX
  local obm, obn, obd = ob[1], ob[2], ob[3]
  local ab = lp.attachBeat
  local abm, abn, abd = ab[1], ab[2], ab[3]
  local trunkX, endX = lp.trunkX, lp.endX
  local stub = lp.stub

  out[o + 1] = abm
  out[o + 2] = abn
  out[o + 3] = abd
  out[o + 4] = trunkX
  o = o + 4
  if stub then
    out[o + 1] = abm
    out[o + 2] = abn
    out[o + 3] = abd
    out[o + 4] = endX
    o = o + 4
  end

  -- 枝の点は、逆走でも順行でも同じ位置なので、1回だけ計算して tmp に置く
  local t = 0
  local f = 0
  for j = 1, cnt do
    beatAddInto(tmp, t, obm, obn, obd, flat[f + 1], flat[f + 2], flat[f + 3])
    tmp[t + 4] = ox + flat[f + 4]
    t = t + 4
    f = f + 4
  end

  -- 枝を逆走
  t = (cnt - 1) * 4
  for j = cnt, 1, -1 do
    out[o + 1] = tmp[t + 1]
    out[o + 2] = tmp[t + 2]
    out[o + 3] = tmp[t + 3]
    out[o + 4] = tmp[t + 4]
    o = o + 4
    t = t - 4
  end

  -- 枝の始点
  out[o + 1] = obm
  out[o + 2] = obn
  out[o + 3] = obd
  out[o + 4] = ox
  o = o + 4

  -- 枝を順行
  t = 0
  for j = 1, cnt do
    out[o + 1] = tmp[t + 1]
    out[o + 2] = tmp[t + 2]
    out[o + 3] = tmp[t + 3]
    out[o + 4] = tmp[t + 4]
    o = o + 4
    t = t + 4
  end

  if stub then
    out[o + 1] = abm
    out[o + 2] = abn
    out[o + 3] = abd
    out[o + 4] = endX
    o = o + 4
  end
  out[o + 1] = abm
  out[o + 2] = abn
  out[o + 3] = abd
  out[o + 4] = trunkX
  return o + 4
end

-- 幹の seg 列に、枝の周回を差し込んだ新しい seg 列 (平らな配列) と、その seg の数を作る
-- 元の seg は、並びも中身もそのまま (すでに付いている枝の周回も含めて) 残る
local function buildNewSegs(main, branches)
  local flat, segCount = main.flat, main.cnt
  local sk = buildSkeleton(flat, segCount)
  local trunkEnd = sk.point[sk.n]

  local loops = {}
  local needCap = false
  for i = 1, #branches do
    local lp = makeLoop(main, branches[i], sk, segCount)
    lp.seq = i
    loops[#loops + 1] = lp
    if segCount > 0 and lp.point > trunkEnd + EPS then needCap = true end
  end

  -- 差し込み位置の順。同じ位置なら、幹の上で早いほうから
  table.sort(loops, function(a, b)
    if a.slot ~= b.slot then return a.slot < b.slot end
    if math.abs(a.point - b.point) > EPS then return a.point < b.point end
    return a.seq < b.seq
  end)

  local out = {}
  local tmp = {}
  local o = 0
  local f = 0
  local li = 1
  for i = 1, segCount + 1 do
    while li <= #loops and loops[li].slot == i do
      o = emitLoop(out, o, loops[li], tmp)
      li = li + 1
    end
    if i <= segCount then
      out[o + 1] = flat[f + 1]
      out[o + 2] = flat[f + 2]
      out[o + 3] = flat[f + 3]
      out[o + 4] = flat[f + 4]
      o = o + 4
      f = f + 4
    end
  end
  -- 枝が幹の終点より未来にあるときは、最後に元の終点で蓋をする
  if needCap then
    local g = (segCount - 1) * 4
    out[o + 1] = flat[g + 1]
    out[o + 2] = flat[g + 2]
    out[o + 3] = flat[g + 3]
    out[o + 4] = flat[g + 4]
    o = o + 4
  end
  return out, o / 4
end

local function mergeBranches(main, branches)
  local out, count = buildNewSegs(main, branches)
  local all = { main }
  for _, br in ipairs(branches) do all[#all + 1] = br end
  commit(main, out, count, all)
end

function Run()
  local orderList = orderNotes()
  local main
  local branches
  if #orderList >= 2 then
    -- 手動: 「順番に選択」で選んだスライドのうち、始点がいちばん早いものが幹 (同じ beat なら選んだ順の早いほう)
    local slides = readSlides(orderList)
    sortByStart(slides)
    main = slides[1]
    branches = {}
    for i = 2, #slides do branches[#branches + 1] = slides[i] end
  else
    local selected = readSlides(toList(Editor:GetSelectNotes()))
    sortByStart(selected)
    if #orderList == 1 then
      -- 自動: 「順番に選択」の1本が幹。選択中のほかのスライドが枝 (始点 beat の早い順)
      local ordered = readSlides(orderList)
      if #ordered == 0 then
        Editor:ShowTip('本体のスライドが見つかりません')
        return
      end
      main = ordered[1]
      branches = without(selected, main)
    else
      -- 「順番に選択」なし: 選択中のスライド。いちばん始点が早いものが幹
      main = selected[1]
      branches = {}
      for i = 2, #selected do branches[#branches + 1] = selected[i] end
    end
  end
  if main == nil or #branches < 1 then
    Editor:ShowTip('スライドを2本以上選んでください（本体 + 装飾。「順番に選択」で本体を選び、LASSO で装飾を選んでもよい）')
    return
  end
  Editor:StartBatch()
  local ok, err = pcall(mergeBranches, main, branches)
  Editor:FinishBatch()
  if not ok then
    Editor:ShowTip('❌ 枝分かれ結合に失敗しました: ' .. tostring(err))
    return
  end
  Editor:ShowTip('✅ 枝分かれ結合: ' .. (#branches + 1) .. '本を処理しました')
end
