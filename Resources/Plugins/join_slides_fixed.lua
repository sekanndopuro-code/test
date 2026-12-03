-- =========================================================
-- Author: Physic (revised, fix v1.2.0)
-- Base  : Join.lua (v1.0.0) / join_slides_revised.lua (v1.1.0)
-- Version: 1.2.0
--
-- v1.1.0 からの変更点:
--   境目でXが異なる同一Beat点が「3点以上連続するクラスタ」に
--   なった場合、または元々の中継点間隔が1/96拍未満だった場合に、
--   安全チェック(shiftedY > prevPrevY)に引っかかってシフトが
--   丸ごとキャンセルされ、ガチ直角(未シフトの完全重複Beat)が
--   残ってしまう不具合を修正。
--
--   修正方針:
--     ・同一Beatが連続する「クラスタ」をまとめて検出する
--     ・クラスタ内の点数(n)に応じて、1/96拍という幅を
--       均等に分割して各点へ割り振る(合計シフト幅は従来と同じ)
--     ・手前の点との間隔がそれより狭い場合は、間隔に収まる範囲
--       まで動的にステップ幅を縮小する(丸ごと諦めない)
--     ・間隔が実質ゼロで安全にずらせない極限ケースのみ、
--       警告を出してシフト無しのまま並べる(クラッシュ・逆転防止)
-- =========================================================

------------------------------------------------------------
-- プラグイン情報
------------------------------------------------------------
PluginName = 'Join Slides (Fixed)'
PluginMode = 7
PluginType = 0
PluginRequire = '6.4.2'

------------------------------------------------------------
-- グローバル変数定義
------------------------------------------------------------
local NoteType = {
    Tap = 1,
    Wipe = 1024,
    Slide = 2048
}

-- 疑似直角を作るための基本オフセット幅の分母(1/96拍相当)
local BASE_EPSILON_DENOM = 96
local TOLERANCE = 1e-6


