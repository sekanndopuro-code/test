PluginMode=7
PluginType=0
PluginRequire="5.2.6"

wipe=1024
if BEAT_DENOM==nil then BEAT_DENOM=1048576 end

if MIN_INTERVAL==nil then MIN_INTERVAL=1/48 end
if MIN_INTERVAL_LABEL==nil then MIN_INTERVAL_LABEL="1/48" end

function lerp(a,b,t)
	return a+(b-a)*t
end

-- ====================================================================
-- ここが本質:
--   ratio = inverseEase( x進行度 )
--
--   wipefill 系プラグインは t を等分割し X = ease(t)*dx を配置する。
--   本プラグインは X を 1px 刻みで配置したいので、逆関数を使い
--   「その X に到達する時刻 t」を求める。 dt/dx が発散する点でも
--   時間軸で見た dx/dt はちゃんと 0 に落ちるため、視覚的に滑らか。
-- ====================================================================

-- Quadratic EaseIn  X(t)=t^2  の逆関数:  t = sqrt(x)
local function inverseEaseIn(x)
	if x<=0 then return 0 end
	if x>=1 then return 1 end
	return math.sqrt(x)
end

-- Quadratic EaseOut X(t)=1-(1-t)^2 の逆関数: t = 1-sqrt(1-x)
local function inverseEaseOut(x)
	if x<=0 then return 0 end
	if x>=1 then return 1 end
	return 1-math.sqrt(1-x)
end

local function beatToValue(b)
	return b.beat + b.numor/b.denom
end

local function valueToBeat(val,template)
	local beatInt=math.floor(val)
	local frac=val-beatInt
	local numor=math.floor(frac*BEAT_DENOM+0.5)
	if numor>=BEAT_DENOM then
		beatInt=beatInt+1
		numor=numor-BEAT_DENOM
	end
	template.beat=beatInt
	template.numor=numor
	template.denom=BEAT_DENOM
	return template
end

-- ====================================================================
-- ウィップを置く部分 (このエディタ独自の一括の入口。PluginBridge.bulkWipesTag)
--   1個ずつ AddNote / SetNoteBeat / SetNoteX / SetNoteWidth を呼ぶと、ノーツ 1個につき 4回もやり取りが要るので、
--   ノーツが多いと何分も掛かる。このエディタでは、置くウィップを全部まとめて 1回で渡す (枝分かれ敷などと同じ「一括」)。
--   本物の Malody V では GetUserInput が入力欄を出してしまうので、このエディタ独自の API (GetOrderNotes) があるときだけ使う。
--   使えない環境・失敗したときは、従来どおり 1個ずつ置く。
-- ====================================================================
local BULK_WIPES_TAG='@@MSE_ADD_WIPES@@'

-- places: {beat=整数部, numor=分子, x=, w=} の表。全部置けたら true。使えない / 失敗のときは、何も置かずに false
local function addWipesBulk(places)
	if Editor.GetOrderNotes==nil then return false end
	if #places==0 then return true end
	local flat={}
	local k=0
	for i=1,#places do
		local p=places[i]
		flat[k+1]=p.beat
		flat[k+2]=p.numor
		flat[k+3]=BEAT_DENOM
		flat[k+4]=p.x
		flat[k+5]=p.w
		k=k+5
	end
	local ok,answer=pcall(function()
		return Editor:GetUserInput(BULK_WIPES_TAG,table.concat(flat,','))
	end)
	return ok and type(answer)=='string' and string.sub(answer,1,2)=='ok'
end

-- 従来の置き方 (1個ずつ)
local function addWipesOneByOne(places)
	for i=1,#places do
		local p=places[i]
		local id=Editor:AddNote(wipe)
		Editor:SetNoteBeat(id,{beat=p.beat,numor=p.numor,denom=BEAT_DENOM},true)
		Editor:SetNoteX(id,p.x)
		Editor:SetNoteWidth(id,p.w)
	end
end

