local SLIDE = 2048            -- GetNoteType の戻り値 (スライド)
local MAX_BEAT_DEN = 1048576  -- beat の分母の上限 (これを超える分母は 1/1048576 拍に丸める)
local EPS = 1e-10

-- ---- beat 計算 (beat は {整数部, 分子, 分母} の配列。API とやりとりするときだけ表にする) ----
local function gcd(a, b)
  a = math.abs(a)
  b = math.abs(b)
  while b ~= 0 do
    a, b = b, a % b
  end
  if a == 0 then return 1 end
  return a
end

-- beat (m + n/d) を約分して、buf[o+1], buf[o+2], buf[o+3] に書き込む。
-- 分母が上限を超えるときは 1/1048576 拍に丸める
local function capBeatInto(buf, o, m, n, d)
  if d <= 0 then d = 1 end
  if d <= MAX_BEAT_DEN then
    if n == 0 then
      buf[o + 1] = m
      buf[o + 2] = 0
      buf[o + 3] = 1
      return
    end
    local g = gcd(n, d)
    buf[o + 1] = m
    buf[o + 2] = n / g
    buf[o + 3] = d / g
    return
  end
  local newNum = math.floor(n / d * MAX_BEAT_DEN + 0.5)
  if newNum >= MAX_BEAT_DEN then
    m = m + 1
    newNum = 0
  end
  if newNum == 0 then
    buf[o + 1] = m
    buf[o + 2] = 0
    buf[o + 3] = 1
    return
  end
  local g = gcd(newNum, MAX_BEAT_DEN)
  buf[o + 1] = m
  buf[o + 2] = newNum / g
  buf[o + 3] = MAX_BEAT_DEN / g
end

local function capBeat(m, n, d)
  local t = {}
  capBeatInto(t, 0, m, n, d)
  return t
end

local function beatPoint(b) return b[1] + b[2] / b[3] end

-- 演算前に (m, n, d) を 0 <= n < d かつ 1 <= d <= MAX_BEAT_DEN に正規化し、
-- 通分時の積が 64bit 符号付き整数上限を超えないようにする (最大でも ~2^41)。
local function normBeatParts(m, n, d)
  if d == nil or d <= 0 then d = 1 end
  if n == nil then n = 0 end
  if m == nil then m = 0 end
  if n < 0 or n >= d then
    local q = math.floor(n / d)
    m = m + q
    n = n - q * d
  end
  if d > MAX_BEAT_DEN then
    local newNum = math.floor(n / d * MAX_BEAT_DEN + 0.5)
    if newNum >= MAX_BEAT_DEN then
      m = m + 1
      newNum = 0
    end
    n = newNum
    d = MAX_BEAT_DEN
  end
  if n == 0 then return m, 0, 1 end
  local g = gcd(n, d)
  return m, math.floor(n / g), math.floor(d / g)
end

-- b1 - b2 (結果が負になってもよい。整数部がマイナス、分子は 0 以上の「マイナス beat」の形で返す)
-- 装飾の始点が本体より早いとき、相対 beat はマイナスになる。0 に丸めると枝の形が変わってしまう
-- 整数部と分数部を分離し、事前約分した最小公倍数で通分することで 64bit 整数ラップアラウンドを防ぐ。
local function beatDiff(b1, b2)
  local m1, n1, d1 = normBeatParts(b1[1], b1[2], b1[3])
  local m2, n2, d2 = normBeatParts(b2[1], b2[2], b2[3])
  local g = gcd(d1, d2)
  local d1g = math.floor(d1 / g)
  local d2g = math.floor(d2 / g)
  local den = d1g * d2
  local dm = m1 - m2
  local dn = n1 * d2g - n2 * d1g
  if dn < 0 then
    dn = dn + den
    dm = dm - 1
  end
  if not SLIDE_JOIN_ALLOW_NEGATIVE_DIFF and dm < 0 then
    return { 0, 0, 1 }
  end
  return capBeat(dm, dn, den)
end

-- b1 + b2 (b1 が負の相対 beat でもよい)
local function beatAdd(b1, b2)
  local m1, n1, d1 = normBeatParts(b1[1], b1[2], b1[3])
  local m2, n2, d2 = normBeatParts(b2[1], b2[2], b2[3])
  local g = gcd(d1, d2)
  local d1g = math.floor(d1 / g)
  local d2g = math.floor(d2 / g)
  local den = d1g * d2
  local num = n1 * d2g + n2 * d1g
  local carry = 0
  if num >= den then
    carry = math.floor(num / den)
    num = num - carry * den
  end
  return capBeat(m1 + m2 + carry, num, den)
end

-- (m1 n1/d1) + (m2 n2/d2) を buf[o+1..o+3] に書き込む。beatAdd と同じ計算 (seg の点ごとに表を作らないための版)
local function beatAddInto(buf, o, m1, n1, d1, m2, n2, d2)
  m1, n1, d1 = normBeatParts(m1, n1, d1)
  m2, n2, d2 = normBeatParts(m2, n2, d2)
  local g = gcd(d1, d2)
  local d1g = math.floor(d1 / g)
  local d2g = math.floor(d2 / g)
  local den = d1g * d2
  local num = n1 * d2g + n2 * d1g
  local carry = 0
  if num >= den then
    carry = math.floor(num / den)
    num = num - carry * den
  end
  capBeatInto(buf, o, m1 + m2 + carry, num, den)
