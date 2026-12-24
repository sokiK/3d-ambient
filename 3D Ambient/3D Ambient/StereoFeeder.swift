//  StereoFeeder.swift
//  タップ（書き込み側スレッド）→ AVAudioEngine（レンダースレッド）へ音を渡すリングバッファ。
//  ステレオ（L/R）を 5ch に展開する。
//
//    0:前L  1:前R  2:センター  3:後L  4:後R
//
//  処理の流れ（1サンプルごと）
//    L/R ─ センター抽出（シンプル or 高精度）→ センター / 前L / 前R
//    後方 = (前L − 前R)/2 を遅延＋高音カット（後Rは逆相）
//
//  処理済みの音はチャンネル別のリングに貯め、各チャンネルが自分の読み出し位置から読む。
//  （呼ばれる順番やフレーム数がチャンネルごとに違っても、サンプル位置が揃う）

import Foundation
import CoreAudio
import os

// MARK: - フィーダー

final class StereoFeeder: @unchecked Sendable {
    static let channelCount = 5

    let sampleRate: Double

    // MARK: 調整値（UI から変更。レンダー側は pull ごとに読む）
    var centerAmount: Float = 0.5
    var spectralCenter = true {
        didSet { if spectralCenter != oldValue { resetPending = true } }
    }
    var centerSharpness: Float = 3

    private var surroundDelayFrames = 720
    private var lowpassCoef: Float = 0.6

    // MARK: リングバッファ（生の L/R）
    private let capacity: Int
    private let ringL: UnsafeMutablePointer<Float>
    private let ringR: UnsafeMutablePointer<Float>
    private var writePos = 0
    private var readPos = 0
    private let lock = OSAllocatedUnfairLock()
    private var maxLatencyFrames: Int
    private var targetLatencyFrames: Int
    private var lastSoundPos = 0
    private let silenceThreshold: Float = 0.0001   // 約 -80dB 未満を無音とみなす
    private var underruns = 0

    // MARK: DSP
    private let extractor = CenterExtractor(fftSize: 1024)
    private var resetPending = false

    private let delayCapacity: Int
    private let delayLine: UnsafeMutablePointer<Float>
    private var delayWrite = 0
    private var lowpassState: Float = 0

    // MARK: 出力リング（チャンネルごとに読み出し位置を持つ）
    //  AVAudioEnvironmentNode がチャンネルごとに別の順番・フレーム数で読むことがあるため、
    //  処理済みの音をチャンネル別のリングに貯め、各チャンネルが自分の位置から読む。
    private let blockSize = 256
    private let outCapacity = 16384
    private var outRings: [UnsafeMutablePointer<Float>]
    private var readIndex: [Int] = Array(repeating: 0, count: StereoFeeder.channelCount)
    private var produced = 0

    // 1ブロック分の作業領域
    private var stages: [UnsafeMutablePointer<Float>]
    private let rawL: UnsafeMutablePointer<Float>
    private let rawR: UnsafeMutablePointer<Float>

