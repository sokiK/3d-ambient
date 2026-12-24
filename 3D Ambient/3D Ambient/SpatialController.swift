//  SpatialController.swift
//  アプリ全体の司令塔。状態管理・監視・設定の反映を行う。
//
//  状態の流れ：
//    停止 ──開始──▶ 待機（AirPodsとChromeの音を待つ。AirPodsには一切触れない）
//    待機 ──AirPodsが出力先 かつ Chromeが音を出し始めた──▶ 動作
//    動作 ──無音が続いた──▶ 休止（AirPodsへの出力とヘッドトラッキングを止める）
//    休止 ──音が戻った──▶ 動作
//    動作/休止 ──出力先が変わった or Chromeが音声出力を止めた──▶ 待機

import Foundation
import SwiftUI
import Combine
import CoreAudio
import AVFAudio
import AppKit
import ServiceManagement
import os

private let controllerLog = Logger(subsystem: "jp.portal-21.3da", category: "controller")

enum RunState {
    case off, waiting, active, idle

    var label: String {
        switch self {
        case .off: return "停止"
        case .waiting: return "接続待機中"
        case .active: return "動作中"
        case .idle: return "休止中"
        }
    }

    /// メニューバーのアイコン
    /// Image("名前") = Assets に登録した自作アイコン、Image(systemName: "名前") = SF Symbols
    var menuBarImage: Image {
        switch self {
        case .off: return Image("MenuBarIcon")                              // 停止（自作アイコン）
        case .waiting: return Image(systemName: "person")                   // 待機
        case .active: return Image(systemName: "person.spatialaudio.fill")  // 動作中（空間化中）
        case .idle: return Image(systemName: "person")                      // 休止
        }
    }
}

@MainActor
final class SpatialController: ObservableObject {
    @Published private(set) var state: RunState = .off
    @Published private(set) var status = "停止中"
    @Published private(set) var latencyText = "—"
    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    var isRunning: Bool { state != .off }

    @Published var settings = SpatialSettings.load() {
        didSet {
            guard settings != oldValue else { return }

            // 「ヘッドトラッキングを使う」をオンにしたとき、モーションの許可を確認する（「開始」のときは確認しない）
            //  ・拒否されている → スイッチをオフに戻してアラートを出す
            //  ・まだ聞かれていない → その場で macOS の許可ダイアログを出し、拒否されたらスイッチをオフに戻す
            if settings.headTracking, !oldValue.headTracking {
                if HeadTracker.isPermissionDenied {
                    Task { @MainActor [weak self] in
                        self?.settings.headTracking = false
                        self?.showMotionPermissionAlert()
                    }
                } else if HeadTracker.isPermissionNotDetermined {
                    requestMotionPermission()
                }
            }

            settings.save()
            renderer?.apply(settings, old: oldValue)
            applyTrackerSettings()
            if settings.headTracking != oldValue.headTracking, state == .active { applyHeadTracking() }
            if settings.autoLatency != oldValue.autoLatency { resetAutoLatency() }
            if settings.airPodsOnly != oldValue.airPodsOnly || settings.autoPause != oldValue.autoPause { poll() }
        }
    }

    private var tap: ChromeAudioTap?
    private var renderer: SpatialRenderer?
    private let tracker = HeadTracker()

    private var pollTimer: Timer?
    private var chromeSilentSince: Date?
    private var activatedAt = Date()
    private var usingOutputClock = false
    private var tapOnlyDoesNotWork = false     // タップだけの集約デバイスで音が来なかったら true

    // 遅延の自動調整
    private var autoTargetMs: Double = 25
    private var stableTicks = 0
    private var latencyTextTicks = 0