function Run()

	local Notes=Editor:GetSelectNotes()

	if Notes.Length<2 then
		Editor:ShowMessage("2つ以上のwipeを選択してください")
		return
	end

	local list={}
	for i=0,Notes.Length-1 do
		local n=Notes[i]
		list[#list+1]={
			note=n,
			time=Editor:GetNoteTime(n,true),
			beat=Editor:GetNoteBeat(n,true),
			x=Editor:GetNoteX(n),
			width=Editor:GetNoteWidth(n),
		}
	end

	table.sort(list,function(a,b) return a.time<b.time end)

	local segCount=#list-1
	local sameXCount=0
	local skippedByIntervalCount=0

	local buffer={}
	local index={}

	local function pushCandidate(beatInt,numor,x,width)
		local key=beatInt*(BEAT_DENOM+1)+numor
		local idx=index[key]
		if idx==nil then
			buffer[#buffer+1]={
				key=key,
				beatInt=beatInt,
				numor=numor,
				xSum=x,
				wSum=width,
				cnt=1,
			}
			index[key]=#buffer
		else
			local e=buffer[idx]
			e.xSum=e.xSum+x
			e.wSum=e.wSum+width
			e.cnt=e.cnt+1
		end
	end

	local tmpEndpointBeat={}
	for i=1,#list do
		local nb=valueToBeat(beatToValue(list[i].beat),tmpEndpointBeat)
		local key=nb.beat*(BEAT_DENOM+1)+nb.numor
		if index[key]==nil then
			buffer[#buffer+1]={
				key=key,
				beatInt=nb.beat,
				numor=nb.numor,
				xSum=0,
				wSum=0,
				cnt=0,
				isEndpoint=true,
			}
			index[key]=#buffer
		else
			buffer[index[key]].isEndpoint=true
		end
	end

	for s=1,segCount do
		local startItem=list[s]
		local endItem  =list[s+1]

		local startBeat=startItem.beat
		local endBeat  =endItem.beat

		local startX=startItem.x
		local endX  =endItem.x

		local startWidth=startItem.width
		local endWidth  =endItem.width

		local dx=endX-startX

		if dx==0 then
			sameXCount=sameXCount+1
		else
			local dir=1
			if dx<0 then dir=-1 end
			local count=math.abs(dx)

			local startBeatValue=beatToValue(startBeat)
			local endBeatValue  =beatToValue(endBeat)

			local useEaseIn
			if QUAD_START_WITH_IN then
				useEaseIn=(s%2==1)
			else
				useEaseIn=(s%2==0)
			end

			local lastBeatValue=startBeatValue

			for i=1,count-1 do
				local x=startX+i*dir
				local xProgress=i/count   -- X 進行度 (0..1)

				-- ratio = 対応する時刻 t (0..1)
				local ratio
				if useEaseIn then
					ratio=inverseEaseIn(xProgress)
				else
					ratio=inverseEaseOut(xProgress)
				end

				local beatValue=
					startBeatValue+
					(endBeatValue-startBeatValue)*ratio

				if (beatValue-lastBeatValue)>=MIN_INTERVAL then
					local tmp={beat=0,numor=0,denom=BEAT_DENOM}
					valueToBeat(beatValue,tmp)

					local width=lerp(startWidth,endWidth,ratio)

					pushCandidate(tmp.beat,tmp.numor,x,width)
					lastBeatValue=beatValue
				else
					skippedByIntervalCount=skippedByIntervalCount+1
				end
			end
		end
	end

	Editor:StartBatch()

	local mergedCount=0
	local droppedByEndpoint=0

	-- 置くウィップを、先に全部決める
	local places={}

	for _,e in ipairs(buffer) do
		if e.isEndpoint then
			if e.cnt>0 then
				droppedByEndpoint=droppedByEndpoint+e.cnt
			end
		else
			if e.cnt>1 then
				mergedCount=mergedCount+(e.cnt-1)
			end
			local avgX=math.floor(e.xSum/e.cnt+0.5)
			local avgW=math.floor(e.wSum/e.cnt+0.5)
			if avgW<1 then avgW=1 end

			places[#places+1]={beat=e.beatInt,numor=e.numor,x=avgX,w=avgW}
		end
	end

	-- このエディタでは 1回で一括して置く。使えない / 失敗のときは、従来どおり 1個ずつ置く
	if not addWipesBulk(places) then
		addWipesOneByOne(places)
	end

	Editor:FinishBatch()

	local msg=""
	if sameXCount>0 then
		msg=msg..sameXCount.."個の区間でX座標が同じためスキップしました\n"
	end
	if mergedCount>0 then
		msg=msg..mergedCount.."個の重複タイミングをX平均でマージしました\n"
	end
	if droppedByEndpoint>0 then
		msg=msg..droppedByEndpoint.."個が端点と同beatのため除外されました\n"
	end
	if skippedByIntervalCount>0 then
		msg=msg..skippedByIntervalCount.."個が間隔"..MIN_INTERVAL_LABEL.."未満のため間引かれました\n"
	end
	if msg~="" then
		Editor:ShowMessage(msg)
	end

end
