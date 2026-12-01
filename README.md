# Slide Editor (非公式)

## 開き方
起動画面の「ファイルを選択…」で、mc・音源(ogg など)・背景画像(任意)を**まとめて選ぶ** (拡張子で自動判別。mc だけ / mc と音源だけでもよい)。「エディタを開く」で開始
   - **mcz は「mczを展開して読み込む…」**で選ぶと、展開して中の mc・音源・背景画像をまとめて読み込む (下の「起動画面のファイル選択」)

## ファイル構成 (機能追加の入口)
| ファイル | 役割 |
|---|---|
| Beat.swift | [整数,分子,分母] の拍。0拍始まり |
| ChartModel.swift | mc の読み書き。未知のキーは保存時に温存 / BPM(TimeMap) / effect (`EffectPoint`: scroll / jump) |
| ZipWriter.swift | mcz(zip) 書き出し |
| ZipReader.swift | mcz(zip) 読み込み。無圧縮 (stored) と deflate に対応 (`ZipReader`)。deflate の展開は Apple の Compression (`COMPRESSION_ZLIB` = zip と同じ raw deflate)。ZIP64 / パスワード付きは非対応 |
| MCZImporter.swift | mcz を展開して `Documents/MalodySlideEditor/<mcz名>/` へ全部書き出す (`MCZImporter.unpack`)。譜面を選ぶ画面に出す version / creator もここで読む |
| AudioController.swift | **曲を開くときに 1 回だけ PCM に展開する `SongPCM`** (ogg は ipa では stb_vorbis、Playgrounds では自前デコーダー。ogg 以外は AVAudioFile)。エディタの再生・テストプレイ・曲の長さが、この同じ PCM を共有する。`SongPCMSource` (PCM を `PCMSource` として読む薄い入れ物) と、オーディオセッションの起こし方 `AudioSessionSetup` もここ。以前あった AVAudioPlayer と WebKit (WKWebView) でのデコードは無くした |
| stb_vorbis.c / StbVorbisBridge.c / StbVorbisBridge.h | **ogg Vorbis を読む C のライブラリ (stb_vorbis v1.22。公開ドメイン / MIT) と、Swift への橋渡し**。`stb_vorbis.c` は nothings/stb のコミット `2c980bb59875b0d32144a71867fbdebb2f77cd20` をそのまま置いてあり、書き換えていない。`StbVorbisBridge.c` の `msd_vorbis_decode()` が ogg を丸ごと Float の左右に展開する。**ipa のビルドだけで使う** (`project.yml` の `SWIFT_OBJC_BRIDGING_HEADER` と `HAVE_STB_VORBIS`)。Playgrounds (`Package.swift`) では除外してあり、Swift 側は `#if HAVE_STB_VORBIS` で従来の自前 ogg デコーダーに切り替わる |
| KeySound.swift | ノーツ音(キー音)。`NoteSoundKind` (hit / hit-1 / hit-2 / sample-normal) のうち選ばれた 1 つの波形 (`KeySoundData`) を鳴らす。ノーツが同時に来たときは、個数ぶん大きい音で鳴らす |
| KeySoundData.swift | ノーツ音 4 種類の波形データ (44.1kHz 16bit PCM を base64 にしたもの。モノラル / ステレオ。長さは約 55〜245ms) |
| EditorState.swift | 状態・再生クロック・Undo・オートセーブ・エクスポート |
| EditorState+Tools.swift | ノーツ配置/削除/範囲コピー/反転/Slide<->Wipe/BPM/effect/seg編集 / **Grid align の吸着** (`snapNote` = 置くとき、`applyCenteredMove` = 動かすとき) |
| Renderers.swift | レーン・縦タイムライン・シークバーの描画 (Canvas) |
| SeekDensity.swift | シークバー (再生ボタンの下) のノーツ密度ヒストグラムの計算 (120 区間 / 20 段階)。描画は `Renderers.swift` の `SeekRenderer` |
| EditorView.swift | 画面レイアウト・右ボタン列・ポップアップ |
| UIAdjust.swift | **UI調整モード** (SETTING)。画面構成だけを編集するモードの画面 (`UIAdjustLayer`)、左の帯の上のズーム (−/＋) / FX ボタンの大きさと位置 (`StripButtonLayout`)、ノッチ / ダイナミックアイランドの範囲 (`NotchGuard`)、画面の角の丸みの推定と、右ボタン列の上下の余白 (`DisplayShape`)、幅の上限 (`UIAdjust`)。下の「UI調整モード」参照 |
| Sheets.swift | `Beat.parse` (拍の入力) だけ。META のシートはやめて、右ボタン列 + 右ウィンドウになった (下の「META / SETTING」) |
| EditorState+Meta.swift | **META の動き**: 列を開く / 閉じる (`openMetaMenu` / `closeMetaMenu`)、More の mcz 共有 (`shareMCZNow` + 共有シート `MCZSharer`)、Review の tap 重なり探し (`reviewChart`) とスライド中継点の重複 beat 一括修正 (`reviewFixDuplicateSegBeats`)、Quit (`quitEditor`) |
| MetaMenuIcons.swift | META の列のアイコン (Information = `InfoIcon` / Review = `ReviewIcon` / Quit = `PowerIcon`) と Review メニューのアイコン (`ReviewNoteOverlapIcon` / `ReviewSegOverlapIcon`)。Back と More は EDIT 中と同じ |
| ReviewNotice.swift | Review で問題 (ノーツの重なり / 中継点のタイミングの重なり) が無かったときに、画面の上へ一瞬だけ出る「0 issue found」の札 (`ReviewNoticeLayer`)。Grid settings の枠を縮めた形 (`ReviewNoticeShape`) |
| SideWindow.swift | **BPM list / Effect list / Information / SETTING** の右ウィンドウ。シートではなく EditorView に重ね、右の端から約 0.16 秒で滑って入る (`SidePanelLayer` / `SideWindow`)。ウィンドウより左を触ると、すぐ閉じる。出し入れは `EditorState.openSidePanel(_:)` / `closeSidePanel()` |
| GridSettingsDialog.swift | **Grid settings** (More メニューから)。シートではなく、EditorView に重ねる本家風の中央ダイアログ (`GridSettingsDialog`)。背景のぼかし `BackdropBlur` もここ |
| MoreMenuIcons.swift | More メニューのアイコン (`MoreMenuIcon`)。本家の画面収録から起こした輪郭 (`MoreMenuIconData`) と、自作の Time range (正方形 + 上矢印) |
| RootView.swift | 起動時のファイル選択。**まとめて選んだファイルを拡張子で mc / 音源 / 背景画像に自動で振り分ける** + **mcz の展開読み込み** (下の「起動画面のファイル選択」) |
| TestPlay.swift | テストプレイの **音声 (自前の Ogg デコーダー + `GameAudio` + 時計)**、`GameSession` (ポーズ画面で変える値: 速度 n / 判定レベル / ヒット音 / オフセット。保存される)、`PauseOverlay`、`TestPlayLaunch` / `TestPlayScreen` (エディタとの橋渡し) |
| SlideCore.swift | **本家 Slide モードの判定・スコア・時間計算エンジン** (UIKit 非依存。仕様書 SLIDE_SPEC-7.md と、本家の libmalodycpp.so の逆アセンブルで確かめた式)。拍→ms の時間鎖 / seg の量子化 / タッチ 10 スロット / 頭の登録・追従・解放の判定 / スコア・ゲージ・Acc・ランク / スクロール (キャリア) の `SlideChart` `SlideEngine` `SlideScore` |
| SlideLayout.swift | 画面の幾何 (UIKit 非依存): 3D に傾いた板 (本家の画面収録から測った射影) の `SlidePlane`、スクロール速度 `SlideScroll`、HUD の数字の並べ方 `SlideHUD`、判定文字 `SlideJudgeText`、ヒット光 `SlideHitLight` |
| SlideSkin.swift / SlideSkinData*.swift | 本家のスキン画像 (背景の縁・判定線・ノーツ・ヒット光・数字・HP・ポーズ) を base64 で埋め込んだもの (`gen_skin.py` で生成) と、その読み込み |
| SlideGameView.swift | **プレイ画面 `GameView`** (CALayer + CADisplayLink + マルチタッチ)。傾いた板の上に、スライドの帯 (各点の高さでレーン幅の水平な辺を取り、隣り合う点を台形で結んだ白 40%。重ならない台形は 1 枚の `CAShapeLayer` のパスにまとめ、重なる台形は別の層に分けて重ねるので、重なった所は濃くなる) / 判定線 (ノーツの下) / ノーツ (3 分割) / 判定文字、画面に平らなヒット光・HUD (score・combo・acc・HP)・ポーズボタン |
| MalodyChartBuilder.swift | エディタの譜面 (`ChartData`) → テストプレイ用 `MalodyChart` (= `SlideChart`) の変換 (メモリ上で直接) |
| TouchEffect.swift         | SETTING の **タッチエフェクト**。画面 (UIWindow) に「触れたことを見るだけ」のジェスチャを付けて、白い輪 (広がって消える) と赤い丸 (指についてくる) を CALayer で描く。**テストプレイ中も、このチェックの ON / OFF に従う** (`TestPlayScreen` が自分で取り付ける) |
| PCMCache.swift | **使わなくなった** (中身は空)。曲を開くときに全部展開する `SongPCM` になったので、背景の先読み展開は要らない。GitHub 上で削除してよい |
| RubberBandPCMSource.swift | **Rubber Band 版の時間伸縮** (0.75 / 0.5 / 0.25 / 0.1 倍の音)。`CRubberBand` (C++) があるビルド = GitHub Actions のときだけ有効。Swift Playgrounds では中身が空になり、`TimeStretch.swift` の自前版で動く。組み込み方は `RubberBand導入手順.md` |
| Effects.swift | effect (scroll / jump) から「表示位置 P(t)」を決める `EffectMap` (テストプレイと、エディタの **FX 表示** の見た目だけが変わる。判定は変わらない) |
| EditorState+FX.swift | **FX 表示 (擬似テストプレイ)** の ON / OFF (`toggleFX` / `setFX`)、FX 表示で使う `EffectMap` の使い回し (`fxEffectMap`)、編集モードを抜ける `leaveEdit` |
| RenderersFX.swift | **FX 表示のレーン描画** (`LaneRenderer.drawFX`)。seg の丸なし・scroll / jump 反映・判定を過ぎたものは出さない・jump で飛んだリボンは画面に切り詰める |
| AudioVisualDSP.swift | **波形 / スペクトログラムの計算** (Foundation だけ。SwiftUI に触れない)。波形の山の高さの表 (mipmap。2000 → 500 → 125 → 31.25 個/秒の 4 段) を作る `computeWaveform`、FFT (1024 点・ハン窓・1 秒に 100 行 / 10 分を超える曲は 60 行・横 256 画素) でタイル (512 行 × 256 画素の RGBA) にする `computeSpectrogram` (コアの数だけ並べて動かす・中止できる)、画面に貼る位置を決める `spectrogramPlacements` / `waveformLines`。Web 版 (`audioVisualWorker.ts` / `LaneAudioVisuals.ts`) と同じ計算。下の「波形 / スペクトログラム (SETTING)」参照 |
| AudioVisuals.swift | **波形 / スペクトログラムの入れ物と描画**。`AudioVisualCache` (SETTING でオンにしたときだけ、背景スレッドで 1 回計算して持つ。`EditorState.audioVisuals`)、`LaneRenderer.drawAudioVisuals` (レーンの背景として貼る / 引く。通常の表示も FX 表示も) |
| PluginPanel.swift | **Adv. メニュー** (`AdvPanel`: プラグイン一覧・読み込みボタン・出力欄) と、プラグインが出すダイアログ (`PluginDialogLayer`) |
| PluginStore.swift | プラグイン一覧 (`PluginStore.shared`)。内蔵 + 読み込んだもの (`Documents/Plugins/` にフォルダごと保存・次回起動時に自動で再読み込み。Files アプリから足した / 消したものは、アプリに戻ったときと Adv. を開いたときに `reload()` で読み直す。前の版の `Documents/MalodySlideEditor/Plugins/` にあったものは、起動時に移す)。.lua / .zip / 画像の取り込みもここ |
| PluginFilePicker.swift | 「ファイル」アプリを開くピッカー (UIKit の `UIDocumentPickerViewController` を、いちばん手前の画面から直接出す。ファイルの複数選択 `present` と、フォルダを選ぶ `presentFolder`) と、「写真」アプリを開くピッカー (`PluginPhotoPicker` / `PHPickerViewController`。`ReadBytesSelect` の `'photo'`) |
| PluginImagePreview.swift | **画像プレビューのダイアログ** (`Editor:ShowImagePreview`)。画像を 256 × (長さ × 分割数) に引き伸ばして白黒にした結果を、長さ / 分割数 / しきい値 / 反転 を変えながら見る画面 (`PluginImagePreviewCard`)。白黒化は `DecodeImage` と同じ関数 (`PluginImageTools`) |
| PluginSession.swift | **操作型プラグイン (PluginType 2)** の実行 (`PluginSession`)、レーンの上に出す画像 (`PluginSprite`)、画像の読み込み (`PluginImageCache`) |
| PluginBridge.swift | Lua → エディタの橋渡しの土台。Run() の間だけ使う**譜面のスナップショット** (`WorkingSnapshot`・`captureSnapshot` / `flushMain` / `discardSnapshot`)、ノーツのハンドル (Lua へ渡す 1, 2, 3… の番号)、ダイアログ・ピッカー、画像データの実体 (`BlobBuffer`)、ホールド / ウィップの一括追加 |
| PluginBridge+Lua.swift | **`Editor:〇〇()` の中身** (ノーツ・BPM・effect・スプライト・クリック位置・ダイアログ・画像)。Lua のスタックから引数を読み、結果を積む。エラーは Swift の `throw` で返す |
| LuaVM.swift | 公式 Lua 5.4 の VM (`lua_State`) を 1 つ持つ入れ物 (`LuaVM`)。`inspect` / `run` / `startSession` / `callEvent`。`Editor` に生やす関数の番号表 (`LuaMethod`) と、C から呼ばれる入口もここ |
| LuaEngine.swift | プラグインの検査 (`inspect`)・実行 (`run`) の入口 (別スレッド・停止可能)・zip の解凍 |
| CLua/ | **Lua 5.4 と Swift をつなぐ C 層**。`LuaCBridge.c` (longjmp 安全トランポリン・中断フック・Beat 計算・スプライトの表)、`LuaSandboxLibs.c` (安全な標準ライブラリ・`bit32` などの互換・画像データの不透明ハンドル `MLuaBlob`)、`module.modulemap` |
| BuiltinPlugins.swift | 内蔵プラグイン 9 つ (`bm_ease` / `bm_img2hold` / `bm_select` (BetterMalody 用) と `quad_InOut` / `quad_OutIn` / `Join Slides (Fixed)` / `終点と始点を繋げる` / `折り返し敷` / `枝分かれ敷`) |
| EditorState+Plugins.swift | プラグインの実行 (`runPlugin`) / 停止 (`stopPlugin`) と、Order ボタン (「順番に選択」) のタップ処理 (`orderTap`) |

## UI調整モード / 小さい文字 300% (SETTING)

