//  CenterExtractor.swift
//  高精度センター抽出（短時間フーリエ変換による周波数ごとの判定）。
//
//  周波数ごとに L と R を比べ、「左右でほぼ同じ（＝中央に定位している）」成分だけをセンターへ移す。
//  単純な (L+R)/2 と違い、左右に振った楽器や広がった残響はセンターに混ざりにくい。
//
//    類似度 ψ = 2·Re(L·R*) / (|L|² + |R|²)    … L と R が完全に同じとき 1、無関係・逆相で 0 以下
//    マスク m = max(0, ψ)^鋭さ × 抽出量          … 時間方向に軽く平滑化してチリチリ音を抑える
//    C = m·(L+R)/2,  L' = L − C,  R' = R − C
//
//  FFT 1024点・50%オーバーラップ（√Hann 窓で完全再構成）。遅延は hop（512サンプル≒10.7ms@48kHz）。

import Foundation
import Accelerate

final class CenterExtractor {
    let fftSize: Int
    let hop: Int
    /// 入力から出力までの遅延（サンプル）
    var latency: Int { fftSize - hop }

    var amount: Float = 0.5
    var sharpness: Float = 3

    private let half: Int
    private let log2n: vDSP_Length
    private let setup: FFTSetup
    private let window: UnsafeMutablePointer<Float>

    // 入力 FIFO / 出力 FIFO / 重ね合わせ用
    private let inL, inR: UnsafeMutablePointer<Float>
    private let outC, outL, outR: UnsafeMutablePointer<Float>
    private let accC, accL, accR: UnsafeMutablePointer<Float>
    private var rover: Int

    // 作業用
    private let frame: UnsafeMutablePointer<Float>
    private let reL, imL, reR, imR, reC, imC: UnsafeMutablePointer<Float>
    private let prevMask: UnsafeMutablePointer<Float>

    init(fftSize: Int = 1024) {
        self.fftSize = fftSize
        hop = fftSize / 2
        half = fftSize / 2
        log2n = vDSP_Length(log2(Double(fftSize)))
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!

        func buffer(_ n: Int) -> UnsafeMutablePointer<Float> {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: n)
            p.initialize(repeating: 0, count: n)
            return p
        }

        window = buffer(fftSize)
        for i in 0..<fftSize {   // 周期的 Hann の平方根（分析＋合成で Hann になり、50%重ねで和が 1）
            window[i] = sqrt(0.5 * (1 - cos(2 * .pi * Float(i) / Float(fftSize))))
        }

