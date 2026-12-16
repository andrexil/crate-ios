// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Defaults tuned to the iPad or iPhone crate runs on. M1-class iPads (8 cores,
/// 8 GB-or-more RAM class: iPad Pro M1/M2, iPad Air M1) get 6 vCPUs and a
/// larger memory limit than the 4-core defaults crate shipped.
enum DeviceProfile {
    static let cores = ProcessInfo.processInfo.activeProcessorCount
    private static let physicalBytes = ProcessInfo.processInfo.physicalMemory
    static let physicalRAMGB = Int(physicalBytes >> 30)

    /// Nominal RAM class from the physical bytes iOS reports: devices sold as
    /// 8 GB report about 7.3 GiB, 16 GB about 15 GiB, and so on.
    static func memoryClassGB(forPhysicalBytes bytes: UInt64) -> Int {
        if bytes >= 15 << 30 { return 16 }
        if bytes >= 7 << 30 { return 8 }
        if bytes >= 5 << 30 { return 6 }
        return 4
    }

    static let memoryClassGB = memoryClassGB(forPhysicalBytes: physicalBytes)

    /// Eight or more cores and an 8 GB-or-larger RAM class.
    static let isHighPerformance = cores >= 8 && memoryClassGB >= 8

    /// vCPUs for a VM installed from now on. On an 8 GB M1-class iPad four
    /// keeps the automatic JIT code region at 512 MB instead of 768 MB, leaving
    /// that host RAM for iOS and the GPU; 16 GB models default to six.
    static var defaultCPUCount: Int {
        guard isHighPerformance else { return min(4, max(1, cores - 1)) }
        return memoryClassGB >= 16 ? 6 : 4
    }

    /// The most vCPUs a VM may be given: one host core stays for iOS and the app.
    static var maxCPUCount: Int { max(1, cores - 1) }

    /// The most guest RAM a VM may have, in GB: half the device's RAM class.
    /// On an 8 GB iPad that is 4 GB, leaving the other half to iOS, the app
    /// and the guest GPU's Metal heaps. A 6 GB guest on an 8 GB iPad makes
    /// iOS warn of low memory and compress pages, which stutters the VM.
    static var maxGuestMemoryGB: Int { max(2, memoryClassGB / 2) }
    static var maxGuestMemoryMiB: Int { maxGuestMemoryGB * 1024 }

    /// Memory limit for a new VM: larger on 16 GB iPads, 4 GB on 8 GB ones.
    static var defaultInstallMemoryGB: Int {
        memoryClassGB >= 16 ? 8 : memoryClassGB >= 8 ? 4 : 2
    }

    /// What fits of the memory iOS lets crate have right now, in MiB:
    /// everything left after a 768 MiB reserve for the app and GPU, plus any
    /// JIT-region savings crate holds back for iOS (`extraHeadroomMiB`).
    /// Rounded down to an even number of MiB, as the engine requires, with
    /// 1 GiB always available.
    static func memoryLimitMiB(available: Int, askedGB: Int, extraHeadroomMiB: Int = 0) -> Int {
        let asked = askedGB * 1024
        guard available > 0 else { return asked }
        let spare = max(0, available - 768 - extraHeadroomMiB)
        let fits = max(1024, spare / 2 * 2)
        return min(asked, fits)
    }
}
