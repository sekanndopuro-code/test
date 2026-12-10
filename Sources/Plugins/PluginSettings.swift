import Foundation
import Combine

// 内蔵プラグインごとの設定 (Adv. パネルの歯車ボタンから変更し、UserDefaults に保存する)。
// 現在は quad_InOut / quad_OutIn の BEAT_DENOM と MIN_INTERVAL に対応する。

struct QuadEaseSettings: Equatable, Codable {
    static let defaultBeatDenom: Int = 1_048_576
    static let defaultMinIntervalText: String = "1/48"
    static let minBeatDenom: Int = 1
    static let maxBeatDenom: Int = 100_000_000

    static let `default` = QuadEaseSettings(
        beatDenom: defaultBeatDenom,
        minIntervalText: defaultMinIntervalText
    )

    var beatDenom: Int
    var minIntervalText: String

    var isDefault: Bool {
        beatDenom == Self.defaultBeatDenom && normalizedMinIntervalText == Self.defaultMinIntervalText
    }

    var normalizedMinIntervalText: String {
        Self.parseMinInterval(minIntervalText)?.normalizedText ?? Self.defaultMinIntervalText
    }

    /// 全角の数字・記号を半角に揃えて前後の空白を除く
    static func normalizeNumericInput(_ raw: String) -> String {
        let halfWidth = raw.applyingTransform(.fullwidthToHalfwidth, reverse: false) ?? raw
        return halfWidth.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// BEAT_DENOM の入力文字列を正の整数として検証する
    static func parseBeatDenom(_ raw: String) -> Int? {
        let s = normalizeNumericInput(raw)
        guard !s.isEmpty, let v = Int(s), (minBeatDenom...maxBeatDenom).contains(v) else { return nil }
        return v
    }

    /// MIN_INTERVAL の入力文字列を分数 (例: "1/48") または小数 (例: "0.02", "0") として検証する
    static func parseMinInterval(_ raw: String) -> (value: Double, normalizedText: String, luaExpr: String)? {
        let s = normalizeNumericInput(raw)
        guard !s.isEmpty else { return nil }

        if s.contains("/") {
            let parts = s.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            let lhsStr = parts[0].trimmingCharacters(in: .whitespaces)
            let rhsStr = parts[1].trimmingCharacters(in: .whitespaces)
            guard !lhsStr.isEmpty, !rhsStr.isEmpty,
                  let lhs = Double(lhsStr), let rhs = Double(rhsStr),
                  lhs.isFinite, rhs.isFinite, lhs >= 0, rhs > 0 else { return nil }
            let val = lhs / rhs
            guard val.isFinite else { return nil }
            if val == 0 {
                return (0, "0", "0")
            }
            let normL = formatNumber(lhs)
            let normR = formatNumber(rhs)
            return (val, "\(normL)/\(normR)", "(\(normL)/\(normR))")
        }

        guard let val = Double(s), val.isFinite, val >= 0 else { return nil }
        let norm = formatNumber(val)
        return (val, norm, norm)
    }

    private static func formatNumber(_ v: Double) -> String {
        if v == 0 { return "0" }
        if v == floor(v), abs(v) < 1e15 {
            return String(Int64(v))
        }
        return String(v)
    }

    /// Lua 実行時にスクリプトの先頭へ差し込む定義文
    func luaPreamble() -> String {
        let denom = max(Self.minBeatDenom, min(Self.maxBeatDenom, beatDenom))
        let parsed = Self.parseMinInterval(minIntervalText) ?? (1.0 / 48.0, Self.defaultMinIntervalText, "(1/48)")
        let escapedLabel = parsed.normalizedText
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        BEAT_DENOM = \(denom)
        MIN_INTERVAL = \(parsed.luaExpr)
        MIN_INTERVAL_LABEL = "\(escapedLabel)"
        """
    }
}

final class PluginSettingsStore: ObservableObject {
    static let shared = PluginSettingsStore()

    /// 歯車ボタンで BEAT_DENOM / MIN_INTERVAL を設定できる内蔵プラグインの ID
    static let quadEasePluginIDs: Set<String> = [
        "builtin/quad_InOut.lua",
        "builtin/quad_OutIn.lua",
    ]

    private static let storageKey = "msd.pluginSettings.quadEase.v1"

    private let defaults: UserDefaults
    @Published private(set) var quadEase: [String: QuadEaseSettings] = [:]

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let data = defaults.data(forKey: Self.storageKey),
           let decoded = try? JSONDecoder().decode([String: QuadEaseSettings].self, from: data) {
            self.quadEase = decoded
        }
    }

    static func supportsSettings(pluginID: String) -> Bool {
        quadEasePluginIDs.contains(pluginID)
    }

    func quadEaseSettings(for pluginID: String) -> QuadEaseSettings {
        quadEase[pluginID] ?? .default
    }

    func isCustomized(pluginID: String) -> Bool {
        guard Self.supportsSettings(pluginID: pluginID) else { return false }
        return !quadEaseSettings(for: pluginID).isDefault
    }

    func setQuadEaseSettings(_ settings: QuadEaseSettings, for pluginID: String) {
        guard Self.supportsSettings(pluginID: pluginID) else { return }
        if settings.isDefault {
            quadEase.removeValue(forKey: pluginID)
        } else {
            quadEase[pluginID] = settings
        }
        persist()
    }

    func resetQuadEaseSettings(for pluginID: String) {
        quadEase.removeValue(forKey: pluginID)
        persist()
    }

    /// 対象プラグインの Lua ソース先頭に設定値の上書きを差し込む
    func applyingOverrides(to source: String, for pluginID: String) -> String {
        guard Self.supportsSettings(pluginID: pluginID) else { return source }
        let preamble = quadEaseSettings(for: pluginID).luaPreamble()
        return preamble + "\n" + source
    }

    private func persist() {
        if quadEase.isEmpty {
            defaults.removeObject(forKey: Self.storageKey)
        } else if let data = try? JSONEncoder().encode(quadEase) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}
