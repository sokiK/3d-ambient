//  UtilityTests.swift
//  バージョン比較・角度の折り返し・プロセスの持ち主

import AVFAudio
import CoreAudio
import Foundation
import Testing
@testable import _D_Ambient

struct UpdateCheckerTests {
    @Test(arguments: [
        ("0.2.0", "0.1.0", true),
        ("v0.1.1", "0.1.0", true),
        ("1.10", "1.9", true),
        ("1.0", "1.0.0", false),
        ("0.1.0", "0.1.0", false),
        ("0.0.9", "0.1.0", false),
        ("1.2.0-beta", "1.1.0", true),
    ])
    func バージョン比較(candidate: String, current: String, newer: Bool) {
        #expect(UpdateChecker.isNewer(candidate, than: current) == newer)
    }
}

struct HeadTrackerTests {
    @Test(arguments: [
        (Float(0), Float(0)),
        (190, -170),
        (-190, 170),
        (360, 0),
        (540, 180),
        (-45, -45),
    ])
    func 角度を折り返す(input: Float, expected: Float) {
        #expect(abs(HeadTracker.wrap(input) - expected) < 1e-4)
    }
}

struct EqualizerVoicingTests {
    private func gains(_ r: SpatialRenderer) -> [Float] { (0..<5).map { r.equalizer.bands[$0].gain } }

    @Test func 初期値では基本の音づくりがそのままかかる() {
        let r = SpatialRenderer(sampleRate: 48_000)
        r.apply(.defaults)
        #expect(gains(r) == SpatialRenderer.voicingBandGains)
        #expect(r.equalizer.globalGain == SpatialRenderer.voicingOutputGain)
        #expect((0..<5).allSatisfy { !r.equalizer.bands[$0].bypass })
    }

    @Test func オンなら調整分が基本に足される() {
        var s = SpatialSettings.defaults
        s.eqEnabled = true
        s.eqLow = 2
        s.eqHigh = -3
        s.outputGain = -1.5
        let r = SpatialRenderer(sampleRate: 48_000)
        r.apply(s)
        let v = SpatialRenderer.voicingBandGains
        #expect(gains(r) == [v[0] + 2, v[1], v[2], v[3], v[4] - 3])
        #expect(r.equalizer.globalGain == SpatialRenderer.voicingOutputGain - 1.5)
    }

    @Test func オフなら帯域の調整分だけ外れる() {
        var s = SpatialSettings.defaults
        s.eqEnabled = false
        s.eqLow = 6
        s.outputGain = 2
        let r = SpatialRenderer(sampleRate: 48_000)
        r.apply(s)
        #expect(gains(r) == SpatialRenderer.voicingBandGains)
        #expect(r.equalizer.globalGain == SpatialRenderer.voicingOutputGain + 2)   // 全体の音量はオフでも効く
    }
}

struct ProcessOwnerTests {
    @Test func 自分のプロセスの持ち主は自分() {
        #expect(ChromeAudioTap.ownerUID(of: getpid()) == getuid())
    }

    @Test func launchdの持ち主はroot() {
        #expect(ChromeAudioTap.ownerUID(of: 1) == 0)
    }

    @Test func 存在しないプロセスはnil() {
        #expect(ChromeAudioTap.ownerUID(of: 999_999) == nil)
    }

    @Test func 対象のChromeはすべて自分のユーザーのもの() throws {
        // ほかのユーザーが Chrome を起動していても、自分のユーザーの分だけが返る
        for obj in try ChromeAudioTap.chromeProcessObjects() {
            let pid: pid_t = try obj.read(kAudioProcessPropertyPID, initial: 0)
            #expect(ChromeAudioTap.ownerUID(of: pid) == getuid())
        }
    }
}
