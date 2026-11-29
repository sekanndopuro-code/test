--[[
  終点と始点を繋げる  (editor.html の「終点と始点を繋げる」をプラグイン化)

  使い方: 結合したいスライドを2個以上選んで実行する。
    ・「順番に選択」(Order ボタン) で選んだスライドがあれば、それを使う。無ければ、選択中 (LASSO・タップ) のスライドを使う
  選んだスライドを「始点 beat が早い順」に並べて (同じ beat のときは、選んだ並びのまま)、
  前のスライドの終点 → 次のスライドの始点 を一直線に繋いで、最も早いスライド1本にまとめる (ほかのスライドは消える)。
  各スライドの中の seg の並び (逆走・折り返し・マイナス beat) には一切手を付けない。
  境目の beat が重複しても、そのまま残す (バグスライドを許す)。

  速さ (seg が何万個もあるとき):
    ・Editor の呼び出しを seg ごとにやると、往復が多すぎて遅い。
      このエディタ独自の GetNoteSlideBodyAll / ReplaceNoteSlideBody / DeleteNotes があれば、スライド1本につき1回の往復で済ませる。
      (本物の Malody V などでは、これらが無いので、従来どおり seg を1個ずつ読み書きする)
    ・seg ごとに Lua の表を作ると重いので、seg は「整数部, 分子, 分母, x」を4つずつ並べた平らな配列で持つ
]]
PluginName='終点と始点を繋げる'
PluginMode=7
PluginType=0

local SLIDE_JOIN_ALLOW_NEGATIVE_DIFF = false
-- @include _common/slide_join.lua

local function mergeSequential(ordered)
  local main = ordered[1]
  local out = {}
  local o = 0
  local count = 0
  for i = 1, #ordered do
    local slide = ordered[i]
    local offsetX = slide.x - main.x
    local base = beatDiff(slide.beat, main.beat)
    local bm, bn, bd = base[1], base[2], base[3]
    if i > 1 then
      -- 前のスライドの終点 → このスライドの始点、を繋ぐ点
      out[o + 1] = bm
      out[o + 2] = bn
      out[o + 3] = bd
      out[o + 4] = offsetX
      o = o + 4
      count = count + 1
    end
    local flat = slide.flat
    local f = 0
    for j = 1, slide.cnt do
      beatAddInto(out, o, flat[f + 1], flat[f + 2], flat[f + 3], bm, bn, bd)
      out[o + 4] = flat[f + 4] + offsetX
      o = o + 4
      f = f + 4
    end
    count = count + slide.cnt
  end
  commit(main, out, count, ordered)
end

function Run()
  -- 「順番に選択」があればそれを、無ければ選択中のスライドを使う
  local orderList = orderNotes()
  local slides
  if #orderList >= 1 then
    slides = readSlides(orderList)
  else
    slides = readSlides(toList(Editor:GetSelectNotes()))
  end
  if #slides < 2 then
    Editor:ShowTip('スライドを2個以上選んでください（「順番に選択」または選択で）')
    return
  end
  sortByStart(slides)
  Editor:StartBatch()
  local ok, err = pcall(mergeSequential, slides)
  Editor:FinishBatch()
  if not ok then
    Editor:ShowTip('❌ 終点と始点を繋げるのに失敗しました: ' .. tostring(err))
    return
  end
  Editor:ShowTip('✅ 終点と始点を繋げる: ' .. #slides .. '個を時系列順に結合しました')
end
