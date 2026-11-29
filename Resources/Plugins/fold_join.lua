--[[
  折り返し敷  (editor.html の「折り返し敷」をプラグイン化)

  行ったり来たりしながら、一筆書きでスライドを1本に結合する (1本目は順行、2本目は逆走して始点へ、3本目はまた順行…)。
  結合したスライドのうち、1番目が「本体」(判定が残る)で、ほかのスライドは消える。

  使い方 (どれか):
    ・「順番に選択」(Order ボタン) でスライドを2本以上選ぶ → 選んだ順どおりに結合する (1番目が本体)
    ・「順番に選択」で本体を1本選んで、LASSO などで装飾にするスライドも選ぶ → 装飾は始点 beat の早い順に結合する
    ・「順番に選択」を使わず、LASSO などでスライドを2本以上選ぶ → 始点がいちばん早いスライドが本体、残りは始点 beat の早い順
  境目の beat が重複しても、そのまま残す (バグスライドを許す)。

  速さ (seg が何万個もあるとき):
    ・Editor の呼び出しを seg ごとにやると、往復が多すぎて遅い。
      このエディタ独自の GetNoteSlideBodyAll / ReplaceNoteSlideBody / DeleteNotes があれば、スライド1本につき1回の往復で済ませる。
      (本物の Malody V などでは、これらが無いので、従来どおり seg を1個ずつ読み書きする)
    ・seg ごとに Lua の表を作ると重いので、seg は「整数部, 分子, 分母, x」を4つずつ並べた平らな配列で持つ
]]
PluginName='折り返し敷'
PluginMode=7
PluginType=0

local SLIDE_JOIN_ALLOW_NEGATIVE_DIFF = false
-- @include _common/slide_join.lua

local function mergeJoin(targets)
  local main = targets[1]
  local out = {}
  local o = 0
  local count = 0
  for i = 1, #targets do
    local slide = targets[i]
    local offsetX = slide.x - main.x
    local base = beatDiff(slide.beat, main.beat)
    local bm, bn, bd = base[1], base[2], base[3]
    local flat, cnt = slide.flat, slide.cnt
    if (i - 1) % 2 == 0 then
      -- 順行
      if i > 1 then
        out[o + 1] = bm
        out[o + 2] = bn
        out[o + 3] = bd
        out[o + 4] = offsetX
        o = o + 4
        count = count + 1
      end
      local f = 0
      for j = 1, cnt do
        beatAddInto(out, o, flat[f + 1], flat[f + 2], flat[f + 3], bm, bn, bd)
        out[o + 4] = flat[f + 4] + offsetX
        o = o + 4
        f = f + 4
      end
    else
      -- 逆走して、このスライドの始点へ戻る
      local f = (cnt - 1) * 4
      for j = cnt, 1, -1 do
        beatAddInto(out, o, flat[f + 1], flat[f + 2], flat[f + 3], bm, bn, bd)
        out[o + 4] = flat[f + 4] + offsetX
        o = o + 4
        f = f - 4
      end
      out[o + 1] = bm
      out[o + 2] = bn
      out[o + 3] = bd
      out[o + 4] = offsetX
      o = o + 4
      count = count + 1
    end
    count = count + cnt
  end
  commit(main, out, count, targets)
end

function Run()
  local orderList = orderNotes()
  local targets
  if #orderList >= 2 then
    -- 手動: 「順番に選択」で選んだ順どおり (1番目が本体)
    targets = readSlides(orderList)
  else
    local selected = readSlides(toList(Editor:GetSelectNotes()))
    sortByStart(selected)
    if #orderList == 1 then
      -- 自動: 「順番に選択」の1本が本体。選択中のほかのスライドが装飾 (始点 beat の早い順)
      local ordered = readSlides(orderList)
      if #ordered == 0 then
        Editor:ShowTip('本体のスライドが見つかりません')
        return
      end
      local main = ordered[1]
      targets = { main }
      local decos = without(selected, main)
      for i = 1, #decos do targets[#targets + 1] = decos[i] end
    else
      -- 「順番に選択」なし: 選択中のスライド。いちばん始点が早いものが本体
      targets = selected
    end
  end
  if #targets < 2 then
    Editor:ShowTip('結合するスライドを2本以上選んでください（「順番に選択」で順番を付けるか、本体のほかに装飾も選ぶ）')
    return
  end
  Editor:StartBatch()
  local ok, err = pcall(mergeJoin, targets)
  Editor:FinishBatch()
  if not ok then
    Editor:ShowTip('❌ 折り返し結合に失敗しました: ' .. tostring(err))
    return
  end
  Editor:ShowTip('✅ 折り返し結合: ' .. #targets .. '本を処理しました')
end