        inL = buffer(fftSize); inR = buffer(fftSize)
        outC = buffer(hop); outL = buffer(hop); outR = buffer(hop)
        accC = buffer(fftSize * 2); accL = buffer(fftSize * 2); accR = buffer(fftSize * 2)
        frame = buffer(fftSize)
        reL = buffer(half); imL = buffer(half)
        reR = buffer(half); imR = buffer(half)
        reC = buffer(half); imC = buffer(half)
        prevMask = buffer(half + 1)
        rover = fftSize - hop
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
        [window, inL, inR, outC, outL, outR, accC, accL, accR,
         frame, reL, imL, reR, imR, reC, imC, prevMask].forEach { $0.deallocate() }
    }

    /// 内部状態を消す（方式を切り替えたとき用。レンダースレッドで呼んでよい）
    func reset() {
        inL.update(repeating: 0, count: fftSize); inR.update(repeating: 0, count: fftSize)
        outC.update(repeating: 0, count: hop); outL.update(repeating: 0, count: hop); outR.update(repeating: 0, count: hop)
        accC.update(repeating: 0, count: fftSize * 2)
        accL.update(repeating: 0, count: fftSize * 2)
        accR.update(repeating: 0, count: fftSize * 2)
        prevMask.update(repeating: 0, count: half + 1)
        rover = latency
    }

    /// 1サンプルずつ処理する。出力は latency サンプル遅れる
    @inline(__always)
    func process(l: Float, r: Float, center: inout Float, left: inout Float, right: inout Float) {
        inL[rover] = l
        inR[rover] = r
        let o = rover - latency
        center = outC[o]
        left = outL[o]
        right = outR[o]
        rover += 1
        if rover >= fftSize {
            rover = latency
            processFrame()
        }
    }

    // MARK: - フレーム処理

    private func processFrame() {
        let n = vDSP_Length(fftSize)

        // 1) 窓をかけて FFT
        vDSP_vmul(inL, 1, window, 1, frame, 1, n)
        forward(frame, re: reL, im: imL)
        vDSP_vmul(inR, 1, window, 1, frame, 1, n)
        forward(frame, re: reR, im: imR)

        // 2) 周波数ごとにセンター成分を求める
        //    index 0 は vDSP の詰め方で re[0]=直流、im[0]=ナイキスト（どちらも実数）
        let mDC = mask(reL[0], 0, reR[0], 0, bin: 0)
        let mNy = mask(imL[0], 0, imR[0], 0, bin: half)
        reC[0] = mDC * 0.5 * (reL[0] + reR[0])
        imC[0] = mNy * 0.5 * (imL[0] + imR[0])
        for k in 1..<half {
            let m = mask(reL[k], imL[k], reR[k], imR[k], bin: k)
            reC[k] = m * 0.5 * (reL[k] + reR[k])
            imC[k] = m * 0.5 * (imL[k] + imR[k])
        }
        for k in 0..<half {
            reL[k] -= reC[k]; imL[k] -= imC[k]
            reR[k] -= reC[k]; imR[k] -= imC[k]
        }

        // 3) 逆 FFT して窓をかけ、重ね合わせ
        inverseAccumulate(re: reC, im: imC, into: accC)
        inverseAccumulate(re: reL, im: imL, into: accL)
        inverseAccumulate(re: reR, im: imR, into: accR)

        // 4) 完成した hop 分を出力 FIFO へ、重ね合わせバッファを hop 分ずらす
        shift(accC, out: outC)
        shift(accL, out: outL)
        shift(accR, out: outR)

        // 5) 入力 FIFO を hop 分ずらす（重なりがあるので memmove）
        let bytes = latency * MemoryLayout<Float>.size
        memmove(inL, inL + hop, bytes)
        memmove(inR, inR + hop, bytes)
    }

    @inline(__always)
    private func shift(_ acc: UnsafeMutablePointer<Float>, out: UnsafeMutablePointer<Float>) {
        out.update(from: acc, count: hop)
        memmove(acc, acc + hop, fftSize * MemoryLayout<Float>.size)
        (acc + fftSize).update(repeating: 0, count: fftSize)
    }

    @inline(__always)
    private func mask(_ lr: Float, _ li: Float, _ rr: Float, _ ri: Float, bin: Int) -> Float {
        let cross = lr * rr + li * ri
        let energy = lr * lr + li * li + rr * rr + ri * ri
        let psi: Float = energy > 1e-12 ? max(0, 2 * cross / energy) : 0
        let target = powf(psi, sharpness) * amount
        let m = 0.6 * prevMask[bin] + 0.4 * target
        prevMask[bin] = m
        return m
    }

    private func forward(_ input: UnsafeMutablePointer<Float>, re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>) {
        var split = DSPSplitComplex(realp: re, imagp: im)
        input.withMemoryRebound(to: DSPComplex.self, capacity: half) { complex in
            vDSP_ctoz(complex, 2, &split, 1, vDSP_Length(half))
        }
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
    }

    private func inverseAccumulate(re: UnsafeMutablePointer<Float>, im: UnsafeMutablePointer<Float>, into acc: UnsafeMutablePointer<Float>) {
        var split = DSPSplitComplex(realp: re, imagp: im)
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_INVERSE))
        frame.withMemoryRebound(to: DSPComplex.self, capacity: half) { complex in
            vDSP_ztoc(&split, 1, complex, 2, vDSP_Length(half))
        }
        // 順変換＋逆変換で 2N 倍になるので戻し、合成窓をかけて足し込む
        var scale = 1 / Float(2 * fftSize)
        vDSP_vsmul(frame, 1, &scale, frame, 1, vDSP_Length(fftSize))
        vDSP_vma(frame, 1, window, 1, acc, 1, acc, 1, vDSP_Length(fftSize))
    }
}
