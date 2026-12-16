// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import AudioToolbox
import AVFAudio
import CrateEngine
import Foundation

/// State shared between crate's capture worker and AudioBridge's serial queue.
private final class CaptureGate: @unchecked Sendable {
    struct State {
        var lastPull = DispatchTime(uptimeNanoseconds: 0)
        var wakeAfter = DispatchTime.now()
        var wakePending = false
        var running = false
    }

    private let lock = NSLock()
    private var state = State()

    func update<T>(_ body: (inout State) -> T) -> T {
        lock.withLock { body(&state) }
    }

    var lastPull: DispatchTime { update { $0.lastPull } }
}

/// The VM's stereo PCM, played on the current iOS route, and the iPad's
/// microphone, captured for the guest's capture stream while it records.
/// Audio Queue and AVAudioEngine convert from and to the card's fixed 48 kHz.
///
/// All session, Audio Queue and AVAudioEngine work runs on `playback`, never
/// on a vCPU or audio render thread. Only the bounded playback inbox and
/// capture ring cross from crate's worker.
final class AudioBridge: NSObject, @unchecked Sendable {
    private let playback = DispatchQueue(label: "com.amendez.crate.audio", qos: .userInitiated)
    private let returned = DispatchQueue(label: "com.amendez.crate.audio-return", qos: .userInitiated)
    private let inbox = AudioInbox()
    private let capture = MicrophoneCapture()
    private let gate = CaptureGate()
    private var output: AudioQueueRef?
    private var generation = 0
    private var active = false
    private var categoryRecords = false
    private var route: OutputRoute?
    private var captureRoute: InputRoute?
    private var interrupted = false
    private var retryAfter = DispatchTime.now()
    private var idle: DispatchSourceTimer?
    private var captureRunning = false
    private var captureIdle: DispatchSourceTimer?
    private var captureRetryAfter = DispatchTime.now()
    private var capturePermissionRequested = false
    private var captureDeniedLogged = false

    override init() {
        super.init()
        let center = NotificationCenter.default
        center.addObserver(self, selector: #selector(interruption), name: AVAudioSession.interruptionNotification, object: nil)
        center.addObserver(self, selector: #selector(routeChanged), name: AVAudioSession.routeChangeNotification, object: nil)
        center.addObserver(self, selector: #selector(reset), name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
    }

    deinit {
        idle?.cancel()
        captureIdle?.cancel()
        if let output { AudioQueueDispose(output, true) }
    }

    /// The runner owns this bridge until after crate_machine_free.
    var callbacks: crate_audio_callbacks {
        crate_audio_callbacks(
            size: MemoryLayout<crate_audio_callbacks>.size,
            context: Unmanaged.passUnretained(self).toOpaque(),
            output: { context, samples, frames in
                guard let context, let samples, frames > 0 else { return }
                let bridge = Unmanaged<AudioBridge>.fromOpaque(context).takeUnretainedValue()
                if bridge.inbox.push(samples, frames: frames) {
                    // One wake per idle-to-audible transition. Allow Linux to
                    // fill the initial three buffers even on a fast route.
                    bridge.playback.asyncAfter(deadline: .now() + .milliseconds(30)) { [weak bridge] in
                        bridge?.startIfNeeded()
                    }
                }
            },
            input: { context, samples, frames in
                guard let context, let samples, frames > 0 else { return }
                let bridge = Unmanaged<AudioBridge>.fromOpaque(context).takeUnretainedValue()
                bridge.pullCapture(samples, frames: Int(frames))
            })
    }

    /// Called after crate_machine_free has joined the sound worker.
    func detach() {
        playback.async {
            self.close()
            self.stopCapture()
            self.interrupted = false
            self.retryAfter = .now()
            self.captureRetryAfter = .now()
            self.gate.update { state in
                state.wakeAfter = .now()
                state.wakePending = false
                state.running = false
            }
        }
    }

    // MARK: - Session

    /// Activates the session with the playback or record category. Changing
    /// category can change the route; routeChanged closes or restarts the
    /// affected stream when it does.
    private func ensureSession(record: Bool) throws {
        let wantRecord = record || captureRunning
        let session = AVAudioSession.sharedInstance()
        if active && categoryRecords == wantRecord { return }
        if wantRecord {
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.defaultToSpeaker, .allowBluetoothHFP, .mixWithOthers])
        } else {
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        }
        try session.setActive(true)
        active = true
        categoryRecords = wantRecord
    }

    /// Leaves the session active while either stream still needs it.
    private func closeSessionIfIdle() {
        guard output == nil, !captureRunning, active else { return }
        active = false
        categoryRecords = false
        let session = AVAudioSession.sharedInstance()
        // The pairing overlay owns the session in moviePlayback mode.
        if session.mode == .default {
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
        }
    }

    // MARK: - Playback queue

    private func startIfNeeded() {
        guard !interrupted, inbox.hasAudio else {
            if interrupted { inbox.clear() }
            return
        }
        guard output == nil else { return }
        guard DispatchTime.now() >= retryAfter else { inbox.clear(); return }
        do {
            try ensureSession(record: captureRunning)
        } catch {
            return failed(error.localizedDescription)
        }
        let session = AVAudioSession.sharedInstance()
        var format = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
            mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0)
        let current = generation
        var made: AudioQueueRef?
        // Disposal is synchronous. Deliver callbacks on a different queue so
        // disposal never waits on playback itself. A returned buffer belongs
        // to its original queue only, even if its address is recycled.
        let status = AudioQueueNewOutputWithDispatchQueue(&made, &format, 0, returned) {
            [weak self] _, buffer in
            let returned = ReturnedBuffer(buffer: buffer)
            self?.playback.async { [weak self] in
                guard let self, self.generation == current, let output = self.output else { return }
                _ = self.fill(returned.buffer, on: output)
            }
        }
        guard status == noErr, let made else { return failed("create: \(status)") }
        output = made
        // Three 10 ms buffers. A short final block is padded with silence.
        for _ in 0..<3 {
            var buffer: AudioQueueBufferRef?
            let result = AudioQueueAllocateBuffer(made, 480 * 4, &buffer)
            guard result == noErr, let buffer else { return failed("allocate: \(result)") }
            guard fill(buffer, on: made) else { return }
        }
        let result = AudioQueueStart(made, nil)
        guard result == noErr else { return failed("start: \(result)") }
        let timer = DispatchSource.makeTimerSource(queue: playback)
        timer.schedule(deadline: .now() + 1, repeating: 0.5)
        timer.setEventHandler { [weak self] in
            guard let self, self.generation == current, self.inbox.isIdle else { return }
            self.close()
        }
        idle = timer
        timer.activate()
        route = OutputRoute(session)
        let ports = session.currentRoute.outputs.map { $0.portType.rawValue }.joined(separator: ", ")
        AppLog.write("audio: 48 kHz stereo on \(ports)")
    }

