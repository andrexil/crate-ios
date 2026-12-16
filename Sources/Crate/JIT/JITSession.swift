// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation
import Observation

/// Whether this launch of crate has JIT, and the code region it claimed.
///
/// JIT on iOS is a property of the process, not a setting: it is on when a
/// debugger has attached to crate, which sets `CS_DEBUGGED` and relaxes iOS's
/// rule against writing code and then running it. Only builds signed for
/// development can be attached to (`get-task-allow`), which is why crate can't
/// come from the App Store. The flag dies with the process, so every launch
/// starts without it until something attaches again.
///
/// Since iOS 26 attaching isn't enough: the pages code runs from must also be
/// authorized by the debugger. crate asks once per launch, for the size chosen
/// in Settings, by stopping on `brk #0x69` (the convention StikDebug's
/// legacy.js answers, as does the built-in enabler), and keeps that region
/// until it quits. A later VM gets the same region.
@MainActor @Observable
final class JITSession {
    enum State: Equatable {
        case checking
        case off(OffReason)
        case on(regionMB: Int)
        case failed(String)
    }

    enum OffReason: Equatable {
        /// Nothing has attached this launch. The usual case.
        case noDebugger
        /// Something attached and left without authorizing the code region:
        /// StikDebug with a script other than legacy.js does this.
        case debuggerLeft
        /// This build can never be attached to (no get-task-allow).
        case notEligible
    }

    private(set) var state = State.checking

    /// The region itself, for the engine, once claimed.
    private(set) var region: crate_code_region?
    let automaticMB: Int
    private(set) var budget: CodeRegion

    var isOn: Bool {
        if case .on = state { return true }
        return pretending
    }

    /// Why JIT isn't on, when there's more to say than "nothing attached".
    var problem: String? {
        if let enablerError { return enablerError }
        switch state {
        case .off(.debuggerLeft):
            return "A debugger turned JIT on but left without authorizing crate's code region. If it was StikDebug, choose the legacy.js script for crate in StikDebug."
        case .off(.notEligible):
            return "This copy of crate can't use JIT: it wasn't signed for development, so nothing can attach to it."
        case .failed(let message):
            return message
        case .checking, .on, .off(.noDebugger):
            return nil
        }
    }

    /// What the last attempt to turn JIT on said went wrong, if it did.
    var enablerError: String?
    var isTurningOn = false
    /// What the built-in helper said stopped it, while turning on.
    var helperFailure: String?
    /// Turning on stopped because LocalDevVPN wasn't connected: it's tried
    /// again when crate is next in front (`cameToFront()`).
    var waitingForVPN = false
    /// How many times crate has come to the front, so a check of the tunnel
    /// can tell if crate came back from LocalDevVPN while it ran.
    var cameToFrontCount = 0
    /// Built-in StikJIT isn't set up yet: shows the Set Up JIT sheet.
    var showingSetup = false
    /// Whether Built-in StikJIT has a pairing, for Settings' Set Up JIT row.
    private(set) var isPaired = PairingFile.exists

