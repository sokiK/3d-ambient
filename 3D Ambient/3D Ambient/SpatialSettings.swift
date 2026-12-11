//  SpatialSettings.swift
//  調整値の一覧。変更は UserDefaults に保存され、次回起動時に復元される。

import Foundation
import AVFoundation

/// 部屋の響きのプリセット
enum RoomPreset: Int, CaseIterable, Codable, Identifiable {
    case smallRoom, mediumRoom, largeRoom, mediumChamber, largeChamber, mediumHall, largeHall, plate, cathedral

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .smallRoom: return "小さい部屋"
        case .mediumRoom: return "中くらいの部屋"
        case .largeRoom: return "大きい部屋"
        case .mediumChamber: return "響く小ホール"
        case .largeChamber: return "響く大ホール"
        case .mediumHall: return "コンサートホール（中）"
        case .largeHall: return "コンサートホール（大）"
        case .plate: return "プレート（金属的な響き）"
        case .cathedral: return "大聖堂"
        }
    }

    var avPreset: AVAudioUnitReverbPreset {
        switch self {
        case .smallRoom: return .smallRoom
        case .mediumRoom: return .mediumRoom
        case .largeRoom: return .largeRoom
        case .mediumChamber: return .mediumChamber
        case .largeChamber: return .largeChamber
        case .mediumHall: return .mediumHall
        case .largeHall: return .largeHall
        case .plate: return .plate
        case .cathedral: return .cathedral
        }
    }
}

/// 立体化の方式
enum RenderQuality: Int, CaseIterable, Codable, Identifiable {
    case hrtfHQ, hrtf, sphericalHead, auto

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .hrtfHQ: return "HRTF 高品質"
        case .hrtf: return "HRTF 標準（軽い）"
        case .sphericalHead: return "球状頭部モデル（簡易）"
        case .auto: return "自動（macOSにおまかせ）"
        }
    }

    var avAlgorithm: AVAudio3DMixingRenderingAlgorithm {
        switch self {
        case .hrtfHQ: return .HRTFHQ
        case .hrtf: return .HRTF
        case .sphericalHead: return .sphericalHead
        case .auto: return .auto
        }
    }
}

/// センター抽出の方式
enum CenterMode: Int, CaseIterable, Codable, Identifiable {
    case simple, spectral

    var id: Int { rawValue }

    var label: String {
        switch self {
        case .simple: return "シンプル（遅延なし）"
        case .spectral: return "高精度（周波数ごとに判定・約11ms遅延）"
        }
    }
}

struct SpatialSettings: Codable, Equatable {
    // センター（正面）
    var centerEnabled = true
    var centerAmount: Double = 0.5      // L/R の共通成分をセンターへ移す割合（0〜1）
    var centerLevel: Double = 1.0       // センター音量（倍）
    var centerMode: CenterMode = .spectral
    var centerSharpness: Double = 3     // 高精度時：どれだけ「完全に中央の音」だけを抜くか（1〜8）

    // サラウンド（後方）
    var surroundEnabled = true
    var surroundLevel: Double = 1.18    // 後方音量（倍）
    var surroundDelayMs: Double = 15    // 後方の遅れ（ms）。前方との分離感が出る
    var surroundCutoffHz: Double = 7000 // 後方の高音カット（Hz）

    // 前方 L/R
    var frontLevel: Double = 1.55       // 前方 L/R 音量（倍）

    // イコライザー（最終出力）
    //  値は基本の音づくり（SpatialRenderer.voicing〜）に足す調整分。±0 で基本の音になる
    //  初期状態はオフ。オンにしたときに 5 帯域の調整分が効く（「全体の音量」だけはオフでも効く）
    var eqEnabled = false
    var eqLow: Double = 0               // 120Hz シェルフ（dB）
    var eqLowMid: Double = 0            // 400Hz
    var eqMid: Double = 0               // 1.5kHz
    var eqHighMid: Double = 0           // 4kHz
    var eqHigh: Double = 0              // 10kHz シェルフ
    var outputGain: Double = 0          // 全体の音量（dB）

    // 部屋の響き
    var roomEnabled = true
    var room: RoomPreset = .mediumRoom
    var reverbLevel: Double = -15       // 響き全体の音量（dB）
    var reverbBlend: Double = 0.2       // 各スピーカーの響きの混ぜ具合（0〜1）

    // 立体化
    var quality: RenderQuality = .hrtfHQ

    // ヘッドトラッキング
    var headTracking = false
    var autoRecenter = false             // 同じ方向をしばらく見ていたら、そこを新しい正面にする
    var autoRecenterDelay: Double = 6   // 何秒同じ方向を見ていたら補正を始めるか
    var autoRecenterDuration: Double = 4 // 正面を合わせきるまでの時間（秒）

    // 自動休止・自動切り替え対策
    var autoPause = true                // 無音が続いたら AirPods への出力を止める
    var idleSeconds: Double = 5         // 何秒無音で休止するか
    var airPodsOnly = true              // 出力先が AirPods / Beats のときだけ動作する

    // 起動
    var autoStartOnLaunch = false       // アプリ起動時に自動で「開始」する

    // 遅延（映像とのズレ・音切れ対策）
    var autoLatency = true              // 音切れしない範囲で遅延を自動で最小にする
    var targetLatencyMs: Double = 30    // 詰めたあとの遅延
    var maxLatencyMs: Double = 120      // これを超えたら詰める

    static let defaults = SpatialSettings()

    /// イコライザーの値だけ初期値に戻す（オン/オフは保持）
    mutating func resetEqualizer() {
        let d = SpatialSettings.defaults
        eqLow = d.eqLow
        eqLowMid = d.eqLowMid
        eqMid = d.eqMid
        eqHighMid = d.eqHighMid
        eqHigh = d.eqHigh
        outputGain = d.outputGain
    }
    static let key = "3DAmbient.settings.v1"
    /// 旧名（ChromeSpatial）時代の保存キー。見つかったら新しいキーへ移す
    static let legacyKey = "ChromeSpatial.settings.v1"

    /// 保存済みの値を初期値に上書きして読み込む（項目が増えても保存値が消えないように）
    static func load(from defaults: UserDefaults = .standard) -> SpatialSettings {
        if defaults.data(forKey: key) == nil, let legacy = defaults.data(forKey: legacyKey) {
            defaults.set(legacy, forKey: key)
            defaults.removeObject(forKey: legacyKey)
        }
        guard let data = defaults.data(forKey: key),
              let saved = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let defaultData = try? JSONEncoder().encode(SpatialSettings.defaults),
              var merged = (try? JSONSerialization.jsonObject(with: defaultData)) as? [String: Any] else {
            return .defaults
        }
        merged.merge(saved) { _, new in new }
        guard let mergedData = try? JSONSerialization.data(withJSONObject: merged),
              let decoded = try? JSONDecoder().decode(SpatialSettings.self, from: mergedData) else {
            return .defaults
        }
        return decoded
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.key)
        }
    }
}
