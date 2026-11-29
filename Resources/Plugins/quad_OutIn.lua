--Plugin Made By Nisemono_
--Modified: quad_OutIn (Out -> In -> Out -> In ...)
--Modified2: BEAT_DENOM=1048576 + 同一beatタイミングのX平均マージ
--Modified3: 区間内で 1/128beat 未満の間隔になるsegを間引く(貪欲フィルタ)
--Modified4: wipefill と同じ視覚曲線になるよう "inverse easing" 化 (X-driven, time-smooth)
--Modified5: 置くウィップを全部決めてから、このエディタでは 1 回のやり取りで一括して置く
--            (以前は 1個ずつ AddNote / SetNoteBeat / SetNoteX / SetNoteWidth していて、ノーツが多いと何分も掛かった)。
--            選んだウィップの beat / x / 幅も、1個につき 1回だけ読む。出来上がる譜面は以前と同じ

PluginName='quad_OutIn'
local QUAD_START_WITH_IN = false
-- @include _common/quad_ease.lua