- **小さい文字の大きさ**: 100% 〜 **300%** (以前は 200% まで。初期値は 150% のまま。`EditorState.smallTextScaleRange`)。iPhone 表示のときだけ効く (iPad は 1 倍)。Adv. メニューのヘッダーは、150% を超えて大きくしたときだけ文字に合わせて高さが広がる (`AdvPanel.headerScale`)
- **メニューの文字の大きさ** (SETTING の「小さい文字の大きさ」の下。100% 〜 200%、初期値 100% = 従来どおり。保存される: UserDefaults `editor.menuScale`。`EditorState.menuScale`): LFB (分割)・再生速度のメニューと、EDIT の More (•••) のメニューを、文字・アイコン・枠・行の高さぜんぶ同じ倍率で大きくする (iPad でも iPhone でも効く)。`EditorView.popupLayer` が、メニュー全体に `scaleEffect` を掛ける (ボタン列側の右端を固定。再生速度 / 分割は下端、More は上端も固定したまま広がり、当たり判定も見た目どおりに広がる)。画面の縦からはみ出すときは、そのメニューだけ倍率を下げる (`EditorView.popupScale`。項目の多い LFB の 10 行は約 150% が上限。More は約 190%)。Grid settings のダイアログ (`GridSettingsDialog`) には効かない
- **ノーツの縦幅** (SETTING の「メニューの文字の大きさ」の下のスライダー。100% 〜 **240%**、5% 刻み、初期値 100% = 従来どおり。保存される: UserDefaults `editor.noteHeightScale`。`EditorState.noteHeightScale` / `noteHeightScaleRange`): iPhone でタップ / ウィップに触りにくいときのために、**タップとウィップの棒の見た目の縦幅と、触れて選べる範囲 (当たり判定) の縦幅を、同じ倍率で**広げる。`EditorState.geo(_:)` が倍率を `LaneGeo.noteScale` に入れ、描画 (`LaneRenderer.drawNotes` / FX 表示の `drawFXNotes`)・当たり判定 (`EditorState.noteHit` / `hitNote`)・投げ縄選択 (`selectInLasso`) が、同じ `LaneRenderer.barCenterY` で棒の位置をそろえる
  - 見た目: タップは高さ 11.5pt、ウィップは 12pt (どちらも 100% のとき) に倍率を掛ける。**棒の下端 (拍の線のすぐ上) は動かさず、上へ伸びる**。ウィップは「<」「>」の矢印の縦も伸びる (幅と端のとがりの深さは変えない)。240% のときタップは約 27.6pt
  - 当たり判定: 棒の真ん中から上下に 14pt (100% のとき) × 倍率。240% で上下に 33.6pt (全体で約 67pt)。横は従来どおり (幅 + 6pt)
  - 効かないもの: スライドの始点・seg の点・リボン (見た目も当たり判定も従来どおり)。テストプレイ (`GameView`) のノーツの太さと判定 (本家と同じく x と時刻だけで判定するので、縦の当たり判定は無い。判定の幅は `SlideCore.swift` の仕様どおり)
  - 画面の外にある拍の線の棒が、伸びて画面に掛かるぶん、`hitNote` の絞り込み幅と、FX 表示の `fxRanges` の余白は、倍率に合わせて広がる (100% のときは従来と同じ)。通常表示の `visibleNoteIndices` の余白 (40pt) は、240% の棒の張り出し (約 33pt) まで収まるので、そのまま
- **UI調整モード** (SETTING のチェックボックス。保存はしない = 開くたびにオフ):
  - オンにすると SETTING が閉じて、**譜面の編集・再生・ボタンは全部効かなくなり** (一番上の層 `UIAdjustLayer` が画面全体のタッチを止める)、画面構成だけを編集するモードになる。画面の上の札の **「完了」** で戻る / **「リセット」** で初めの幅 (帯 145pt、右ボタン列は iPad 58pt・iPhone 82pt) に戻す
  - **左の帯**: 右端の持ち手 (青い縦線) を右へドラッグすると、帯の幅が広がる (`EditorState.stripWidth`。従来は 145pt、上限は 3 倍 or レーンの最低幅 360pt が残るまで)。**ズーム (−/＋) と FX ボタン、帯の中の拍番号・目盛り・現在位置の三角も、幅に比例して大きくなる** (`StripRenderer` の `k` / `StripButtonLayout`)
    - **ノッチ / ダイナミックアイランド** (横画面では左端・上下中央。島は長さ 125pt) とは重ならない (`NotchGuard`)。−/＋ と「Zoom n」は島より上に収まる大きさまで (iPhone 16 で約 190%)。**FX は、大きくなって島に掛かる位置になるときだけ、島を跨いで島の下へ移る** (島の上端と下端の間には入らない)。大きくなっていない (従来の幅の) ときは、これまでと同じ位置
    - 島の有無は、実機は画面左右の安全領域の大きさ (島 約59pt 以上 / 旧ノッチ 約44〜50pt / 無し 0)、iPad の iPhone 表示プレビューは選んだ機種で決める。島の無い機種 (iPhone SE・iPad) では、FX は「Zoom n」の下のまま
  - **右ボタン列**: 左端の持ち手を左へドラッグすると、列の幅が広がり (`EditorState.rightPanelWidth`。初めの幅は iPad で 58pt、**iPhone で 82pt** = 本家を iPhone で画面収録した画像から実測。保存した幅があればそちらを使う)、**アイコンが幅に比例して大きくなる** (`PanelButton` の `panelIconScale`。比例の基準は 58pt)。レーンは、広がったぶんだけ細くなる
    - **限界** (`RightPanel.iconScaleLimit`): アイコンの縁から縁までのすき間を従来のまま保ち、並ぶ数ぶんが画面の高さに収まる大きさまで。それ以上は、列を広げてもアイコンは大きくならない (持ち手は、通常の列の限界で止まる。限界では持ち手が橙色になる)
    - **列の上下の余白は、画面の角の丸みに合わせる** (`DisplayShape.edgeMargin`)。角の丸みは機種で違う (iPhone X〜11 で約 39〜41pt、12 mini 44pt、12 / 12 Pro 47pt、12 Pro Max 53pt、新しい Pro 系は 55pt 以上、iPhone SE などは直角)。実機では丸みそのものは取れないので、**横画面の左右の安全領域 (ノッチ / 島の側。X 系 44pt・12〜14 で 47〜50pt・島の機種 59〜62pt) から半径を推定**する (`DisplayShape.radius(forSideInset:)`。同じ安全領域で半径が違う機種は、角に掛からないよう大きいほうに寄せてある)。余白は 半径 × 0.46 (実寸 pt) を設計 pt に直したもの (iPhone 16 Pro で従来と同じ 約 52pt。X 系で 約 38〜42pt、16 Pro 系で 約 53〜58pt)。**安全領域が上下左右とも 0 の機種 (iPhone SE など) は直角として 0**。画面が取れず推定できないときは、従来の 52pt (`RightPanel.compactEdgeExtra`)。余白が小さい機種ほど、縦に収まる限界が上がって、列の限界が広がる (通常の列で、16 Pro 系 約 85pt・X 系 約 92pt・直角の画面 約 108pt。EDIT 中は直角の画面だけ 100% → 約 111%)。iPad の iPhone 表示プレビューは、選んだ機種の安全領域 (SE 0 / 16 は 59 / 16 Pro・Pro Max は 62) で同じ計算をする
    - **EDIT 中はアイコンが 9 + 2 個あって、従来の間隔がすでに縦いっぱい**なので、通常の列 (6 + 2 個。角が丸い iPhone で約 150%、iPad で約 187%) よりずっと小さい (角が丸い iPhone で 100% = 大きくならない、iPad で約 111%)。列の幅は EDIT に入っても変わらない (レーンが動かないように) ので、EDIT 中は幅が広いままアイコンだけが上限の大きさになる。札には、通常の列と EDIT 中の倍率を両方出している
  - 決めた幅は保存される (`UserDefaults` の `editor.stripWidth` / `editor.rightPanelWidth`)。メニューや BPM / Effect のウィンドウ、More メニューの位置は、列の幅に追従する

## 起動画面のファイル選択 (RootView.swift)
「ファイルを選択…」1つのボタンで、mc・音源・背景画像を**複数まとめて**選べる。種類は拡張子で決める (`RootView.kind(of:)`)。
- **mc**: `.mc` / **音源**: `ogg mp3 wav m4a aac flac aif aiff caf` (これ以外でも、システムが「音声」と判断する拡張子は音源) / **背景画像**: `png jpg jpeg webp heic heif gif bmp tif tiff` (同じく、システムが「画像」と判断するものは画像)。大文字・小文字は区別しない。足したい拡張子は `RootView.audioExts` / `imageExts` に書く
- どの組み合わせでもよい (mc だけ / mc + 音源 / 3つ全部 / 選ぶ順がバラバラ)。mc だけなら、音源・背景なしで開く
- **今回の選択に mc が入っている** → 別の譜面に切り替えたものとして、前に選んでいた音源・背景は外す (今回いっしょに選んだものだけが付く)。**mc が入っていない** → いまの mc はそのままで、音源 / 背景だけ入れ替える (あとから音源だけ足すこともできる)
- 同じ種類が複数あれば最初の1つだけ使い、その旨を画面に出す。拡張子で判別できないファイルは無視して、理由を画面に出す
- 画面の3行 (譜面 / 音源 / 背景画像) は、読み込み状況の表示だけ

### mcz を展開して読み込む (「mczを展開して読み込む…」)
- mcz を 1 つ選ぶと、`Documents/MalodySlideEditor/<mcz名>/` に**全部展開**して (zip 内のフォルダ階層は取り除く。`__MACOSX` と `._` で始まるファイルは無視)、その中の mc・音源・背景画像を読み込む。Files アプリの「このiPad内 > (アプリ名) > MalodySlideEditor」から展開したファイルが見える
- **展開先の mc を開く**ので、オートセーブはその mc に書き戻される (元の mcz は書き換えない)
- 同じ名前のフォルダがすでにあるときは `<mcz名> 2` のように別のフォルダに展開する (前に編集した mc を上書きしないため)
- mc が複数入っている mcz (難易度ごとなど) は、「開く譜面を選ぶ」画面 (version / creator つき) で 1 つ選ぶ。mc が 1 つならそのまま読み込む
- 音源・背景画像は、選んだ mc に書いてある名前 (曲のファイル = `sound` / 背景ファイル = `meta.background`) と同じファイルを優先する。名前が合うものが無いときは、拡張子で最初に見つかった音源 / 画像を使う
- 「ファイルを選択…」で mcz **だけ**を選んでも、同じ動きになる (mc などと同時に選んだ mcz は無視する)

## 画面の比率 / 背景画像 

- **画面の比率 (4:3 / 16:9 / 16:7 など)**: 下の寸法はすべて 高さ 820pt を基準にした値。`DesignCanvas` (EditorView.swift) が、画面の高さが 820pt になる倍率 (画面の高さ ÷ 820) で UI 全体を拡大・縮小し、横幅の増減はレーン (中央の大きいビュー) だけが吸収する。左の帯・シークバー・右ボタン列・フォント・ノーツの太さは、どの比率でも高さに対して同じ大きさ。タッチ座標も設計画面の座標で届く。幅の目安: 4:3 → 約 1093pt / iPad Air 4 → 1180pt / 16:9 → 約 1458pt / 16:7 → 約 1875pt。テストプレイ画面は、もともと画面の幅・高さに対する割合で決めているので、この仕組みの対象外
- 左から: **左の帯 145pt** (`StripView.width`。拍の番号と目盛り) → シークバー 66pt → 時刻表示 38pt → レーン (右の余白を含めて 約 873pt。譜面の左端 `LaneGeo.trackL` = 25.2pt、幅 `trackW` = ビューの幅 − 35.4pt (約 837.6pt。左の余白 25.2 + 右の余白 10.2)。どちらも本家の縦線 (32分割) を実測した値) → 右ボタン列 58pt (`RightPanel.width`。本家は左端に細い白線があり、アイコンの中心は列の真ん中)。再生ボタンは本家と同じ六角形 (`SeekPanel` / `PlayToggleButton`)
- **背景画像**: 起動画面で選んだ背景画像を、`EditorBackground` (EditorView.swift) が画面全体 (ホームインジケータの下まで) に敷き、黒を重ねて暗くする。レーン・右ボタン列は背景を塗らず (右ボタン列は半透明の黒)、画像が透けて見える。左の帯とシークバーは、本家と同じ半透明の暗い色 (`StripRenderer.faceColor` = 黒の約58%。背景画像と、レーンからはみ出したノーツが透ける) で塗り、時刻表示の欄からレーンの番号欄までは明るい半透明のパネル (`Color.timePanel`) を敷く。画像が無いときは、これまでどおり黒
  - 暗さは SETTING の **背景画像の暗さ** (0〜95%、初期値 70%。背景画像があるときだけ表示。保存される: UserDefaults `editor.bgDim`。本家の画面を測ると、背景は このエディタの 60% 設定より約 0.72 倍暗い → 70% が近い)。`EditorState.bgDim`
  - 画像は長辺 2048px 以内に縮めて読み込む (`EditorState.makeBackground`)。mcz 書き出しには、元の画像をそのまま入れる (従来どおり)
  - **写真から入れ替える**: META → Information の「背景ファイル」の下の **写真から読み込む** (`PhotosPicker`。「ファイル」アプリではなく写真アプリ)。すでに背景があれば置き換える。HEIC / PNG などは JPEG (画質 0.9) に変換し、すでに向きが正しい JPEG は元のまま使う (`EditorState.backgroundJPEG`)。背景ファイル名は今書いてある名前を引き継ぎ (拡張子が jpg / jpeg 以外なら `.jpg` に直す。空なら `bg.jpg`)、`meta.background` にも書く。Quit しても消えないよう、画像ファイルとしても残す (mc がアプリ内のフォルダにあるときはそのフォルダ、それ以外は `Documents/MalodySlideEditor/<mc名>/`)。Quit して開き直しても、同じ起動画面のあいだは入れ替えた画像が使われる (`EditorState.applyBackground`)
- 拍の番号は、本家と同じく **N 拍目と N+1 拍目の線の真ん中**に置く (左の帯も、レーンも、標準の書体を横に 0.77〜0.78 倍に潰した細長い数字。帯は数字の高さ 約24.5pt、レーンは 約14.5pt。`drawNumber`)。左の帯の細かい目盛りは、左から 約 27pt の長さ
- **左の帯の見た目の倍率は固定**: 本家はレーンのズームに連動せず、1拍 = 約 178pt (高さ 820pt で 約 4.6拍。`EditorState.stripBeats`)。ただし、**帯を上下になぞったときのスクロール量はズームに比例する** (`EditorState.stripScrollBeats` = レーンの表示拍数 `visibleBeats`。帯の高さぶん指を動かすと、レーンの高さぶん譜面が動く。拡大するほど細かく、縮小するほど大きく動く。ピンチ中の小数のズームにもなめらかに追従する。1回のドラッグの間は、始めた時点のズームで固定)。帯の右には暗い側面 (斜めの面取り、約10.5pt) が続く。側面は帯の枠の外なので `SeekRenderer` が描く
- **拡大/縮小ボタン**: 左端が画面の外で切れた五角形 (`ZoomButtonShape`、幅 39 × 高さ 45pt、先端は x=37.7)。塗りは不透明な (127, 131, 138)、縁は白 1.5pt、記号は 25 × 3.3pt の白い棒。上端は − が 10.75pt、＋が 68pt (`ZoomButton` / EditorView.swift)
- **FX ボタン** (`FXButton` / EditorView.swift): 拡大/縮小ボタンの下 (中心が上端から約 160pt)。同じ五角形で、OFF = 灰色 / ON = 選択色 (`Color.panelBlue`) で塗る。文字は「FX」だけ (幅 39pt に「FX ON」は収まらないので、ON / OFF は色で見せる)。押すと **FX 表示 (擬似テストプレイ)** が切り替わる (下の「FX 表示」)
- **右ボタン列のアイコン** (`PanelIcons.swift`): 本家は高さ約 36pt の太い白線 (線の太さ 約 4pt、角は丸い)。EDIT=えんぴつ / BPM=メトロノーム / TEST=カチンコ / META=一覧 は、本家のスクリーンショットから輪郭を起こした (`PanelIconData`)。本家に無い SETTING (歯車) は同じ太さで描いた。EFFECT は文字の「✦」のまま (アイコン未作成)。アイコンは `PanelButton` の `icon:` に `PanelIconView(kind:color:)` を渡す。ボタンに枠と文字 (キャプション) は無く、アイコンだけ。選択中はシアンになる。配置は本家の実測どおり、アイコンの中心どうしが 68.5pt おき (`RightPanel.slotPitch`)、最初のアイコンの中心は画面の上端から 45pt、下の2つ (再生速度 / 分割) は下端から 45pt。EDIT 中はボタンが増えて収まらないので、そのときだけ間隔を詰める。現在の再生速度・分割は、それぞれのポップアップの中で青 (`Color.panelBlue` = 本家の動画から実測した R0 G206 B255) になっている項目で分かる (選択中のアイコンも同じ青)。
  - **右下の2つのアイコン**: 上=再生速度は本家の「メーター」、下=分割 (LFB) は本家の「定規」。どちらも本家の動画から輪郭を起こした (`PanelIconData.speed` / `.divide`)。メニューが開いている間も、アイコンの色は白のまま (本家と同じ)
  - **再生速度 / 分割のメニュー** (`EditorView.popupList`): 本家の動画から実測した値で、幅 57.8pt・1行 51.6pt・上下の余白 10.4pt、背景は黒の 50% (下の譜面が透ける)、縁は白 70% の細い線。画面の下端から 2.5pt 上に下端をそろえて出し (再生速度も分割も同じ)、ボタン列の左端から 10.8pt 空ける。項目は本家より多いまま (再生速度は 0.25x / 0.1x、分割は 1/48 などと「入力…」)。文字は `PanelFont.menu` (本家の字体は iPad に無いので、幅と高さの比が近い DIN Condensed で代用。字体を変えるときはここだけ)
  - **EDIT を押したときの動き** (`AnyTransition.panelSwap`): 古いアイコン列が右へ滑りながら消え (0.08 秒)、そのあと新しい列が右から滑り込む (0.12 秒)。Back のときも同じ。下の2つのアイコンは動かない
  - **EDIT 中の名前** (`PanelEditLabel`): 本家は、各アイコンの左に黒 80% の箱 (高さ 43pt) の上に白い字で Back / Note / Wipe / Slide / Remove / More が出て、EDIT に入って 2.6 秒たつと 0.7 秒かけて消える。同じ動きにしてある (本家に無いボタンは Lasso / Order / Adv. / Undo / Redo)。文字は `PanelFont.label` (Avenir Next Condensed)
  - **EDIT 中のアイコン**: Back (←) / Note (角丸の細長い輪) / Wipe (線とひし形) / Slide (ギザギザの輪) / Remove (ゴミ箱) / More (点3つ) は、本家の動画から輪郭を起こしたもの。Adv. / Undo / Redo は本家に無いので、これまでの文字のまま。Order も本家に無く、縦長の長方形を2つ並べて中に小さく「1」「2」を描いた自作のアイコン (`OrderIcon` / PanelIcons.swift。線の太さ・高さは他のアイコンと同じ)Order で選んだ数だけは、アイコンの右上に小さな数字で出る本家のフロッピー (保存) は、自作では保存が文字表示なので、まだ使っていない