    private struct ReturnedBuffer: @unchecked Sendable {
        let buffer: AudioQueueBufferRef
    }

    private func fill(_ buffer: AudioQueueBufferRef, on queue: AudioQueueRef) -> Bool {
        let size = buffer.pointee.mAudioDataBytesCapacity
        inbox.read(into: buffer.pointee.mAudioData, bytes: Int(size))
        buffer.pointee.mAudioDataByteSize = size
        let result = AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
        if result != noErr { failed("enqueue: \(result)") }
        return result == noErr
    }

    private func failed(_ message: String) {
        AppLog.write("audio: playback unavailable (\(message))")
        retryAfter = .now() + 2
        close()
    }

    private func close(waitForSilence: Bool = false) {
        generation &+= 1
        idle?.cancel()
        idle = nil
        inbox.clear(waitForSilence: waitForSilence)
        if let output { AudioQueueDispose(output, true) }
        output = nil
        route = nil
        closeSessionIfIdle()
    }

    // MARK: - Microphone capture

    /// Runs on crate's sound worker. Copy captured audio into the guest's
    /// period and wake AudioBridge when capture should be checked or started.
    private func pullCapture(_ samples: UnsafeMutablePointer<Int16>, frames: Int) {
        capture.read(into: samples, frames: frames)
        let now = DispatchTime.now()
        let schedule = gate.update { state -> Bool in
            state.lastPull = now
            guard !state.running, !state.wakePending, now >= state.wakeAfter else { return false }
            state.wakePending = true
            return true
        }
        if schedule {
            playback.async { [weak self] in self?.checkCapture() }
        }
    }

