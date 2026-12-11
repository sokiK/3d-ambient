//  HeadTracker.swift
//  CMHeadphoneMotionManager（macOS 14+）で AirPods の頭の向きを取得する。
//  「正面リセット」した時点の向きを基準に、相対角度（度）を返す。
//
//  自動の正面補正：
//    頭の向きが一定範囲（stableRange）に収まったまま autoRecenterDelay 秒続いたら、
//    その方向へ autoRecenterDuration 秒かけてゆっくり正面を合わせる（左右の向きのみ）。
//    センサーの少しずつのズレ（ドリフト）や、座る向きを変えたときに自然に追従する。

import Foundation
import CoreMotion

final class HeadTracker {
    // CMHeadphoneMotionManager は、作ったり止めたりするだけでも「モーションとフィットネス」の
    // 許可ダイアログが出ることがある。ヘッドトラッキングを実際に始めるまで作らない（lazy）
    private lazy var manager = CMHeadphoneMotionManager()
    private var isRunning = false
    private var reference: CMAttitude?

    /// (yaw, pitch, roll) 度。メインスレッドで呼ばれる
    var onUpdate: ((Float, Float, Float) -> Void)?

    var isAvailable: Bool { manager.isDeviceMotionAvailable }

    /// 「モーションとフィットネス」の許可が拒否（または制限）されているか
    static var isPermissionDenied: Bool {
        let status = CMHeadphoneMotionManager.authorizationStatus()
        return status == .denied || status == .restricted
    }

    /// 「モーションとフィットネス」の許可をまだ聞かれていないか
    static var isPermissionNotDetermined: Bool {
        CMHeadphoneMotionManager.authorizationStatus() == .notDetermined
    }

    // 許可ダイアログを出すための一時的な読み取り
    nonisolated(unsafe) private static var probe: CMHeadphoneMotionManager?
    nonisolated(unsafe) private static var probeTimer: Timer?

    /// まだ聞かれていなければ、今すぐ macOS の許可ダイアログを出す。
    /// （このための専用 API はないため、センサーの読み取りを一時的に始めてダイアログを出させる）
    /// 結果が決まったら completion(true / false) をメインスレッドで呼ぶ。2 分たっても決まらなければ呼ばない。
    static func requestPermission(_ completion: @escaping (Bool) -> Void) {
        switch CMHeadphoneMotionManager.authorizationStatus() {
        case .authorized:
            completion(true); return
        case .denied, .restricted:
            completion(false); return
        default:
            break
        }
        guard probe == nil else { return }   // すでに問い合わせ中

        let manager = CMHeadphoneMotionManager()
        probe = manager
        manager.startDeviceMotionUpdates(to: .main) { _, _ in }

        let startedAt = Date()
        let timer = Timer(timeInterval: 0.5, repeats: true) { timer in
            let status = CMHeadphoneMotionManager.authorizationStatus()
            let timedOut = Date().timeIntervalSince(startedAt) > 120
            guard status != .notDetermined || timedOut else { return }
            timer.invalidate()
            probeTimer = nil
            probe?.stopDeviceMotionUpdates()
            probe = nil
            if !timedOut { completion(status == .authorized) }
        }
        RunLoop.main.add(timer, forMode: .common)
        probeTimer = timer
    }

    // 自動の正面補正
    var autoRecenter = true
    var autoRecenterDelay: Double = 6
    var autoRecenterDuration: Double = 4
    var stableRange: Float = 12

    private var yawCenter: Float = 0
    private var anchorYaw: Float = 0
    private var stableSince: Date?
    private var lastUpdate: Date?

    /// 許可ダイアログはここでは出さない（許可を求めるのはスイッチをオンにしたときの requestPermission だけ）。
    /// まだ許可されていなければ何もしない。
    func start() {
        guard CMHeadphoneMotionManager.authorizationStatus() == .authorized,
              manager.isDeviceMotionAvailable else { return }
        resetState()
        isRunning = true
        manager.startDeviceMotionUpdates(to: .main) { [weak self] motion, _ in
            guard let self, let motion else { return }
            self.handle(motion)
        }
    }

    /// 今向いている方向を「正面」にする
    func recenter() {
        resetState()
    }

    /// 動かしていなければセンサーには触れない（触れるだけで許可ダイアログが出ることがあるため）
    func stop() {
        if isRunning {
            manager.stopDeviceMotionUpdates()
            isRunning = false
        }
        resetState()
    }

    private func resetState() {
        reference = nil
        yawCenter = 0
        anchorYaw = 0
        stableSince = nil
        lastUpdate = nil
    }

    private func handle(_ motion: CMDeviceMotion) {
        guard let attitude = motion.attitude.copy() as? CMAttitude else { return }
        if reference == nil {
            reference = attitude.copy() as? CMAttitude
        }
        if let reference {
            attitude.multiply(byInverseOf: reference)
        }

        let deg = Float(180.0 / Double.pi)
        let yaw = Float(attitude.yaw) * deg
        let pitch = Float(attitude.pitch) * deg
        let roll = Float(attitude.roll) * deg

        let now = Date()
        let dt = Float(lastUpdate.map { now.timeIntervalSince($0) } ?? 0)
        lastUpdate = now

        if autoRecenter {
            if stableSince == nil || abs(Self.wrap(yaw - anchorYaw)) > stableRange {
                // 大きく向きが変わった → ここから「同じ方向を見ている時間」を数え直す
                anchorYaw = yaw
                stableSince = now
            } else if let since = stableSince, now.timeIntervalSince(since) > autoRecenterDelay {
                // しばらく同じ方向 → 正面をゆっくりその方向へ
                let k = min(1, dt / Float(max(autoRecenterDuration, 0.1)))
                yawCenter = Self.wrap(yawCenter + Self.wrap(yaw - yawCenter) * k)
            }
        }

        onUpdate?(Self.wrap(yaw - yawCenter), pitch, roll)
    }

    /// 角度を -180〜180 に収める
    static func wrap(_ angle: Float) -> Float {
        var a = angle.truncatingRemainder(dividingBy: 360)
        if a > 180 { a -= 360 }
        if a < -180 { a += 360 }
        return a
    }
}
