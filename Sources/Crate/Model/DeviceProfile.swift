// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Defaults tuned to the iPad or iPhone crate runs on. M1-class iPads (8 cores,
/// 8 GiB or more: iPad Pro M1 11/12.9, iPad Air M1) get more vCPUs and may use
/// more of the memory iOS leaves free than the 4-core defaults crate shipped.
enum DeviceProfile {
    static let cores = ProcessInfo.processInfo.activeProcessorCount
    static let physicalRAMGB = Int(ProcessInfo.processInfo.physicalMemory >> 30)

    /// Eight or more cores and at least 8 GiB of RAM: Apple silicon iPads Pro
    /// and Air. Older 4-6 GiB iPads and iPhones keep the conservative defaults.
    static let isHighPerformance = cores >= 8 && ProcessInfo.processInfo.physicalMemory >= 8 << 30

    /// vCPUs for a VM installed from now on. Two cores stay with iOS, the app
    /// and the GPU/audio workers on an 8-core iPad; smaller devices keep 4.
    static var defaultCPUCount: Int {
        isHighPerformance ? 6 : min(4, max(1, cores - 1))
    }

    /// The most vCPUs a VM may be given: one host core stays for iOS and the app.
    static var maxCPUCount: Int { max(1, cores - 1) }

    /// Memory limit for a new VM: larger on 16 GiB iPads, otherwise 6 GB.
    static var defaultInstallMemoryGB: Int {
        isHighPerformance && physicalRAMGB >= 16 ? 8 : 6
    }

    /// What fits of the memory iOS lets crate have right now, in MiB.
    /// High-performance iPads keep a quarter of the spare budget for GPU and
    /// JIT allocations instead of the half the older devices reserve, so an M1
    /// iPad Pro can give the VM several GB more at the same jetsam headroom.
    static func memoryLimitMiB(available: Int, askedGB: Int) -> Int {
        let asked = askedGB * 1024
        guard available > 0 else { return asked }
        let headroom = isHighPerformance ? max(1024, available / 8) : 768
        let spare = max(0, available - headroom)
        let usable = isHighPerformance ? spare * 3 / 4 : spare / 2
        let fits = max(1024, usable / 2 * 2)
        return min(asked, fits)
    }
}
