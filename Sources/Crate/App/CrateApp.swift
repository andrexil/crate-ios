// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftUI

@main
struct CrateApp: App {
    @State private var store: MachineStore
    @State private var jit: JITSession
    /// crate runs one VM per process: this is the one.
    @State private var runner = MachineRunner()
    /// Here rather than on the Install screen, so an install carries on while
    /// another tab shows.
    @State private var installer = Installer()
    private let options: LaunchOptions

    init() {
        // When the GPU recovers from a fault or a hang anywhere in the app,
        // Metal discards every queue's work in flight, ANGLE's too. MoltenVK
        // would then count ANGLE's device as lost, and the guest's OpenGL, its
        // desktop, would stop until the app started again. Resumed, it only
        // loses those frames. Set before anything loads MoltenVK.
        setenv("MVK_CONFIG_RESUME_LOST_DEVICE", "1", 0)
        AppLog.begin()
        VulkanDriver.choose()
        MemoryLog.watchWarnings()
        let memory = MemoryReport()
        AppLog.write("memory: physical \(memory.physical), limit \(memory.limit.map(String.init) ?? "n/a"), "
                     + "available \(memory.available.map(String.init) ?? "n/a"), footprint \(memory.footprint) bytes")
        options = LaunchOptions.parse(ProcessInfo.processInfo.arguments)
        options.applyToDefaults()
        let store = MachineStore()
        if options.empty { store.removeAll() }
        if options.samples { store.restoreSamples() }
        _store = State(initialValue: store)
        // First, while a debugger that will leave once it has authorized the
        // code region is still attached.
        let jit = JITSession(largestCPUCount: max(store.machines.map(\.cpuCount).max() ?? 0,
                                                   DeviceProfile.defaultCPUCount))
        jit.start()
        #if DEBUG
        if options.jitOverlay { jit.previewAuthorizing() }
        #endif
        _jit = State(initialValue: jit)
    }

    var body: some Scene {
        WindowGroup {
            RootView(launchTab: options.tab, forceRail: options.rail)
                .environment(store)
                .environment(jit)
                .environment(runner)
                .environment(installer)
        }
    }
}

/// Launch arguments for looking at one state of the UI without tapping to it,
/// e.g. `xcrun simctl launch booted com.amendez.crate --tab=install --jit=off`.
struct LaunchOptions {
    var tab: AppTab?
    var jit: Bool?
    var empty = false
    var samples = false
    /// The open Duo's tab column, on any device.
    var rail = false
    /// Debug builds: the overlay JIT shows while its region is authorized.
    var jitOverlay = false

    static func parse(_ arguments: [String]) -> LaunchOptions {
        var options = LaunchOptions()
        for argument in arguments.dropFirst() {
            switch argument {
            case "--tab=home": options.tab = .home
            case "--tab=install": options.tab = .install
            case "--tab=settings": options.tab = .settings
            case "--jit=on": options.jit = true
            case "--jit=off": options.jit = false
            case "--empty": options.empty = true
            case "--samples": options.samples = true
            case "--rail": options.rail = true
            case "--jit-overlay": options.jitOverlay = true
            default: break
            }
        }
        return options
    }

    /// `--jit=on|off` sets the debug builds' pretend-JIT switch, which the
    /// real JIT state overrides when it's on.
    func applyToDefaults() {
        if let jit { UserDefaults.standard.set(jit, forKey: SettingsKey.previewJIT) }
    }
}
