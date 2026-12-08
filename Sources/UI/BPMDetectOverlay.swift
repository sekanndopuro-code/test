import SwiftUI

/// BPM特定モード中にレーン上部へ表示する2段フローティング HUD。
/// - Row 1: 時刻 (ms) 直接入力・±1/±5ms ナッジ・Beat (基準 Beat 編集)・1個目基準スナップ ON/OFF
/// - Row 2: 拍数プリセット＆自由入力・算出 BPM (+ 整数/0.5丸め候補)・仮クリック ON/OFF・確定 / 全確定
struct BPMDetectOverlay: View {
    let state: EditorState

    @Environment(\.editorCompact) private var compact
    @Environment(\.designScale) private var designScale

    private enum ActivePopover: Equatable {
        case none, span, ms, anchor
    }

    private typealias FocusedInfo = (marker: BPMDetectMarker, beat: Beat, isFirst: Bool)

    private static let spanPresets: [String] = ["1/4", "1/2", "3/4", "1", "2", "4", "8", "16"]
    private static let mintColor = Color(red: 0.40, green: 1.0, blue: 0.82)
    private static let mintBright = Color(red: 0.39, green: 1.0, blue: 0.85)
    private static let goldColor = Color(red: 1.0, green: 0.84, blue: 0.25)
    private static let goldText = Color(red: 1.0, green: 0.90, blue: 0.50)
    private static let darkText = Color(red: 0.04, green: 0.08, blue: 0.07)

    @State private var popover: ActivePopover = .none
    @State private var spanInput: String = ""
    @State private var msInput: String = ""
    @State private var anchorInput: String = ""
    @State private var useRounded: Bool = false

    /// iPhone 横画面では DesignCanvas が縮小されるため、文字とボタン高さを補正して押しやすくする
    private var hudScale: CGFloat {
        let baseK: CGFloat = compact ? min(1.75, max(1.35, 0.78 / max(0.38, designScale))) : 1.0
        return baseK * 1.1
    }

    private func sz(_ v: CGFloat) -> CGFloat {
        (v * hudScale * 10.0).rounded() / 10.0
    }

    private var btnMinH: CGFloat? {
        compact ? (28.0 * hudScale).rounded() : nil
    }

    private var borderW: CGFloat {
        compact ? 1.4 : 0.9
    }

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
        let effectiveCommitBpm: Double? = (useRounded && roundedCand != nil) ? roundedCand?.value : rawBpm

        VStack(spacing: sz(6)) {
            hudCard(
                focused: focused,
                activeSeg: activeSeg,
                validSegmentCount: validSegmentCount,
                displayMs: displayMs,
                displayBeatLabel: displayBeatLabel,
                rawBpm: rawBpm,
                roundedCand: roundedCand,
                effectiveCommitBpm: effectiveCommitBpm
            )
            popoverSection(activeSeg: activeSeg, hasFocused: focused != nil)
        }
        .padding(.top, sz(6))
        .padding(.horizontal, sz(8))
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

    // MARK: - メイン HUD カード

    @ViewBuilder
    private func hudCard(
        focused: FocusedInfo?,
        activeSeg: BPMDetectSegment?,
        validSegmentCount: Int,
        displayMs: Double,
        displayBeatLabel: String,
        rawBpm: Double?,
        roundedCand: BPMRoundedCandidate?,
        effectiveCommitBpm: Double?
    ) -> some View {
        VStack(alignment: .leading, spacing: sz(5)) {
            row1View(focused: focused, displayMs: displayMs, displayBeatLabel: displayBeatLabel)
            row2View(
                activeSeg: activeSeg,
                validSegmentCount: validSegmentCount,
                rawBpm: rawBpm,
                roundedCand: roundedCand,
                effectiveCommitBpm: effectiveCommitBpm
            )
        }
        .fixedSize(horizontal: false, vertical: true)
        .padding(.horizontal, sz(9))
        .padding(.vertical, sz(5.5))
        .background(Color(red: 0.04, green: 0.05, blue: 0.06).opacity(0.86))
        .overlay(RoundedRectangle(cornerRadius: sz(10)).stroke(Color.white.opacity(0.30), lineWidth: compact ? 1.5 : 1))
        .cornerRadius(sz(10))
        .shadow(color: Color.black.opacity(0.45), radius: 8, y: 3)
    }

