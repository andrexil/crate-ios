// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// How Crate gets JIT turned on for itself.
enum JITMethod: String, CaseIterable, Identifiable {
    case builtInStikJIT
    case stikDebug

    var id: Self { self }

    var title: String {
        switch self {
        case .builtInStikJIT: "Built-in StikJIT"
        case .stikDebug: "StikDebug"
        }
    }

    static let standard = Self.builtInStikJIT
}

/// The settings Crate keeps in UserDefaults, by key, so every `@AppStorage`
/// that reads one spells it the same way.
enum SettingsKey {
    static let jitMethod = "jit.method"
    static let jitAtLaunch = "jit.turnOnAtLaunch"
    static let codeRegionMB = "jit.codeRegionMB"
    static let installMemoryGB = "install.memoryGB"
    static let installDiskGB = "install.diskGB"
    /// Settings > Logs: whether crate logs at all, and whether it logs its
    /// memory while a VM runs. Both on unless turned off.
    static let logsEnabled = "logs.enabled"
    static let logsTrackMemory = "logs.trackMemory"
    /// Settings > Graphics: what runs the guests' Vulkan (VulkanDriver).
    static let vulkanDriver = "gpu.vulkanDriver"
    /// The corner the full-screen VM menu's button was last dragged to
    /// (MachineMenuButton).
    static let menuCorner = "machine.menuCorner"

    /// Debug builds: pretend JIT is on (see `JITSession.previewOn`).
    static let previewJIT = "preview.jitOn"
}

/// The region is prepared once per launch. iOS charges every page up front.
/// The engine can reach only 128 MiB per CPU (crate.h, set_jit_region).
struct CodeRegion {
    static let choices = [128, 256, 384, 512, 768, 1024]
    static let catalogCPUs = 4
    static let standard = catalogCPUs * 128
    private static let maximum = 1024

    /// Leave a core for the app and iOS. Apply the same limit at launch and boot.
    static func usableCPUs(_ requested: Int, active: Int = ProcessInfo.processInfo.activeProcessorCount) -> Int {
        max(1, min(requested, active - 1))
    }

    /// Leave room for a new catalog VM as well as any larger imported VM.
    static func automaticMB(largestCPUCount: Int) -> Int {
        guard largestCPUCount > catalogCPUs else { return standard }
        return min(largestCPUCount, maximum / 128) * 128
    }

    let sizeMB: Int
    private let savingsMiB: Int

    init(automaticMB: Int, selectedMB: Int?) {
        if let selectedMB, Self.choices.contains(selectedMB) {
            sizeMB = selectedMB
            savingsMiB = 0
        } else {
            sizeMB = automaticMB
            // Keep the savings available to iOS. Otherwise a large VM request
            // would spend them again when the guest fills its page cache.
            savingsMiB = Self.maximum - automaticMB
        }
    }

    /// Available memory already excludes the prepared region. The engine
    /// requires an even number of MiB. Zero means the limit is unavailable.
    func guestMiB(askedGB: Int, availableMiB: Int, claimedMiB: Int) -> Int {
        let asked = askedGB * 1024
        guard availableMiB > 0 else { return asked }
        // If the requested region did not fit, the old request would have
        // fallen back to the same gap. No extra memory was saved in that case.
        let extra = claimedMiB == sizeMB ? savingsMiB : 0
        return DeviceProfile.memoryLimitMiB(available: availableMiB, askedGB: askedGB,
                                            extraHeadroomMiB: extra)
    }

    /// When the size chosen doesn't fit where the debugger can authorize it,
    /// crate takes the largest gap that does, down to this.
    static let minimumFallback = 256
}
