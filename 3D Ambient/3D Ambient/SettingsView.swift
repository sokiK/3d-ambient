//  SettingsView.swift
//  設定ウィンドウ。左のサイドバーで分類を選び、右側で調整する。
//  変更はすぐ音に反映され、自動で保存される。

import SwiftUI
import Combine

enum SettingsPane: String, CaseIterable, Identifiable, Hashable {
    case general = "一般"
    case headTracking = "ヘッドトラッキング"
    case surround = "スピーカー設定"
    case center = "センター"
    case room = "残響"
    case rendering = "立体化の方式"
    case equalizer = "イコライザー"
    case latency = "遅延・同期"
    case about = "アプリについて"

    var id: Self { self }

    var symbol: String {
        switch self {
        case .general: return "gearshape"
        case .headTracking: return "airpodspro"
        case .center: return "person.wave.2"
        case .surround: return "dot.radiowaves.left.and.right"
        case .room: return "building.columns"
        case .rendering: return "person.spatialaudio.fill"
        case .equalizer: return "slider.vertical.3"
        case .latency: return "timer"
        case .about: return "info.circle"
        }
    }
}

struct SettingsView: View {
    @ObservedObject var controller: SpatialController
    @State private var selection: SettingsPane? = .general
    @State private var isCheckingUpdate = false
    @State private var updateMessage: String?
    @State private var updatePage: URL?
    @State private var isConfirmingReset = false
    @State private var didReset = false

    private var s: Binding<SpatialSettings> { $controller.settings }

    var body: some View {
        NavigationSplitView {
            List(SettingsPane.allCases, selection: $selection) { pane in
                Label(pane.rawValue, systemImage: pane.symbol).tag(pane)
            }
            .navigationSplitViewColumnWidth(min: 180, ideal: 200)
        } detail: {
            let pane = selection ?? .general
            Form {
                content(for: pane)
            }
            .formStyle(.grouped)
            .navigationTitle(pane.rawValue)
        }
        .frame(minWidth: 680, minHeight: 480)
    }

    // MARK: - 各ページ

    @ViewBuilder
    private func content(for pane: SettingsPane) -> some View {
        switch pane {
        case .general: general
        case .headTracking: headTracking
        case .center: center
        case .surround: surround
        case .equalizer: equalizer
        case .room: room
        case .rendering: rendering
        case .latency: latency
        case .about: about
        }
    }

    private var general: some View {
        Group {
            Section("リセット")  {
                Button("すべての設定をデフォルト値に戻す", role: .destructive) { isConfirmingReset = true }
            }
            Section("状態") {
                LabeledContent("現在の状態", value: controller.state.label)
                Text(controller.status).font(.caption).foregroundStyle(.secondary)
                HStack {
                    Button(controller.isRunning ? "停止" : "開始") { controller.toggle() }
                    Spacer()
                }
            }
            Section("起動") {
                Toggle("ログイン時に自動で起動", isOn: Binding(
                    get: { controller.launchAtLogin },
                    set: { controller.setLaunchAtLogin($0) }
                ))
                Toggle("起動したら自動で「開始」状態にする", isOn: s.autoStartOnLaunch)
            }
            Section("自動休止・自動切り替え対策") {
                Toggle("Bluetooth機器が出力先のときだけ動作", isOn: s.airPodsOnly)
                Toggle("無音が続いたら「休止中」にする", isOn: s.autoPause)
                SliderRow(title: "休止中に移行するまでの時間", value: s.idleSeconds, range: 1...30, step: 1) { "\(Int($0))秒" }
                Note("休止中はオーディオ停止状態と判定されるためAppleデバイス間の自動切り替えなど邪魔しません。")
            }
        }
        // 押したらまず確認し、戻したあとは完了を知らせる
        .alert("設定をリセットします", isPresented: $isConfirmingReset) {
            Button("リセット", role: .destructive) {
                controller.resetToDefaults()
                // 確認のアラートが閉じきってから完了のアラートを出す（同時だと出ないことがある）
                Task {
                    try? await Task.sleep(for: .milliseconds(300))
                    didReset = true
                }
            }
            Button("キャンセル", role: .cancel) {}
        } message: {
            Text("スピーカー位置・サラウンド・イコライザーなどの調整値がすべて初期値に戻ります。この操作は取り消せません。")
        }
        .alert("すべての設定を初期値に戻しました", isPresented: $didReset) {
            Button("OK", role: .cancel) {}
        }
    }

