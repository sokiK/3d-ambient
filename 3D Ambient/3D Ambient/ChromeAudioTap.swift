//  ChromeAudioTap.swift
//  Core Audio Process Tap（macOS 14.2+）で Google Chrome の出力音声を横取りする。
//  タップ中は Chrome 本来の出力はミュートされ（mutedWhenTapped）、停止すると元に戻る。

import Foundation
import CoreAudio
import AudioToolbox

enum TapError: LocalizedError {
    case noChromeProcess
    case badFormat
    case osStatus(String, OSStatus)

    var errorDescription: String? {
        switch self {
        case .noChromeProcess:
            return "Chromeの音声プロセスが見つかりません。Chromeで一度動画を再生してから開始してください。"
        case .badFormat:
            return "タップの音声フォーマットを取得できませんでした。"
        case .osStatus(let what, let status):
            return "\(what)に失敗しました（OSStatus \(status)）"
        }
    }
}

@inline(__always)
func check(_ status: OSStatus, _ what: String) throws {
    guard status == noErr else { throw TapError.osStatus(what, status) }
}

// MARK: - Core Audio プロパティ読み出しヘルパー

extension AudioObjectID {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    static let unknown = AudioObjectID(kAudioObjectUnknown)

    private func address(_ selector: AudioObjectPropertySelector) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector,
                                   mScope: kAudioObjectPropertyScopeGlobal,
                                   mElement: kAudioObjectPropertyElementMain)
    }

    /// 固定長（POD）のプロパティを読む
    func read<T>(_ selector: AudioObjectPropertySelector, initial: T) throws -> T {
        var addr = address(selector)
        var size = UInt32(MemoryLayout<T>.size)
        var value = initial
        try check(AudioObjectGetPropertyData(self, &addr, 0, nil, &size, &value), "プロパティ取得(\(selector))")
        return value
    }

    /// AudioObjectID の配列プロパティを読む
    func readObjectList(_ selector: AudioObjectPropertySelector) throws -> [AudioObjectID] {
        var addr = address(selector)
        var size: UInt32 = 0
        try check(AudioObjectGetPropertyDataSize(self, &addr, 0, nil, &size), "リストサイズ取得")
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        guard count > 0 else { return [] }
        var list = [AudioObjectID](repeating: .unknown, count: count)
        try check(AudioObjectGetPropertyData(self, &addr, 0, nil, &size, &list), "リスト取得")
        return list
    }

    /// CFString のプロパティを読む（Core Audio は retain 済みで返す）
    func readString(_ selector: AudioObjectPropertySelector) throws -> String {
        var addr = address(selector)
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var cf: Unmanaged<CFString>? = nil
        try check(AudioObjectGetPropertyData(self, &addr, 0, nil, &size, &cf), "文字列取得")
        return (cf?.takeRetainedValue() as String?) ?? ""
    }
}

// MARK: - Chrome タップ本体

final class ChromeAudioTap {
    private var tapID: AudioObjectID = .unknown
    private var aggregateID: AudioObjectID = .unknown
    private var ioProcID: AudioDeviceIOProcID?
    private let queue = DispatchQueue(label: "3DAmbient.tap.io", qos: .userInteractive)

    private(set) var streamFormat = AudioStreamBasicDescription()

    /// Chrome（本体＋Helper）の音声プロセスオブジェクトを列挙
    /// 実際に音を出しているのは "Google Chrome Helper"（com.google.Chrome.helper）
    /// Core Audio は Mac 全体で共有されているため、ほかのユーザー（ユーザー切り替えで
    /// 裏でログイン中の人など）の Chrome も見えてしまう。自分のユーザーの Chrome だけを対象にする。
    static func chromeProcessObjects() throws -> [AudioObjectID] {
        let all = try AudioObjectID.system.readObjectList(kAudioHardwarePropertyProcessObjectList)
        let myUID = getuid()
        return all.filter { obj in
            let bundleID = (try? obj.readString(kAudioProcessPropertyBundleID)) ?? ""
            guard bundleID.hasPrefix("com.google.Chrome") else { return false }
            guard let pid: pid_t = try? obj.read(kAudioProcessPropertyPID, initial: pid_t(0)), pid > 0 else { return false }
            return ownerUID(of: pid) == myUID
        }
    }

