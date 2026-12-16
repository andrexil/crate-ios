// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AVFAudio
import Foundation

/// Bounded stereo 48 kHz Int16 ring between the microphone tap and crate's
/// capture worker. Overflow drops the oldest audio; underrun gives silence.
final class AudioCaptureRing: @unchecked Sendable {
    private let lock = NSLock()
    /// Two seconds of stereo frames.
    private static let capacity = 48_000 * 2 * 2
    private var samples: [Int16] = []

    init() { samples.reserveCapacity(Self.capacity) }

    var bufferedFrames: Int { lock.withLock { samples.count / 2 } }

    func write(_ stereo: [Int16]) {
        guard !stereo.isEmpty else { return }
        lock.withLock {
            let excess = samples.count + stereo.count - Self.capacity
            if excess > 0 {
                samples.removeFirst(min(excess, samples.count))
            }
            samples.append(contentsOf: stereo)
        }
    }

    func read(into output: UnsafeMutablePointer<Int16>, frames: Int) {
        let wanted = max(0, frames) * 2
        guard wanted > 0 else { return }
        lock.withLock {
            let count = min(samples.count, wanted)
            if count > 0 {
                samples.withUnsafeBufferPointer { buffer in
                    _ = memcpy(output, buffer.baseAddress!, count * MemoryLayout<Int16>.stride)
                }
                samples.removeFirst(count)
            }
            if count < wanted {
                memset(output.advanced(by: count), 0, (wanted - count) * MemoryLayout<Int16>.stride)
            }
        }
    }

    func clear() {
        lock.withLock { samples.removeAll(keepingCapacity: true) }
    }
}

/// The iPad's microphone, resampled and downmixed to the sound card's
/// 48 kHz mono, duplicated to stereo S16. Only AudioBridge's serial queue
/// starts and stops it; the tap callback only converts and writes the ring.
final class MicrophoneCapture: @unchecked Sendable {
    enum Failure: Error, LocalizedError {
        case noInputFormat

        var errorDescription: String? {
            switch self {
            case .noInputFormat: "no microphone input format is available"
            }
        }
    }

    private let ring = AudioCaptureRing()
    private var engine: AVAudioEngine?
    private(set) var isRunning = false

    func start() throws {
        stop()
        let engine = AVAudioEngine()
        let input = engine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0,
              let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: format, to: target) else {
            throw Failure.noInputFormat
        }
        let ring = self.ring
        let ratio = 48_000 / format.sampleRate
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            Self.convert(buffer, with: converter, to: target, ratio: ratio, into: ring)
        }
        engine.prepare()
        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            throw error
        }
        self.engine = engine
        isRunning = true
    }

    func stop() {
        if let engine {
            engine.inputNode.removeTap(onBus: 0)
            engine.stop()
        }
        engine = nil
        isRunning = false
        ring.clear()
    }

    func read(into output: UnsafeMutablePointer<Int16>, frames: Int) {
        ring.read(into: output, frames: frames)
    }

    private static func convert(_ input: AVAudioPCMBuffer, with converter: AVAudioConverter,
                                to format: AVAudioFormat, ratio: Double,
                                into ring: AudioCaptureRing) {
        let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 64
        guard capacity > 0,
              let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
            return
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, inputStatus in
            if supplied {
                inputStatus.pointee = .noDataNow
                return nil
            }
            supplied = true
            inputStatus.pointee = .haveData
            return input
        }
        guard status != .error, output.frameLength > 0, let channel = output.floatChannelData?[0] else {
            return
        }
        let frames = Int(output.frameLength)
        var stereo = [Int16](repeating: 0, count: frames * 2)
        for frame in 0..<frames {
            let clamped = max(-1, min(1, channel[frame]))
            let sample = Int16((clamped * 32767).rounded())
            stereo[frame * 2] = sample
            stereo[frame * 2 + 1] = sample
        }
        ring.write(stereo)
    }
}