    /// Decides whether the guest recording should start the microphone. The
    /// guest's capture stream runs only while an application records, so the
    /// microphone (and its orange indicator) is open only then.
    private func checkCapture() {
        let now = DispatchTime.now()
        let lastPull = gate.update { state -> DispatchTime in
            state.wakePending = false
            state.wakeAfter = now + .milliseconds(300)
            return state.lastPull
        }
        guard now < lastPull + .milliseconds(1500) else { return }
        guard !interrupted, !captureRunning else { return }
        guard DispatchTime.now() >= captureRetryAfter else { return }
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            startCapture()
        case .denied:
            if !captureDeniedLogged {
                captureDeniedLogged = true
                AppLog.write("audio: microphone access is off; allow it for crate in Settings > Privacy & Security > Microphone")
            }
            captureRetryAfter = .now() + 60
            gate.update { $0.wakeAfter = captureRetryAfter }
        case .undetermined:
            captureRetryAfter = .now() + 2
            guard !capturePermissionRequested else { return }
            capturePermissionRequested = true
            AVAudioApplication.requestRecordPermission { [weak self] granted in
                self?.playback.async {
                    guard let self else { return }
                    self.capturePermissionRequested = false
                    self.captureRetryAfter = .now()
                    if granted {
                        self.captureDeniedLogged = false
                        self.gate.update { $0.wakeAfter = .now() }
                        let lastPull = self.gate.lastPull
                        if DispatchTime.now() < lastPull + .milliseconds(1500) {
                            self.startCapture()
                        }
                    } else {
                        self.captureDeniedLogged = true
                        AppLog.write("audio: microphone access was denied; allow it for crate in Settings > Privacy & Security > Microphone")
                        self.captureRetryAfter = .now() + 60
                        self.gate.update { $0.wakeAfter = self.captureRetryAfter }
                    }
                }
            }
        @unknown default:
            break
        }
    }

    private func startCapture() {
        guard !captureRunning, !interrupted else { return }
        do {
            try ensureSession(record: true)
        } catch {
            captureRetryAfter = .now() + 2
            gate.update { $0.wakeAfter = captureRetryAfter }
            AppLog.write("audio: microphone unavailable (\(error.localizedDescription))")
            return
        }
        do {
            try capture.start()
        } catch {
            captureRetryAfter = .now() + 2
            gate.update { $0.wakeAfter = captureRetryAfter }
            AppLog.write("audio: microphone unavailable (\(error.localizedDescription))")
            closeSessionIfIdle()
            return
        }
        captureRunning = true
        captureRoute = InputRoute(.sharedInstance())
        gate.update { $0.running = true }
        let timer = DispatchSource.makeTimerSource(queue: playback)
        timer.schedule(deadline: .now() + 0.5, repeating: 0.5)
        timer.setEventHandler { [weak self] in self?.checkCaptureIdle() }
        captureIdle = timer
        timer.activate()
        AppLog.write("audio: microphone capture at 48 kHz stereo")
    }

    private func checkCaptureIdle() {
        guard captureRunning else { return }
        if DispatchTime.now() >= gate.lastPull + .milliseconds(1200) {
            stopCapture()
        }
    }

    private func stopCapture() {
        captureIdle?.cancel()
        captureIdle = nil
        let wasRunning = captureRunning
        captureRunning = false
        captureRoute = nil
        gate.update { state in
            state.running = false
            state.wakeAfter = .now()
        }
        if wasRunning { capture.stop() }
        closeSessionIfIdle()
    }

    /// After a route change, open the microphone again on the new input.
    private func restartCapture() {
        guard captureRunning else { return }
        captureIdle?.cancel()
        captureIdle = nil
        capture.stop()
        captureRunning = false
        captureRoute = nil
        gate.update { $0.running = false }
        startCapture()
    }

    // MARK: - Route and interruptions

    private struct OutputRoute: Equatable {
        let outputs: [String]
        let rate: Double

        init(_ session: AVAudioSession) {
            outputs = session.currentRoute.outputs.map(\.uid)
            rate = session.sampleRate
        }
    }

    private struct InputRoute: Equatable {
        let inputs: [String]
        let rate: Double

        init(_ session: AVAudioSession) {
            inputs = session.currentRoute.inputs.map(\.uid)
            rate = session.sampleRate
        }
    }

    @objc private func interruption(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: raw) else { return }
        let options = AVAudioSession.InterruptionOptions(rawValue:
            note.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0)
        playback.async {
            let involved = self.active || self.interrupted || self.captureRunning || self.output != nil
            guard involved else { return }
            if type == .began {
                self.interrupted = true
                self.active = false
                self.categoryRecords = false
                self.close()
                self.stopCapture()
            } else {
                self.interrupted = false
                self.active = false
                self.categoryRecords = false
                self.retryAfter = .now()
                self.captureRetryAfter = .now()
                self.gate.update { state in
                    state.wakeAfter = .now()
                    state.wakePending = false
                    state.running = false
                }
                self.close(waitForSilence: !options.contains(.shouldResume))
            }
        }
    }

    @objc private func routeChanged(_ note: Notification) {
        guard let raw = note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: raw) else { return }
        let previous = note.userInfo?[AVAudioSessionRouteChangePreviousRouteKey] as? AVAudioSessionRouteDescription
        let privatePorts: [AVAudioSession.Port] = [.headphones, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP]
        let unplugged = reason == .oldDeviceUnavailable &&
            previous?.outputs.contains(where: { privatePorts.contains($0.portType) }) == true
        playback.async {
            self.retryAfter = .now()
            let session = AVAudioSession.sharedInstance()
            let outputRoute = OutputRoute(session)
            let inputRoute = InputRoute(session)
            // Session activation can itself post route notifications. Keep
            // playing if the output and its sample rate did not change.
            if let route = self.route, route != outputRoute {
                self.close(waitForSilence: unplugged)
            }
            // A new input route or format needs a fresh AVAudioEngine tap.
            if self.captureRunning, let captureRoute = self.captureRoute, captureRoute != inputRoute {
                self.restartCapture()
            }
        }
    }

    @objc private func reset() {
        playback.async {
            self.interrupted = false
            self.active = false
            self.categoryRecords = false
            self.retryAfter = .now()
            self.captureRetryAfter = .now()
            self.capturePermissionRequested = false
            self.stopCapture()
            self.close()
            self.gate.update { state in
                state.wakeAfter = .now()
                state.wakePending = false
                state.running = false
            }
        }
    }
}