end

-- ---- エディタとのやりとり ----
local function readBeat(t)
  local d = t.denom
  if d == nil or d < 1 then d = 1 end
  return { t.beat or 0, t.numor or 0, d }
end

-- Editor の「ノーツの配列」(.Length と 0 始まりの添字) を、Lua の普通の配列にする
local function toList(arr)
  local list = {}
  if arr ~= nil then
    for i = 0, arr.Length - 1 do
      list[#list + 1] = arr[i]
    end
  end
  return list
end

-- このエディタ独自の「まとめて読み書きする」API があるか (無い環境では、seg を1個ずつ読み書きする)
local HAS_BULK_READ = Editor.GetNoteSlideBodyAll ~= nil
local HAS_BULK_WRITE = Editor.ReplaceNoteSlideBody ~= nil
local HAS_BULK_DELETE = Editor.DeleteNotes ~= nil

-- 「順番に選択」(Order ボタン) でタップした順のノーツ。この機能が無い環境では空
local function orderNotes()
  if Editor.GetOrderNotes == nil then return {} end
  return toList(Editor:GetOrderNotes())
end

local function clearOrder()
  if Editor.ClearOrderNotes ~= nil then Editor:ClearOrderNotes() end
end

-- スライド1本の seg を全部読む。戻り値は (平らな配列, seg の数)。
-- 平らな配列は「整数部, 分子, 分母, x」を seg の数だけ並べたもの
local function readSegs(note)
  if HAS_BULK_READ then
    -- 1回の往復で受け取る (seg を1個ずつ読むと、何万個もあるとき遅い)
    local flat = Editor:GetNoteSlideBodyAll(note)
    return flat, flat.Length
  end
  local flat = {}
  local o = 0
  local segCount = Editor:GetNoteSlideBodyCount(note)
  for k = 0, segCount - 1 do
    local b = readBeat(Editor:GetNoteSlideBodyBeat(note, k))
    flat[o + 1] = b[1]
    flat[o + 2] = b[2]
    flat[o + 3] = b[3]
    flat[o + 4] = Editor:GetNoteSlideBodyX(note, k)
    o = o + 4
  end
  return flat, segCount
end

-- ノーツの一覧から、スライドだけを読み出す。同じノーツは1回だけ。
-- 始点・x は数値にして持つ。seg は平らな配列 (flat) と seg の数 (cnt)。order = 一覧の中での位置
local function readSlides(notes)
  local list = {}
  local seen = {}
  for i = 1, #notes do
    local note = notes[i]
    if not seen[note] then
      seen[note] = true
      if Editor:GetNoteType(note) == SLIDE then
        local startBeat = readBeat(Editor:GetNoteBeat(note, true))
        local flat, cnt = readSegs(note)
        list[#list + 1] = {
          note = note,
          beat = startBeat,
          point = beatPoint(startBeat),
          x = Editor:GetNoteX(note),
          flat = flat,
          cnt = cnt,
          order = #list + 1
        }
      end
    end
  end
  return list
end

-- 始点 beat の早い順に並べる (同じ beat なら、一覧での並びのまま)
local function sortByStart(list)
  table.sort(list, function(a, b)
    if a.point ~= b.point then return a.point < b.point end
    return a.order < b.order
  end)
end

-- list から main を除いたもの
local function without(list, main)
  local out = {}
  for i = 1, #list do
    if list[i].note ~= main.note then out[#out + 1] = list[i] end
  end
  return out
end

-- 本体スライドの seg を out (平らな配列。seg が count 個) に置き換えて、本体以外のスライドを消す。「順番に選択」はリセットする
local function commit(main, out, count, slides)
  if HAS_BULK_WRITE then
    -- 並べ替えずに、1回の往復で丸ごと置き換える (beat が行ったり来たりする seg も、そのまま残る)
    Editor:ReplaceNoteSlideBody(main.note, out)
  else
    Editor:DeleteNoteSlideBody(main.note)
    -- 並べ替えずに、足した順のまま末尾に足す (beat が行ったり来たりする seg も、そのまま残る)
    local add = Editor.AppendNoteSlideBody ~= nil and Editor.AppendNoteSlideBody or Editor.AddNoteSlideBody
    local o = 0
    for i = 1, count do
      add(Editor, main.note, { beat = out[o + 1], numor = out[o + 2], denom = out[o + 3] })
      Editor:SetNoteSlideBodyX(main.note, i - 1, out[o + 4])
      o = o + 4
    end
  end
  local doomed = {}
  for i = 1, #slides do
    if slides[i] ~= main then doomed[#doomed + 1] = slides[i].note end
  end
  if HAS_BULK_DELETE then
    if #doomed > 0 then Editor:DeleteNotes(doomed) end
  else
    for i = 1, #doomed do Editor:DeleteNote(doomed[i]) end
  end
  clearOrder()
end