    @ViewBuilder
    private func row1View(focused: FocusedInfo?, displayMs: Double, displayBeatLabel: String) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: sz(6)) {
                msButton(focused: focused, displayMs: displayMs)
                nudgeButtons(enabled: focused != nil)
                rowDivider
                anchorButton(displayBeatLabel: displayBeatLabel)
                snapToggleButton
            }
        }
    }

    @ViewBuilder
    private func row2View(
        activeSeg: BPMDetectSegment?,
        validSegmentCount: Int,
        rawBpm: Double?,
        roundedCand: BPMRoundedCandidate?,
        effectiveCommitBpm: Double?
    ) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: sz(6)) {
                spanButton(activeSeg: activeSeg)
                bpmReadoutView(rawBpm: rawBpm, roundedCand: roundedCand, effectiveCommitBpm: effectiveCommitBpm)
                rowDivider
                previewClickButton
                commitButtons(
                    rawBpm: rawBpm,
                    effectiveCommitBpm: effectiveCommitBpm,
                    validSegmentCount: validSegmentCount
                )
            }
        }
    }

    // MARK: - Row 1 部品

    private func msButton(focused: FocusedInfo?, displayMs: Double) -> some View {
        let isOpen = popover == .ms
        return Button {
            openMsPopover(focused: focused)
        } label: {
            Text(String(format: "%.1f ms", displayMs))
                .font(.system(size: sz(12), weight: .semibold, design: .monospaced))
                .foregroundColor(.white)
                .padding(.horizontal, sz(7.5))
                .padding(.vertical, sz(3.5))
                .frame(minHeight: btnMinH)
                .background(isOpen ? Self.mintBright.opacity(0.22) : Color.white.opacity(0.10))
                .overlay(
                    RoundedRectangle(cornerRadius: sz(5))
                        .stroke(isOpen ? Self.mintBright : Color.white.opacity(0.28), lineWidth: borderW)
                )
                .cornerRadius(sz(5))
        }
        .buttonStyle(.plain)
    }

    private func nudgeButtons(enabled: Bool) -> some View {
        HStack(spacing: sz(3.5)) {
            ForEach([-5.0, -1.0, 1.0, 5.0], id: \.self) { delta in
                Button {
                    state.nudgeFocusedBPMMarker(delta)
                } label: {
                    Text(delta > 0 ? "+\(Int(delta))" : "\(Int(delta))")
                        .font(.system(size: sz(11), weight: .semibold, design: .monospaced))
                        .foregroundColor(.white)
                        .padding(.horizontal, sz(5.5))
                        .padding(.vertical, sz(3.5))
                        .frame(minWidth: compact ? (32.0 * hudScale).rounded() : nil, minHeight: btnMinH)
                        .background(Color.white.opacity(0.10))
                        .overlay(
                            RoundedRectangle(cornerRadius: sz(5))
                                .stroke(Color.white.opacity(0.24), lineWidth: borderW)
                        )
                        .cornerRadius(sz(5))
                }
                .buttonStyle(.plain)
                .disabled(!enabled)
                .opacity(enabled ? 1.0 : 0.35)
            }
        }
    }

    private func anchorButton(displayBeatLabel: String) -> some View {
        let isOpen = popover == .anchor
        return Button {
            openAnchorPopover()
        } label: {
            Text("Beat \(displayBeatLabel)")
                .font(.system(size: sz(11.5), weight: .semibold, design: .monospaced))
                .foregroundColor(Self.goldText)
                .padding(.horizontal, sz(7.5))
                .padding(.vertical, sz(3.5))
                .frame(minHeight: btnMinH)
                .background(isOpen ? Self.goldColor.opacity(0.22) : Color.white.opacity(0.08))
                .overlay(
                    RoundedRectangle(cornerRadius: sz(5))
                        .stroke(isOpen ? Self.goldColor : Self.goldColor.opacity(0.40), lineWidth: borderW)
                )
                .cornerRadius(sz(5))
        }
        .buttonStyle(.plain)
    }

    private var snapToggleButton: some View {
        let isOn = state.bpmDetect.snapFirstMarker
        return Button {
            state.toggleBPMDetectSnapFirstMarker()
        } label: {
            Text(isOn ? "基準スナップ ON" : "基準スナップ OFF")
                .font(.system(size: sz(11), weight: .semibold))
                .foregroundColor(isOn ? Color.black : Color.white.opacity(0.85))
                .padding(.horizontal, sz(7.5))
                .padding(.vertical, sz(3.5))
                .frame(minHeight: btnMinH)
                .background(isOn ? Self.goldColor.opacity(0.92) : Color.white.opacity(0.10))
                .overlay(
                    RoundedRectangle(cornerRadius: sz(5))
                        .stroke(isOn ? Self.goldColor : Color.white.opacity(0.24), lineWidth: borderW)
                )
                .cornerRadius(sz(5))
        }
        .buttonStyle(.plain)
    }

    // MARK: - Row 2 部品

    private func spanButton(activeSeg: BPMDetectSegment?) -> some View {
        let isOpen = popover == .span
        return Button {
            openSpanPopover(activeSeg: activeSeg)
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: sz(4)) {
                Text("拍数")
                    .font(.system(size: sz(10), weight: .medium))
                    .foregroundColor(Color.white.opacity(0.72))
                Text(activeSeg.map { "\($0.spanText) 拍" } ?? "-- 拍")
                    .font(.system(size: sz(12.5), weight: .bold, design: .monospaced))
                    .foregroundColor(activeSeg != nil ? Color.laneCyan : Color.white.opacity(0.45))
            }
            .padding(.horizontal, sz(8))
            .padding(.vertical, sz(3.5))
            .frame(minHeight: btnMinH)
            .background(isOpen ? Color.laneCyan.opacity(0.18) : Color.white.opacity(0.10))
            .overlay(
                RoundedRectangle(cornerRadius: sz(6))
                    .stroke(isOpen ? Color.laneCyan : Color.white.opacity(0.28), lineWidth: borderW)
            )
            .cornerRadius(sz(6))
        }
        .buttonStyle(.plain)
    }

    private func bpmReadoutView(
        rawBpm: Double?,
        roundedCand: BPMRoundedCandidate?,
        effectiveCommitBpm: Double?
    ) -> some View {
        HStack(alignment: .center, spacing: sz(5)) {
            Text("BPM")
                .font(.system(size: sz(10), weight: .medium))
                .foregroundColor(Color.white.opacity(0.68))
            Text(effectiveCommitBpm.map { String(format: "%.3f", $0) } ?? "---.---")
                .font(.system(size: sz(15), weight: .bold, design: .monospaced))
                .foregroundColor(rawBpm != nil ? Self.mintColor : Color.white.opacity(0.40))
                .lineLimit(1)

            if let cand = roundedCand {
                Button {
                    useRounded.toggle()
                } label: {
                    Text(useRounded ? "丸め中 \(cand.label)" : "≈\(cand.label)")
                        .font(.system(size: sz(11), weight: .semibold, design: .monospaced))
                        .foregroundColor(useRounded ? Self.darkText : Self.mintColor)
                        .padding(.horizontal, sz(6.5))
                        .padding(.vertical, sz(3))
                        .frame(minHeight: btnMinH)
                        .background(useRounded ? Self.mintColor : Self.mintColor.opacity(0.15))
                        .overlay(
                            RoundedRectangle(cornerRadius: sz(5))
                                .stroke(Self.mintColor, lineWidth: borderW)
                        )
                        .cornerRadius(sz(5))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var previewClickButton: some View {
        let isOn = state.bpmDetect.previewClick
        return Button {
            state.toggleBPMDetectPreviewClick()
        } label: {
            Text(isOn ? "仮クリック ON" : "仮クリック OFF")
                .font(.system(size: sz(11.5), weight: .semibold))
                .foregroundColor(isOn ? Self.darkText : Color.white)
                .padding(.horizontal, sz(8.5))
                .padding(.vertical, sz(4))
                .frame(minHeight: btnMinH)
                .background(isOn ? Self.mintColor : Color.white.opacity(0.12))
                .overlay(
                    RoundedRectangle(cornerRadius: sz(6))
                        .stroke(isOn ? Self.mintColor : Color.white.opacity(0.28), lineWidth: borderW)
                )
                .cornerRadius(sz(6))
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private func commitButtons(rawBpm: Double?, effectiveCommitBpm: Double?, validSegmentCount: Int) -> some View {
        Button {
            state.commitSelectedBPMSegment(overrideBpm: effectiveCommitBpm)
        } label: {
            Text("確定")
                .font(.system(size: sz(12), weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, sz(10.5))
                .padding(.vertical, sz(4))
                .frame(minHeight: btnMinH)
                .background(rawBpm != nil ? Color.panelBlue : Color.white.opacity(0.14))
                .cornerRadius(sz(6))
        }
        .buttonStyle(.plain)
        .disabled(rawBpm == nil)
        .opacity(rawBpm != nil ? 1.0 : 0.55)

        if validSegmentCount >= 2 {
            Button {
                state.commitAllBPMSegments(useRounded: useRounded)
            } label: {
                Text("全確定(\(validSegmentCount))")
                    .font(.system(size: sz(11.5), weight: .bold))
                    .foregroundColor(.white)
                    .padding(.horizontal, sz(8.5))
                    .padding(.vertical, sz(4))
                    .frame(minHeight: btnMinH)
                    .background(Color.panelBlue.opacity(0.68))
                    .overlay(
                        RoundedRectangle(cornerRadius: sz(6))
                            .stroke(Color.panelBlue, lineWidth: compact ? 1.5 : 1)
                    )
                    .cornerRadius(sz(6))
            }
            .buttonStyle(.plain)
        }
    }

    // MARK: - ポップオーバー本体

    @ViewBuilder
    private func popoverSection(activeSeg: BPMDetectSegment?, hasFocused: Bool) -> some View {
        if popover == .span, let seg = activeSeg {
            spanPopoverView(activeSeg: seg)
        } else if popover == .ms, hasFocused {
            msPopoverView
        } else if popover == .anchor {
            anchorPopoverView
        }
    }

    private func spanPopoverView(activeSeg: BPMDetectSegment) -> some View {
        VStack(alignment: .leading, spacing: sz(7)) {
            Text("ノーツ間の拍数を選択・入力")
                .font(.system(size: sz(11.5), weight: .semibold))
                .foregroundColor(Color.white.opacity(0.80))

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: sz(5)) {
                    ForEach(Self.spanPresets, id: \.self) { preset in
                        let isActive = activeSeg.spanText == preset
                        Button {
                            applySpan(preset, toMarkerID: activeSeg.toID)
                        } label: {
                            Text(preset)
                                .font(.system(size: sz(12.5), weight: .semibold, design: .monospaced))
                                .foregroundColor(isActive ? Color(red: 0.04, green: 0.08, blue: 0.09) : .white)
                                .padding(.horizontal, sz(9))
                                .padding(.vertical, sz(4.5))
                                .frame(minWidth: compact ? (36.0 * hudScale).rounded() : nil, minHeight: btnMinH)
                                .background(isActive ? Color.laneCyan : Color.white.opacity(0.12))
                                .overlay(
                                    RoundedRectangle(cornerRadius: sz(5))
                                        .stroke(isActive ? Color.laneCyan : Color.white.opacity(0.26), lineWidth: borderW)
                                )
                                .cornerRadius(sz(5))
                        }
                        .buttonStyle(.plain)
                    }
                }
            }

            HStack(spacing: sz(6)) {
                TextField("例: 4, 1/3, 1:1/4, 0.5", text: $spanInput)
                    .font(.system(size: sz(12.5), design: .monospaced))
                    .foregroundColor(.white)
                    .keyboardType(.numbersAndPunctuation)
                    .submitLabel(.done)
                    .onSubmit { applySpan(spanInput, toMarkerID: activeSeg.toID) }
                    .padding(.horizontal, sz(8))
                    .padding(.vertical, sz(4.5))
                    .frame(minHeight: btnMinH)
                    .background(Color.white.opacity(0.10))
                    .overlay(RoundedRectangle(cornerRadius: sz(5)).stroke(Color.white.opacity(0.28), lineWidth: borderW))
                    .cornerRadius(sz(5))

                popoverActionButtons(onOK: {
                    applySpan(spanInput, toMarkerID: activeSeg.toID)
                })
            }
        }
        .padding(.horizontal, sz(10))
        .padding(.vertical, sz(8))
        .frame(maxWidth: sz(340))
        .background(Color(red: 0.05, green: 0.07, blue: 0.09).opacity(0.96))
        .overlay(RoundedRectangle(cornerRadius: sz(10)).stroke(Color.laneCyan.opacity(0.55), lineWidth: compact ? 1.5 : 1))
        .cornerRadius(sz(10))
        .shadow(color: Color.black.opacity(0.6), radius: 10, y: 4)
    }

    private var msPopoverView: some View {
        HStack(spacing: sz(6)) {
            Text("時刻 (ms)")
                .font(.system(size: sz(11.5), weight: .semibold))
                .foregroundColor(Color.white.opacity(0.80))

            TextField("0.0", text: $msInput)
                .font(.system(size: sz(12.5), design: .monospaced))
                .foregroundColor(.white)
                .keyboardType(.decimalPad)
                .submitLabel(.done)
                .onSubmit { applyMs() }
                .frame(width: sz(102))
                .frame(minHeight: btnMinH)
                .padding(.horizontal, sz(8))
                .padding(.vertical, sz(4.5))
                .background(Color.white.opacity(0.10))
                .overlay(RoundedRectangle(cornerRadius: sz(5)).stroke(Color.white.opacity(0.28), lineWidth: borderW))
                .cornerRadius(sz(5))

            popoverActionButtons(onOK: applyMs)
        }
        .padding(.horizontal, sz(10))
        .padding(.vertical, sz(8))
        .background(Color(red: 0.05, green: 0.07, blue: 0.09).opacity(0.96))
        .overlay(
            RoundedRectangle(cornerRadius: sz(10))
                .stroke(Self.mintBright.opacity(0.55), lineWidth: compact ? 1.5 : 1)
        )
        .cornerRadius(sz(10))
        .shadow(color: Color.black.opacity(0.6), radius: 10, y: 4)
    }

    private var anchorPopoverView: some View {
        HStack(spacing: sz(6)) {
            Text("1個目の基準Beat")
                .font(.system(size: sz(11.5), weight: .semibold))
                .foregroundColor(Self.goldText)

            TextField("例: 0, 32, 16:1/2", text: $anchorInput)
                .font(.system(size: sz(12.5), design: .monospaced))
                .foregroundColor(.white)
                .keyboardType(.numbersAndPunctuation)
                .submitLabel(.done)
                .onSubmit { applyAnchor() }
                .frame(width: sz(112))
                .frame(minHeight: btnMinH)
                .padding(.horizontal, sz(8))
                .padding(.vertical, sz(4.5))
                .background(Color.white.opacity(0.10))
                .overlay(RoundedRectangle(cornerRadius: sz(5)).stroke(Color.white.opacity(0.28), lineWidth: borderW))
                .cornerRadius(sz(5))

            popoverActionButtons(onOK: applyAnchor)
        }
        .padding(.horizontal, sz(10))
        .padding(.vertical, sz(8))
        .background(Color(red: 0.05, green: 0.07, blue: 0.09).opacity(0.96))
        .overlay(
            RoundedRectangle(cornerRadius: sz(10))
                .stroke(Self.goldColor.opacity(0.55), lineWidth: compact ? 1.5 : 1)
        )
        .cornerRadius(sz(10))
        .shadow(color: Color.black.opacity(0.6), radius: 10, y: 4)
    }

    @ViewBuilder
    private func popoverActionButtons(onOK: @escaping () -> Void) -> some View {
        Button(action: onOK) {
            Text("OK")
                .font(.system(size: sz(11.5), weight: .bold))
                .foregroundColor(.white)
                .padding(.horizontal, sz(10))
                .padding(.vertical, sz(4.5))
                .frame(minHeight: btnMinH)
                .background(Color.panelBlue)
                .cornerRadius(sz(5))
        }
        .buttonStyle(.plain)

        Button {
            popover = .none
        } label: {
            Text("×")
                .font(.system(size: sz(12), weight: .semibold))
                .foregroundColor(.white)
                .padding(.horizontal, sz(8.5))
                .padding(.vertical, sz(4.5))
                .frame(minHeight: btnMinH)
                .background(Color.white.opacity(0.10))
                .overlay(RoundedRectangle(cornerRadius: sz(5)).stroke(Color.white.opacity(0.24), lineWidth: borderW))
                .cornerRadius(sz(5))
        }
        .buttonStyle(.plain)
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(Color.white.opacity(0.22))
            .frame(width: 1, height: sz(18))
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

    private func openMsPopover(focused: FocusedInfo?) {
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
        guard let val = Double(normalized), val.isFinite,
              val >= 0, val <= BPMDetectStoreData.maxMarkerTimeMs else {
            state.showToast("0〜\(Int(BPMDetectStoreData.maxMarkerTimeMs)) の数値 (ms) を入力してください")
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
