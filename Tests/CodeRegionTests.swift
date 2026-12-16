// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// swiftc Sources/Crate/Model/JIT.swift Sources/Crate/Model/DeviceProfile.swift Tests/CodeRegionTests.swift -o /tmp/region && /tmp/region
@main
enum CodeRegionTests {
    static func main() {
        precondition(DeviceProfile.memoryClassGB(forPhysicalBytes: 7_885_258_752) == 8)
        precondition(DeviceProfile.memoryClassGB(forPhysicalBytes: 16 << 30) == 16)
        precondition(DeviceProfile.memoryClassGB(forPhysicalBytes: 5_500_000_000) == 6)
        precondition(DeviceProfile.memoryClassGB(forPhysicalBytes: 4 << 30) == 4)
        precondition(CodeRegion.usableCPUs(8, active: 5) == 4)
        precondition(CodeRegion.usableCPUs(4, active: 1) == 1)
        precondition(CodeRegion.usableCPUs(4, active: 10) == 4)
        let standard = CodeRegion.automaticMB(largestCPUCount: 4)
        precondition(standard == 512 && standard == CodeRegion.standard)
        precondition(CodeRegion.automaticMB(largestCPUCount: 0) == standard)
        precondition(CodeRegion.automaticMB(largestCPUCount: 5) == 640)
        precondition(CodeRegion.automaticMB(largestCPUCount: 6) == 768)
        precondition(CodeRegion.automaticMB(largestCPUCount: 8) == 1024)
        precondition(CodeRegion.automaticMB(largestCPUCount: 32) == 1024)

        let automatic = CodeRegion(automaticMB: standard, selectedMB: nil)
        precondition(automatic.sizeMB == standard)
        // A saving of 512 MiB must leave the previous 4,316 MiB guest intact.
        precondition(automatic.guestMiB(askedGB: 10, availableMiB: 5596, claimedMiB: standard) == 4316)
        precondition(automatic.guestMiB(askedGB: 10, availableMiB: 5597, claimedMiB: standard) == 4316)
        precondition(automatic.guestMiB(askedGB: 2, availableMiB: 5596, claimedMiB: standard) == 2048)
        precondition(automatic.guestMiB(askedGB: 4, availableMiB: 0, claimedMiB: standard) == 4096)
        precondition(automatic.guestMiB(askedGB: 4, availableMiB: 256, claimedMiB: standard) == 1024)
        // An address-space fallback leaves no saving to set aside.
        precondition(automatic.guestMiB(askedGB: 10, availableMiB: 5084, claimedMiB: 384) == 4316)
        for selected in CodeRegion.choices {
            let manual = CodeRegion(automaticMB: standard, selectedMB: selected)
            precondition(manual.sizeMB == selected)
            precondition(manual.guestMiB(askedGB: 10, availableMiB: 5084, claimedMiB: selected) == 4316)
        }
        print("CodeRegion: PASS")
    }
}