- **時刻表示**: 細い字 (25.5pt) を 1文字 20.25pt の送りで並べ、白くやわらかく光らせる (`TimeLabelRenderer`)。「:」「.」は 3pt の四角で、1文字ぶんの枠を取る。上の時刻 (総時間) は画面の上端から、下の時刻 (現在時刻) は下端から、どちらも 113.5pt が中心。書体は標準の書体なので、本家の字形とは少し違う
- ステータスバー: `MalodySlideEditorApp.swift` の `.statusBarHidden(true)` で隠す指定になっている。Swift Playgrounds の実行中は、Playgrounds 側が出すため消えないことがある

## ノーツの描画 
`Renderers.swift` の `LaneRenderer.drawNotes` と `Color` の拡張 (`tapOuter` など) が、本家の見た目の入口。変えたいときは、この色の数値と下の定数を触る。
- **タップ**: 高さ 約 12pt。外側の明るい水色の縁 (1.5pt) → 濃い青緑の帯 (1.5pt) → 白に近い水色の芯 (5pt)。角は丸く、外側にごく弱い水色のにじみ (`drawTap`)
- **ウィップ**: 左右の端がとがった六角形の棒 (黄色の縁 2pt → オリーブ色の帯 1.5pt → 淡い黄色の芯)。さらに外側に「<」「>」の矢印がつく。ノーツの端 = 矢印の先 (`drawWipe`)
- **スライドの点**: 外側の白い輪 (半径 11.4pt、透明度 α=0.86) → 水色の輪 (〜7.8pt、α=0.60) → 中心の白 (〜4.5pt、α=0.94) (`drawDot`)。本家は輪ごとに透け具合が違うので (23個の点を背景との回帰で実測)、重ねずに輪の形で塗り分けている。リボンは 白に近い水色 を 約 40% の濃さで重ねる (`Color.ribbonFill`。本家の単スライドを実測した値。以前の 55% はスライドが二重に重なった所を測っていた)。点は、リボンを全部描いたあとで重ねるので、いつもリボンの手前に見える
- **選択中**: 水色の部分が赤になる (`selTapOuter` など。形・明るさは通常と同じ)。ただしスライドは、**赤くなるのは始点の点とリボンだけ**で、seg の点は通常の色のまま (本家と同じ)
- `LaneRenderer.barLift` (初期値 8pt): 本家は、タップ / ウィップの棒の下端が拍の線のすぐ上に乗る (棒の真ん中が線に重ならない)。0 にすると、これまでどおり棒の真ん中が線に重なる。当たり判定 (`noteHit`) と LASSO の判定も、この分だけ棒に合わせて動く
- `LaneRenderer.drawSlideHeadBar` (初期値 false): 本家はスライドの始点に棒を描かない (リボンと点だけ)。true にすると、これまでどおり始点にも棒を描く
- 縦の拍の線は、本家に合わせて白く濃くした (背景に対して約 60%)。横の線 (1/2 = シアン / 1/4 = マゼンタ) も濃くした (`lineStyle`)

## シークバーのノーツ密度 (本家のヒストグラム。2360×1640px基準)
再生ボタンの下のシークバーには、曲全体を縦に **120 等分** した 1 本 1 本の赤い棒 (`SeekRenderer` / `SeekDensity`)。
- **本数**: 120 本 (112 ではない)。1 本のピッチ 6.84pt (13.69px)、棒の太さ 5.4pt、棒の上端は区間の上端から 0.14pt 下。曲の頭が下、末が上。曲の頭から数えて何本目かは `SeekDensity.counts` の添字 (0 が頭)
- **高さの基準**: 本家のシークバーは画面より 約0.16% 長い (821.3pt。`SeekRenderer.regionScale`)。再生位置の線も 120 本もこの高さに対して並べ、シークバーのタッチ (`SeekView`) も同じ高さで割る。実測では、再生位置の線の中心が本家の 1378.4px、計算が 1378.7px
- **長さ**: 右端 (幅 − 0.5pt) から左へ、最大 67.4pt (`barMaxW`)。最大の棒は、左の帯の側面 (暗い斜めの面) の左端まで届く。長さは 20 段階 (1 段 = 3.37pt = 6.74px) にそろっている
  - 側面の下に入った部分は、側面が「黒 50% の透明な面」なので、半分の明るさ (棒 (238,102,100) → (119,51,50)) になる。再生位置の線も同じ。側面の縁の細い白線は、棒の手前に出る
- **何を数えるか**: 区間ごとの「ノーツの数」。タップ / ウィップ / スライドの始点 だけ (スライドの seg = 中継点は数えない)。曲の外 (マイナスの時刻 / 曲より後ろ) のノーツは数えない
- **長さの決め方**: 区間の数を **20 で頭打ち** (`SeekDensity.levelCap`) にしてから、いちばん大きい区間を 1.0 (= 最大の長さ) にした割合。本家の画面では、長さが 20 段階の整数倍にそろっていて、しかも最大の棒が 120 本中 19 本もあった (= 上限で頭打ち)。そのため「純粋な最大 = 1.0」ではなく、この形にしてある。純粋に「最大の区間 = 1.0」だけにしたいときは `levelCap` を `Int.max` にする
- **再生位置**: 白い線 (太さ 2.3pt) の両端に、橙色の縦棒 (6 × 12.3pt)。以前の赤い線から変更。ヒストグラムの手前に描く。側面に掛かる部分を暗くする処理は、棒・線・縦棒を 1 つの Path にまとめて 1 回で塗る (別々に塗ると、重なった所が二重に暗くなる)
- 以前あった「いま見えているレーンの範囲」の白い帯は、本家に無いので消した (`SeekRenderer.showViewWindow = true` で戻せる)
- 計算結果は `EditorState.seekDensityRatios()` に置いてあり、譜面・BPM・曲の長さを触ったとき (`recomputeTotal`) だけ作り直す。再生中の毎フレームは、使い回すだけ

## 枠 (レーンの幅) からはみ出したノーツの描画 / ホームバー
- ノーツ (リボン・点・棒) は、レーンの幅の外 (左の帯・シークバー・右のボタン列の下) まで描く。本家と同じ見え方。`LaneView` (EditorView.swift) が、描画用の Canvas だけを左右に広げ (左は画面の左端まで、右はボタン列の幅 `RightPanel.width` ぶん)、座標はこれまでのレーンのまま左へ平行移動して描く。レーンの層は `EditorView` で `zIndex(-1)` にして、左の帯・シークバー・Adv. メニュー・右ボタン列より下に置いている。**当たり判定は変わらない**: タッチを受けるのはレーンの幅と同じ大きさの透明な層だけで、描画の Canvas は `allowsHitTesting(false)`
- テストプレイ画面 (`SlideGameView.swift`) は、画面全体に本家のレイアウト (高さ 1080 単位) を敷いている
  - **本家の画面収録から測った寸法** (平面の単位。`SlideLayout.swift` の `SlideFrame` / `SlideHUD`): wipe の高さ 約 37 (本家 約 15。端の細い部分も同じ倍率) / タップは 24 (本家と一致) / レーンの枠 (bar0) は横 約 175 単位幅 (元の画像の 約 2.82 倍。縦は等倍)、内側の端は左右とも平面の端から 約 23 単位内側 / HUD の字の大きさ score・acc 約 0.443、combo 約 0.40 (間隔 16.8 / 55.8 は元のまま)、縦位置 score 約 98.5 / combo 約 136 / acc 約 177.3
  - **スライドの帯の描き方**: 隣り合う 2 点を結ぶ台形 (上下の辺は水平で、幅は `note.w`)。以前は区間ごとに進行方向へ回した長方形を並べていたため、曲がり角の外側に扇形の隙間が出ていた。高さの範囲が重ならない台形は同じ層のパスに入れ (P が単調なスライドは必ず 1 枚)、重なる台形は空いている次の層へ回す (`emitRibbon`。最大 8 枚。白 40% を 8 枚重ねるとほぼ不透明なので、それより深い重なりは最後の層にまとめる)。高さのない区間 (同じ時刻の seg) は面積が 0 なので描かない (エディタと同じ)
  - **ヒット光は暗黙アニメーションを切って置く** (`spawnHit` の `noAnimation`)。判定は `render` の外 (`tick` の `engine.update` / `touchesBegan`) から呼ばれるので、切らないと、使い回した層が「前の光の位置 → 今の位置」へ 0.25 秒かけて滑り、tap / wipe の光が左右に動いて見える
- ホームバー (画面下の横棒): `RootView` / `MalodySlideEditorApp` で `defersSystemGestures(on: .bottom)` だけを付けている (下端からの1回目の上スワイプではホームへ戻らず、2回目で戻る)。**バーは隠さない**: 隠す (`persistentSystemOverlays(.hidden)`) と、下端に触れた瞬間に白く出て反応するため。隠さずに遅延にすると、バーは半透明のまま残り、はっきり上へ持ち上げるまで反応しない (本家 Malody と同じ)。ノーツ幅スライダーは、画面の下端 19pt (`LaneWidthSlider.edgeDead`) から始まったタッチを受けない (そこから横になぞり始めると、iPad がホームバーの操作と見なすため)。`TestPlayScreen` は、まだ `persistentSystemOverlays(.hidden)` のまま。iPadOS の「ゲームモード」(Info.plist の `GCSupportsGameMode` / `LSSupportsGameMode`) とは別の機能で、ホームバーには関係しない

## 画面の下端 / 幅スライダー
- `RootView` で、下の安全領域 (ホームインジケータの所) も無視して、UI を画面の下端まで続けている。本家は帯・シークバー・レーン・右ボタン列がすべて下端まで途切れない。再生ライン (シアンの横棒) は画面の高さの 91.3% (`LaneGeo.playY`。本家の実測)。右ボタン列の下の2つのアイコンも、本家と同じ位置 (中心が下端から 45pt) に置く
- **幅スライダー** (`LaneWidthSlider`): 本家と同じ、透明な白 (約 50%) の単色の帯だけ。レーンの左端 (x=0) から、置かれるノーツの幅の位置までを塗る。つまみ・暗い土台・文字は無い。帯は画面の下端から 約 19pt 上、高さ 18pt。指で触れる範囲は、その周りの下端までの 52pt

## Rubber Band による時間伸縮 (うなり・揺らぎ対策)
- 遅い再生 (0.75 / 0.5 / 0.25 / 0.1 倍) の音は、`GameAudio.makeStretcher` (TestPlay.swift) が作る。**Rubber Band を組み込んだビルド (GitHub Actions)** では `RubberBandPCMSource`、**組み込んでいないビルド (Swift Playgrounds)** では自前のフェーズボコーダー (`StretchedPCMSource` / TimeStretch.swift) を使う。`#if canImport(CRubberBand)` で切り替わるので、Playgrounds で開く運用はそのまま変えなくてよい
- どちらで動いているかは、再生したあとの SETTING の下の診断表示「伸ばした音(Rubber Band R3)」/「伸ばした音(自前(窓1024))」で分かる
- SETTING の「立ち上がりをはっきりさせる」: Rubber Band のときは **オン = Faster (R2・短い窓。立ち上がりがはっきり)、オフ = Finer (R3。うなりが少ない高品質)**。自前のときは今までどおり窓 512 / 1024
- 調整できる値 (`RubberBandPCMSource.swift` の先頭)
  - `trimFrames`: 音の位置の微調整 (出力側のフレーム数。正 = 音が早くなる、負 = 遅くなる)。0.25 倍でクリックがノーツとズレて聞こえるときだけ触る
  - `finerMinRate`: この速度より遅いときは Finer をやめて Faster にする (初期値 0 = 常に Finer)。0.1 倍で音が途切れるときは 0.2 などにする
- Rubber Band 本体のソースは **リポジトリに置かず、ビルドのたびに公式から取ってくる** (RubberBand導入手順.md)。ライセンスは GPL v2 以上 (自分用 / ソース公開の範囲ならそのままでよい。ソースを公開せずに ipa を配るなら商用ライセンスが必要)

## 仕様メモ
- 拍表示は mc と同じ 0 始まり。x は中心座標(0〜255)、w は幅
- 音源の同期: 音源位置 = 譜面時間 − offset(ms)  (editor.html と同じ)
- オートセーブ: 編集の1.2秒後に元の .mc へ上書き + アプリ内 Documents/MalodySlideEditor/ にバックアップ
  * **外で書き換えられたファイルは上書きしない**: 保存の直前に、mc の今の中身が「このエディタが最後に読んだ / 書いた中身」(`EditorState.baseline`) と同じか確かめる。違っていたら (Malody など別のアプリが編集して保存した) 書き込まずに止め、このエディタの内容を `<mc名>_editor_copy.mc` としてアプリ内 (Documents/MalodySlideEditor/) に残す
  * アプリに戻ってきたとき (`didBecomeActive`) も同じ確認をする。未保存の変更が無ければ、ファイルの内容を自動で読み込み直す (Undo 履歴は空になる)。未保存の変更があるときは確認ダイアログ: 「Malody側の内容を読み込む」(エディタ側は `_editor_copy.mc` に残る) / 「このエディタの内容で上書き」(上書き前のファイルは `<mc名>_malody_copy.mc` に残る)。ダイアログの返事を待つあいだ、Quit ではエディタを閉じない
- **Files アプリからプラグインを管理する**: Info.plist に `UIFileSharingEnabled` = YES と `LSSupportsOpeningDocumentsInPlace` = YES を入れて作った ipa なら、Files アプリの「このiPad内 > (アプリ名)」に Documents が見える。
  その中の `Plugins/` に .lua (サブフォルダに入れた .lua と画像もよい) を入れると使え、消すと一覧から消える。.zip は自動では展開されないので、アプリの「プラグイン(lua)を読み込む」から入れる。`MalodySlideEditor/` には譜面のバックアップが入る