    private var outputAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                           mScope: kAudioObjectPropertyScopeGlobal,
                                                           mElement: kAudioObjectPropertyElementMain)
    private var outputListener: AudioObjectPropertyListenerBlock?
    private var engineObserver: NSObjectProtocol?

    // 作り直しを減らすための使い回し
    //  休止→待機→動作のたびに AVAudioEngine＋HRTF を作り直すと重く、メモリも増えやすいので、
    //  出力デバイスとサンプルレートが同じなら、止めておいた SpatialRenderer をそのまま使う。
    private var rendererDevice: AudioDeviceID = .unknown
    private var spareRenderer: SpatialRenderer?
    private var spareRendererDevice: AudioDeviceID = .unknown
    private var activationCount = 0

    // 出力デバイス変更の通知は短時間に何度も来るので、作り直しまで少し待つ
    private static let restartHoldSeconds: TimeInterval = 0.8
    private var restartHoldUntil: Date?

    // Core Audio への問い合わせ（coreaudiod との通信で止まることがある）はメインスレッドの外で行う
    private let probeQueue = DispatchQueue(label: "3DAmbient.probe", qos: .utility)
    private var probeInFlight = false

    init() {
        // 頭の向き：左右の首振り（ヨー）だけを、向きを反転して反映する
        // （うなずき・首かしげは反映しない。実機で確認した正しい向きに固定）
        tracker.onUpdate = { [weak self] yaw, _, _ in
            guard let self, self.state == .active, let renderer = self.renderer else { return }
            renderer.setListener(yaw: -yaw, pitch: 0, roll: 0)
        }
        applyTrackerSettings()

        // 起動時に、モーションの許可の状態とスイッチを揃える
        // （スイッチがオンなのに許可が「拒否」または「未決定」なら、黙ってオフにする。アラートは出さない）
        // ※ init の中では didSet が呼ばれないので、ここで保存する
        if settings.headTracking, HeadTracker.isPermissionDenied || HeadTracker.isPermissionNotDetermined {
            settings.headTracking = false
            settings.save()
        }

        // 起動時に自動で開始
        if settings.autoStartOnLaunch {
            Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(1))
                self?.start()
            }
        }
    }

    // MARK: 表示の更新
    //  @Published は同じ値を代入しても変更を通知し、設定画面が丸ごと描き直される。
    //  値が変わったときだけ代入する。

    private func setStatus(_ text: String) {
        if status != text { status = text }
    }

    private func setLatencyText(_ text: String) {
        if latencyText != text { latencyText = text }
    }

    // MARK: 操作

    func toggle() {
        isRunning ? stop() : start()
    }

    /// 「開始」：まず「システムオーディオ録音」の許可を確認し、許可されていなければアラートを出して開始しない
    func start() {
        guard state == .off else { return }
        switch AudioCapturePermission.status() {
        case .authorized, .unavailable:
            beginRunning()
        case .notDetermined:
            AudioCapturePermission.request { granted in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    if granted { self.beginRunning() } else { self.showPermissionAlert() }
                }
            }
        case .denied:
            showPermissionAlert()
        }
    }

    private func beginRunning() {
        guard state == .off else { return }
        state = .waiting
        resetAutoLatency()
        startMonitoring()
        poll()
    }

    /// 許可されていないことを知らせるアラート
    private func showPermissionAlert() {
        teardown(discardRenderer: true, reason: "録音の許可なし")
        stopMonitoring()
        state = .off
        setStatus("停止中：システムオーディオ録音が許可されていません")

        NSApplication.shared.activate()   // メニューバーアプリなので、アラートを前面に出す
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "システムオーディオ録音が許可されていません"
        alert.informativeText = "「システム設定」を開き、「画面収録とシステムオーディオ録音」で 3D Ambient を許可したあとアプリを再起動してください。"
        alert.addButton(withTitle: "システム設定を開く")
        alert.addButton(withTitle: "閉じる")
        if alert.runModal() == .alertFirstButtonReturn {
            openPrivacySettings()
        }
    }

    func stop() {
        teardown(discardRenderer: true, reason: "停止")
        stopMonitoring()
        state = .off
        setStatus("停止中")
        setLatencyText("—")
    }

    func recenter() {
        tracker.recenter()
    }

    func resetToDefaults() {
        let autoStart = settings.autoStartOnLaunch
        settings = .defaults
        settings.autoStartOnLaunch = autoStart   // 起動設定は残す
    }

    /// ログイン時に自動で起動する（macOS の「ログイン項目」に登録）
    func setLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            setStatus("ログイン項目の設定に失敗しました：\(error.localizedDescription)")
        }
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    // MARK: 監視

    private func startMonitoring() {
        let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.poll() }
        }
        RunLoop.main.add(timer, forMode: .common)   // メニューを開いている間も動かす
        pollTimer = timer

        // 既定の出力デバイスが変わったら（AirPods が iPhone に移った等）通知を受ける
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.outputDeviceChanged(reason: "既定の出力デバイスの変更通知") }
        }
        AudioObjectAddPropertyListenerBlock(AudioObjectID.system, &outputAddress, DispatchQueue.main, block)
        outputListener = block
    }

    private func stopMonitoring() {
        pollTimer?.invalidate()
        pollTimer = nil
        if let block = outputListener {
            AudioObjectRemovePropertyListenerBlock(AudioObjectID.system, &outputAddress, DispatchQueue.main, block)
        }
        outputListener = nil
    }

    /// 出力デバイスや AVAudioEngine の構成が変わった。
    /// 音はすぐ止めるが、通知は短時間に何度も来ることがあるので、作り直しは少し待ってから（restartHoldSeconds）。
    /// 構成が変わったエンジンは使い回さずに捨てる。
    private func outputDeviceChanged(reason: String) {
        controllerLog.info("\(reason, privacy: .public)（状態: \(self.state.label, privacy: .public)、取っておいたエンジン: \(self.spareRenderer == nil ? "なし" : "あり→破棄", privacy: .public)）")
        // 取っておいたエンジンは、待機中でも出力が変わった時点で使えなくなる
        spareRenderer = nil
        spareRendererDevice = .unknown
        guard state == .active || state == .idle else { return }
        teardown(discardRenderer: true, reason: reason)
        state = .waiting
        restartHoldUntil = Date().addingTimeInterval(Self.restartHoldSeconds)
        poll()
    }

    /// 0.25 秒ごとに状態を見直す。
    /// Core Audio への問い合わせはバックグラウンドで行い、結果をメインスレッドで判定する
    private func poll() {
        guard state != .off, !probeInFlight else { return }
        probeInFlight = true
        let airPodsOnly = settings.airPodsOnly
        probeQueue.async { [weak self] in
            let outputOK = !airPodsOnly || ChromeAudioTap.defaultOutputIsAirPods()
            let chromeOutputting = ChromeAudioTap.isChromeOutputting()
            let outputName = outputOK ? "" : ChromeAudioTap.defaultOutputName()
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.probeInFlight = false
                self.evaluate(outputOK: outputOK, chromeOutputting: chromeOutputting, outputName: outputName)
            }
        }
    }

    private func evaluate(outputOK: Bool, chromeOutputting: Bool, outputName: String) {
        guard state != .off else { return }

        switch state {
        case .off:
            return

        case .waiting:
            setLatencyText("—")
            if !outputOK {
                let name = outputName
                setStatus("待機中：現在の出力先：\(name.isEmpty ? "不明" : name)")
            } else if !chromeOutputting {
                setStatus("待機中：Chromeで動画や音声を再生すると開始します")
            } else if let hold = restartHoldUntil, Date() < hold {
                // 出力デバイスが変わった直後。通知が落ち着くまで待つ
            } else {
                restartHoldUntil = nil
                activate()
            }

        case .active, .idle:
            if !outputOK {
                teardown(reason: "出力先がAirPods以外になった"); state = .waiting; poll(); return
            }

            guard let renderer else { return }

            // Chrome が音声出力を止め、かつ実際に無音が 2 秒続いたら、タップごと片付ける
            let silentNow = renderer.feeder.secondsSinceSound > 2
            if chromeOutputting || !silentNow {
                chromeSilentSince = nil
            } else if let since = chromeSilentSince {
                if Date().timeIntervalSince(since) > 2 { teardown(reason: "Chromeの音声が止まった"); state = .waiting; poll(); return }
            } else {
                chromeSilentSince = Date()
            }

            let elapsed = Date().timeIntervalSince(activatedAt)

            // タップだけの集約デバイスで音が届かない環境なら、出力デバイスをクロックに含めて作り直す
            if !usingOutputClock, elapsed > 1.5, renderer.feeder.framesWritten == 0 {
                tapOnlyDoesNotWork = true
                teardown(reason: "タップの音が届かないので作り直し")
                activate()
                return
            }

            // 作り直しても音のデータが一切届かない → 取り込めていないので止めて知らせる
            if usingOutputClock, elapsed > 1.5, renderer.feeder.framesWritten == 0 {
                showPermissionAlert()
                return
            }

            let silent = renderer.feeder.secondsSinceSound
            if state == .active, settings.autoPause, silent > settings.idleSeconds {
                pauseOutput()
            } else if state == .idle, silent < 0.3 || !settings.autoPause {
                resumeOutput()
            }

            if state == .active {
                adjustLatency(renderer)
            }
        }
    }

    // MARK: 遅延の自動調整
    //  音切れ（アンダーラン）が起きたら遅延を 5ms 増やし、10 秒間音切れがなければ 2ms 減らす。
    //  Chrome は AirPods 自体の遅延に合わせて映像を遅らせているので、
    //  このアプリが「追加」する遅延を小さく保てば映像とのズレも小さくなる。

    private func resetAutoLatency() {
        autoTargetMs = 25
        stableTicks = 0
        applyLatencyTarget()
    }

    private func applyLatencyTarget() {
        guard let renderer else { return }
        if settings.autoLatency {
            renderer.feeder.setLatency(targetMs: autoTargetMs, maxMs: autoTargetMs + 25)
        } else {
            renderer.feeder.setLatency(targetMs: settings.targetLatencyMs, maxMs: settings.maxLatencyMs)
        }
    }

    private func adjustLatency(_ renderer: SpatialRenderer) {
        let underruns = renderer.feeder.takeUnderruns()
        if settings.autoLatency {
            if underruns > 0 {
                autoTargetMs = min(autoTargetMs + 5, 120)
                stableTicks = 0
                applyLatencyTarget()
            } else {
                stableTicks += 1
                if stableTicks >= 40 {   // 10 秒
                    stableTicks = 0
                    if autoTargetMs > 8 {
                        autoTargetMs = max(autoTargetMs - 2, 8)
                        applyLatencyTarget()
                    }
                }
            }
        }

        // 表示は 1 秒ごと
        latencyTextTicks += 1
        if latencyTextTicks >= 4 {
            latencyTextTicks = 0
            let buffered = renderer.feeder.bufferedMs
            let processing = renderer.feeder.processingMs
            let mode = settings.autoLatency ? "自動（目標 \(Int(autoTargetMs))ms）" : "手動"
            setLatencyText("追加遅延 約\(Int(buffered + processing))ms（バッファ \(Int(buffered)) ＋ 処理 \(Int(processing))）・\(mode)")
        }
    }

    // MARK: 起動・休止・片付け

    private func activate() {
        do {
            let processes = try ChromeAudioTap.chromeProcessObjects()
            guard !processes.isEmpty else { return }

            let tap = ChromeAudioTap()
            usingOutputClock = tapOnlyDoesNotWork
            let format = try tap.prepare(processes: processes, useOutputClock: usingOutputClock)

            // 出力デバイスとサンプルレートが同じなら、止めておいたものを使い回す
            let device = ChromeAudioTap.defaultOutputDevice()
            let renderer: SpatialRenderer
            if let spare = spareRenderer, spare.feeder.sampleRate == format.mSampleRate, spareRendererDevice == device {
                spare.feeder.resetForReuse()
                renderer = spare
            } else {
                renderer = SpatialRenderer(sampleRate: format.mSampleRate)
            }
            spareRenderer = nil
            spareRendererDevice = .unknown
            activationCount += 1
            controllerLog.info("開始 \(self.activationCount, privacy: .public) 回目（SpatialRenderer 生存数 \(SpatialRenderer.liveCount, privacy: .public)）")
            renderer.apply(settings)
            try renderer.start()

            let feeder = renderer.feeder
            let interleaved = (format.mFormatFlags & kAudioFormatFlagIsNonInterleaved) == 0
            let channels = Int(format.mChannelsPerFrame)
            try tap.start { abl in
                feeder.write(abl, interleaved: interleaved, channels: channels)
            }

            // 出力構成が変わって AVAudioEngine が止まったときも待機に戻す
            engineObserver = NotificationCenter.default.addObserver(
                forName: .AVAudioEngineConfigurationChange, object: renderer.engine, queue: .main
            ) { [weak self] _ in
                Task { @MainActor in self?.outputDeviceChanged(reason: "AVAudioEngineの構成変更通知") }
            }

            self.tap = tap
            self.renderer = renderer
            self.rendererDevice = device
            applyLatencyTarget()
            activatedAt = Date()
            chromeSilentSince = nil
            state = .active
            setStatus("動作中：空間化しています")
            applyHeadTracking()
        } catch {
            teardown(discardRenderer: true, reason: "開始エラー")
            stopMonitoring()
            state = .off
            setStatus(error.localizedDescription)
        }
    }

    /// 無音が続いたので AirPods への出力を止める（タップは音の再開を検知するため動かしたまま）
    private func pauseOutput() {
        tracker.stop()
        renderer?.stop()
        state = .idle
        setStatus("休止中：無音のため出力を止めています")
    }

    private func resumeOutput() {
        guard let renderer else { return }
        renderer.feeder.flush()
        do {
            try renderer.start()
            state = .active
            setStatus("動作中")
            applyHeadTracking()
        } catch {
            teardown(discardRenderer: true, reason: "再開エラー")
            state = .waiting
        }
    }

    /// モーションの許可ダイアログを出し、拒否されたら「ヘッドトラッキングを使う」をオフに戻す
    private func requestMotionPermission() {
        HeadTracker.requestPermission { granted in
            Task { @MainActor [weak self] in
                guard let self else { return }
                if granted {
                    self.applyHeadTracking()
                } else {
                    self.settings.headTracking = false
                }
            }
        }
    }

    /// 「モーションとフィットネス」が許可されていないことを知らせるアラート
    private func showMotionPermissionAlert() {
        NSApplication.shared.activate()   // メニューバーアプリなので、アラートを前面に出す
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "モーションとフィットネスが許可されていません"
        alert.informativeText = "「システム設定」を開き、「モーションとフィットネス」で 3D Ambient を許可したあとアプリを再起動してください。"
        alert.addButton(withTitle: "システム設定を開く")
        alert.addButton(withTitle: "閉じる")
        if alert.runModal() == .alertFirstButtonReturn {
            let candidates = [
                "x-apple.systempreferences:com.apple.preference.security?Privacy_Motion",
                "x-apple.systempreferences:com.apple.preference.security?Privacy"
            ]
            for string in candidates {
                if let url = URL(string: string), NSWorkspace.shared.open(url) { return }
            }
        }
    }

    /// プライバシー設定（画面収録とシステムオーディオ録音）を開く
    func openPrivacySettings() {
        let candidates = [
            "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture",
            "x-apple.systempreferences:com.apple.preference.security?Privacy"
        ]
        for string in candidates {
            if let url = URL(string: string), NSWorkspace.shared.open(url) { return }
        }
    }

    /// タップとエンジンを止める。
    /// discardRenderer = false：エンジン（SpatialRenderer）は止めて取っておき、次の開始で使い回す
    /// discardRenderer = true ：取っておいたものも含めて捨てる（停止・エラー・出力構成の変更時）
    private func teardown(discardRenderer: Bool = false, reason: String) {
        if tap != nil || renderer != nil || (discardRenderer && spareRenderer != nil) {
            controllerLog.info("片付け：\(reason, privacy: .public)（エンジンは\(discardRenderer ? "破棄" : "取っておく", privacy: .public)）")
        }
        tracker.stop()
        if let engineObserver { NotificationCenter.default.removeObserver(engineObserver) }
        engineObserver = nil
        tap?.stop()
        renderer?.stop()
        if discardRenderer {
            spareRenderer = nil
            spareRendererDevice = .unknown
        } else if let renderer {
            spareRenderer = renderer
            spareRendererDevice = rendererDevice
        }
        tap = nil
        renderer = nil
        rendererDevice = .unknown
        chromeSilentSince = nil
    }

    private func applyTrackerSettings() {
        tracker.autoRecenter = settings.autoRecenter
        tracker.autoRecenterDelay = settings.autoRecenterDelay
        tracker.autoRecenterDuration = settings.autoRecenterDuration
    }

    private func applyHeadTracking() {
        guard state == .active else { return }
        if settings.headTracking {
            if tracker.isAvailable {
                tracker.start()
            }
        } else {
            tracker.stop()
            renderer?.setListener(yaw: 0, pitch: 0, roll: 0)
        }
    }
}
