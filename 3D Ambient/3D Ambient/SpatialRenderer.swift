//  SpatialRenderer.swift
//  音の経路
//
//    前L・前R・センター・後L・後R ─▶ AVAudioEnvironmentNode（HRTF で立体化）─▶ イコライザー ─▶ リミッター ─▶ 出力（AirPods）

import Foundation
import AVFoundation
import AudioToolbox
import os

private let rendererLog = Logger(subsystem: "jp.portal-21.3da", category: "renderer")

final class SpatialRenderer {
    let engine = AVAudioEngine()
    let environment = AVAudioEnvironmentNode()
    let equalizer = AVAudioUnitEQ(numberOfBands: 5)
    /// 最終段のピークリミッター。音量やイコライザーを上げすぎても急な大音量にならないようにする
    let limiter = AVAudioUnitEffect(audioComponentDescription: AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: kAudioUnitSubType_PeakLimiter,
        componentManufacturer: kAudioUnitManufacturer_Apple,
        componentFlags: 0,
        componentFlagsMask: 0))
    let feeder: StereoFeeder
    private var speakers: [AVAudioSourceNode] = []   // index は StereoFeeder のチャンネル順

    /// 今生きている SpatialRenderer の数（メインスレッドからのみ触る）。
    /// 正しく解放されていれば、動作中でも 1 以下のまま増えない。
    nonisolated(unsafe) private(set) static var liveCount = 0

    init(sampleRate: Double) {
        feeder = StereoFeeder(sampleRate: sampleRate)
        SpatialRenderer.liveCount += 1
        rendererLog.info("SpatialRenderer 作成（生存数 \(SpatialRenderer.liveCount, privacy: .public)）")
        engine.attach(environment)
        engine.attach(equalizer)
        engine.attach(limiter)

        guard let mono = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1) else {
            fatalError("mono format")
        }

        for channel in 0..<StereoFeeder.channelCount {
            let feeder = self.feeder
            // @Sendable にしてメインアクター隔離を引き継がせない（オーディオスレッドで実行されるため）
            let node = AVAudioSourceNode(format: mono) { @Sendable _, _, frameCount, abl -> OSStatus in
                let buffers = UnsafeMutableAudioBufferListPointer(abl)
                if let out = buffers[0].mData?.assumingMemoryBound(to: Float.self) {
                    feeder.render(channel: channel, frames: Int(frameCount), into: out)
                }
                return noErr
            }
            engine.attach(node)
            engine.connect(node, to: environment, format: mono)    // 3D 定位にはモノラル入力が必要
            speakers.append(node)
        }

        engine.connect(environment, to: equalizer, format: nil)
        engine.connect(equalizer, to: limiter, format: nil)
        engine.connect(limiter, to: engine.mainMixerNode, format: nil)

        environment.listenerPosition = AVAudio3DPoint(x: 0, y: 0, z: 0)
        environment.distanceAttenuationParameters.maximumDistance = 100

        // イコライザーの帯域（ゲインは apply で設定）
        let bands: [(AVAudioUnitEQFilterType, Float)] = [
            (.lowShelf, 120), (.parametric, 400), (.parametric, 1500), (.parametric, 4000), (.highShelf, 10000)
        ]
        for (i, band) in bands.enumerated() {
            let b = equalizer.bands[i]
            b.filterType = band.0
            b.frequency = band.1
            b.bandwidth = 1.0
            b.gain = 0
            b.bypass = true
        }
    }

    deinit {
        engine.stop()
        SpatialRenderer.liveCount -= 1
        rendererLog.info("SpatialRenderer 解放（生存数 \(SpatialRenderer.liveCount, privacy: .public)）")
    }

    func start() throws {
        engine.prepare()
        try engine.start()
    }

    func stop() {
        engine.stop()
    }

    /// 設定をまとめて反映する。old を渡すと変わった部分だけ反映する
    func apply(_ s: SpatialSettings, old: SpatialSettings? = nil) {
        // 配置（固定）：前方 ±30°、センター 0°、後方 ±110°、距離 1.5m
        let d: Float = 1.5
        place(0, angle: -30, distance: d)     // 前L
        place(1, angle:  30, distance: d)     // 前R
        place(2, angle: 0, distance: d)       // センター
        place(3, angle: -110, distance: d)    // 後L
        place(4, angle:  110, distance: d)    // 後R
        environment.distanceAttenuationParameters.referenceDistance = max(d * 2, 1)

        // 音量
        speakers[0].volume = Float(s.frontLevel)
        speakers[1].volume = Float(s.frontLevel)
        speakers[2].volume = s.centerEnabled ? Float(s.centerLevel) : 0
        speakers[3].volume = s.surroundEnabled ? Float(s.surroundLevel) : 0
        speakers[4].volume = s.surroundEnabled ? Float(s.surroundLevel) : 0

        // 5ch 展開
        feeder.centerAmount = s.centerEnabled ? Float(s.centerAmount) : 0
        feeder.spectralCenter = s.centerMode == .spectral
        feeder.centerSharpness = Float(s.centerSharpness)
        feeder.setSurround(delayMs: s.surroundDelayMs, cutoffHz: s.surroundCutoffHz)
        if !s.autoLatency {   // 自動調整中はコントローラ側が決める
            feeder.setLatency(targetMs: s.targetLatencyMs, maxMs: s.maxLatencyMs)
        }

        // 立体化方式（変わったときだけ。切り替え時に一瞬音が途切れることがある）
        if old == nil || old?.quality != s.quality {
            for node in speakers { node.renderingAlgorithm = s.quality.avAlgorithm }
        }

        // 部屋の響き
        if old == nil || old?.room != s.room {
            environment.reverbParameters.loadFactoryReverbPreset(s.room.avPreset)
        }
        environment.reverbParameters.enable = s.roomEnabled
        environment.reverbParameters.level = Float(s.reverbLevel)
        for node in speakers { node.reverbBlend = Float(s.reverbBlend) }

        // イコライザー
        //  基本の音づくり（voicing）は常にかける。設定画面の値は、その上に足す「ユーザーの調整分」
        //  （スライダーが ±0 のときに voicing の音になる。「イコライザーを使う」がオフなら調整分だけ外れる）
        let userGains = [s.eqLow, s.eqLowMid, s.eqMid, s.eqHighMid, s.eqHigh]
        for (i, g) in userGains.enumerated() {
            equalizer.bands[i].gain = Self.voicingBandGains[i] + (s.eqEnabled ? Float(g) : 0)
            equalizer.bands[i].bypass = false
        }
        equalizer.globalGain = Self.voicingOutputGain + Float(s.outputGain)
    }

    /// 基本の音づくり（dB）：低音 120Hz・中低音 400Hz・中音 1.5kHz・中高音 4kHz・高音 10kHz
    static let voicingBandGains: [Float] = [3.0, 2.0, 1.5, 1.0, 2.0]
    /// 基本の音づくりの全体の音量（dB）
    static let voicingOutputGain: Float = 0.5

    /// angle = 正面からの角度（度、右が正）。リスナーは原点で -Z 方向を向く
    private func place(_ index: Int, angle: Float, distance: Float) {
        let a = angle * .pi / 180
        speakers[index].position = AVAudio3DPoint(x: distance * sin(a), y: 0, z: -distance * cos(a))
    }

    /// 頭の向き（度）。ヘッドトラッキングから呼ぶ
    func setListener(yaw: Float, pitch: Float, roll: Float) {
        environment.listenerAngularOrientation = AVAudio3DAngularOrientation(yaw: yaw, pitch: pitch, roll: roll)
    }
}