    init(largestCPUCount: Int) {
        let automatic = CodeRegion.automaticMB(largestCPUCount: CodeRegion.usableCPUs(largestCPUCount))
        automaticMB = automatic
        budget = CodeRegion(automaticMB: automatic, selectedMB: nil)
        // The built-in helper's word that it's about to attach, which stops
        // crate: the overlay goes up first (`attachingNoticed`).
        let observer = Unmanaged.passUnretained(self).toOpaque()
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), observer,
            { _, observer, _, _, _ in
                guard let observer else { return }
                let session = Unmanaged<JITSession>.fromOpaque(observer).takeUnretainedValue()
                DispatchQueue.main.async { MainActor.assumeIsolated { session.attachingNoticed() } }
            },
            Self.attachingNotice as CFString, nil, .deliverImmediately)
    }

    /// Posted by the built-in helper (CrateJITHelper) just before it attaches.
    nonisolated static let attachingNotice = "com.amendez.crate.jit.attaching"

    /// The helper is about to attach: the overlay goes up now, and stays
    /// through the authorizing that follows (`check`). If neither comes, as
    /// when the attach fails, it goes after a while.
    private func attachingNoticed() {
        guard isTurningOn, !isOn, authorizing == nil else { return }
        AppLog.write("jit: the helper is about to attach")
        authorizing = .inProgress
        Task {
            try? await Task.sleep(for: .seconds(10))
            if authorizing == .inProgress, state != .checking {
                AppLog.write("jit: no attach after the helper's notice; overlay down")
                authorizing = nil
            }
        }
    }

    /// Re-reads `isPaired` after Set Up JIT may have changed it.
    func pairingChanged() {
        isPaired = PairingFile.exists
    }

    /// Checks at launch: when a debugger is already attached (crate was
    /// started from one), claims the region in the background.
    func start() {
        Task { await check() }
    }

    /// Reads the flags and, if a debugger is attached, claims the region. Once
    /// a region is claimed it stays for the launch, so this does nothing more.
    ///
    /// Authorizing the region stops crate on a breakpoint the debugger
    /// answers, and the debugger pauses the whole process meanwhile, screen
    /// included, for a second or two. So the overlay goes up first
    /// (`authorizing`, JITClaimOverlay), and stays a moment after: iOS hands
    /// over the touches made during the pause as crate resumes, and the
    /// overlay takes them rather than whatever was under the finger.
    func check() async {
        if case .on = state { return }
        state = .checking
        let selected = UserDefaults.standard.object(forKey: SettingsKey.codeRegionMB) as? Int
        let request = CodeRegion(automaticMB: automaticMB, selectedMB: selected)
        let sizeMB = request.sizeMB
        let prepared = await Task.detached(priority: .userInitiated) {
            Self.prepare(sizeMB: sizeMB)
        }.value
        guard case .mapped(let mapped, let needsAuthorization) = prepared else {
            if case .done(let state, let region) = prepared {
                self.state = state
                self.region = region
            }
            // Up since the helper's notice, for an attach that came to nothing.
            authorizing = nil
            return
        }
        if needsAuthorization, authorizing == nil {
            authorizing = .inProgress
            // On screen before the pause, which then keeps showing the last
            // frame drawn: a few frames' time.
            try? await Task.sleep(for: .milliseconds(100))
        }
        let (state, region) = await Task.detached(priority: .userInitiated) {
            Self.finish(mapped, needsAuthorization: needsAuthorization)
        }.value
        self.budget = request
        self.state = state
        self.region = region
        if needsAuthorization {
            authorizing = .done(succeeded: region != nil)
            try? await Task.sleep(for: .milliseconds(350))
            authorizing = nil
        }
    }

    /// While the debugger authorizes the code region, and a moment after:
    /// what JITClaimOverlay shows.
    enum Authorizing: Equatable {
        case inProgress
        case done(succeeded: Bool)
    }

    /// Set here and by turnOn (JITEnabler), which takes it down when the
    /// debugger never arrives.
    var authorizing: Authorizing?

    #if DEBUG
    /// The `--jit-overlay` launch argument: the overlay, as a claim shows it,
    /// for a look at it where nothing can authorize a region.
    func previewAuthorizing() {
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            authorizing = .inProgress
            try? await Task.sleep(for: .seconds(2))
            authorizing = .done(succeeded: true)
            try? await Task.sleep(for: .milliseconds(350))
            authorizing = nil
        }
    }
    #endif

    /// Whether a debugger is attached that can authorize the region: on iOS 26
    /// and later it has to still be there (traced), earlier CS_DEBUGGED is enough.
    nonisolated static var debuggerReady: Bool {
        var flags: UInt32 = 0
        guard crate_jit_cs_flags(&flags), flags & csDebugged != 0 else { return false }
        if #available(iOS 26, *) { return crate_jit_traced() }
        return true
    }

    // MARK: - Claiming

    nonisolated private static let csGetTaskAllow: UInt32 = 0x0000_0004
    nonisolated private static let csDebugged: UInt32 = 0x1000_0000

    /// Set while the region is being claimed and tested, so a launch that
    /// finds it set knows the last one died there and doesn't try again.
    nonisolated private static let claimingKey = "jit.claiming"

    /// What claiming found before the step that needs the debugger: an end
    /// (no JIT, or a failure), or a region mapped and ready to authorize.
    private enum Prepared {
        case done(State, crate_code_region?)
        case mapped(crate_code_region, needsAuthorization: Bool)
    }

    /// Reads the flags and maps the region: quick, and nothing pauses.
    nonisolated private static func prepare(sizeMB: Int) -> Prepared {
        var flags: UInt32 = 0
        guard crate_jit_cs_flags(&flags) else {
            AppLog.write("jit: csops failed, assuming no JIT")
            return .done(.off(.noDebugger), nil)
        }
        let traced = crate_jit_traced()
        AppLog.write("jit: flags=\(String(flags, radix: 16)) debugged=\(flags & csDebugged != 0) "
                     + "eligible=\(flags & csGetTaskAllow != 0) traced=\(traced)")
        guard flags & csDebugged != 0 else {
            return .done(.off(flags & csGetTaskAllow != 0 ? .noDebugger : .notEligible), nil)
        }
        let needsAuthorization: Bool
        if #available(iOS 26, *) { needsAuthorization = true } else { needsAuthorization = false }
        if needsAuthorization && !traced {
            return .done(.off(.debuggerLeft), nil)
        }

        let defaults = UserDefaults.standard
        if defaults.bool(forKey: claimingKey) {
            defaults.set(false, forKey: claimingKey)
            AppLog.write("jit: the last launch died claiming its code region; not trying again")
            return .done(.failed("crate closed while claiming its code region last time, so this launch skipped it. Turn JIT on again to retry."), nil)
        }
        // Cleared when `finish` is done, or here if it isn't reached.
        defaults.set(true, forKey: claimingKey)
        defaults.synchronize()

        var region = crate_code_region()
        // Below 64 GiB iOS sometimes leaves no gap of the size chosen; less
        // than this isn't worth having.
        let minimumMB = min(sizeMB, CodeRegion.minimumFallback)
        if crate_code_region_map(sizeMB << 20, minimumMB << 20, needsAuthorization, &region) != CRATE_REGION_OK {
            defaults.set(false, forKey: claimingKey)
            let errorText = String(cString: strerror(errno))
            AppLog.write("jit: no room for \(sizeMB) MB below 64 GiB: iOS first offered "
                         + "\(String(crate_code_region_first_offer, radix: 16)), largest gap \(crate_code_region_largest_gap >> 20) MiB")
            let (state, region) = failure(needsAuthorization
                ? "iOS wouldn't map \(sizeMB) MB for code low enough for the debugger to authorize (\(errorText)). Close crate and open it again to retry."
                : "iOS wouldn't map \(sizeMB) MB for code (\(errorText)). Try a smaller code region.")
            return .done(state, region)
        }
        let claimedMB = region.size >> 20
        if claimedMB < sizeMB {
            AppLog.write("jit: no room for \(sizeMB) MB below 64 GiB (iOS first offered "
                         + "\(String(crate_code_region_first_offer, radix: 16))); taking the largest gap, \(claimedMB) MB")
        }
        return .mapped(region, needsAuthorization: needsAuthorization)
    }

    /// Has the debugger authorize the mapped region (the pause) and tests it.
    nonisolated private static func finish(_ mapped: crate_code_region, needsAuthorization: Bool) -> (State, crate_code_region?) {
        defer { UserDefaults.standard.set(false, forKey: claimingKey) }
        var region = mapped
        let claimedMB = region.size >> 20
        // Logged before the step that can kill the process, so a crash there has an address.
        AppLog.write("jit: claiming \(claimedMB) MB at \(String(UInt(bitPattern: region.executable), radix: 16)) "
                     + "(iOS first offered \(String(crate_code_region_first_offer, radix: 16))), "
                     + "authorized=\(needsAuthorization)")
        let started = Date.now
        let status = crate_code_region_finish(&region, needsAuthorization)
        let errorText = String(cString: strerror(errno))
        switch status {
        case CRATE_REGION_OK:
            break
        case CRATE_REGION_REFUSED:
            return failure("The debugger refused to authorize crate's code region. If it's StikDebug, choose the legacy.js script for crate.")
        case CRATE_REGION_REMAP_FAILED:
            return failure("iOS wouldn't map the code region a second time for writing.")
        default:
            return failure("iOS wouldn't make the code region writable (\(errorText)).")
        }
        let seconds = Date.now.timeIntervalSince(started)
        guard crate_code_region_test(&region) else {
            return failure("Code written into the region didn't run correctly.")
        }
        AppLog.write("jit: on, \(claimedMB) MB authorized in \(String(format: "%.2f", seconds)) s and tested, "
                     + "code at \(String(UInt(bitPattern: region.executable), radix: 16)), "
                     + "written at \(String(UInt(bitPattern: region.writable), radix: 16))")
        return (.on(regionMB: claimedMB), region)
    }

    nonisolated private static func failure(_ message: String) -> (State, crate_code_region?) {
        AppLog.write("jit: failed: \(message)")
        return (.failed(message), nil)
    }

    // MARK: - UI preview

    /// Debug builds only: pretend JIT is on, to see the screens that need it
    /// without a debugger. Set by the `--jit=on` launch argument.
    var pretending: Bool = JITSession.storedPretending {
        didSet { UserDefaults.standard.set(pretending, forKey: SettingsKey.previewJIT) }
    }

    private static var storedPretending: Bool {
        #if DEBUG
        UserDefaults.standard.bool(forKey: SettingsKey.previewJIT)
        #else
        false
        #endif
    }
}