- mcz は `<mc名>/` フォルダ内に mc・音源・背景を無圧縮zipで格納 (書き出し)。読み込みは deflate の mcz も読める (`ZipReader`)
- 再生中の描画: レーン等の Canvas は `FrameCanvas`(EditorView.swift) 経由で毎フレーム描き直す
- テストプレイ: 右の TEST ボタン。エディタで表示中の位置(2秒前)から始まる。最初から遊ぶときは先頭にシークしてから押す
- **BPM list / Effect list の開き方**: 下から上がるシートではなく、本家と同じく画面の右の端から横に滑って入る右ウィンドウ (幅 445.5pt、高さは画面の上下 23pt を残していっぱい、黒 72% の半透明。右ボタン列の上まで覆い、列のアイコンは開いている間だけ見えなくなる)。本家の「値を入れて Add すると勝手に閉じる」は再現していない。閉じるのは、ウィンドウより左 (範囲外) を触ったとき。キーボードが出ると、ウィンドウの下端がキーボードの上へ上がる
- **Effect (scroll / jump)**: 右ボタン列の **EFFECT** (BPM の下、✦) で右ウィンドウが開く。BPM list と同じ作りで、Beat・種類 (scroll / jump)・値を入れて Add / 更新、一覧から選んで Remove。同じ拍・同じ種類は置き換え、scroll と jump は同じ拍に並べられる。Undo / Redo も効く。mc には `"effect":[{"beat":[..],"scroll":0.01},{"beat":[..],"jump":10000000}]` の形で保存される (読み込んだ mc の effect はそのまま温存する。scroll / jump 以外の形のものも、触らずに書き戻す)
  - **エディタのノーツの並びは、ふだんは変わらない** (今までどおり拍で並ぶ)。effect で見た目が変わるのは **テストプレイ** と、**FX ボタンを ON にしたレーン** (下の「FX 表示」)。判定は時刻で決まるので、effect の影響を受けない
  - effect がある拍には、BPM の黄色い点線と同じように **青い点線** と値 (`scroll 2` / `jump 1000`) が出る。値は **レーンの左側** (BPM の値は右側なので、同じ拍に重なっても読める)。同じ拍に scroll と jump があるときは、線は 1 本で値は 1 行に並ぶ。関連コード: `Renderers.swift` の `drawEffects`
  - scroll: その拍から、譜面の流れる速さが 値 倍になる (1 = 普通 / 0 = 止まる / マイナス = 逆走)。jump: その拍になった瞬間、譜面が先へ一気に飛ぶ。**値は ms で、1000 = 1 秒間に進む距離ぶん**。そのときの **scroll の値に比例**する (scroll 1 で jump 1000 → 1 秒ぶん / scroll 2 → 2 秒ぶん / scroll 0 → 飛ばない)。同じ拍に scroll と jump があるときは、scroll を先に変えてから飛ぶ
  - **仕組み** (`EffectMap` / Effects.swift): ノーツの画面の高さは「その時刻の表示位置 P(t) − 今の表示位置 P(今)」で決まる (effect が無ければ P(t) = t で従来どおり)。scroll は P の傾き、jump は P の段差。**effect が 1 つも無い譜面は、従来のコードがそのまま動く** (見た目も速さも変わらない)
  - **スライドの描き方** (本家の仕様をnoteの解説どおりに再現): リボンは「隣り合う点どうしを、表示位置で結んだ台形」を並べたもの。判定は時刻の位置で決まるので、見た目とずれる
    - jump で中継点を遠くへ飛ばすと、始点から画面の外へ伸びる、ほぼ一直線のリボンになる (点滅スライド)。飛ばした点を判定が過ぎると、そこまでの台形は線の下に落ちて消える
    - 逆走 (scroll がマイナス) では、**区間の終わりの点を判定が過ぎたら、その区間の台形は描かない**。中継点のあるスライドだけ、その点を境に途切れて見える (途切れスライド)。中継点の無いスライドは、逆走しても残る。この「消す」処理は、逆走のある譜面のリボンだけで働く
  - 巨大な値 (jump 10000000 など) でも描画が壊れないよう、リボンの台形は描く範囲に切り詰めてから描く (`RibbonQuad.clipped`)
  - jump の飛ぶ距離は `jump(ms) ÷ 1000 × その時の scroll` 秒ぶん (`EffectMap.make`)。mc の値のまま `MalodyChart.load` から `EffectMap.Event.jumpMs` に渡している
  - 制限: ビットマップ方式 (台形が何百個も重なるリボン) では、逆走で台形を消す処理は働かない。effect のある譜面では、一度に描くノーツは 400 個まで
  - **FX 表示 (擬似テストプレイ)**: 左上のズームボタンの下の **FX** ボタンで切り替える (EditorState+FX.swift / RenderersFX.swift)。ON のあいだ、レーンはテストプレイの見え方になる。見るだけの表示で、編集はできない (ON にすると編集モードを抜ける。EDIT を押すと FX は切れる)。保存はしない (開くたびに OFF)。再生中もそのまま流れる
    - **seg の丸は出さない**。リボンとタップ / ウィップだけを描く
    - **scroll / jump を反映する**。高さの決め方はテストプレイと同じ「P(t) − P(今)」で、`EffectMap` をテストプレイと共有している (scroll 0.65 なら拍の間隔が 0.65 倍、グリッドと拍の番号も一緒に縮む)。**jump がマイナスなら、その時刻を跨いだ瞬間に、その先のノーツが奥側へぴょいんと戻る**。秒 → ピクセルの倍率は最初の BPM で固定 (BPM 変化のある譜面は、テストプレイと同じく時間で決まるので、拍の間隔が BPM に応じて変わる。effect も BPM 変化も無い譜面では、ふだんの表示とぴったり同じ位置)
    - **判定を過ぎたものは出さない** (時刻が今より前のタップ / ウィップ、全体が過ぎたスライド)。スライドは、始点が画面の上端に入ってから出す。逆走のある譜面は、区間の終わりの点を過ぎたら、その区間のリボンを消す (どちらもテストプレイと同じ)
    - jump で遠くへ飛んだ点があっても、リボンは **画面の縦の範囲に切り詰めて**描く (`clipQuad`)。幅の広いスライドを遠くの点へ伸ばして作る、画面全体に広がる半透明の面も、そのまま見える
    - 左上に、いまの再生ラインの scroll (**SC 0.65**) を出す。BPM / effect の線と値も、FX 表示では飛んだあとの位置に出る
    - 仕組み: 通常は「見えている拍の範囲」が 1 つだが、scroll / jump があると時刻の順と画面の順が一致しない。そこで、見える表示位置の範囲を `EffectMap.timeRanges` で時刻の範囲 → 拍の範囲に直し (`LaneRenderer.fxRanges`)、その範囲のノーツだけを描く。`LaneGeo.py` は、FX 表示のときだけ `LaneGeo.fx` (`FXWarp`) を通して高さを返す
    - 制限: 1 画面に描くのは、タップ / ウィップ 600 個、リボンの台形 8000 個まで
  - 未保存の編集内容も含めて、その場で mc を組み立てて遊ぶ (ファイルへは書かない)
  - 判定・スコア・ACC・ゲージは **本家の仕様 (`SlideCore.swift`)**: 窓 BEST 45 / COOL 85 / GOOD 130 / MISS 170 ms (+ 判定レベルのずれ)、スコアは 1000 / 750 / 400 に判定レベルの倍率とゲージ A を掛けて整数で切り捨て、スライドは 100ms ごとのティック (+200)、追従は直近 20 回の誤差の平均、解放は終了の 130ms 前から。判定は **指が触れた時刻そのもの** で行う (フレームの時刻ではない。本家は判定時刻をフレームから渡している点だけ違う)
  - 見た目は本家の画面収録とスキンに合わせる。左上のポーズボタン → ポーズ画面 (**ヒット音のチェックボックス**、スクロール速度 n、判定レベル、オフセット、コンティニュー / リトライ / 終了)。ヒット音は既定でオン (頭を BEST / COOL / GOOD で叩いたときと type 4 を捌いたときに、エディタと同じキー音が鳴る。ミス・ティック・早期解放では鳴らない)
  - スクロール速度 n は整数 (既定 10。速度係数 = exp(n × 0.05) × 0.7。本家の画面収録のノーツの速さから逆算した値)
- ポーズ画面の待ち時間対策: `GameAudio.halt()` がデコードスレッドの完了を待たない作りに変更 (待つのは再開時の `prepare` のみ)。ポーズ画面の上部に「pause処理 〇 ms」を診断用に表示 (不要なら PauseOverlay の Text を削除)

## 編集ツール / ノーツの選択・移動 / 未選択時の操作
- EDIT を押した直後は **どのツールも未選択**。Note / Wipe / Slide / Remove のアイコンは、選択中にもう一度タップすると未選択に戻る
- **未選択のとき**: ノーツの配置・選択はできない。代わりにレーンを上下スライドで移動、ピンチでズームイン/アウト (再生ラインの位置を基準に拡大縮小。ズームは連続値で、−/＋ボタンは1段階ずつ)。EDIT に入っていない閲覧モードでも同じ操作ができる
- **Note / Wipe / Slide を選択中**:
  - 既存のノーツ(スライドはリボン・点を含む)に触れると選択され、青い成分が赤い色になる (Wipe は黄色 → 赤)。続けて別のノーツに触れると選択に追加される
  - 選択中のノーツの当たり判定内に指を置いて上下左右にスライドすると、選択中の全ノーツがまとめて移動する (移動量は1回の操作につき Undo 1回分)
    - 縦: 触れたノーツが 1/n 拍のグリッドに吸着する量で、全ノーツを同じだけ動かす (相対位置は保つ。0拍より前には行かない)
      * SETTING の **既存のノーツを再スナップする** (初期値オフ。保存される: UserDefaults `editor.resnapExistingNotes`) で動きが変わる。**オフ (初期値)**: 指の移動量を 1/n 拍の整数倍に丸めた量だけ、いまの拍からずらす (固定変位)。もともと LFB に乗っていなかったズレはそのまま保存される。LFB 24 で 1 マス上 → 32 に変えて 1 マス下へ戻すと 1/24 − 1/32 = 1/96 拍のズレになる (本家と同じ手法)。足した結果は約分して保存する (4/96 → 1/24)。**オン**: 上に書いた動き (触れたノーツが、動かした先でいちばん近い 1/n 拍の線に乗る。ズレは消える)。関連コード: `EditorState+Tools.swift` の `applyMove` / `movedBeat`、`EditorState.resnapExistingNotes`
      * Slide modify の seg の縦ドラッグ (`allowSegVerticalMove`) は、この設定の対象外 (従来どおり 1/n 拍の線に吸着)
    - 横: グリッド有効時は1マス単位。全体が x:0〜255 の範囲から出ないところで止まる
  - 選択中のノーツに触れて、動かさずに離すと、そのノーツだけ選択から外れる
  - **幅スライダー**: レーン下の幅スライダーは、**EDIT を開いている間は常に表示**される (ツール未選択 / LASSO / Remove / Time range / Slide modify のときも。LASSO などで選んだノーツの幅をその場で変えるため)。ノーツを選択している間にこれを動かすと、選択中の全ノーツの幅がスライダーの値になる (指を離すまでが Undo 1回分)。何も選択していないときは、これから置くノーツの幅を決めるだけ
    - **seg は動かさない。幅だけ**が変わる。SETTING の「レーンからノーツをはみ出せる」がオンのとき (以前の動き) は、位置 (x) も動かさず、左右の端が x:0〜255 の枠からはみ出してもよい (中心が 0〜255 の外に出ないことだけが条件で、幅を変えても中心は動かない)。オフ (初期値) のときは、広げた結果、端が外枠を越えるなら、端が外枠ぴったりになるまで始点の x を内側へずらす (幅を戻せば位置も戻る)。グリッド有効時の幅は、新しいノーツを置くときと同じく 1マスの整数倍に丸める (`snapWidth`)。グリッド無効時は 1〜255 の整数
    - 関連コード: `EditorState+Tools.swift` の `widthSliderBegan / widthSliderMoved / widthSliderEnded / resized`、`EditorView.swift` の `LaneWidthSlider`
  - ノーツの当たり判定が無い所に触れると選択が全部解除される (このタッチでは配置しない。選択が無い状態で空きスペースに触れると従来どおり配置)
  - 判定は `EditorState.hitNote` (縦±14pt / 横はノーツ幅の半分+6pt)。選択状態は `EditorState.selectedIDs` (Note.id で管理。mc には書き出さない)
- **Note ツール (タップ) の配置: 同じ拍のタップを避ける** (Wipe / Slide ツールには効かない):
  - 指を離した位置に置くタップが、**同じ拍にすでにあるタップ** (スライドでも wipe でもないもの。Review と同じ数え方) と **一部でも被る** ときは、**1 マス空けて**横にずらして置く。被っていなければ、近くにあってもそのまま置く (端どうしが触れるだけも、被るには入れない)
  - 「1 マス」は Grid lines の 1 マス (255 ÷ Grid lines。Grid align がオフでも同じ)。避ける先は、条件を満たすいちばん近い位置 (左右が同じ距離なら、指を置いた側)。Grid align がオンなら、中心はグリッド線の上。実際の間隔は Review の「近すぎ」(1 未満) には掛からない
  - **レーンの枠の中に空きを作れないときは、置かない** (何も起きない。トーストも出さない)。枠は `snapNote` と同じで、SETTING の「レーンからノーツをはみ出せる」がオフなら端が 0〜255 に収まること、オンなら中心が 0〜255 にあること。Grid align がオンでグリッド線の上に収まる位置が無いときだけ、端が枠ぴったりの位置も試す
  - 避けるのは置くときだけ。すでにある譜面や、移動・コピー・プラグインでの配置は変えない。置いたあとは、ふつうの 1 回の Undo で消える
  - 関連コード: `EditorState+Tools.swift` の `tapXAvoidingOverlap` (`laneDrag` の `.note` が、指を離したときに呼ぶ)
- **Slide ツールでのスライド作成 (ドラッグは使わない。タップだけ)**:
  1. 1回目のタップ = 始点ノート (この時点では譜面に入れず、ゴーストで表示。右の Slide アイコンが「完」になる)
  2. 2回目以降のタップ = seg。**置いた順がそのまま seg の順番**になる (時系列に並べ替えない)。最後に置いた点にはシアンの輪がつく
  3. 「完」を押すと、その始点への seg の配置が終わる (Slide ツールのまま。次のタップが新しい始点)。seg を 1 つも置かずに「完」なら、始点は取り消される
  - **時系列順でない seg** (直前に置いた seg = 終点より前の時間。始点より前 = beat がマイナスも含む) は、SETTING の「beatが時系列順でないsegを置くのを許可する」をオンにしたときだけ置ける (初期値オフ = 本家と同じ。保存される: UserDefaults `editor.allowUnorderedSeg`。前の版の `editor.allowNegativeSeg` の値は、新しい設定が未保存のときだけ引き継ぐ)。オフのときは、**終点の seg より前の時間**をタップすると、Slide ツールでは「完」と同じ扱いで seg の配置を終える。Slide modify では seg は足さずに選択を外す。Slide modify で seg を縦にドラッグ (縦移動を許可しているとき) しても、前後の seg の時間を越えない (もともと順番が崩れている側は縛らない)。保存のときは負の拍を `"beat":[-12,2,4]` (= -11.5 拍。整数部にマイナス、分子は 0 以上) の書き方にする (`Beat.json`)。
    `[0,-2,4]` のように分子にマイナスがある譜面を読み込んだときも、保存のときに直す (本家で不具合になるため)
  - 作成中は、どこをタップしても seg を置く (既存ノーツの選択・移動はしない)。seg 1 個の追加が Undo 1 回分。Undo で最初の seg を戻すと、始点だけの状態に戻る
  - Slide 以外のツールに切り替えると作成中は終わる (置いた seg は残る)
  - レーンの上下スライドは編集ツール選択中は使えないので、別の拍に seg を置くときは、レーン以外のスクロール操作 (帯・シークバー) で動かす
  - 関連コード: `EditorState+Tools.swift` の `slideDraft*` / `appendDraftSeg` / `finishSlide`、`Renderers.swift` の `drawSlideDraft`
- **Remove**:
  - 選択中のノーツ (赤いノーツ) がある時に押すと、そのノーツをまとめて削除して、ツールも Remove に切り替わる (削除は Undo 1回分。再生中は削除を断るので、ツールも選択も今のまま)。More の **Time range** で範囲を選んでから Remove を押せば、範囲の一括削除になる
  - 何も選択していない時は従来どおり Remove ツール (レーンをタップして1個ずつ消す) の ON/OFF。**Slide modify 中は、選択があっても Remove ツールに切り替わる** (掴んだスライドが選択状態になるので、そのまま削除するとスライドごと消えてしまうため。切り替わると選択は外れる)
  - **Remove ツールでスライドをタップ**: タップした位置にいちばん近い点 (始点 / seg) を探す。始点か **1 番目の seg** がいちばん近ければスライド全体を削除。2 番目以降の seg がいちばん近ければ、**その seg とそれ以降の seg** を削除する (「それ以降」は時間の順ではなく、譜面に記録されている seg の並び = 置いた順。削除は Undo 1回分)。近さは、点の高さはそのまま、横はスライドの幅の中なら 0 として測る (`EditorState.removeTapped`)
  - 関連コード: `EditorState+Tools.swift` の `removeButtonTapped` / `removeSelected`
