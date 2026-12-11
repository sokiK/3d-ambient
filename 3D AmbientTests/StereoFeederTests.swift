//  StereoFeederTests.swift
//  リングバッファ（タップ → レンダー）の受け渡し

import CoreAudio
import Testing
@testable import _D_Ambient

struct StereoFeederTests {
    private let sampleRate = 48_000.0

    /// センター抽出なし・サラウンドなしで、L/R がそのまま前L/前R に出る状態にする
    private func makeFeeder() -> StereoFeeder {
        let feeder = StereoFeeder(sampleRate: sampleRate)
        feeder.spectralCenter = false
        feeder.centerAmount = 0
        return feeder
    }

    /// インターリーブのステレオ（L R L R …）を書き込む
    private func write(_ feeder: StereoFeeder, left: [Float], right: [Float]) {
        var samples: [Float] = []
        for i in 0..<left.count { samples += [left[i], right[i]] }
        samples.withUnsafeMutableBufferPointer { buffer in
            var abl = AudioBufferList(
                mNumberBuffers: 1,
                mBuffers: AudioBuffer(mNumberChannels: 2,
                                      mDataByteSize: UInt32(buffer.count * MemoryLayout<Float>.size),
                                      mData: UnsafeMutableRawPointer(buffer.baseAddress)))
            feeder.write(&abl, interleaved: true, channels: 2)
        }
    }

    private func render(_ feeder: StereoFeeder, channel: Int, frames: Int) -> [Float] {
        var out = [Float](repeating: .nan, count: frames)
        out.withUnsafeMutableBufferPointer { feeder.render(channel: channel, frames: frames, into: $0.baseAddress!) }
        return out
    }

    @Test func 書き込んだ音が前L_前Rにそのまま出る() {
        let feeder = makeFeeder()
        let n = 256
        let left = (0..<n).map { Float($0) / Float(n) }
        let right = left.map { -$0 }
        write(feeder, left: left, right: right)

        #expect(feeder.framesWritten == n)
        #expect(render(feeder, channel: 0, frames: n) == left)
        #expect(render(feeder, channel: 1, frames: n) == right)
        #expect(feeder.takeUnderruns() == 0)
    }

    @Test func 音が足りなければ無音で埋めて音切れを数える() {
        let feeder = makeFeeder()
        let out = render(feeder, channel: 0, frames: 256)

        #expect(out.allSatisfy { $0 == 0 })
        #expect(feeder.takeUnderruns() > 0)
        #expect(feeder.takeUnderruns() == 0)   // 取り出すとリセットされる
    }

    @Test func 無音の時間を数える() {
        let feeder = makeFeeder()
        let n = 4800   // 0.1 秒
        write(feeder, left: [Float](repeating: 0.5, count: n), right: [Float](repeating: 0.5, count: n))
        #expect(feeder.secondsSinceSound == 0)

        write(feeder, left: [Float](repeating: 0, count: n), right: [Float](repeating: 0, count: n))
        #expect(abs(feeder.secondsSinceSound - 0.1) < 1e-9)
    }

    @Test func 溜まりすぎたら目標の遅延まで詰める() {
        let feeder = makeFeeder()
        feeder.setLatency(targetMs: 20, maxMs: 50)
        let n = Int(sampleRate * 0.06)   // 60ms 分（上限 50ms を超える）
        write(feeder, left: [Float](repeating: 0.1, count: n), right: [Float](repeating: 0.1, count: n))

        #expect(abs(feeder.bufferedMs - 20) < 0.1)
    }
}
