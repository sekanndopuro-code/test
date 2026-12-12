import Foundation

/// ローカル JSON に保存するスライド／ノーツのシリアライズ形式。
/// `.mc` / `.mcz` には書き出さず、`Application Support/MalodySlideEditor/TraceLayers/` にのみ保持する。
struct TraceSavedSeg: Codable, Hashable, Sendable {
    var beat: [Int]
    var x: Int

    init(beat: [Int], x: Int) {
        self.beat = beat
        self.x = x
    }

    init(seg: Seg) {
        let nb = seg.beat.normalizedBeat
        self.beat = [nb.m, nb.n, nb.d]
        self.x = seg.x
    }

    var toSeg: Seg {
        let b: Beat
        if beat.count >= 3, beat[2] > 0 {
            b = Beat(beat[0], beat[1], beat[2]).normalizedBeat
        } else {
            b = .zero
        }
        return Seg(beat: b, x: x)
    }
}

struct TraceSavedNote: Codable, Hashable, Sendable {
    var beat: [Int]
    var x: Int
    var w: Int
    var type: Int?
    var segs: [TraceSavedSeg]
    var layer: Int = 1

    init(beat: [Int], x: Int, w: Int, type: Int? = nil, segs: [TraceSavedSeg], layer: Int = 1) {
        self.beat = beat
        self.x = x
        self.w = w
        self.type = (type == 0) ? nil : type
        self.segs = segs
        self.layer = (layer == 2) ? 2 : 1
    }

    init(note: Note) {
        let nb = note.beat.normalizedBeat
        self.beat = [nb.m, nb.n, nb.d]
        self.x = note.x
        self.w = note.w
        self.type = (note.type == 0) ? nil : note.type
        self.segs = note.segs.map { TraceSavedSeg(seg: $0) }
        self.layer = (note.layer == 2) ? 2 : 1
    }

    var beatValue: Beat {
        guard beat.count >= 3, beat[2] > 0 else { return .zero }
        return Beat(beat[0], beat[1], beat[2]).normalizedBeat
    }

    func toNote(id: NoteID = NoteIDGen.next()) -> Note {
        Note(
            beat: beatValue,
            x: x,
            w: w,
            type: type,
            segs: segs.map(\.toSeg),
            extra: [:],
            id: id,
            layer: (layer == 2) ? 2 : 1
        )
    }
}

/// トレースホスト 1 本ぶんの定義。
/// `noteID` はアプリ稼働中のランタイム識別子で、JSON には保存せず読み込み時に紐づける。
struct TraceHostEntry: Codable, Sendable, Equatable, Identifiable {
    var id: UUID
    var originalNote: TraceSavedNote
    /// 稼働中エディタ盤面上のホストスライド NoteID（JSON 保存対象外）
    var noteID: NoteID = 0

    enum CodingKeys: String, CodingKey {
        case id
        case originalNote
    }

    init(id: UUID = UUID(), noteID: NoteID, originalNote: TraceSavedNote) {
        self.id = id
        self.noteID = noteID
        self.originalNote = originalNote
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decode(UUID.self, forKey: .id)
        self.originalNote = try c.decode(TraceSavedNote.self, forKey: .originalNote)
        self.noteID = 0
    }

    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(id, forKey: .id)
        try c.encode(originalNote, forKey: .originalNote)
    }
}

/// コンパイル済みホストスライドのフォールバック照合用シグネチャ。
struct TraceCompiledHostSig: Codable, Hashable, Sendable {
    var beat: [Int]
    var x: Int
    var w: Int
    var segCount: Int
    var lastSegBeat: [Int]?
    var lastSegX: Int?

    init(note: Note) {
        let nb = note.beat.normalizedBeat
        self.beat = [nb.m, nb.n, nb.d]
        self.x = note.x
        self.w = note.w
        self.segCount = note.segs.count
        if let last = note.segs.last {
            let lb = last.beat.normalizedBeat
            self.lastSegBeat = [lb.m, lb.n, lb.d]
            self.lastSegX = last.x
        } else {
            self.lastSegBeat = nil
            self.lastSegX = nil
        }
    }
}

/// 自動生成した effect（ホスト用 jump ペア・開幕ワイプ栓用 jump ペア）の照合用シグネチャ。
struct TraceManagedEffectSig: Codable, Hashable, Sendable {
    var beat: [Int]
    var kind: String
    var value: Double

    init(beat: Beat, kind: EffectPoint.Kind, value: Double) {
        let nb = beat.normalizedBeat
        self.beat = [nb.m, nb.n, nb.d]
        self.kind = kind.rawValue
        self.value = value
    }

    func matches(_ e: EffectPoint) -> Bool {
        guard e.kind.rawValue == kind else { return false }
        let nb = e.beat.normalizedBeat
        guard beat.count == 3, nb.m == beat[0], nb.n == beat[1], nb.d == beat[2] else { return false }
        let tol = max(1e-6, abs(value) * 1e-9)
        return abs(e.value - value) <= tol
    }
}

/// 前回 `.mc` へ書き出したコンパイル結果の識別情報。
/// 起動時や再読込時に、コンパイル済み `.mc` から自動生成物だけを正確に識別して分離するために使う。
struct TraceCompiledMetadata: Codable, Sendable, Equatable {
    /// 保存時点のコンパイル済み `.mc` の SHA-256 (hex)
    var mcDigest: String?
    /// `hosts` の各エントリに対応する `.mc` 書き出し順 (`sortedNotesForSerialization`) の添字（未コンパイルの元ホスト含む）
    var hostNoteIndices: [Int]
    /// 外部編集などで `mcDigest` が不一致のときのフォールバック照合用シグネチャ（`hosts` と同じ順序）
    var hostNoteSignatures: [TraceCompiledHostSig]
    /// 開幕ワイプ栓の `.mc` 書き出し順添字（生成していない場合は nil）
    var openingWipeNoteIndex: Int?
    /// 開幕ワイプ栓のフォールバック照合用シグネチャ
    var openingWipeSignature: LayerNoteSignature?
    /// 自動生成した effect 一覧（ホスト用 -99999/+99999 ペアおよび開幕ワイプ栓用 +jump/-jump ペア）
    var managedEffects: [TraceManagedEffectSig]
}

/// 譜面ごとのトレースレイヤー永続化データ。
struct TraceLayerStoreData: Codable, Sendable, Equatable {
    var version: Int = 1
    var hosts: [TraceHostEntry]
    var traceSlides: [TraceSavedNote]
    var compiled: TraceCompiledMetadata?
}

/// バックグラウンド保存・エクスポートスレッドへ安全に渡すトレースレイヤーのスナップショット。
struct TraceLayerCompileSnapshot: Sendable {
    var hosts: [TraceHostEntry]
    var traceSlides: [Note]
    /// Trace タブ編集中に盤面へ載せている通常ノーツだけのベース譜面（Normal タブ時は nil で `chart` 自体がベース）
    var baseChartOverride: ChartData?

    var isEmpty: Bool {
        hosts.isEmpty && traceSlides.isEmpty
    }
}