- **LASSO** (**More メニューの Time range の下**。以前は EDIT の右ボタン列にあったが、Time range と同じ「選択の道具」なので More の中に移した。投げ縄の絵のアイコンは `MoreMenuIcons.swift` の `drawLasso`): 指でなぞって囲んだ範囲のノーツを、まとめて選択状態にする (お絵描きソフトの投げ縄と同じ使い方)
  - More メニューの Lasso をもう一度選ぶと未選択に戻る (選択したノーツは残る)。使っている間は、More ボタンが青くなり、メニューの Lasso も青くなる。切り替えたとき、使い方のトーストを1回出す (不要なら `EditorView.swift` の `moreList` の Lasso の `showToast` を削除)
  - レーンを指でなぞると、白い点線 + うす白の塗りで囲む範囲を見せる。**指を離すと、終点と始点を直線で結んで閉じ**、中にあるノーツが赤い選択状態になる
    - 線が自分と交差してもよい (始点を少し行き過ぎて閉じたときなど)。巻き数が 0 でない所を「中」とする (`EditorState.windingContains`)
  - 「中にある」の判定: タップ / ウィップは**中心の点**。スライドは**始点か seg の点のどれか**が中に入っていれば、スライド全体を選ぶ (リボンが線をまたいでいるだけでは選ばない)
  - **今の選択に追加**する (置き換えない)。LASSO 中はレーンを上下スライドできないので、帯・シークバーで拍を動かしながら、何回かに分けて囲める
  - 10pt 以上動かさずに離した (タップ) とき: ノーツの上ならそのノーツの選択 ON/OFF、何も無い所なら**全部の選択を解除**
  - 選択したあとは、そのまま Remove (まとめて削除) / More の Copy・Flip・変換、または Note / Wipe / Slide ツールに切り替えてドラッグ移動 (選択は残る)
  - 再生中は使えない (他のツールと同じ)
  - 関連コード: `EditorState+Tools.swift` の `lassoTouch` / `lassoTap` / `selectInLasso` / `windingContains`、`EditorState.lassoPoints` (なぞっている途中の線)、`Renderers.swift` の `drawLasso`、`EditorView.swift` の `moreList` (Lasso の項目)
- **Slide modify** (More → Slide modify): 本家と同じく、上の窓は無い。**スライドを先に選ぶ操作も要らず**、レーンで直接 seg を編集する。ほかのツールに切り替える (Note / Wipe / Slide などのアイコン、Back) と終わる
  - **点 (seg) をドラッグ**: 掴んだ瞬間に、その点があるスライドが選択状態になり (始点とリボンだけが赤くなる。**seg の点は通常の色のまま**)、そのまま動かせる。重なっているときは、いちばん近い点 (ほぼ同じなら選択中のスライド) を掴む。ドラッグ1回が Undo 1回分 (元の位置に戻して離したら Undo は積まない)。掴んでいる間は、その点に白い太い輪が付く
    - 動くのは **横 (x) だけ** (グリッドに吸着)。縦 (時間) にも動かすには、SETTING の「slide modifyでのsegの移動で縦方向の移動を許可する」をオンにする (初期値オフ。保存される: UserDefaults `editor.allowSegVerticalMove`。オンのときは 1/n 拍に吸着)
  - **選択中のスライドの上をタップ** (始点・リボン・点のどこでも): 選択が外れる (「完了」ボタンの代わり)。点を掴んだ場合はドラッグになるので、選択は外れない
  - **別のスライドをタップ**: そちらを選び直す
  - **空いている所をタップ**: 選択中のスライドがあれば、その最後に seg を追加 (Slide ツールと同じく、置いた順が seg の順番。すでに点がある位置には足さない)。ただし終点の seg より前の時間は、上の設定がオフなら追加せず選択を外す。選択中のスライドが無ければ何もしない
  - seg の**削除は Remove ツール** (上の「Remove ツールでスライドをタップ」)。Slide modify には「削除」ボタンも上の窓も無い
  - 選択中のスライドの seg には、動かせる目印のシアンの輪が付く。本家には無いので、消したいときは `LaneRenderer.drawSegRings = false`
  - レーンの上下スライドはツール選択中は使えないので、拍を移動するときは左の帯 (タイムライン) かシークバーを使う
  - Slide modify に入るとき、選択がスライド1つだけなら、そのスライドがそのまま編集対象になる
  - 関連コード: `EditorState+Tools.swift` の `slideModifyTap` `addSegAt` `hitSegAny` `dragSeg` `removeTapped` / `Renderers.swift` の `drawSlideModify` `drawNotes` (選択中の色)
- **長押しで選択解除**: ツール未選択 (EDIT 直後 / 選択中のツールをもう一度タップして外したあと / 閲覧モード) のとき、レーンを**動かさずに押し続ける**と、選択中のノーツが全部解除される (トーストで知らせる)
  - 秒数は SETTING の「長押しで選択解除」で **1.0〜5.0 秒** (0.1 秒刻み、初期値 2.0 秒)。値は次回起動時も保存される (UserDefaults: `editor.holdDeselectSec`)
  - 指が 10pt を超えて動いた (= 上下スライドになった) / 指を離した / ピンチが始まったときは取り消される。選択が無いときは何もしない。押している間にツールを選んだときも解除しない
  - 関連コード: `EditorView.swift` の `LaneView` (タッチの始まり=`holdBegan` / 動き・離す・ピンチ=`holdCancel`) と `SideWindow.swift` の `SettingWindowContent.holdRow`、`EditorState+Tools.swift` の `holdBegan / holdCancel / holdFired`、`EditorState.holdDeselectSec`
- 選択は、Back を押したときに解除される (未選択に戻しただけでは残るので、パン・ズームしてからコピーや貼り付けができる)

## Adv. (Malody V の Lua プラグインを動かす)
EDIT の右ボタン列、**Order の下・More の上**に **Adv.** (λ) がある。

- **開き方**: Adv. を押すと、レーンの**右端を固定したまま左端が右へ動いて横に縮み**、再生ボタン (シークバー) とレーンの間にプラグインのメニュー (幅 196pt、`AdvPanel.width`) が出る。もう一度 Adv. を押す (またはメニュー右上の ✕ / Back) と閉じる
- **プラグインは縦にスクロール**する (`ScrollView` + `LazyVStack`)。何百個並んでも使える
- **実行**: 並んでいるプラグインを押すと、その `Run()` を実行する。実行中は別スレッドで動くので画面は固まらず、メニュー右上の**停止**で止められる (Lua のループの途中で止まる)
- **プラグイン(lua)を読み込む**: メニューの一番下のボタンで「ファイル」アプリが開く。**.lua / .zip / 画像を、複数まとめて**選べる (ファイルアプリの画面の右上の「選択」を押すと、チェックを付けて複数選べる)
  - **フォルダごと読み込む** (その下のボタン): フォルダを選ぶと、中の .lua / .zip / 画像 (サブフォルダも。1 フォルダ 300 ファイルまで) を、フォルダの並びのまま `Plugins/<フォルダ名>/` に入れる。1 つずつ選ばなくてよい
  - **画像だけを選んだとき**: `Plugins/` の直下に入れる (どのプラグインからも使える共通の置き場)。.lua を先に入れてから、画像をあとで足してもよい (以前は「画像だけは追加できません」になっていた)
  - `.zip` (Malody V のプラグインの配り方: .lua + 画像) は、中身を `Plugins/<zip の名前>/` に展開する。`.lua` は `Plugins/<ファイル名>/` に入れ、一緒に選んだ画像もそこに入る。画像 (`PluginIcon` や `AddSprite` の画像) は、その .lua と同じフォルダから探し、無ければ1つ上のフォルダ → … → `Plugins/` の直下の順に探す (`PluginImageCache`)。取り込んだあと・Files アプリから戻ったあと・Adv. を開いたときに、「見つからなかった」記録は捨てて探し直す
  - 読み込むときにプラグインの先頭 (`PluginName` / `PluginMode` / `PluginType` / `PluginRequire` / `PluginIcon`) を読む。構文エラーのファイルや、`Run()` も `OnActive()` も無いファイルは追加せず、理由を表示する
  - 保存されたものは、次回起動時も並ぶ。**長押し → 削除**で消せる (内蔵は消せない)。そのフォルダに .lua が無くなったら、画像ごと消える
  - ファイルアプリを SwiftUI の `.fileImporter` ではなく UIKit のピッカーで開くのは、外側の画面 (RootView) にも `.fileImporter` があると、内側のものが開かないことがあるため
- **Undo**: 1回の実行 = Undo 1回分。↶ で実行前に丸ごと戻る
- **print() の出力**はメニュー下部の「出力」欄に出る。エラーは「ファイル名:行番号: 内容」でダイアログに出る
- **内蔵プラグイン** (`BuiltinPlugins.swift`): `quad_InOut` / `quad_OutIn` / `Join Slides (Fixed)` (添付された Malody V 用プラグイン。`quad_InOut` / `quad_OutIn` は、置くウィップを**一括で置く**ように直してある。下の「quad_InOut / quad_OutIn の一括配置」) と、editor.html から移植した `終点と始点を繋げる` / `折り返し敷` / `枝分かれ敷` が最初から入っている (結合系は、上の Order ボタンの「順番に選択」を使う)
- **BetterMalody 用の内蔵プラグイン** (添付された Lua をそのまま収録): `BM Ease effects` (カーソルから scroll を 16 種類のカーブで置く。入力は `scroll, 開始値, 終了値, 長さ(拍), 1拍あたりの点の数`) / `BM Image to holds (img2hold)` (画像を選ぶと、黒い部分を 1 幅のホールド (seg 1 個のスライド) に変える。カーソルの拍から上へ並ぶ。入力は `長さ(拍) 1拍あたりのtick 閾値(0-255) 反転(0/1)`) / `BM Select by filter` (種類・x・幅・拍の条件でノーツを選択。`slide x=10-50 !w=3-4` のように書く)。
  * `hs` (Taiko 用) の effect はこのエディタには無いので、置かずに「未対応」に出す。Taiko / Key 用の指定 (`tap` `long` `lane=` `don` `ka` など) は、Slide の譜面には該当するノーツが無いので何も選ばれない
  * img2hold は、画像を横 256 × 縦 (長さ × tick) に引き伸ばして白黒にする (`DecodeImage`)。細かい画像だと、ホールドの数が多すぎて時間がかかる (メニューの停止で止められる)
  * img2hold の **画像の取り込み元** は、最初のメニューで「写真」(`ReadBytesSelect` の `'photo'`。写真アプリの画像ピッカー。アクセス許可は要らない) か「ファイル」を選ぶ。画像を選ぶと **プレビュー画面** (`Editor:ShowImagePreview`) が開き、**長さ(拍) / 分割数(1拍あたりの tick) / しきい値 / 反転** を、結果を見ながら変えられる。「ホールドを作成」を押すと、その設定で作る (キャンセルでは何も作らない)
    + プレビューは、`DecodeImage` と同じ関数で 256 × (長さ × 分割数) の白黒を作り、しきい値をかけたもの (ホールドになる所が水色)。拍の線 (下 = カーソルの拍 = 0) と、ホールドの本数 (縦に続く暗い所の塊 1つ = 1本。実際に作る本数と同じ数え方) も出る。「白黒」に切り替えると、しきい値をかけない画像が見える
    + 表示の比率は、「レーンの比率」(既定。現在のズームでレーンに並べたときの縦横比の目安。高さ 820pt・レーンの幅 837.6pt が基準) と「256×N px」(引き伸ばした後のピクセルの比率) を切り替えられる
    + 本数が 5000 本を超えると、時間がかかる目安を出す。本数が 0 のときは「ホールドを作成」を押せない
    + `Editor.ShowImagePreview` が無いエディタ (本物の BetterMalody など) では、これまでどおり `長さ 分割数 しきい値 反転` を文字で入力する

### 操作型プラグイン (PluginType 2。例: GizaSlide)
`Run()` を1回実行する型とは別に、**押すと「アクティブ」になり、レーンのタッチを受け取り続ける**型に対応している。Adv. メニューでは、行に **ON** と出て、アイコン (`PluginIcon`) が付く。

- **使い方 (GizaSlide の例)**: スライドを1本選ぶ → Adv. で GizaSlide を押す (ON) → レーンの真ん中に**つまみ**が出る → つまみを横にドラッグすると、スライドがギザギザの形になる → もう一度押す (OFF) か、別のツール・Back でつまみが消えて終わる
- **イベント**: アクティブの間、レーンのタッチが次のように渡る。`OnActive` (押した瞬間) / `OnDeactive` (終わるとき) / `OnClick` (動かさずに離した) / `OnDragStart` (動かし始め。位置は指を置いたところ) / `OnDragMove` (動くたび) / `OnDragEnd` (離したとき)。プラグインに無いイベントは何もしない
- **位置**: イベントの中で `Editor:GetClickX()` (レーン上の x: 0〜255)、`GetClickBeat()` (いまの分割に合わせた拍)、`GetClickBeatFree()` (合わせない拍) が、触れている位置を返す
- **スプライト**: `Editor:AddSprite(名前, 画像のファイル名)` で、レーンの上に画像を出す。戻り値のモジュールの `.Beat` (縦の位置の拍) / `.X` (中心の横位置。レーン幅に対する %) / `.Width` (幅。レーン幅に対する %。高さは画像の縦横比のまま) を書き換えると、すぐ画面に反映される。**`.EndBeat`** (拍の表) も入れると、画像を `.Beat` から `.EndBeat` まで縦に引き伸ばして描く (選択範囲の表示用。どちらの拍が大きくてもよい。`Delete_Effects.lua` の黄色い範囲など)。同じ名前で `AddSprite` をもう一度呼ぶと、新しい画像を作らずに同じモジュールを使う。`RemoveModule(名前)` で消す。`FindModule(名前)` で探せる。アクティブが終わると、残っていても消える
- **Undo**: 1回のドラッグ (または1回のクリック) = Undo 1回分
- **メインスレッドで動く**: 1つのイベントは短く終わるので、タッチ処理の中で、そのまま実行する (書き換えの途中が一瞬映ることがない)。1つのイベントは2秒まで (超えると止める)。そのかわり、操作型の中では `ShowMessage` は表示だけして待たず、`GetUserInput` は使えない (nil が返る)。エラーは画面の下に表示される
- 実装: `PluginSession` (エンジンを起動・イベントを1つずつ呼ぶ) / `EditorState.pluginTouch` (タッチの振り分け) / `EditTool.plugin` / `Renderers.drawSprites` (画像の描画)

### 順番に選択 (Order ボタン)
EDIT の右ボタン列、**Remove の下・Adv. の上**に **Order** (①②) がある。スライドを**タップした順に番号を付けて**記録するツールで、結合系プラグインがこの順番を使う (editor.html の「順番に選択」と同じ)。

- **使い方**: Order を押してから、スライドをタップする。1番目は**赤**、2番目以降は**水色**で、始点に番号が出る。ほかのツールに切り替えても順番は残る (ボタンの文字が `Order 3` のように、選んだ数になる)。もう一度 Order を押すと、ツールだけ OFF (順番は残る)
- **重なったスライド**: 順番に入れたスライドは、タップの当たり判定から外れる。同じ場所をもう一度タップすると、下に重なっているスライドが選べる
- **リセット**: スライドの無い所をタップすると、順番を全部リセットする (ほかのツールの「何も無い所をタップで選択解除」と同じ)。結合系プラグインを実行すると、結合したあとにリセットされる
- LASSO などの通常の選択とは**別**に記録される (併用できる)。Undo の対象ではない。消えたスライドは順番から外れ、番号が詰まる
- `EditorState.orderIDs` (順番) / `EditorState.orderTap` (タップの処理) / `Renderers.drawOrder` (番号の表示)
- Lua からは `Editor:GetOrderNotes()` (順番に並んだノーツ。`.Length` と 0 始まりの添字) と `Editor:ClearOrderNotes()` (リセット)。**このエディタ独自の API** なので、本物の Malody V では存在しない (プラグイン側で `Editor.GetOrderNotes ~= nil` を調べて使う)

### 結合系プラグイン (editor.html から移植)
スライドを選んでから、メニューのプラグインを押す。選ぶのは**スライドだけ** (タップ・ウィップが混ざっていても無視される)。結合したあと、本体以外のスライドは消えて、順番はリセットされる。

| プラグイン | 順番に選択 **2本以上** (手動) | 順番に選択 **1本** + 選択中のスライド (自動) | 順番に選択 **なし** (選択中のスライド) |
|---|---|---|---|
| **終点と始点を繋げる** | 選んだスライドを、始点 beat の早い順に、前の終点 → 次の始点を一直線に繋ぐ (同じ beat は選んだ順) | (1本だけでは、2個以上選ぶよう表示) | 選択中のスライドを、始点 beat の早い順に繋ぐ |
| **折り返し敷** | **選んだ順どおり**に、行ったり来たりしながら一筆書きで結合 (1番目が本体。順行 → 逆走 → 順行…) | 1番目が本体。選択中のほかのスライドを、始点 beat の早い順に結合 | 始点がいちばん早いスライドが本体。残りは始点 beat の早い順 |
| **枝分かれ敷** | 選んだスライドのうち、始点がいちばん早いものが幹 (同じ beat は選んだ順の早いほう)。残りが枝 | 1番目が幹。選択中のほかのスライドが枝 (始点 beat の早い順) | 始点がいちばん早いスライドが幹 |

