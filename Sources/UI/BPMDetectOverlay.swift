import SwiftUI

/// BPM特定モード中にレーン上部へ表示するシンプルなフローティングバー。
/// 要素: 時刻(ms)・紐づくBeat・拍数入力・算出BPM・仮クリック/仮グリッドON/OFF・確定(1区間 / 全区間)。
struct BPMDetectOverlay: View {
    let state: EditorState
    @State private var showSpanAlert = false
    @State private var spanInput = ""
    @State private var editingMarkerID: UUID? = nil

    var body: some View {
        let calc = state.bpmDetect.computed()
        let focused = state.bpmDetectFocusedMarker()
        let activeSeg = state.bpmDetectActiveSegment()
        let validSegmentCount = calc.segments.filter { $0.bpm != nil }.count
        let displayMs = focused?.marker.timeMs ?? (state.currentSec() * 1000.0)
        let displayBeatLabel: String = {
            if let f = focused { return f.beat.label }
            return state.snapBeat(state.timeMap.beat(atSec: max(0.0, state.currentSec()))).label
        }()

        HStack(spacing: 10) {
            // 1) 時刻 (ms) & 紐づく Beat
            VStack(alignment: .leading, spacing: 2) {
                Text(Self.formatMs(displayMs))
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundColor(.white)
                    .lineLimit(1)
                Text("Beat \(displayBeatLabel)")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundColor(Color.white.opacity(0.75))
                    .lineLimit(1)
            }

            divider

            // 2) 拍数入力（整数・分数・帯分数・小数）
            Button {
                guard let seg = activeSeg else {
                    state.showToast("ノーツを2つ以上置くと拍数を変更できます")
                    return
                }
                editingMarkerID = seg.toID
                spanInput = seg.spanText
                showSpanAlert = true
            } label: {
                VStack(alignment: .leading, spacing: 1) {
                    Text("拍数")
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundColor(Color.white.opacity(0.65))
                    Text(activeSeg.map { "\($0.spanText) 拍" } ?? "-- 拍")
                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                        .foregroundColor(activeSeg != nil ? Color.laneCyan : Color.white.opacity(0.45))
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(Color.white.opacity(0.10))
                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.white.opacity(0.28), lineWidth: 0.8))
                .cornerRadius(6)
            }
            .buttonStyle(.plain)

            // 3) 算出 BPM（リアルタイム表示）
            VStack(alignment: .leading, spacing: 1) {
                Text("算出BPM")
                    .font(.system(size: 9.5, weight: .medium))
                    .foregroundColor(Color.white.opacity(0.65))
                if let bpm = activeSeg?.bpm {
                    Text(String(format: "%.3f", bpm))
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .foregroundColor(Color(red: 0.40, green: 1.0, blue: 0.82))
                        .lineLimit(1)
                } else {
                    Text("---.---")
                        .font(.system(size: 15, weight: .bold, design: .monospaced))
                        .foregroundColor(Color.white.opacity(0.4))
                        .lineLimit(1)
                }
            }

            divider

            // 4) 仮クリック / 仮グリッド ON/OFF
            Button {
                state.toggleBPMDetectPreviewClick()
            } label: {
                Text(state.bpmDetect.previewClick ? "仮クリック ON" : "仮クリック OFF")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(state.bpmDetect.previewClick ? Color.black : Color.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 6)
                    .background(state.bpmDetect.previewClick
                                ? Color(red: 0.40, green: 1.0, blue: 0.82)
                                : Color.white.opacity(0.12))
                    .overlay(RoundedRectangle(cornerRadius: 6)
                        .stroke(Color.white.opacity(state.bpmDetect.previewClick ? 0.0 : 0.28), lineWidth: 0.8))
                    .cornerRadius(6)
            }
            .buttonStyle(.plain)

            // 5) 確定ボタン（1区間確定 + 複数区間時は全確定）
            Button {
                state.commitSelectedBPMSegment()
            } label: {
                Text("確定")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 11)
                    .padding(.vertical, 6)
                    .background(activeSeg?.bpm != nil ? Color.panelBlue : Color.white.opacity(0.14))
                    .cornerRadius(6)
            }
            .buttonStyle(.plain)
            .disabled(activeSeg?.bpm == nil)

            if validSegmentCount >= 2 {
                Button {
                    state.commitAllBPMSegments()
                } label: {
                    Text("全確定(\(validSegmentCount))")
                        .font(.system(size: 11.5, weight: .bold))
                        .foregroundColor(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(Color.panelBlue.opacity(0.72))
                        .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.panelBlue, lineWidth: 1))
                        .cornerRadius(6)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.black.opacity(0.76))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.32), lineWidth: 1))
        .cornerRadius(10)
        .padding(.top, 10)
        .padding(.horizontal, 12)
        .alert("ノーツ間の拍数", isPresented: $showSpanAlert) {
            TextField("例: 4, 1/2, 3/4, 1:1/4", text: $spanInput)
                .keyboardType(.numbersAndPunctuation)
            Button("OK") {
                if let id = editingMarkerID {
                    state.updateBPMDetectSegmentSpan(toMarkerID: id, spanText: spanInput)
                }
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("整数・分数 (1/2, 3/4, 1/3 等)・帯分数 (1:1/2)・小数で入力してください")
        }
    }

    private var divider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.22))
            .frame(width: 1, height: 26)
    }

    private static func formatMs(_ ms: Double) -> String {
        let clamped = max(0.0, ms)
        return String(format: "%.1f ms", clamped)
    }
}
