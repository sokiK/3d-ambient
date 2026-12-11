//  AudioCapturePermission.swift
//  「システムオーディオ録音」の許可の状態を調べる・許可を求める。
//
//  macOS には、この許可の状態を調べる公開 API がないため、
//  macOS 内部の TCC（プライバシー許可を管理する仕組み）の関数を実行時に呼び出している。
//  （Apple のサンプルを元にした AudioCap などでも使われている方法。
//    Mac App Store では使えないが、GitHub などでの直接配布なら問題ない。
//    将来の macOS で使えなくなった場合は .unavailable を返し、従来どおり開始する）

import Foundation

enum AudioCapturePermission {
    enum Status {
        case authorized      // 許可されている
        case denied          // 拒否されている
        case notDetermined   // まだ聞かれていない
        case unavailable     // 状態を調べられない（この場合は開始させる）
    }

    private typealias PreflightFunc = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias RequestFunc = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void

    private static let service = "kTCCServiceAudioCapture" as CFString
    nonisolated(unsafe) private static let handle: UnsafeMutableRawPointer? =
        dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)

    /// 現在の許可の状態
    static func status() -> Status {
        guard let handle, let symbol = dlsym(handle, "TCCAccessPreflight") else { return .unavailable }
        let preflight = unsafeBitCast(symbol, to: PreflightFunc.self)
        switch preflight(service, nil) {
        case 0: return .authorized
        case 1: return .denied
        default: return .notDetermined
        }
    }

    /// 許可のダイアログを出す（まだ聞かれていないとき用）。結果はメインスレッドで返す
    static func request(_ completion: @escaping (Bool) -> Void) {
        guard let handle, let symbol = dlsym(handle, "TCCAccessRequest") else {
            completion(true)   // 調べられない場合は開始させる
            return
        }
        let request = unsafeBitCast(symbol, to: RequestFunc.self)
        request(service, nil) { granted in
            DispatchQueue.main.async { completion(granted) }
        }
    }
}