- 各スライド内部の seg の並び (逆走・折り返し・マイナス beat) は変えない。枝分かれ敷は、枝を幹の seg の通り道の上の、その枝の終点にあたる位置から差し込む
- **枝分かれ敷 (新しい仕様)**: 枝は、幹の上のその枝の終点にあたる位置から、枝を逆走して始点へ → 枝を順行して終点へ → 幹へ戻る、とたどる。
  * 幹にも枝にも、**すでに枝分かれ敷を使ったスライド**を使える。幹: いま付いている枝の周回はそのまま残して、新しい枝を「幹の通り道」(beat が前の seg より先へ進む seg だけを拾った折れ線。beat が戻る周回は入れない) の正しい位置へ差し込む。枝: 枝の中の周回ごと、逆走 → 順行でたどる (枝が終点より先まで周回しているときは、いちばん遅い beat を幹との接続点にする)
  * 装飾の始点が本体より早くてもよい。その部分は、マイナス beat (整数部がマイナス、分子は 0 以上) の seg になる
  * **速さ**: seg が何万個もあるときは、下の `GetNoteSlideBodyAll` / `ReplaceNoteSlideBody` / `DeleteNotes` を使って、スライド1本につき1回の往復で読み書きする (以前は seg ごとに往復して、30分ほどかかることがあった)。これらが無い環境 (本物の Malody V など) では、従来どおり seg を1個ずつ読み書きする。seg は Lua の表を作らず、「整数部, 分子, 分母, x」を4つずつ並べた平らな配列で持つ
- **バグスライド (beat の重複) は常に許す**: このエディタは beat が重複しても描画が崩れないので、境目の自動ずらし (結合順 × 1/8477 拍) も、重複 seg の自動修復 (1/9001 拍ずつ) も行わない (editor.html の「バグスライドを許す」を常に ON にしたのと同じ)。結合のたびに beat が動かず、境目が直角のまま残る
- 「順番に選択」が1本だけで、ほかに選んだスライドも無いとき (折り返し敷・枝分かれ敷) は、何もせず、選び方を表示する。元の editor.html にあった「1本だけでバグ修復」は、重複を常に許すようにしたので無くなった
- 「終点と始点を繋げる」「折り返し敷」のロジックは editor.html の `mergeSequentialInto` / `mergeJoinInto` と補助関数を1対1で移植したもの (枝分かれ敷は、上の新しい仕様で作り直したので、editor.html の `mergeBranchesInto` とは結果が変わる)。元の関数を (`allowDupBeat = true` で) そのまま実行した結果と、ランダムな譜面 1800 通り (順番なし / 1本 + 装飾 / 手動の3パターン) で出力が完全に一致することを確認している (`lua-engine-src/test_html_diff.js`)

### quad_InOut / quad_OutIn の一括配置
選んだウィップの間に、2次のイージング (In / Out を交互) でウィップを敷き詰めるプラグイン。ウィップの数が多いと (数千個になる)、実行に何分も掛かっていた。
- **遅かった理由**: 置くウィップ 1個につき `AddNote` → `SetNoteBeat` → `SetNoteX` → `SetNoteWidth` の 4回、Lua とメインスレッドのやり取りがあり、そのたびに譜面の配列が書き換わって画面が描き直されていた (ウィップが 5000 個なら 約 2万回)
- **今は**: 置くウィップを全部決めてから、**1回のやり取りで一括して置く** (枝分かれ敷などの「一括」と同じ考え方)。選んだウィップの beat / x / 幅も、1個につき 1回だけ読む。**出来上がる譜面は以前と同じ** (beat・x・幅・個数・並び順・メッセージ。選んだウィップが 2〜60 個のランダムな譜面 112 通りで、以前の版と完全に一致することを確認している。ウィップ 100 個を選んだ例で、やり取りは 約 1万9千回 → 約 400 回)
- **入口**: `PluginBridge+Lua.swift` の `bulkAnswer` / `PluginBridge.swift` の `addWipes`。新しい `Editor:AddWipesBulk({…})` を使うか、これまでどおり `bulkHoldsTag` と同じ「通り道」で、`Editor:GetUserInput(PluginBridge.bulkWipesTag, "整数部,分子,分母,x,幅,…")` (見出しが `@@MSE_ADD_WIPES@@` で始まるとき) は、ダイアログを出さずにウィップを一括で置く。1個ぶんは 5つの数 (beat は `[整数部, 分子, 分母]`、x は 0〜255、幅は 1〜255 に収める。beat が負なら 0 拍)。答えは `"ok <置いた数>"` で、5つずつに割り切れないなど読めない入力は、何も置かずに nil。どちらの呼び方も同じ結果になる
- **本物の Malody V では**: `GetUserInput` が入力欄を出してしまうので、このエディタ独自の API (`Editor.GetOrderNotes`) があるときだけ一括で置く。無い環境や、一括が失敗したときは、従来どおり 1個ずつ置く (置く前に失敗するので、二重には置かれない)
- Undo は、今までどおり 1回の実行 = 1回分

### 仕組み
**公式 C 版 Lua 5.4.9 (MIT) をそのままアプリに組み込んで動かしている**。Lua のソースはリポジトリに置かず、ビルドのたびに `scripts/fetch-lua.sh` が公式から取ってきて `Vendor/CLua/src` に展開する (`Vendor/` は `.gitignore`。Rubber Band と同じ運用)。iOS で使えない `loslib.c` (`system()` を呼ぶ) などは展開時に外し、代わりに `Sources/Plugins/CLua/LuaSandboxLibs.c` が安全な標準ライブラリを提供する。
- **対応する Lua**: 5.4 の全文法 (整数 / 浮動小数・`//`・ビット演算・coroutine・`goto` など)。標準ライブラリは `string` / `table` / `math` / `utf8` / `coroutine` / `os` (`time` `clock` `date` `difftime` のみ) / `io` (`write` だけ。出力は Adv. の「出力」欄へ) / `bit32` (5.2 互換)。5.1 / 5.2 向けに書かれたプラグインのために、`unpack` `loadstring` `math.atan2` `math.pow` `math.log10` `table.getn` も残してある。**使えない**: `require` / `dofile` / `loadfile` / `io.open` / `os.execute`、バイナリチャンクの `load`
- Lua 5.4 は整数と浮動小数を区別する (`3.0` は `3.0` と表示される・`string.format('%d', 2.5)` はエラー)。`GetNoteX` などが返す座標・個数は整数、`GetNoteTime` は浮動小数
- プラグインごとに VM (グローバル環境) が別なので、プラグイン同士で変数が混ざらない。`Run()` のたびに最初から読み直す
- **中断**: `lua_sethook` の命令カウントフックが、停止ボタン (C11 アトミックの旗) と期限 (操作型の 1 イベント = 2 秒) を見ている。`while true do end` も、`pcall` の中の無限ループも、coroutine の中も、すぐ止まる
- **Swift とのやり取り**: `Editor:〇〇()` は、C の関数 (`LuaCBridge.c` のトランポリン) を経由して `PluginBridge+Lua.swift` に直接届く (JSON は使わない)。Lua のエラー (longjmp) は、Swift のフレームを抜けたあとで C 側が投げる
- **譜面のスナップショット**: Run() の開始前に、譜面・選択・表示位置を丸ごと手元へ写し取り (`captureSnapshot`)、`Editor:〇〇()` はすべてそのコピーを読み書きする (メインスレッドとのやり取りは 0 回)。エディタへ書き戻す (`flushMain`) のは、**ダイアログを出す直前**と**正常終了 (.ok) のとき**だけで、Undo 1 回分・`chartChanged` 1 回。ダイアログを出す前にエラー / 中断で終わったときは、書き戻さずに捨てる (譜面を壊さず、余計な Undo も積まない)。操作型プラグインも、1 イベントごとに同じ流れ
- **画像データ**: `ReadBytesSelect` が返すのは `MLuaBlob` (Swift が持つ画像データへの不透明ハンドル。Lua 側は 16 バイトだけ)。`#blob` / `blob:byte(i, j)` / `blob:sub(i, j)` / `blob:tostring()` と、`string.byte(blob, …)` / `string.sub(blob, …)` / `string.len(blob)` が使える。`ShowImagePreview` / `DecodeImage` は `MLuaBlob` と普通の文字列のどちらも受け取り、`DecodeImage` の戻り値は 1 ピクセル = 1 バイトの普通の Lua 文字列 (`string.byte(gray, i)` がそのまま動く)。Base64 は使わない
- **内蔵プラグインの情報** (`PluginName` など) は `BuiltinPlugins.staticInfo` に静的に持っていて、起動のたびに Lua を動かして調べない (`.lua` を変えたら、ここも直す。`Milestone1Tests` が Lua の検査結果と突き合わせて、直し忘れを知らせる)。ユーザーのプラグインの検査結果は `Library/Caches/plugin_meta_cache_v1.json` に覚えておき、ファイルが変わっていなければ使い回す
- **Swift Playgrounds では動かない**: Lua の C ソースが要るので、GitHub Actions (`build-ipa.yaml`) か、`bash scripts/fetch-lua.sh` と `xcodegen generate` を済ませた Xcode でビルドする

### Editor の API (APIリファレンス.txt との対応)
`Editor:関数名(...)` の形で呼ぶ。ノーツは**番号** (1, 2, 3…。本物の Malody と同じく数値なので、`'m-' .. note .. 'grip'` のように文字列と連結できる)、`GetSelectNotes()` などの一覧は `.Length` と 0 始まりの添字 (`Notes[0]`)。拍は `{beat=, numor=, denom=}` の表。

| 状態 | 関数 |
|---|---|
| **実装済み (添付プラグインで使用・動作確認済み)** | `GetSelectNotes` `GetNoteTime` `GetNoteBeat` `GetNoteX` `GetNoteWidth` `GetNoteType` `GetNoteSlideBodyCount` `GetNoteSlideBodyBeat` `GetNoteSlideBodyX` `AddNote` `DeleteNote` `SetNoteBeat` `SetNoteX` `SetNoteWidth` `AddNoteSlideBody` `SetNoteSlideBodyX` `DeleteNoteSlideBody` `BeatAdd` `BeatMinus` `StartBatch` `FinishBatch` `ShowMessage` `ShowTip` |
| **実装済み (操作型プラグイン GizaSlide で使用・動作確認済み)** | `GetClickX` `GetClickBeat` `GetClickBeatFree` `AddSprite` `RemoveModule` `FindModule` `MakeBeat` `GetNoteBeat(note, false)` (終点) |
| **このエディタ独自 (本物の Malody V には無い)** | `GetOrderNotes` (Order ボタンで選んだ順のスライド) `ClearOrderNotes` (その順番をリセット) `GetNoteSlideBodyAll` (スライドの seg を全部、1回の往復で読む。戻り値は 1 始まりの平らな表で、`[整数部, 分子, 分母, x]` が seg の数だけ並び、`.Length` が seg の数) `ReplaceNoteSlideBody` (スライドの seg を、同じ形の平らな表で丸ごと置き換える。並べ替えない) `DeleteNotes` (ノーツの番号を並べた表を渡して、まとめて消す) `AppendNoteSlideBody` (seg を並べ替えず、足した順のまま末尾に足す。beat が行ったり来たりするバグスライド用) `AddHoldsBulk(ompu, {頭tick, x, 長さtick, …})` (ホールドを一括で置く。置いた数を返す) `AddWipesBulk({整数部, 分子, 分母, x, 幅, …})` (ウィップを一括で置く。置いた数を返す。5 つずつに割り切れないときは何も置かずに nil) |
| **実装済み (使い方は推測。実際のプラグインで確かめて調整)** | `GetCurrentTime` (ms) `GetSystemTime` `GetCurrentBeat` `GetCurrentDivide` `GetNoteCount` `GetNoteAt` `GetTimeCount` `GetTimeAt` `GetEffectCount` `GetEffectAt` `AddTime` `DeleteTime` `AddEffect` `DeleteEffect` `SelectNote` `SetGridLine` `SeekTo` `MakeBeat` `GetUserInput` |
| **実装済み (BetterMalody 用の内蔵プラグインで使用。モックで動作確認)** | `GetUserOption` (題, 選択肢の表, コールバック。選んだ番号は 0 始まり。キャンセルではコールバックを呼ばない) `ReadBytesSelect` (題, コールバック, 取り込み元。取り込み元は省略可で `'file'` = 「ファイル」アプリ (既定) / `'photo'` = 「写真」アプリ (画像だけ)。1つ選ぶ。中身は 1文字 = 1バイトの文字列。キャンセルは nil) `DecodeImage` (画像を 幅×高さ の白黒に。1ピクセル = 1文字、上の行から。写真の向きは直す) `ChartInfo` (譜面の meta の値。mode など) `ClearSelection` / `AddEffect` は scroll・jump 以外の種類 (hs など) を未対応として通過 |
| **このエディタ独自 (画像プレビュー)** | `ShowImagePreview` (題, 画像のバイト列, 長さ(拍), 分割数, しきい値, 反転(true/false), コールバック。画像のプレビュー画面を出して、「ホールドを作成」を押したときだけコールバックを `(長さ, 分割数, しきい値, 反転)` で呼ぶ。キャンセルでは呼ばない。本物の Malody V / BetterMalody には無いので、プラグイン側で `Editor.ShowImagePreview ~= nil` を調べて使う) |
| **未対応 (呼ばれると、何もせず通過して、実行後にどれが呼ばれたかを表示)** | `GetNoteFlag` `GetNoteGroup` (どちらも 0 を返す) `SetNoteFlag` `SetNoteGroup` `WriteFilePlugin` `ReadFileSelect` `ReadData` `WriteData` `WriteChartCustom` `CallShortcut` `GetUserSelect` `AddText` `AddSpriteUndo` `AddTextUndo` `RemoveSpriteUndo` |

- `GetUserInput(題, 初期値, コールバック)`: OK を押したときだけ、答えの文字列を `コールバック(値)` に渡して呼ぶ (キャンセルでは呼ばない)。戻り値でも同じ文字列を返すので、コールバックを使わない書き方もできる。`(題, コールバック)` のように初期値を省いてもよい。`wipe2hold` のようにコールバックで受け取るプラグインは、この対応で動く (操作型プラグインの中では、これまでどおり nil が返り、コールバックは呼ばれない)
- `GetNoteBeat(note, true)` は始点、`GetNoteBeat(note, false)` は終点 (スライドは、始点 + 最後の seg の相対 beat)。`GetNoteTime` も同じ
- ノーツの種類は `Tap = 1` / `Wipe = 1024` / `Slide = 2048` (`GetNoteType` の戻り値、`AddNote` の引数)。スライドは「seg を持つノーツ」なので、`AddNote(2048)` で作ったノーツは、`AddNoteSlideBody` で seg を足すまではタップとして保存される
- `AddNoteSlideBody(note, beat)` は、seg を **beat の順になる位置に挿入**して、その位置 (0 始まり) を返す (本物の Malody と同じ。同じ beat なら、あとから足したほうが後ろ)。`SetNoteSlideBodyX` などの添字は、この並び順
- スライドの seg の beat / x は、始点からの**相対値** (mc と同じ)。`DeleteNoteSlideBody(note)` は seg を全部消し、`DeleteNoteSlideBody(note, i)` は i 番目 (0 始まり) だけ消す
- 拍の分母は約分して保存する。分母が 2^22 を超える拍や、極端に遠い拍は 1/1048576 拍に丸める。負の拍は 0 拍に直す
- `SetNoteX` は 0〜255、`SetNoteWidth` は 1〜255 に収める
- API を足す場所: ① `LuaVM.swift` の `LuaMethod` に case と名前 (`all` の表) を足す → ② `PluginBridge+Lua.swift` の `execute` に `case` を足す (引数は `LuaArgs` で読み、結果は `mlua_push…` で積んで、返す値の個数を `return` する。エラーは `throw LuaArgError(message:)`)。譜面を触るときは `snap` (スナップショット) の上で行い、書き換えたら `touch()` を呼ぶ。Beat だけで済む計算は C (`LuaCBridge.c` の `mlua_register_beat_methods`) に足してもよい

