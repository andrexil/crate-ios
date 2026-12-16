// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// One installed VM: a distribution at a version, and the hardware it is given.
struct Machine: Identifiable, Codable, Hashable {
    var id = UUID()
    var distributionID: String
    var version: String
    var codename: String?
    var cpuCount: Int
    var memoryGB: Int
    var diskGB: Int
    var diskUsedGB: Double
    var desktop: String
    var display: String
    var architecture = "arm64"
    /// An asset name. Nil until the VM has run once and there is something to show.
    var screenshot: String?
    var lastStarted: Date?
    /// The catalog image it was installed from ("debian-kde"); nil for a VM
    /// put on the iPhone by hand.
    var imageID: String?
    /// The kernel command line its image boots with; nil for one put on by
    /// hand, which gets MachineRunner's own.
    var cmdline: String?
    /// Whether the guest's Vulkan runs on the iPhone's GPU (Venus), beside its
    /// OpenGL. Set from the image at install; nil, from before there was the
    /// choice, goes by the image (`venusByDefault`).
    var venus: Bool?
    /// On iPhone Duo in landscape, the desktop runs on under the side bar to
    /// the screen's edge. Nil, from before there was the choice, is on.
    var fullWidthInLandscape: Bool?
    /// Finger touches go to the guest as a direct multi-touch touchscreen.
    /// Nil, from before there was the choice, is on.
    var touchscreen: Bool?
    /// Runs the guest desktop at a lower resolution (at most 1368 pixels on
    /// the long side) for smoother graphics. Nil, from before there was the
    /// choice, is on for 8 GB iPads.
    var performanceDisplay: Bool?
    /// When its card's preview (GuestFiles.preview) was last saved; nil
    /// before it has been stopped from its screen.
    var previewDate: Date?

    var isFullWidthInLandscape: Bool { fullWidthInLandscape ?? true }

    var usesTouchscreen: Bool { touchscreen ?? true }

    var usesPerformanceDisplay: Bool {
        performanceDisplay ?? (DeviceProfile.memoryClassGB <= 8)
    }

    var usesVenus: Bool { venus ?? Self.venusByDefault(imageID: imageID) }

    /// For an image whose catalog entry doesn't say: on, except for Debian 13.
    /// Its Mesa (25.0) offers a Venus device that can't draw to a window, so
    /// a Vulkan app picks it and fails where, without Venus, it would draw on
    /// the CPU. Its desktop draws through OpenGL either way.
    static func venusByDefault(imageID: String?) -> Bool {
        !["debian-kde", "debian-xfce"].contains(imageID)
    }

    var distribution: Distribution { .named(distributionID) }
    var name: String { distribution.name }

    /// "13.2" or "13.2 Trixie".
    var versionLabel: String {
        [version, codename].compactMap { $0 }.joined(separator: " ")
    }
}

// MARK: - Sample data

// For previewing the UI (`--samples`): they have no files, and the next
// launch without `--samples` takes them out of the list again.
extension Machine {
    static let sampleDebian = Machine(
        distributionID: "debian", version: "13.2", codename: "Trixie",
        cpuCount: 4, memoryGB: 6, diskGB: 32, diskUsedGB: 7.4,
        desktop: "Xfce", display: "1280 × 800", screenshot: "debian-xfce",
        lastStarted: Date(timeIntervalSinceNow: -3 * 3600))

    static let sampleArch = Machine(
        distributionID: "arch", version: "2026.11.01",
        cpuCount: 4, memoryGB: 4, diskGB: 32, diskUsedGB: 9.1,
        desktop: "Hyprland", display: "1280 × 800", screenshot: "arch-hyprland",
        lastStarted: Date(timeIntervalSinceNow: -2 * 86400))

    static let samples = [sampleDebian, sampleArch]
}