    private var headTracking: some View {
        Group {
            Text("**ヘッドトラッキングはAirPodsと一部Beats製品のみで利用可。他メーカーのBluetooth機器では非対応。**")
                .foregroundStyle(.red)
            Section("ヘッドトラッキング設定") {
                Toggle("ヘッドトラッキングを使う", isOn: s.headTracking)
                HStack {
                    Button("正面リセット") { controller.recenter() }
                    Spacer()
                }
            }
            Section("正面の自動補正") {
                Toggle("一定時間ごとに正面向きを自動で補正する", isOn: s.autoRecenter)
                SliderRow(title: "補正を始めるまでの時間", value: s.autoRecenterDelay, range: 2...30, step: 1) { "\(Int($0))秒" }
                SliderRow(title: "補正を開始して完了するまでの時間", value: s.autoRecenterDuration, range: 1...15, step: 0.5) { String(format: "%.1f秒", $0) }
            }
        }
    }
    
    
    private var surround: some View {
        Group {
            Section("前方スピーカー") {
                SliderRow(title: "前方音量", value: s.frontLevel, range: 0...2, format: times)
            }
            Section("後方スピーカー") {
                Toggle("サラウンドを使う", isOn: s.surroundEnabled)
                SliderRow(title: "後方音量", value: s.surroundLevel, range: 0...2, format: times)
                SliderRow(title: "後方の遅れ", value: s.surroundDelayMs, range: 0...40, step: 1) { "\(Int($0))ms" }
                SliderRow(title: "後方の高音カット", value: s.surroundCutoffHz, range: 2000...16000, format: hz)
            }
        }
    }

    private var center: some View {
        Group {
            Section("センター") {
                Toggle("センターを調整する", isOn: s.centerEnabled)
                Picker("抽出方式", selection: s.centerMode) {
                    ForEach(CenterMode.allCases) { Text($0.label).tag($0) }
                }
                SliderRow(title: "センターへ寄せる量", value: s.centerAmount, range: 0...1, format: percent)
                SliderRow(title: "センター音量", value: s.centerLevel, range: 0...2, format: times)
            }
            if controller.settings.centerMode == .spectral {
                Section("高精度モード") {
                    SliderRow(title: "抽出の鋭さ", value: s.centerSharpness, range: 1...8, step: 0.5) { String(format: "%.1f", $0) }
                    Note("数値を上げるほど「完全に中央にある音」だけを抜き出します。")
                }
            }
        }
    }

    private var equalizer: some View {
        Section{
            Toggle("イコライザーを使う", isOn: s.eqEnabled)
            SliderRow(title: "低音（120Hz）", value: s.eqLow, range: -12...12, step: 0.5, format: db)
            SliderRow(title: "中低音（400Hz）", value: s.eqLowMid, range: -12...12, step: 0.5, format: db)
            SliderRow(title: "中音（1.5kHz）", value: s.eqMid, range: -12...12, step: 0.5, format: db)
            SliderRow(title: "中高音（4kHz）", value: s.eqHighMid, range: -12...12, step: 0.5, format: db)
            SliderRow(title: "高音（10kHz）", value: s.eqHigh, range: -12...12, step: 0.5, format: db)
            SliderRow(title: "全体の音量", value: s.outputGain, range: -12...12, step: 0.5, format: db)
            HStack {
                Spacer()
                Button("初期値に戻す") { controller.settings.resetEqualizer() }
            }
        }
    }

    private var room: some View {
        Section{
            Toggle("残響を鳴らす", isOn: s.roomEnabled)
            Picker("部屋のサイズ感", selection: s.room) {
                ForEach(RoomPreset.allCases) { Text($0.label).tag($0) }
            }
            SliderRow(title: "響き全体の音量", value: s.reverbLevel, range: -40...10, step: 1, format: db)
            SliderRow(title: "響きの混ぜ具合", value: s.reverbBlend, range: 0...1, format: percent)
        }
    }