## More メニュー: コピー / 範囲選択 / 変換
コピー・反転・変換はすべて「選択状態のノーツ (赤いノーツ)」が対象。
- **見た目 (本家の画面収録から実測)**: 幅 275pt・1行 45.6pt。黒 50% の半透明 + 白の細い縁で、下の譜面や背景が透けて見える。各項目は「アイコン + 文字」(本家と同じ機能の項目は本家のアイコン。Time range だけ、正方形の中に上矢印の自作アイコン)。選択中のツール (Time range / Slide modify) は青 (`Color.panelBlue`)
- **位置**: 本家は、メニューの上端が More ボタンの中心の 263pt 上。自作は More ボタンが本家より下にある (EDIT のボタンが多い) ので、メニューもその分下に出る (`EditorView.moreMenuTop` / `RightPanel.moreCenterY`)。画面の下にはみ出すときだけ上へ寄せる
- 本家の「Cut」は未実装なので、その行は無い (本家の下側にある、項目の無い空白も省いてある)。アイコンの輪郭を直したいときは `MoreMenuIcons.swift` の `MoreMenuIconData`
- **Copy**: 選択中のノーツを保存する (いちばん前のノーツの拍を基準にした相対位置で持つ)。何も選択していないときはトーストで知らせる
  * SETTING の **time rangeを用いたコピペで始点beatから最初のノーツまでの長さを保存する** (初期値オフ。保存される: UserDefaults `editor.copyKeepsRangeOffset`) をオンにすると、**Time range の範囲が出ている間の Copy** は「範囲の始点の拍」を基準にする。Paste すると範囲の始点が再生ラインに来て、始点から最初のノーツまでのズレ (LFB に乗っていない 25:273/18392 の分など) もそのまま保たれる。再生ラインを範囲の始点に合わせて貼ると、もとのノーツと同じ拍に重なる (同時押し用)。Time range を抜けたあとの Copy は、オンでも最初のノーツが基準。関連コード: `EditorState+Tools.swift` の `copySelection`、`EditorState.copyKeepsRangeOffset`