    init(sampleRate: Double) {
        self.sampleRate = sampleRate

        func buffer(_ n: Int) -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n)
            p.initialize(repeating: 0, count: n)
            return p
        }

        capacity = max(Int(sampleRate), 16384)
        ringL = buffer(capacity); ringR = buffer(capacity)
        delayCapacity = Int(sampleRate * 0.06) + 1
        delayLine = buffer(delayCapacity)
        stages = (0..<StereoFeeder.channelCount).map { _ in buffer(256) }
        outRings = (0..<StereoFeeder.channelCount).map { _ in buffer(16384) }
        rawL = buffer(256); rawR = buffer(256)

        maxLatencyFrames = Int(sampleRate * 0.12)
        targetLatencyFrames = Int(sampleRate * 0.03)

        setSurround(delayMs: 15, cutoffHz: 7000)
    }

    deinit {
        ringL.deallocate(); ringR.deallocate()
        delayLine.deallocate()
        stages.forEach { $0.deallocate() }
        outRings.forEach { $0.deallocate() }
        rawL.deallocate(); rawR.deallocate()
    }

    // MARK: 調整

    func setSurround(delayMs: Double, cutoffHz: Double) {
        surroundDelayFrames = min(max(0, Int(sampleRate * delayMs / 1000)), delayCapacity - 1)
        lowpassCoef = Float(1 - exp(-2 * Double.pi * cutoffHz / sampleRate))
    }

    func setLatency(targetMs: Double, maxMs: Double) {
        let target = Int(sampleRate * targetMs / 1000)
        let maxF = max(Int(sampleRate * maxMs / 1000), target + 256)
        lock.withLockUnchecked {
            targetLatencyFrames = target
            maxLatencyFrames = maxF
        }
    }

    // MARK: 状態（メインスレッドから参照）

    /// 何秒間無音が続いているか
    var secondsSinceSound: Double {
        lock.withLockUnchecked { Double(writePos - lastSoundPos) / sampleRate }
    }

    /// 開始してから一度でも音（無音でないサンプル）を受け取ったか
    var hasReceivedSound: Bool {
        lock.withLockUnchecked { lastSoundPos > 0 }
    }

    /// タップから受け取った累計フレーム数（0 のままなら音が届いていない）
    var framesWritten: Int {
        lock.withLockUnchecked { writePos }
    }

    /// 今バッファに溜まっている音の長さ（ms）
    var bufferedMs: Double {
        lock.withLockUnchecked { Double(writePos - readPos) / sampleRate * 1000 }
    }

    /// 処理による遅延（ms）。高精度センター抽出の分
    var processingMs: Double {
        spectralCenter ? Double(extractor.latency) / sampleRate * 1000 : 0
    }

    /// 前回呼んでからの音切れ（アンダーラン）回数を返してリセット
    func takeUnderruns() -> Int {
        lock.withLockUnchecked {
            let u = underruns
            underruns = 0
            return u
        }
    }

    /// 使い回す前に状態をすべて初期化する（エンジンとタップが止まっているときに呼ぶこと）
    func resetForReuse() {
        lock.withLockUnchecked {
            writePos = 0
            readPos = 0
            lastSoundPos = 0
            underruns = 0
        }
        produced = 0
        for ch in 0..<StereoFeeder.channelCount {
            readIndex[ch] = 0
            outRings[ch].update(repeating: 0, count: outCapacity)
        }
        delayLine.update(repeating: 0, count: delayCapacity)
        delayWrite = 0
        lowpassState = 0
        resetPending = true   // センター抽出の内部状態も次のブロックで消す
    }

    /// 休止から再開するとき、溜まった古い音を捨てる
    func flush() {
        lock.withLockUnchecked {
            readPos = max(readPos, writePos - targetLatencyFrames)
        }
    }

    // MARK: 書き込み（タップの IOProc スレッド）

    func write(_ abl: UnsafePointer<AudioBufferList>, interleaved: Bool, channels: Int) {
        let buffers = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: abl))
        guard buffers.count > 0, let d0 = buffers[0].mData?.assumingMemoryBound(to: Float.self) else { return }

        let left: UnsafePointer<Float>
        let right: UnsafePointer<Float>
        let stride: Int
        let frames: Int

        if interleaved {
            stride = max(channels, 1)
            frames = Int(buffers[0].mDataByteSize) / (MemoryLayout<Float>.size * stride)
            left = UnsafePointer(d0)
            right = UnsafePointer(channels > 1 ? d0 + 1 : d0)
        } else {
            stride = 1
            frames = Int(buffers[0].mDataByteSize) / MemoryLayout<Float>.size
            left = UnsafePointer(d0)
            if buffers.count > 1, let d1 = buffers[1].mData?.assumingMemoryBound(to: Float.self) {
                right = UnsafePointer(d1)
            } else {
                right = UnsafePointer(d0)
            }
        }
        guard frames > 0, frames < capacity else { return }

        var peak: Float = 0
        lock.withLockUnchecked {
            for i in 0..<frames {
                let idx = (writePos + i) % capacity
                let l = left[i * stride], r = right[i * stride]
                ringL[idx] = l
                ringR[idx] = r
                peak = max(peak, abs(l), abs(r))
            }
            writePos += frames
            if peak > silenceThreshold { lastSoundPos = writePos }
            if writePos - readPos > maxLatencyFrames {
                readPos = writePos - targetLatencyFrames
            }
        }
    }

    // MARK: 読み出し（AVAudioEngine のレンダースレッド。全チャンネル同じスレッドから呼ばれる）

    func render(channel: Int, frames: Int, into out: UnsafeMutablePointer<Float>) {
        guard frames > 0 else { return }
        let n = min(frames, outCapacity / 2)

        // このチャンネルの分が足りなければ、全チャンネル分をまとめて作る
        while produced - readIndex[channel] < n {
            generateBlock()
        }

        let idx = readIndex[channel] % outCapacity
        let ring = outRings[channel]
        let first = min(n, outCapacity - idx)
        out.update(from: ring + idx, count: first)
        if first < n {
            (out + first).update(from: ring, count: n - first)
        }
        readIndex[channel] += n
        if frames > n { (out + n).update(repeating: 0, count: frames - n) }
    }

    /// 1ブロック（256フレーム）処理して全チャンネルのリングに追加
    private func generateBlock() {
        pull(blockSize)
        let pos = produced % outCapacity   // outCapacity は blockSize の倍数なので折り返しをまたがない
        for ch in 0..<StereoFeeder.channelCount {
            (outRings[ch] + pos).update(from: stages[ch], count: blockSize)
        }
        produced += blockSize

        // 読まれていないチャンネルが周回遅れにならないよう追いつかせる
        for ch in 0..<StereoFeeder.channelCount where produced - readIndex[ch] > outCapacity - blockSize {
            readIndex[ch] = produced - blockSize
        }
    }

    private func pull(_ n: Int) {
        // 1) 生の L/R を取り出す
        lock.withLockUnchecked {
            let available = writePos - readPos
            let m = max(0, min(available, n))
            for i in 0..<m {
                let idx = (readPos + i) % capacity
                rawL[i] = ringL[idx]
                rawR[i] = ringR[idx]
            }
            readPos += m
            if m < n {
                underruns += 1
                (rawL + m).update(repeating: 0, count: n - m)
                (rawR + m).update(repeating: 0, count: n - m)
            }
        }

        // 2) 調整値をこのブロック分だけ確定
        if resetPending {
            extractor.reset()
            resetPending = false
        }
        let spectral = spectralCenter
        let a = min(max(centerAmount, 0), 1)
        extractor.amount = a
        extractor.sharpness = max(centerSharpness, 0.5)
        let delay = surroundDelayFrames
        let k = lowpassCoef

        let fl = stages[0], fr = stages[1], c = stages[2], sl = stages[3], sr = stages[4]

        // 3) 1サンプルずつ 5ch に展開
        for i in 0..<n {
            let l = rawL[i], r = rawR[i]

            var cc: Float = 0, ll: Float = 0, rr: Float = 0
            if spectral {
                extractor.process(l: l, r: r, center: &cc, left: &ll, right: &rr)
            } else {
                cc = a * 0.5 * (l + r)
                ll = l - cc
                rr = r - cc
            }
            c[i] = cc
            fl[i] = ll
            fr[i] = rr

            // 後方：左右差の成分を遅らせて高音を削る
            let side = 0.5 * (ll - rr)
            delayLine[delayWrite] = side
            var readIdx = delayWrite - delay
            if readIdx < 0 { readIdx += delayCapacity }
            delayWrite += 1
            if delayWrite >= delayCapacity { delayWrite = 0 }

            lowpassState += k * (delayLine[readIdx] - lowpassState)
            sl[i] = lowpassState
            sr[i] = -lowpassState
        }
    }
}