function Run()
    local selectedNotes = Editor:GetSelectNotes()
    local notesCount = selectedNotes == nil and 0 or selectedNotes.Length
    local mainSlide = nil
    local segmentsList = {}

    if notesCount < 2 then
        Editor:ShowMessage('Please select two or more slide notes.')
        return
    end

    mainSlide = selectedNotes[0]
    for i = 0, notesCount - 1 do
        local note = selectedNotes[i]
        if Editor:GetNoteType(note) ~= NoteType.Slide then
            Editor:ShowMessage('Only slide notes can be joined.')
            return
        end
        if BeatToPoint(Editor:GetNoteBeat(note, true)) < BeatToPoint(Editor:GetNoteBeat(mainSlide, true)) then
            mainSlide = note
        end
    end

    Editor:StartBatch()

    local hasBulkRead = Editor.GetNoteSlideBodyAll ~= nil
    local hasBulkWrite = Editor.ReplaceNoteSlideBody ~= nil
    local hasBulkDelete = Editor.DeleteNotes ~= nil

    local mainStartBeat = Editor:GetNoteBeat(mainSlide, true)
    local doomed = {}

    for i = 0, notesCount - 1 do
        local note = selectedNotes[i]
        local noteStartBeat = Editor:GetNoteBeat(note, true)
        local noteX = Editor:GetNoteX(note)

        -- セグメント情報を保存 (Rank=0: 経路上の点/終点)
        if hasBulkRead then
            local flat = Editor:GetNoteSlideBodyAll(note)
            local segmentsCount = flat.Length
            local o = 0
            for _ = 1, segmentsCount do
                local relBeat = { beat = flat[o + 1], numor = flat[o + 2], denom = flat[o + 3] }
                local segBeat = Editor:BeatAdd(noteStartBeat, relBeat)
                table.insert(segmentsList, {
                    X = noteX + flat[o + 4],
                    Beat = segBeat,
                    Y = BeatToPoint(segBeat),
                    Rank = 0
                })
                o = o + 4
            end
        else
            local segmentsCount = Editor:GetNoteSlideBodyCount(note)
            for seg = 0, segmentsCount - 1 do
                local segBeat = Editor:BeatAdd(noteStartBeat, Editor:GetNoteSlideBodyBeat(note, seg))
                table.insert(segmentsList, {
                    X = noteX + Editor:GetNoteSlideBodyX(note, seg),
                    Beat = segBeat,
                    Y = BeatToPoint(segBeat),
                    Rank = 0
                })
            end
        end

        -- メインのスライド以外は始点の情報も保存 (Rank=1: 次ノーツの開始点)
        if note ~= mainSlide then
            table.insert(segmentsList, {
                X = noteX,
                Beat = noteStartBeat,
                Y = BeatToPoint(noteStartBeat),
                Rank = 1
            })
            doomed[#doomed + 1] = note
        end
    end

    -- Y(Beat)昇順。Yが同値の場合はRank昇順
    -- (前のノーツの終点 → 次のノーツの始点、の順番になるように)
    table.sort(segmentsList, function(a, b)
        if math.abs(a.Y - b.Y) > TOLERANCE then
            return a.Y < b.Y
        end
        return a.Rank < b.Rank
    end)

    ------------------------------------------------------------
    -- パス1: 完全に同一の点(拍もXも同じ)のみスキップする。
    -- 拍が同じでXが異なる点は、この時点では消さずに全て残す。
    ------------------------------------------------------------
    local merged = {}
    for i = 1, #segmentsList do
        local seg = segmentsList[i]
        if #merged == 0 then
            table.insert(merged, seg)
        else
            local prev = merged[#merged]
            local isTrueDup = (math.abs(seg.Y - prev.Y) <= TOLERANCE)
                           and (math.abs(seg.X - prev.X) <= TOLERANCE)
            if not isTrueDup then
                table.insert(merged, seg)
            end
        end
    end

    ------------------------------------------------------------
    -- パス2: 同一Beatが連続する「クラスタ」ごとに、疑似直角用の
    -- 微小オフセットをクラスタ内の点数に応じて均等に割り振る。
    -- (クラスタが2点なら従来通り1点だけ1/96ずれるのと同じ結果になる)
    ------------------------------------------------------------
    local finalized = {}
    local i = 1
    while i <= #merged do
        local j = i
        while j < #merged and math.abs(merged[j + 1].Y - merged[i].Y) <= TOLERANCE do
            j = j + 1
        end
        local clusterSize = j - i + 1

        if clusterSize == 1 then
            table.insert(finalized, merged[i])
        else
            -- クラスタ手前の点との実際の間隔(拍のPoint換算)
            local prevY = (#finalized > 0) and finalized[#finalized].Y or -math.huge
            local availableGap = merged[i].Y - prevY

            -- 基本の合計シフト幅は1/96拍。安全マージンとして
            -- 利用可能な間隔の半分までしか使わないようにする。
            local baseTotalShift = 1 / BASE_EPSILON_DENOM
            local safeTotalShift = math.min(baseTotalShift, math.max(0, availableGap - TOLERANCE) * 0.5)

            if safeTotalShift <= TOLERANCE then
                -- 手前の点と間隔がほぼゼロで、安全にずらせない極限ケース。
                -- シフトはせず、そのまま並べる(順序崩壊やクラッシュだけは防ぐ)。
                Editor:ShowTip('Join Slides: some overlapping points could not be offset safely (spacing too tight).')
                for k = i, j do
                    table.insert(finalized, merged[k])
                end
            else
                -- クラスタ内の(clusterSize-1)個の間隔ぶん、
                -- safeTotalShiftを均等に分割した分母を作る
                local stepDenom = math.ceil((clusterSize - 1) / safeTotalShift)
                if stepDenom < 1 then stepDenom = 1 end

                for k = i, j do
                    local offsetSteps = (j - k) -- 最後の点(=真の境界Beat)は0
                    local seg = merged[k]
                    if offsetSteps == 0 then
                        table.insert(finalized, seg)
                    else
                        local shiftBeat = { beat = 0, numor = offsetSteps, denom = stepDenom }
                        local shiftedBeat = Editor:BeatMinus(seg.Beat, shiftBeat)
                        table.insert(finalized, {
                            X = seg.X,
                            Beat = shiftedBeat,
                            Y = BeatToPoint(shiftedBeat),
                            Rank = seg.Rank
                        })
                    end
                end
            end
        end
        i = j + 1
    end

    local mainX = Editor:GetNoteX(mainSlide)
    if hasBulkWrite then
        local out = {}
        local o = 0
        for idx = 1, #finalized do
            local seg = finalized[idx]
            local relBeat = Editor:BeatMinus(seg.Beat, mainStartBeat)
            out[o + 1] = relBeat.beat
            out[o + 2] = relBeat.numor
            out[o + 3] = relBeat.denom
            out[o + 4] = seg.X - mainX
            o = o + 4
        end
        Editor:ReplaceNoteSlideBody(mainSlide, out)
    else
        Editor:DeleteNoteSlideBody(mainSlide)
        local addFn = Editor.AppendNoteSlideBody ~= nil and Editor.AppendNoteSlideBody or Editor.AddNoteSlideBody
        for idx = 1, #finalized do
            local seg = finalized[idx]
            local relBeat = Editor:BeatMinus(seg.Beat, mainStartBeat)
            local insertedIdx = addFn(Editor, mainSlide, relBeat)
            if insertedIdx ~= nil then
                Editor:SetNoteSlideBodyX(mainSlide, insertedIdx, seg.X - mainX)
            else
                Editor:SetNoteSlideBodyX(mainSlide, idx - 1, seg.X - mainX)
            end
        end
    end

    if hasBulkDelete then
        if #doomed > 0 then Editor:DeleteNotes(doomed) end
    else
        for k = 1, #doomed do Editor:DeleteNote(doomed[k]) end
    end

    Editor:FinishBatch()
end

------------------------------------------------------------
-- Utilities
------------------------------------------------------------

function BeatToPoint(beat)
    return beat.beat + (beat.numor / beat.denom)
end

function PointToBeat(point)
    local beat = math.floor(point)
    local numor = math.floor((point - beat) * 1000)
    local denom = 1000
    return { beat = beat, numor = numor, denom = denom }
end