- **Paste**: 保存したノーツを、再生ラインの位置にいちばん前のノーツが来るように貼り付ける。貼り付けたノーツは選択状態になる
- **Time range**: 始点の拍 → 終点の拍の順にレーンをタップすると、その間 (両端を含む。ノーツの先頭の拍で判定) のノーツが選択状態になる。3回目のタップで始点からやり直し。Time range を抜けると範囲の表示は消えるが、選択は残る (Note / Wipe / Slide を選べば、そのまま動かせる)
- **Flip notes horizontal**: 選択中のノーツを左右反転。何も選択していないときは何もしない (トーストで知らせる。全ノーツの反転は、大きい譜面で処理落ちするため行わない)。鏡の軸はレーンの真ん中 (x=127.5。x' = 255 - x)。グリッド線の上にあった中心 (スライドは始点と各 seg の点それぞれ) は、反転後もグリッド線 (j → 線の数 - j) の上に来る (`EditorState+Tools.swift` の `flippedX`)。以前は軸が x=127 (254 - x) で、反転後が 1 ずれていた
- **Grid settings**: 押した瞬間に、画面の真ん中に本家風のダイアログが出る (下から上がるシートの待ち時間なし)。背景は `UIVisualEffectView` で強くぼかし、枠は黒 50% の半透明。Grid lines はバーを触る / なぞって 1〜64 を決める。Grid align はチェックボックス。「完了」で反映、「戻る」で破棄。表示の切り替えは `EditorState.showGridDialog`
- **Grid align ON のときのノーツ位置 (本家と同じ)**: 幅は 1マスの整数倍。**ノーツの中心** が、いちばん近いグリッド線に合う (`EditorState.snapNote`)。幅が偶数マスなら両端もグリッド線の上、奇数マス (例: 32 Grid で 7マス) は両端がマスの半分ずれる。ノーツがレーン (0〜255) の外にはみ出さない範囲で線を選ぶので、奇数マスのノーツは左右の壁から半マス以上内側になる。スライドの seg を置く / 動かすときも同じ規則 (seg の x は中心)。ノーツを移動するときは、中心をマスの整数倍だけ動かす (`snapDeltaX`)
- **Slide to Wipe / Wipe to Slide**: 選択中のノーツだけを変換する (Wipe to Slide は選択中の Wipe が2個以上必要)。変換後のノーツは選択状態になる
- 関連コード: タッチ処理 `EditorState+Tools.swift` の `laneTouch` / ジェスチャ `EditorView.swift` の `LaneView` / 描画色 `Renderers.swift` の `selTap*` `selWipe*` `selRibbon` `selDot`

## META / SETTING (右ボタン列 + 右ウィンドウ。シートはやめた)
BPM list / Effect list と同じ作りに統一した。`SidePanel` に `.information` / `.setting` を足して、`SidePanelLayer` / `SideWindow` がそのまま出し入れする (右の端から滑って入る・ウィンドウより左を触ると閉じる・右ボタン列は開いている間だけ見えなくなる)。

- **META** (`EditorState.metaOpen`): 押すと、右ボタン列が EDIT と同じ動き (`panelSwap`) で **Back / Information / More / Review / Quit** に入れ替わる。アイコンの左の名前 (Back / Information / More / Review / Quit) も EDIT と同じく、2.6 秒たつと消える。本家の Delete all / Upload は使わない。階層は無い
  - **Information**: 右ウィンドウ (`InformationWindowContent`)。曲名 / Original Title / アーティスト / Original Artist / Version / Creator (入力欄。打つたびに譜面へ反映してオートセーブ)、**曲のファイル / 背景ファイル (mc に書くファイル名の入力欄。書き換えられる。付属の音源・画像のファイル名そのものは変わらず、mc の記述だけが変わる。mcz に書き出すときは新しい名前で入る。曲のファイルを空にすると、読み込んだ音源のファイル名が使われる)**、背景ファイルの下の **写真から読み込む**、オフセット (ms。入力欄 + −10 / +10 ボタン。マイナスも打てる)。縦にスクロールでき、入力欄以外を触るとキーボードが下がる
  - **More (•••)**: 押した瞬間に mcz を作って、共有シート (保存 / AirDrop / ファイルなど) を出す。もう 1 回タップする必要は無い (`EditorState.shareMCZNow` → `MCZSharer`)。失敗したときはトーストで知らせる
  - **Review** (自作。More の下、Quit の上。アイコンは正方形の中に小さい正方形 = `ReviewIcon`): 押すと、ボタンの左に EDIT の More と同じ見た目のポップアップメニュー (`EditPopup.review`) が開き、2 つの機能を別々に実行できる
    - **ノーツの重なり `(該当箇所へジャンプ)`** (`EditorState.reviewChart`): 通常ノーツ (tap) 同士の重なり / 近すぎ探し。**同じ拍** の tap と tap で、**端と端 (x ± w/2) の間隔が 1 マス未満** のところを探す。ここでいう 1 マスは Grid lines の 1 マスではなく、**レーンの座標 (0〜255) の 1 単位** (256 分割の 1 マス)。Grid lines の設定には左右されない。完全に重なっている・一部だけ重なっている・ぴったり接している (間隔 0)・1 マスに届かず空いている、のすべてを見つける (w が奇数だと端が .5 になるので、間隔 0.5 も見つかる。間隔がちょうど 1 なら見つけない)。調べるのは tap どうしだけで、tap と wipe、tap とスライドの始点・seg、wipe 同士、スライド同士は、重なっていても調べない。見つかったら、再生中なら止めて、いちばん早い拍へ飛ぶ (複数あっても時系列で最初の 1 か所。直さずにもう一度押すと、同じところへ飛ぶ)。見つからなければ、画面の上に半透明の黒い札「0 issue found」が一瞬だけ出て勝手に消える (`ReviewNoticeLayer`。Grid settings と同じ濃さ・縁・形を縮めたもの。0.08 秒で出て、0.4 秒見せて、0.22 秒で消える)
    - **中継点のタイミングの重なり `(一括修正)`** (`EditorState.reviewFixDuplicateSegBeats`): 譜面内の全スライドについて、同一スライド内の `seg` 配列に同じ beat の中継点がある場合に、後ろの要素の beat を `1/65536` (2^16 分の 1) 刻みで後ろの空きタイミングへ一括修正する。`seg[0]` が `[0,0,1]` でも始点との重複とはみなさず、`seg` 配列どうしの重複のみ判定する。隣り合っていない重複 (`[2,0,1] → [4,0,1] → [2,0,1]`) や 3 点以上の重複もすべて解消し、`[2,1,3]` のように分母が 65536 を割り切らない拍も分母を 65536 に揃えて元の拍より後ろの格子点へずらす (分母が 65536 を超えない)。経路圧縮付き Union-Find で O(N) で処理するため、重複 seg が数万個あってもクラッシュしない。修正は 1 回の Undo で元に戻せる。重複が 0 件のときは「0 issue found」を出す
  - **Quit**: 押した瞬間に、再生を止めて・保存して・エディタを閉じてファイル選択へ戻る (`EditorState.quitEditor`)。確認ダイアログは出さない (保存してから閉じるので、編集は失われない)
  - **Back**: いつもの列 (EDIT / BPM / EFFECT / TEST / META / SETTING) に戻る
- **SETTING**: 右ウィンドウ (`SettingWindowContent`)。項目は、これまでの SETTING と同じ (曲の音量 / ノーツサウンドの音量 / ノーツサウンドの種類 / 背景画像の暗さ / 立ち上がりをはっきりさせる / beatが時系列順でないsegを置くのを許可する / slide modifyでのsegの移動で縦方向の移動を許可する / 現在位置を分割(LFB)の線にスナップする / 曲の長さ・スクロールの範囲を制限する (初期値オン。オフにすると、遠い点も曲の長さに含め、再生ラインをマイナスの拍や曲の終わりより先にも動かせる) / Undo / Redo を 2 点 / 3 点同時押しで行う (初期値オフ。オンにすると、EDIT 中に 2 本指のタップで Undo、3 本指のタップで Redo。右メニューの ↶ ↷ ボタンは消える。`MultiFingerTap.swift`) / 長押しで選択解除)。文字・縁取り・選んでいる色 (`Color.panelBlue`) を他の右ウィンドウにそろえ、縦にスクロールできる。チェックボックスは白い縁取りの四角

## レーンからノーツをはみ出せる (SETTING のチェックボックス)

- SETTING の **レーンからノーツをはみ出せる** (`EditorState.allowNoteOverflow`。保存される: UserDefaults `editor.allowNoteOverflow`。**初期値はオフ**)
  * **オン** (以前の動き): 制限は「ノーツの**中心**が x:0〜255 の外に出ない」ことだけ。端 (中心 ± 幅の半分) は外枠の外へはみ出してよい
  * **オフ**: ノーツの**端**も外枠 (x:0 / x:255) から出さない。対象は 置く / 動かす / 幅スライダー / スライドの seg を置く・動かす (Slide ツール・Slide modify)
    + **Grid align がオンのとき**: 普通は今までどおり、中心を最寄りのグリッド線に合わせる。ただし、その位置だと端が外枠を越えるときだけ、中心のグリッド吸着をやめて、**端が外枠ぴったりになる位置**に止める (例: 16 Grid で幅 4 マス (64) なら、左端 x=32 / 右端 x=223 が、端が外枠に接する位置)
    + 幅が奇数のときは、整数の x では端が 0.5 ずれるので、内側へ寄せる (外へは出ない)。幅 255 だけは収まる位置が無いので x=127〜128
    + スライドは、始点と全 seg の点の端が収まるように止める (各点の幅は、ノーツの幅 w と同じ)
    + すでにはみ出している譜面のノーツを動かすときは、「いまの位置まで」は許す (これ以上外へは行かせない。中へは戻せる)
    + プラグイン (Lua) が置く / 動かすノーツ、貼り付け (Paste)、反転 (Flip) は、この設定では止めない (反転は左右対称なので、収まっていたノーツは収まったまま)
  * 関連コード: `EditorState+Tools.swift` の `snapNote` / `laneCenterRange` / `laneFitted` / `laneFittedHead` / `beginMove` (固定変位の端の計算) / `applyCenteredMove` / `resized`

## SETTING / キー音
- 右ボタン列の META の下の **SETTING** で、BPM list / Effect list と同じ右ウィンドウが開く (閉じるのは、ウィンドウより左を触ったとき。中身は「META / SETTING」を参照)
  - 曲の音量 / ノーツサウンドの音量 (0〜100%、5%刻み)。値は次回起動時も保存される (UserDefaults: `editor.musicVolume` / `editor.noteVolume`)
  - **ノーツサウンドの種類**: `hit` / `hit-1` / `hit-2` / `sample-normal` の 4 つから選ぶ (2×2 のボタン。選んでいるものが水色。初期値は `sample-normal`)。押すと 1 発鳴って確かめられる。次回起動時も保存される (UserDefaults: `editor.noteSound`。値は音の名前そのまま)。再生中に切り替えると、次に予約するノーツから新しい音になる (すでに予約した 0.25 秒ぶんは前の音のまま)
  - 曲を再生したまま開いて、音量を調整できる (開いても再生は止まらない。ウィンドウより左を触ると閉じる)
  - ノーツサウンドのスライダーは、指を離した時に1発鳴って音量を確かめられる。0% でキー音オフ
  * **タッチエフェクト** (チェックボックス、初期値オフ。保存される: UserDefaults `editor.touchEffect`)。オンのとき、画面のどこを触っても、触れた所に白い輪 (直径 90pt・0.3 秒で 0.5 倍 → 1.5 倍に広がって透明になる) が出て、触れている間は赤い半透明の丸 (直径 56pt) が指についてくる。テストプレイ中も、このチェックに合わせて同じものが出る (オフなら出ない。以前は常に出ていた)
    + 軽さ: 描くのは CALayer だけで、SwiftUI の再描画は起こさない。輪の動きは Core Animation が描くので、アプリ側は毎フレーム何もしない。層は使い回す。オフのときはジェスチャも層も画面から外す
    + 他の操作に影響しない: タッチを見るだけのジェスチャで、他のジェスチャを止めない・遅らせない・タッチを奪わない。複数の指も出る。テストプレイが出ている間はエディタ側を外す (二重表示を避ける)
    + 関連コード: `TouchEffect.swift` (`TouchEffectInstaller` / `TouchEffectOverlay` / `TouchObserver`)、`EditorView.swift` の `.background(TouchEffectInstaller(...))`、`EditorState.touchEffect`、`SideWindow.swift` の `touchEffectRow`
  * **波形を表示 / スペクトログラムを表示** (チェックボックス 2 つ。どちらも初期値オフ。保存される: UserDefaults `editor.showWaveform` / `editor.showSpectrogram`。`EditorState.showWaveform` / `showSpectrogram`。補足の説明文は付けていない = `checkRow` の `note` は省略できる)。オンにすると、レーンの背景 (拍の線・ノーツより下) に、読み込んでいる曲の **波形** (水色の、中心線について左右対称な横線) / **スペクトログラム** (横 = 周波数が左から右へ低 → 高、色 = 大きさ。黒 → 藍 → 赤 → だいだい → 金) が見える。両方オンにもできる。Web 版と同じ見た目・同じ計算 (`AudioVisualDSP.swift` / `AudioVisuals.swift`)
    + 読み込みは時間が掛かってよい・読んだあとは軽い: **オンにした最初の 1 回だけ**、曲 (`SongPCM`) を背景スレッド (QoS utility) で計算する。計算中も画面は止まらず、終わるまでは何も出ない。0.18 秒を超えて掛かるときだけ「スペクトログラムを計算中...」→「スペクトログラムの準備ができました」の札が出る。終わったあとは、毎フレーム **表を読むだけ** (FFT などは一切しない): 波形 = 画面の拡大率に合う粗さの表から横線 (約 550 本) を 1 つの `Path` にして 1 回で stroke / スペクトログラム = 画面に掛かるタイル 2〜3 枚を貼る。オフのときは何も計算せず、何も描かない。一度計算した結果は、オフにしても、エディタを閉じるまで持っている (オンに戻すとすぐ出る)。前回オンのまま終了したときは、次に曲を開いたときに自動で計算を始める
    + 計算の目安 (PC・1 コア・44.1kHz ステレオで測定): 最適化あり (ipa) で、3 分の曲 = 波形 約 20ms / スペクトログラム 約 0.25 秒、10 分 = 約 0.9 秒。最適化なし (Playgrounds 相当) でも 3 分 = 約 1.3 秒。コアが複数あれば、行ごとに並べて動かすので、さらに速い。メモリはスペクトログラムが 1 分あたり約 6MB (3 分 = 18MB / 10 分 = 61MB。10 分を超える曲は 1 秒 60 行にして増えすぎを抑える)。計算の途中でエディタを閉じると、計算も止まる
    + 位置合わせ: 譜面の時刻 t の曲の位置は **t − オフセット** (オフセットを変えると、波形もずれる)。見える範囲を、BPM が変わる所で区間に分け (区間の中は時刻と高さが比例する)、その直線の上に曲を並べるので、どの BPM でも拍の線とずれない。FX 表示は、scroll / jump が変わる所でも区間を分け、**逆走する区間は上下を反転して貼る**。scroll 0 の区間 (全部が 1 か所に重なる) は描かない
    + 色の範囲は、曲全体の明るさの 99.85% 点を基準に自動で決める (小さい音の曲でも、暗くなりすぎない)。左右の音は平均して 1 本にする。スペクトログラムは透明度 0.9 で重ねる
    + 関連コード: `AudioVisualDSP.swift` (計算・位置)、`AudioVisuals.swift` (`AudioVisualCache` / `LaneRenderer.drawAudioVisuals`)、`Renderers.swift` の `LaneRenderer.draw` と `RenderersFX.swift` の `drawFX` (拍の線より前に `drawAudioVisuals` を呼ぶ)、`EditorState.swift` (`showWaveform` / `showSpectrogram` / `audioVisuals`)、`SideWindow.swift` の `audioVisualRows`
- キー音が鳴るタイミング
  - エディタ再生中: ノーツ先頭が再生ライン(シアンの横棒)に触れる瞬間。同時押し(1ms以内)は1発にまとめ、まとめた個数 (`keyCounts`) だけ大きい音で鳴らす
  - テストプレイ: tap の頭 (BEST / COOL / GOOD) と type 4 を捌いた瞬間 (`SlideEngine.onHitSound`。ポーズ画面のチェックでオフにできる)。ほぼ同時 (最初の音から 20ms 以内) に捌いた分は、個数ぶん大きい音に差し替える (`KeySound.chordWindow`)
  - 再生中のキー音は「鳴る時刻を指定して先行予約」(0.25秒先まで)。フレームレートに依存せず、曲と同じ時計から予約する (下の「再生クロック」参照)
- **同時ノーツで音が大きくなる決まり** (`KeySound.chordGain`): n 個同時のときの大きさ = 元の音 × n^0.75 (2 個で +4.5dB / 3 個で +7.2dB / 4 個で +9.0dB / 6 個で +11.7dB)。`KeySound.maxChord` (= 6) 個以上は同じ大きさ。
  * 同じ波形を重ねて鳴らすのではなく、個数 1〜6 ぶんの「大きくした波形」を、種類を選んだ時に作っておき (`KeySound.buffers`)、1 つの声で鳴らす。1.0 を越えそうな山は、`limiterKnee` (0.6) から上をなめらかに丸める (`softLimit`) ので、割れない。1 個のときは元の波形のまま
  * 大きさの増え方は `KeySound.chordExponent` (1.0 なら、同じ音を n 個重ねたのと同じ。小さいほど控えめ)、上限は `maxChord` で変えられる
- キー音の音色を変えたい / 足したいとき: `KeySoundData` の波形 (`Wave`: channels = 1 または 2 / 44.1kHz / 16bit PCM / リトルエンディアン / ステレオは L, R 交互) を、同じ形式の base64 に置き換える。足すときは `NoteSoundKind` (KeySound.swift) に case を足し、`KeySoundData.wave(for:)` と SETTING のボタン (`noteSoundRows`) にも足す。長さは波形から自動で決まる
  * 今の 4 つは、添付された ogg (hit.ogg / hit-1.ogg / hit-2.ogg / sample-normal.ogg) を 16bit PCM にほどき、無音の末尾を切って、末尾を 8ms のフェードにしたもの。音量・音色はそのまま (音量はそろえていない。波形の山は hit 約 -8dB / hit-1 約 -2dB (右) / hit-2 約 -5.5dB (右) / sample-normal 約 -0.5dB)
  * sample-normal は、左右の差が -47dB しかないのでモノラルで持っている (hit は元からモノラル。hit-1 / hit-2 はステレオのまま)
  * 以前の音 (画面収録した別の音ゲーの音と、そのフォールバックのコード合成音、`KeySound.softClipDrive`) は無くなった

## 再生ボタンの反応速度
- 再生ボタンを押してから動き出すまでの余裕は `EditorState.playLead` (現在 0.05 秒)。短いほど反応が速いが、短すぎると曲の頭出しがずれる
- 再生開始では「曲の下ごしらえ(`GameAudio.begin`)→ 鳴らす時刻の予約 → 画面の時計を開始」の順にする。順序を逆にすると、下ごしらえに掛かった分だけ曲が譜面より遅れて始まる
- 停止中、表示位置が 0.04 秒止まると `GameAudio.warm` が次の再生位置を先に用意する。位置が合っていれば再生ボタンの瞬間の下ごしらえを省く (曲は展開済みのメモリを読むだけなので、普通の速度ではほとんど効果が要らない。伸ばした音で効く)

## 再生/停止の遅延対策 と 曲の長さの異常 (修正メモ)
- **停止の遅れ**: `KeySound.cancelScheduled` が、停止のたびに 8 ノード全部へ `stop()`+`play()` (計16回の同期呼び出し) をしていた。
  今は「まだ鳴っていない予約を持つノード」だけを `stop()` し、再生状態への復帰は次に鳴らす時 (`ensureRunning`) に回す
- (以前ここにあった AVAudioPlayer の停止 / 再生やり直しの対策は、AVAudioPlayer の経路ごと無くした。曲の再生は `GameAudio` (AVAudioEngine) だけで、割り込み・イヤホンの抜き差しのあとは `GameAudio.begin` がエンジンを起こし直す)
- **ボタン**: 再生/停止ボタンは「指が触れた瞬間」に切り替わる (`PlayToggleButton`)。従来の「離した時」に戻す方法はそのファイルのコメント参照
- **再生ボタンの形と位置**: 本家と同じ正六角形 (左右が尖る。頂点から頂点まで 100pt、高さ 86.6pt、白い縁 2.8pt、中は不透明なグレー)。中心は画面の左端から 205pt (`SeekPanel.hexCenterX` = 60pt)、縦は画面の真ん中。左の頂点が現在位置の白い線にとどくよう、線を 11pt だけ伸ばしている。**押せる範囲は従来どおりの縦長の長方形** (幅 102pt = `SeekPanel.totalWidth` − 2、高さ = 画面の約1/5。本家の六角形だと小さくて、シークバーを誤って触って現在位置がずれるため、わざと大きくしてある)。六角形の絵はタッチを受けず、透明な長方形が受ける。`SeekPanel` (EditorView.swift) が、シークバー(66pt) + 時刻表示(38pt) + 再生ボタンを重ねて作る。
  ボタンの当たり判定の外 (上側・下側) のシークバーを触ってドラッグすると曲の位置を動かせる。その間だけボタンは透明になる (`SeekView` の `seeking` → `PlayToggleButton` の `dimmed`)。
  大きさを変えるときは `SeekPanel` の `btnH` / `btnW`、アイコンの大きさは `PlayToggleButton` の `size: 44`
- **描画**: スライドの描画は、画面に掛かっている区間だけを描き、表示範囲に切り詰める (seg が数万個ある譜面でも再生が重くならない)
- **tick**: 1フレームに Canvas が4つあるため、同じフレーム内の2回目以降の `tick()` は省く
- **曲の長さが異常に長くなる**: 譜面に壊れた値 (例: `[0, 1983827953, 1]` = 約20億拍先の seg) があると、曲の長さがそれに引きずられていた
  (03.mc は 824 拍のスライドに 4 個ある。約757万分になる)。
  今は「曲の長さ + 60秒 (音源が無ければ3時間)」より遠い点を長さの計算から除き、読み込み時にトーストで件数を知らせる。
  譜面データ自体は書き換えない (保存時もそのまま)

## 再生クロック (曲・レーン・キー音を同じ時計で動かす)
再生中の画面は、CADisplayLink (`EditorState.onFrame`) が1フレームに1回、「そのフレームが画面に出る時刻 `frameHost`」を取り、
`currentSec()` はその時刻から譜面時刻を返す。レーン・縦タイムライン・シークバー・時刻表示は同じフレームなら必ず同じ値になる。
(以前は Canvas ごとに `CACurrentMediaTime()` を読み、`AVAudioPlayer.currentTime` との差が60msを超えるたびに時計を丸ごと飛ばしていた → レーンのワープ。今は AVAudioPlayer を使っていない)

- **エンジン方式** (音源あり。全部の速度): テストプレイと同じ `GameAudio` (TestPlay.swift) を使う。
  `lastRenderTime` から得た「実際に鳴っているサンプル位置」で毎フレーム時計を合わせ直す。出力遅延も込みで「聞こえる位置」を譜面時刻にする。
  キー音は `GameAudio.uptime(atChartTime:)` − `outputLatency` の時刻に予約する (曲のサンプルと同じタイミングで聞こえる)
- **壁時計** (音源なしで開いたとき・オーディオエンジンを起動できなかったとき): 動き出した時刻からの経過時間だけで進める (曲が無いので、合わせる相手がいない)。以前あった「AVAudioPlayer + 推測航法」の従来方式は、曲を `SongPCM` に展開するようにして無くした
- 速度の切り替え・ポーズ・シークで毎回 `play()` が時計を作り直すので、ズレは蓄積しない
- **再生ボタンの反応 (エンジン方式)**: 停止中、表示位置が0.1秒止まると `GameAudio.warm` が、次の再生位置のシーク・デコード・最初のバッファ投入を別スレッドで済ませておく。
  再生ボタンでは `begin` が「用意済みの位置と20ms以内で合っているか」を見て、合っていれば再生の予約だけで始める (合っていなければ従来どおりその場でシーク)。
  SETTING の下に「再生開始の下ごしらえ ○ ms (先読み済み / 先読みなし)」を出している (不要なら `SideWindow.swift` の `SettingWindowContent.playInfoText` を削除)。
  位置を動かして0.04秒以内に再生を押したときは「先読みなし」になるが、曲は展開済みのメモリなので、その場のシークでも待ちはほとんど無い (伸ばした音のときは少し待たされる)
- **曲の展開 (SongPCM。再生ボタンの待ち時間対策と、曲を開く時間の短縮)**: 曲は、エディタを開くときに **1 回だけ** Float の左右 PCM に展開する (`SongPCM.decode` / AudioController.swift。`RootView.openEditor` が別スレッドで呼ぶ)。
  エディタの再生 (`GameAudio(song:)`)・テストプレイ (`startTestPlay`)・曲の長さ (`recomputeTotal`) は、その同じ PCM を読むだけ。以前のように、曲を開くたびに WKWebView で WAV へ変換したり、`GameAudio` で自前デコーダーによりもう一度全部展開したり、テストプレイのたびにファイルを書き直してまたデコードしたりしない。
  - ogg は、ipa では **stb_vorbis** で展開する (PC での測定は 185 秒の曲で約 0.3 秒。iPad での実測は SETTING の「音源読込」の行に出る。展開した結果は、libvorbis と float の誤差 (約 2e-7) の範囲で一致することを PC で確認済み)。stb_vorbis が読めない ogg (Opus など) は、自前の ogg デコーダー → AVAudioFile の順に試す。ogg 以外 (mp3 / wav / m4a) は AVAudioFile
  - Playgrounds (Package.swift) では C が入らないので、ogg は自前の Swift デコーダーで展開する。最適化なしのビルドなので、曲を開くときに数十秒待たされる (ipa では起きない)
  - 展開済みの PCM はメモリを読むだけなので、シーク・最初の buffer 作りは `memcpy` だけで一瞬。`GameAudio.warm` の先読みが間に合わなくても、再生ボタンで待たされない
  - 使うメモリは 曲の長さ × 約 21MB/分 (44.1kHz ステレオ。モノラルの曲は半分)。上限は 20 分 (`SongPCM.maxFrames`)。超える曲は読み込まず、音なしで開く
  - 0.75 倍などの伸ばした音 (`RubberBandPCMSource` / `StretchedPCMSource`) も、元の曲を読む部分がこの展開済みの曲 (`SongPCMSource`) になる (伸ばす計算そのものは従来どおり)
  - SETTING の「音源読込」の行に、どの方法で何 ms で展開したかが出る (「stb_vorbis で展開 (44100 Hz・2ch・350 ms)」など)
  - `GameAudio` の先読み・世代管理 (`warm` / `generation` / `idleQueued`) は、まだ残している。`AVAudioPlayerNode` に buffer を積む作りが同じなのと、伸ばした音 (Rubber Band) は作るのに時間が掛かるため。これらを無くすには、曲とキー音を 1 つのレンダーコールバックでミックスする作りに替える必要がある (音ズレに直結するので、まだやっていない)
- 譜面を触ったあとのキー音の表 (`keyTimes`) は、止まっている間の先読み (`scheduleWarm`) の中で作り直す。以前は再生開始の最初のフレームで作っていたので、ノーツが多い譜面で再生の出だしが引っ掛かっていた

## 再生速度 / 分割 (右下のボタン)
- ⏱ (再生速度): **1.0x / 0.75x / 0.5x / 0.25x / 0.1x** から選ぶ。数値入力はない (音が合うことを優先して、一覧の値だけにしている)
- ▤ (分割): 一覧の最後にある **入力…** で 1/2〜1/1024 を入力できる ("48" でも "1/48" でも可)。mc の `test.divide` にも保存される
  - 分割が細かいときは、レーンの横線は画面に収まる細かさまでしか描かない (吸着は入力した分割のまま)
- 再生は全部の速度でエンジン方式 (`GameAudio`)。エンジンを作れなかったときは、音なしの壁時計で進む
  - 1.0 倍: 曲をそのまま流す
  - 1.0 倍未満 (0.75 / 0.5 / 0.25 / 0.1): **自前の時間伸縮** (`StretchedPCMSource` / TimeStretch.swift) で伸ばした音を流す。音程は変えない
    - 以前の 0.5〜0.75 倍は AVAudioPlayer で鳴らしていたが、音が大きくズレたため、同じ方式にそろえた
    - 以前は `AVAudioUnitTimePitch` を使っていたが、その内部遅延は速度によって大きく変わり、正しく補正できなかった (0.5倍未満で曲と譜面が大きくズレる原因)
    - 今は、速度に伸ばした音そのものをデコード時に作って、ふつうの速度の PCM として player → mixer に直結で流す。
      出力 n フレーム目 = 元の曲の (開始位置 + n × 速度) フレーム付近、と作り方で決まっているので、遅延の見積もりが要らない
    - 時計は速度 1.0 と同じ仕組み (`refreshAnchor` が実際に鳴っているサンプル位置で毎フレーム合わせ直す。経過時間 × 速度 が曲の進み)
    - 方式はフェーズボコーダー (窓 1024、位相ロックつき)。音の重心は曲と同じ位置に来る。ドラムなど鋭い音の立ち上がりは少しにじむ (実測: 3ms のクリックで、0.25倍は前後 約15〜20ms、0.1倍は前 約50ms・後 約70ms。いずれも「伸ばした後の時間」での幅)
    - **音が途切れる問題 (0.5倍未満で同じところを細切れに鳴らす)** への対策: 伸ばした音は再生に間に合う速さで作り続ける必要がある。
      以前の実装は、最適化なしのビルドだと実時間の約2倍の速さでしか作れず、少し忙しくなっただけで間に合わなくなっていた。
      今は FFT を Float + ポインタに書き直し、左右を 1 本の複素 FFT にまとめて (FFT は 1 ホップ 2 回)、作業領域を使い回すことで、同じ音を最適化なしでも約 40 倍の速さで作れる (音は以前と同じ。対数スペクトル距離 0.01dB)。
      あわせて、伸ばした音は先に作っておく量を 10 個 → 24 個 (約 4.5 秒ぶん) に増やした (`GameAudio.stretchedQueued`)。
    - SETTING の下のチェックボックス (保存される。次の再生から反映):
      - **立ち上がりをはっきりさせる**: 伸ばす窓を 1024 → 512 にする (`GameAudio.setStretchSize`)。実測でにじみがほぼ半分 (0.1倍: 前46ms・後74ms → 前26ms・後36ms、0.25倍: 前22ms・後17ms → 前9ms・後15ms)。代わりに 60Hz 付近の低音の振幅が ±14% ゆらぐ (100Hz 以上は変わらない)
    - **再生ボタンの反応**: 停止中は、位置が止まって 0.04 秒たつと、その位置の音を先に用意する (`EditorState.scheduleWarm` → `GameAudio.warm`)。
      用意するのは最初の数個 (`idleQueued` = 4) だけにして、再生が始まってから目標 (伸ばした音は 24 個) まで増やす。
      以前は用意のたびに 24 個ぶんを作り続けて (最適化なしのビルドで約 1 秒)、その間 CPU を使っていた
    - 診断: 再生を止めると、SETTING の下の表示に「先読みの残り最小 x/24」が出る。x が 0〜2 なら作成が再生に間に合っていない。10 以上なら十分余裕がある
    - 音が合わないと感じたら: `GameAudio.begin` の `latency` (出力遅延) と、`StretchedPCMSource` の窓の大きさ (`fftSize`。小さいほど立ち上がりがはっきりするが音は粗くなる) を見る