    private var rendering: some View {
        Section {
            Picker("立体化の方式", selection: s.quality) {
                ForEach(RenderQuality.allCases) { Text($0.label).tag($0) }
            }
            .pickerStyle(.radioGroup)
            Note("切り替えた瞬間に音が一瞬途切れることがあります。")
        }
    }

    private var latency: some View {
        Group {
            Section("現在の遅延") {
                Text(controller.state == .active ? controller.latencyText : "動作中のときに表示されます")
                    .font(.callout)
            }
            Section("遅延・映像との同期") {
                Toggle("自動調整（音切れしない範囲で遅延を最小にする）", isOn: s.autoLatency)
                if !controller.settings.autoLatency {
                    SliderRow(title: "目標の遅延", value: s.targetLatencyMs, range: 10...100, step: 5) { "\(Int($0))ms" }
                    SliderRow(title: "詰めるまでの上限", value: s.maxLatencyMs, range: 50...300, step: 10) { "\(Int($0))ms" }
                }
                Note("Chromeは AirPods 自体の遅延に合わせて映像を遅らせています。このアプリが追加する遅延を小さく保つほど映像とのズレが小さくなります。高精度センター抽出は約11msの遅延が加わります。")
            }
        }
    }

    private var about: some View {
        Group {
            Section {
                if let url = URL(string: AppInfo.guideURL) {
                    Link(destination: url) {
                        Label("アプリの使い方", systemImage: "book")
                    }
                }
                if let url = URL(string: AppInfo.feedbackURL) {
                    VStack(alignment: .leading, spacing: 2) {
                        Link(destination: url) {
                            Label("フィードバック", systemImage: "bubble.left.and.bubble.right")
                        }
                        Note("開発者のXアカウントを開きます")
                    }
                }
            }
            Section {
                LabeledContent("アプリ名", value: AppInfo.name)
                LabeledContent("バージョン", value: AppInfo.version)
                Note(AppInfo.summary)
            }
            Section {
                if let url = URL(string: AppInfo.githubURL) {
                    LabeledContent("GitHub") {
                        Link(AppInfo.githubURL, destination: url)
                    }
                }
                LabeledContent("ライセンス", value: AppInfo.license)
            }
            Section("アプリの更新") {
                HStack {
                    Button("アップデートを確認") { checkForUpdate() }
                        .disabled(isCheckingUpdate)
                    if isCheckingUpdate { ProgressView().controlSize(.small) }
                    Spacer()
                }
                if let updateMessage {
                    Text(updateMessage).font(.callout)
                }
                if let updatePage {
                    Link("ダウンロードページを開く", destination: updatePage)
                }
            }
        }
    }

    private func checkForUpdate() {
        isCheckingUpdate = true
        updateMessage = nil
        updatePage = nil
        Task {
            do {
                switch try await UpdateChecker.check() {
                case .upToDate(let current):
                    updateMessage = "最新版です（\(current)）。"
                case .available(let version, let page):
                    updateMessage = "新しいバージョン \(version) があります。"
                    updatePage = page
                }
            } catch {
                updateMessage = "確認できませんでした：\(error.localizedDescription)"
            }
            isCheckingUpdate = false
        }
    }
}

// MARK: - 部品

/// ラベル＋現在値＋スライダー
struct SliderRow: View {
    let title: String
    @Binding var value: Double
    let range: ClosedRange<Double>
    var step: Double? = nil
    let format: (Double) -> String

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack {
                Text(title)
                Spacer()
                Text(format(value)).monospacedDigit().foregroundStyle(.secondary)
            }
            if let step {
                Slider(value: $value, in: range, step: step)
            } else {
                Slider(value: $value, in: range)
            }
        }
    }
}

/// 補足説明
struct Note: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private func deg(_ v: Double) -> String { "\(Int(v.rounded()))°" }
private func times(_ v: Double) -> String { String(format: "×%.2f", v) }
private func percent(_ v: Double) -> String { "\(Int((v * 100).rounded()))%" }
private func db(_ v: Double) -> String { String(format: "%+.1fdB", v) }
private func hz(_ v: Double) -> String { v >= 1000 ? String(format: "%.1fkHz", v / 1000) : "\(Int(v))Hz" }