    /// プロセスの持ち主（ユーザー ID）。調べられなければ nil
    static func ownerUID(of pid: pid_t) -> uid_t? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info.kp_eproc.e_ucred.cr_uid
    }

    /// Chrome の音声プロセスの状況（件数と、そのうち音声 I/O 中の件数）
    /// readable = false のときは「出力中か」のプロパティ自体が読めなかった
    static func chromeActivity() -> (count: Int, running: Int, readable: Bool) {
        guard let objects = try? chromeProcessObjects() else { return (0, 0, false) }
        var running = 0
        var readable = false
        for obj in objects {
            let out: UInt32? = try? obj.read(kAudioProcessPropertyIsRunningOutput, initial: UInt32(0))
            let any: UInt32? = try? obj.read(kAudioProcessPropertyIsRunning, initial: UInt32(0))
            if out != nil || any != nil { readable = true }
            if (out ?? 0) != 0 || (any ?? 0) != 0 { running += 1 }
        }
        return (objects.count, running, readable)
    }

    /// Chrome が音声を出していそうか。状態が読めない場合は「出している」とみなし、無音検知に任せる
    static func isChromeOutputting() -> Bool {
        let a = chromeActivity()
        guard a.count > 0 else { return false }
        return a.running > 0 || !a.readable
    }

    /// 既定の出力デバイス
    static func defaultOutputDevice() -> AudioDeviceID {
        (try? AudioObjectID.system.read(kAudioHardwarePropertyDefaultOutputDevice, initial: AudioDeviceID.unknown)) ?? .unknown
    }

    /// 既定の出力デバイスの名前
    static func defaultOutputName() -> String {
        let id = defaultOutputDevice()
        guard id != .unknown else { return "" }
        return (try? id.readString(kAudioObjectPropertyName)) ?? ""
    }

    /// 既定の出力が AirPods / Beats（または Bluetooth ヘッドホン）か
    /// 名前を変えている場合に備えて、Bluetooth 接続かどうかでも判定する
    static func defaultOutputIsAirPods() -> Bool {
        let name = defaultOutputName()
        if name.localizedCaseInsensitiveContains("AirPods") || name.localizedCaseInsensitiveContains("Beats") {
            return true
        }
        let id = defaultOutputDevice()
        guard id != .unknown else { return false }
        let transport: UInt32 = (try? id.read(kAudioDevicePropertyTransportType, initial: UInt32(0))) ?? 0
        return transport == kAudioDeviceTransportTypeBluetooth || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    /// タップと集約デバイスを作り、音声フォーマットを返す
    /// useOutputClock = false：タップだけの集約デバイス（AirPods を掴まないので自動切り替えに優しい）
    /// useOutputClock = true ：既定の出力デバイスをクロック元に含める（false で音が来ない環境向けの予備）
    func prepare(processes: [AudioObjectID], useOutputClock: Bool) throws -> AudioStreamBasicDescription {
        // 1) プロセスタップ（Chrome の音をステレオにミックスダウンして取得）
        //    ※ もしここで型エラーが出たら processes.map { NSNumber(value: $0) } を渡す
        let desc = CATapDescription(stereoMixdownOfProcesses: processes)
        desc.uuid = UUID()
        desc.name = "3D Ambient Tap"
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped   // タップ中は Chrome 本来の音を消す

        try check(AudioHardwareCreateProcessTap(desc, &tapID), "プロセスタップ作成")

        streamFormat = try tapID.read(kAudioTapPropertyFormat, initial: AudioStreamBasicDescription())
        guard streamFormat.mSampleRate > 0, streamFormat.mChannelsPerFrame > 0 else { throw TapError.badFormat }

        // 2) タップを読むための非公開の集約デバイス
        var aggregate: [String: Any] = [
            kAudioAggregateDeviceNameKey: "3D Ambient Aggregate",
            kAudioAggregateDeviceUIDKey: UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[
                kAudioSubTapDriftCompensationKey: true,
                kAudioSubTapUIDKey: desc.uuid.uuidString
            ]]
        ]
        if useOutputClock {
            let outputID: AudioDeviceID = try AudioObjectID.system.read(kAudioHardwarePropertyDefaultOutputDevice,
                                                                        initial: .unknown)
            let outputUID = try outputID.readString(kAudioDevicePropertyDeviceUID)
            aggregate[kAudioAggregateDeviceMainSubDeviceKey] = outputUID
            aggregate[kAudioAggregateDeviceSubDeviceListKey] = [[kAudioSubDeviceUIDKey: outputUID]]
        }
        try check(AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID), "集約デバイス作成")
        return streamFormat
    }

    /// 取り込み開始。handler はオーディオスレッドで呼ばれる
    func start(handler: @escaping @Sendable (UnsafePointer<AudioBufferList>) -> Void) throws {
        try check(AudioDeviceCreateIOProcIDWithBlock(&ioProcID, aggregateID, queue) { @Sendable _, inputData, _, _, _ in
            handler(inputData)
        }, "IOProc作成")
        // 初回はここで「システムオーディオ録音」の許可ダイアログが出る
        try check(AudioDeviceStart(aggregateID, ioProcID), "取り込み開始")
    }

    func stop() {
        if aggregateID != .unknown {
            AudioDeviceStop(aggregateID, ioProcID)
            if let ioProcID { AudioDeviceDestroyIOProcID(aggregateID, ioProcID) }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != .unknown {
            AudioHardwareDestroyProcessTap(tapID)
        }
        ioProcID = nil
        aggregateID = .unknown
        tapID = .unknown
    }

    deinit { stop() }
}
