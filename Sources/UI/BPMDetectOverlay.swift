import SwiftUI

/// BPM特定モード中にレーン上部へ表示する2段フローティング HUD。
/// - Row 1: 時刻 (ms) 直接入力・±1/±5ms ナッジ・Beat (基準 Beat 編集)・1個目基準スナップ ON/OFF
/// - Row 2: 拍数プリセット＆自由入力・算出 BPM (+ 整数/0.5丸め候補)・仮クリック ON/OFF・確定 / 全確定
struct BPMDetectOverlay: View {
    let state: EditorState

    private enum ActivePopover: Equatable {
        case none, span, ms, anchor
    }

    private static let spanPresets: [String] = ["1/4", "1/2", "3/4", "1", "2", "4", "8", "16"]

    @State private var popover: ActivePopover = .none
    @State private var spanInput: String = ""
    @State private var msInput: String = ""
    @State private var anchorInput: String = ""
    @State private var useRounded: Bool = false

    var body: some View {
        let calc = state.bpmDetect.computed()
        let focused = state.bpmDetectFocusedMarker()
        let activeSeg = state.bpmDetectActiveSegment()
        let validSegmentCount = calc.segments.filter { $0.bpm != nil }.count

        let displayMs = max(0.0, focused?.marker.timeMs ?? (state.currentSec() * 1000.0))
        let displayBeatLabel: String = {
            if let f = focused {
                return "\(f.isFirst ? "★" : "")\(f.beat.label)"
            }
            return state.snapBeat(state.timeMap.beat(atSec: max(0.0, state.currentSec()))).label
        }()

        let rawBpm = activeSeg?.bpm
        let roundedCand = rawBpm.flatMap { BPMDetectCalculator.roundedCandidate($0) }
        let effectiveCommitBpm: Double? = {
            if useRounded, let cand = roundedCand { return cand.value }
            return rawBpm
        }()

        VStack(spacing: 6) {
            // メイン 2段フローティング HUD（狭い画面でもはみ出さないよう横スクロール許容）
            VStack(alignment: .leading, spacing: 5) {
                // Row 1: ms + ±1/±5ms ナッジ + Beat(アンカー編集) + 基準スナップ ON/OFF
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        // 時刻 (ms) タップで直接入力
                        Button {
                            openMsPopover(focused: focused)
                        } label: {
                            Text(String(format: "%.1f ms", displayMs))
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundColor(.white)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(popover == .ms
                                            ? Color(red: 0.39, green: 1.0, blue: 0.85).opacity(0.22)
                                            : Color.white.opacity(0.10))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5)
                                        .stroke(popover == .ms
                                                ? Color(red: 0.39, green: 1.0, blue: 0.85)
                                                : Color.white.opacity(0.28), lineWidth: 0.9)
                                )
                                .cornerRadius(5)
                        }
                        .buttonStyle(.plain)

                        // ±5ms / ±1ms ナッジボタン
                        HStack(spacing: 3) {
                            ForEach([-5.0, -1.0, 1.0, 5.0], id: \.self) { delta in
                                Button {
                                    state.nudgeFocusedBPMMarker(delta)
                                } label: {
                                    Text(delta > 0 ? "+\(Int(delta))" : "\(Int(delta))")
                                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                        .foregroundColor(.white)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 4)
                                        .background(Color.white.opacity(0.10))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 5)
                                                .stroke(Color.white.opacity(0.24), lineWidth: 0.8)
                                        )
                                        .cornerRadius(5)
                                }
                                .buttonStyle(.plain)
                                .disabled(focused == nil)
                                .opacity(focused != nil ? 1.0 : 0.35)
                            }
                        }

                        rowDivider

                        // Beat（タップで1個目の基準 Beat 編集）
                        Button {
                            openAnchorPopover()
                        } label: {
                            Text("Beat \(displayBeatLabel)")
                                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                .foregroundColor(Color(red: 1.0, green: 0.90, blue: 0.50))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(popover == .anchor
                                            ? Color(red: 1.0, green: 0.84, blue: 0.25).opacity(0.22)
                                            : Color.white.opacity(0.08))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5)
                                        .stroke(popover == .anchor
                                                ? Color(red: 1.0, green: 0.84, blue: 0.25)
                                                : Color(red: 1.0, green: 0.84, blue: 0.25).opacity(0.40),
                                                lineWidth: 0.9)
                                )
                                .cornerRadius(5)
                        }
                        .buttonStyle(.plain)

                        // 1個目の基準スナップ ON/OFF トグル（デフォルト OFF）
                        Button {
                            state.toggleBPMDetectSnapFirstMarker()
                        } label: {
                            Text(state.bpmDetect.snapFirstMarker ? "基準スナップ ON" : "基準スナップ OFF")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundColor(state.bpmDetect.snapFirstMarker
                                                 ? Color.black
                                                 : Color.white.opacity(0.82))
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(state.bpmDetect.snapFirstMarker
                                            ? Color(red: 1.0, green: 0.84, blue: 0.25).opacity(0.92)
                                            : Color.white.opacity(0.10))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5)
                                        .stroke(state.bpmDetect.snapFirstMarker
                                                ? Color(red: 1.0, green: 0.84, blue: 0.25)
                                                : Color.white.opacity(0.24), lineWidth: 0.8)
                                )
                                .cornerRadius(5)
                        }
                        .buttonStyle(.plain)
                    }
                }

                // Row 2: 拍数 + 算出BPM(+丸め候補) + 仮クリック + 確定 / 全確定
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        // 拍数ボタン（プリセット + 自由入力）
                        Button {
                            openSpanPopover(activeSeg: activeSeg)
                        } label: {
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text("拍数")
                                    .font(.system(size: 9.5, weight: .medium))
                                    .foregroundColor(Color.white.opacity(0.68))
                                Text(activeSeg.map { "\($0.spanText) 拍" } ?? "-- 拍")
                                    .font(.system(size: 12.5, weight: .bold, design: .monospaced))
                                    .foregroundColor(activeSeg != nil ? Color.laneCyan : Color.white.opacity(0.45))
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(popover == .span
                                        ? Color.laneCyan.opacity(0.18)
                                        : Color.white.opacity(0.10))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6)
                                    .stroke(popover == .span ? Color.laneCyan : Color.white.opacity(0.28), lineWidth: 0.9)
                            )
                            .cornerRadius(6)
                        }
                        .buttonStyle(.plain)

                        // 算出 BPM + 丸め候補トグル
                        HStack(alignment: .firstTextBaseline, spacing: 5) {
                            Text("BPM")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundColor(Color.white.opacity(0.65))
                            Text(effectiveCommitBpm.map { String(format: "%.3f", $0) } ?? "---.---")
                                .font(.system(size: 15, weight: .bold, design: .monospaced))
                                .foregroundColor(rawBpm != nil
                                                 ? Color(red: 0.40, green: 1.0, blue: 0.82)
                                                 : Color.white.opacity(0.40))
                                .lineLimit(1)

                            if let cand = roundedCand {
                                Button {
                                    useRounded.toggle()
                                } label: {
                                    Text(useRounded ? "丸め中 \(cand.label)" : "≈\(cand.label)")
                                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                        .foregroundColor(useRounded
                                                         ? Color(red: 0.04, green: 0.08, blue: 0.07)
                                                         : Color(red: 0.40, green: 1.0, blue: 0.82))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 3)
                                        .background(useRounded
                                                    ? Color(red: 0.40, green: 1.0, blue: 0.82)
                                                    : Color(red: 0.40, green: 1.0, blue: 0.82).opacity(0.15))
                                        .overlay(
                                            RoundedRectangle(cornerRadius: 5)
                                                .stroke(Color(red: 0.40, green: 1.0, blue: 0.82), lineWidth: 0.9)
                                        )
                                        .cornerRadius(5)
                                }
                                .buttonStyle(.plain)
                            }
                        }

                        rowDivider

                        // 仮クリック / 仮グリッド ON/OFF
                        Button {
                            state.toggleBPMDetectPreviewClick()
                        } label: {
                            Text(state.bpmDetect.previewClick ? "仮クリック ON" : "仮クリック OFF")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundColor(state.bpmDetect.previewClick
                                                 ? Color(red: 0.04, green: 0.08, blue: 0.07)
                                                 : Color.white)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 5)
                                .background(state.bpmDetect.previewClick
                                            ? Color(red: 0.40, green: 1.0, blue: 0.82)
                                            : Color.white.opacity(0.12))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(state.bpmDetect.previewClick
                                                ? Color(red: 0.40, green: 1.0, blue: 0.82)
                                                : Color.white.opacity(0.28), lineWidth: 0.9)
                                )
                                .cornerRadius(6)
                        }
                        .buttonStyle(.plain)

                        // 1区間確定
                        Button {
                            state.commitSelectedBPMSegment(overrideBpm: effectiveCommitBpm)
                        } label: {
                            Text("確定")
                                .font(.system(size: 11.5, weight: .bold))
                                .foregroundColor(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(rawBpm != nil ? Color.panelBlue : Color.white.opacity(0.14))
                                .cornerRadius(6)
                        }
                        .buttonStyle(.plain)
                        .disabled(rawBpm == nil)
                        .opacity(rawBpm != nil ? 1.0 : 0.55)

                        // 全確定（有効区間が2つ以上のとき）
                        if validSegmentCount >= 2 {
                            Button {
                                state.commitAllBPMSegments(useRounded: useRounded)
                            } label: {
                                Text("全確定(\(validSegmentCount))")
                                    .font(.system(size: 11, weight: .bold))
                                    .foregroundColor(.white)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 5)
                                    .background(Color.panelBlue.opacity(0.68))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6)
                                            .stroke(Color.panelBlue, lineWidth: 1)
                                    )
                                    .cornerRadius(6)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(Color(red: 0.04, green: 0.05, blue: 0.06).opacity(0.86))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.white.opacity(0.30), lineWidth: 1))
            .cornerRadius(10)
            .shadow(color: Color.black.opacity(0.45), radius: 8, y: 3)

            // インラインポップオーバー群（開いたまま別操作されても自動で値同期）
            if popover == .span, let seg = activeSeg {
                spanPopoverView(activeSeg: seg)
            } else if popover == .ms, focused != nil {
                msPopoverView
            } else if popover == .anchor {
                anchorPopoverView
            }
        }
        .padding(.top, 8)
        .padding(.horizontal, 8)
        .onChange(of: activeSeg?.id) { _, _ in
            if roundedCand == nil { useRounded = false }
            if popover == .span {
                if let seg = activeSeg {
                    spanInput = seg.spanText
                } else {
                    popover = .none
                }
            }
        }
        .onChange(of: roundedCand?.value) { _, newVal in
            if newVal == nil { useRounded = false }
        }
        .onChange(of: focused?.marker.id) { _, _ in
            if popover == .ms {
                if let f = focused {
                    msInput = String(format: "%.1f", f.marker.timeMs)
                } else {
                    popover = .none
                }
            }
        }
        .onChange(of: focused?.marker.timeMs) { _, newMs in
            if popover == .ms, let ms = newMs {
                msInput = String(format: "%.1f", ms)
            }
        }
        .onChange(of: state.bpmDetect.anchor) { _, newAnchor in
            if popover == .anchor {
                anchorInput = newAnchor.beat.label
            }
        }
    }

    // MARK: - ポップオーバー本体

    private func spanPopoverView(activeSeg: BPMDetectSegment) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text("ノーツ間の拍数を選択・入力")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Color.white.opacity(0.78))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 5) {
                    ForEach(Self.spanPresets, id: \.self) { preset in
                        let isActive = activeSeg.spanText == preset
                        Button {
                            applySpan(preset, toMarkerID: activeSeg.toID)
                        } label: {
                            Text(preset)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundColor(isActive ? Color(red: 0.04, green: 0.08, blue: 0.09) : .white)
                                .padding(.horizontal, 9)
                                .padding(.vertical, 5)
                                .background(isActive ? Color.laneCyan : Color.white.opacity(0.12))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5)
                                        .stroke(isActive ? Color.laneCyan : Color.white.opacity(0.26), lineWidth: 0.8)
                                )
                                .cornerRadius(5)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack(spacing: 6) {
                TextField("例: 4, 1/3, 1:1/4, 0.5", text: $spanInput)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundColor(.white)
                    .keyboardType(.numbersAndPunctuation)
                    .submitLabel(.done)
                    .onSubmit { applySpan(spanInput, toMarkerID: activeSeg.toID) }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(Color.white.opacity(0.10))
                    .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.white.opacity(0.28), lineWidth: 0.8))
                    .cornerRadius(5)

                popoverActionButtons(onOK: {
                    applySpan(spanInput, toMarkerID: activeSeg.toID)
                })
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: 340)
        .background(Color(red: 0.05, green: 0.07, blue: 0.09).opacity(0.96))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Color.laneCyan.opacity(0.55), lineWidth: 1))
        .cornerRadius(10)
        .shadow(color: Color.black.opacity(0.6), radius: 10, y: 4)
    }

    private var msPopoverView: some View {
        HStack(spacing: 6) {
            Text("時刻 (ms)")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Color.white.opacity(0.78))

            TextField("0.0", text: $msInput)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.white)
                .keyboardType(.decimalPad)
                .submitLabel(.done)
                .onSubmit { applyMs() }
                .frame(width: 96)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.10))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.white.opacity(0.28), lineWidth: 0.8))
                .cornerRadius(5)

            popoverActionButtons(onOK: applyMs)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(red: 0.05, green: 0.07, blue: 0.09).opacity(0.96))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color(red: 0.39, green: 1.0, blue: 0.85).opacity(0.55), lineWidth: 1)
        )
        .cornerRadius(10)
        .shadow(color: Color.black.opacity(0.6), radius: 10, y: 4)
    }

    private var anchorPopoverView: some View {
        HStack(spacing: 6) {
            Text("1個目の基準Beat")
                .font(.system(size: 11, weight: .semibold))
                .foregroundColor(Color(red: 1.0, green: 0.90, blue: 0.50))

            TextField("例: 0, 32, 16:1/2", text: $anchorInput)
                .font(.system(size: 12, design: .monospaced))
                .foregroundColor(.white)
                .keyboardType(.numbersAndPunctuation)
                .submitLabel(.done)
                .onSubmit { applyAnchor() }
                .frame(width: 108)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.10))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.white.opacity(0.28), lineWidth: 0.8))
                .cornerRadius(5)

            popoverActionButtons(onOK: applyAnchor)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(Color(red: 0.05, green: 0.07, blue: 0.09).opacity(0.96))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Color(red: 1.0, green: 0.84, blue: 0.25).opacity(0.55), lineWidth: 1)
        )
        .cornerRadius(10)
        .shadow(color: Color.black.opacity(0.6), radius: 10, y: 4)
    }

    @ViewBuilder
    private func popoverActionButtons(onOK: @escaping () -> Void) -> some View {
        Button(action: onOK) {
            Text("OK")
                .font(.system(size: 11.5, weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(Color.panelBlue)
                .cornerRadius(5)
        }
        .buttonStyle(.plain)

        Button {
            popover = .none
        } label: {
            Text("×")
                .font(.system(size: 12, weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(Color.white.opacity(0.10))
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(Color.white.opacity(0.24), lineWidth: 0.8))
                .cornerRadius(5)
        }
        .buttonStyle(.plain)
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.22))
            .frame(width: 1, height: 18)
    }

    // MARK: - アクション

    private func openSpanPopover(activeSeg: BPMDetectSegment?) {
        guard let seg = activeSeg else {
            state.showToast("ノーツを2つ以上置くと拍数を変更できます")
            return
        }
        if popover == .span {
            popover = .none
            return
        }
        spanInput = seg.spanText
        popover = .span
    }

    private func openMsPopover(focused: (marker: BPMDetectMarker, beat: Beat, isFirst: Bool)?) {
        guard let f = focused else {
            state.showToast("測定ノーツを置くと時刻を微調整できます")
            return
        }
        if popover == .ms {
            popover = .none
            return
        }
        msInput = String(format: "%.1f", f.marker.timeMs)
        popover = .ms
    }

    private func openAnchorPopover() {
        if popover == .anchor {
            popover = .none
            return
        }
        anchorInput = state.bpmDetect.anchor.beat.label
        popover = .anchor
    }

    private func applySpan(_ text: String, toMarkerID: UUID) {
        if state.updateBPMDetectSegmentSpan(toMarkerID: toMarkerID, spanText: text) {
            popover = .none
        }
    }

    private func applyMs() {
        let normalized = BPMBeatSpan.normalize(msInput)
        guard let val = Double(normalized), val.isFinite, val >= 0 else {
            state.showToast("0 以上の数値 (ms) を入力してください")
            return
        }
        if state.setFocusedBPMMarkerMs(val) {
            popover = .none
        }
    }

    private func applyAnchor() {
        if state.updateBPMDetectAnchorBeat(anchorInput) {
            popover = .none
        }
    }
}
