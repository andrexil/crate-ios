// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftUI
import UniformTypeIdentifiers

/// One VM's settings, from its card's menu: its vCPUs, memory, whether its
/// Vulkan uses the GPU, and on iPhone Duo how its screen sits.
struct MachineSettingsSheet: View {
    let machine: Machine

    @Environment(MachineStore.self) private var store
    @Environment(MachineRunner.self) private var runner
    @Environment(\.dismiss) private var dismiss
    @Environment(\.hasHinge) private var hasHinge

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Memory limit", selection: memoryGB) {
                        ForEach(memoryChoices, id: \.self) { gb in
                            Text("\(gb) GB").tag(gb)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                } header: {
                    Text("Memory Limit")
                } footer: {
                    Text(memoryFooter)
                }

                Section {
                    Picker("CPU cores", selection: cpuCount) {
                        ForEach(cpuChoices, id: \.self) { cores in
                            Text("\(cores)").tag(cores)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                } header: {
                    Text("CPU Cores")
                } footer: {
                    Text(cpuFooter)
                }

                Section {
                    Toggle("Performance Display", isOn: performanceDisplay)
                } header: {
                    Text("Display")
                } footer: {
                    Text(performanceFooter)
                }

                Section {
                    Toggle("Native Touchscreen", isOn: touchscreen)
                } header: {
                    Text("Input")
                } footer: {
                    Text(touchscreenFooter)
                }

                Section {
                    Toggle("Vulkan on the GPU", isOn: venus)
                } header: {
                    Text("Graphics")
                } footer: {
                    Text(venusFooter)
                }

                FolderSettings(machineID: machine.id,
                               isDebian: machine.distributionID == Distribution.debian.id,
                               running: runner.isRunning && runner.machineID == machine.id)

                if hasHinge {
                    Section {
                        Toggle("Full Width in Landscape", isOn: fullWidth)
                    } header: {
                        Text("Display")
                    } footer: {
                        Text("With iPhone Duo open in landscape, the desktop runs under the toolbar to the edge of the screen, the toolbar's buttons over it. Off, it stops beside them.")
                    }
                }
            }
            .navigationTitle("\(machine.name) Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }

    // MARK: - Memory

    /// What Install offers, and the VM's own if it's something else.
    private var memoryChoices: [Int] {
        Set(InstallScreen.memoryChoices + [current.memoryGB]).sorted()
    }

    /// The guest learns its memory as it boots, so a change waits for the next
    /// start: a running VM keeps what it started with.
    private var memoryFooter: String {
        var text = "The most memory the VM may use. A change applies the next time the VM starts. This \(UIDevice.current.localizedModel) gives a VM up to \(DeviceProfile.maxGuestMemoryGB) GB so iOS and the GPU keep room."
        if let limit = MemoryReport().limit, UInt64(current.memoryGB) << 30 > limit {
            text += " crate can only claim \(Format.memory(limit)) on this \(UIDevice.current.localizedModel), so the VM gets less."
        }
        return text
    }

    private var memoryGB: Binding<Int> {
        Binding(
            get: { current.memoryGB },
            set: { gb in
                var changed = current
                changed.memoryGB = gb
                store.update(changed)
            })
    }

    // MARK: - CPU

    /// What Install offers for the device, and the VM's own if it is different.
    private var cpuChoices: [Int] {
        let cap = DeviceProfile.maxCPUCount
        let offered = [2, 4, 6].filter { $0 <= cap }
        return Array(Set(offered + [current.cpuCount])).sorted()
    }

    private var cpuFooter: String {
        var text = "Virtual CPU cores for the VM. A change applies the next time the VM starts."
        text += " This \(UIDevice.current.localizedModel) has \(DeviceProfile.cores) cores; crate keeps at least one for iOS and the app."
        if current.cpuCount > DeviceProfile.maxCPUCount {
            text += " The VM gets \(DeviceProfile.maxCPUCount) cores."
        }
        return text
    }

    private var cpuCount: Binding<Int> {
        Binding(
            get: { current.cpuCount },
            set: { cores in
                var changed = current
                changed.cpuCount = cores
                store.update(changed)
            })
    }

    // MARK: - Display performance

    private var performanceFooter: String {
        "Runs the VM desktop at a lower resolution (up to 1368 pixels on the long side, about 1368×1024 here), so each frame has about a quarter fewer pixels to draw and copy. Turn off for the sharpest text in iPadOS More Space zoom."
    }

    private var performanceDisplay: Binding<Bool> {
        Binding(
            get: { current.usesPerformanceDisplay },
            set: { on in
                var changed = current
                changed.performanceDisplay = on
                store.update(changed)
            })
    }

    // MARK: - Input

    private var touchscreenFooter: String {
        "Fingers touch the VM's screen directly as a multi-touch touchscreen. Off, a tap clicks, a drag holds the pointer, and two fingers scroll, as before. Apple Pencil always uses the stylus tablet with pressure and tilt."
    }

    private var touchscreen: Binding<Bool> {
        Binding(
            get: { current.usesTouchscreen },
            set: { on in
                var changed = current
                changed.touchscreen = on
                store.update(changed)
            })
    }

    // MARK: - Graphics

    private var venusFooter: String {
        var text = "Vulkan apps in the VM, such as games and Blender, draw on the GPU. Off, they draw on the CPU, much more slowly. The desktop uses the GPU either way. A change applies the next time the VM starts."
        if !Machine.venusByDefault(imageID: current.imageID) {
            text += " It starts off for Debian 13, whose Vulkan can't show a window this way."
        }
        if DeviceProfile.memoryClassGB <= 8 {
            text += " On this 8 GB iPad it also uses host memory for GPU heaps; off leaves more room for iOS and the VM."
        }
        return text
    }

    private var venus: Binding<Bool> {
        Binding(
            get: { current.usesVenus },
            set: { on in
                var changed = current
                changed.venus = on
                store.update(changed)
            })
    }

    // MARK: - Display

    /// Saved as it changes, from the store's copy: the sheet's own may be stale.
    private var fullWidth: Binding<Bool> {
        Binding(
            get: { current.isFullWidthInLandscape },
            set: { on in
                var changed = current
                changed.fullWidthInLandscape = on
                store.update(changed)
            })
    }

    private var current: Machine {
        store.machines.first { $0.id == machine.id } ?? machine
    }
}

private struct FolderSettings: View {
    let machineID: UUID
    let isDebian: Bool
    let running: Bool
    @AppStorage private var saved: Data?
    @State private var choosing = false
    @State private var showError = false
    @State private var setupCopied = false

    init(machineID: UUID, isDebian: Bool, running: Bool) {
        self.machineID = machineID
        self.isDebian = isDebian
        self.running = running
        _saved = AppStorage(SharedFolder.key(for: machineID))
    }

    private var selectedFolder: SharedFolder? {
        saved.flatMap { try? PropertyListDecoder().decode(SharedFolder.self, from: $0) }
    }

    var body: some View {
        Section {
            if saved != nil {
                LabeledContent("Folder", value: selectedFolder?.name ?? "Choose the folder again")
            }
            Button(saved == nil ? "Choose Folder…" : "Change Folder…") { choosing = true }
                .disabled(running)
            if isDebian, let command = GuestFolderSetup.command {
                Button("Copy Setup Command", systemImage: "doc.on.doc") {
                    UIPasteboard.general.string = command
                    setupCopied = true
                }
                .disabled(selectedFolder == nil)
            }
            if saved != nil {
                Button("Stop Sharing", role: .destructive) { SharedFolder.remove(for: machineID) }
                    .disabled(running)
            }
        } header: {
            Text("Shared Folder")
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                Text("Linux can read and write the selected folder at \(GuestFolderMount.mountPoint).")
                if running {
                    Text("Shut down the VM to change the folder.")
                }
                if isDebian, selectedFolder != nil {
                    Text("For an existing Debian VM, copy the setup command and run it in Crate’s Terminal to install davfs2, check the mount and add clipboard sync. Restart Debian after setup, then use the VM menu → Paste iPad Clipboard.")
                }
            }
        }
        .fileImporter(isPresented: $choosing, allowedContentTypes: [.folder]) { result in
            do {
                try SharedFolder.select(result.get(), for: machineID)
            } catch let error as NSError {
                if error.domain != NSCocoaErrorDomain || error.code != NSUserCancelledError {
                    showError = true
                }
            }
        }
        .alert("Couldn’t share this folder", isPresented: $showError) {
            Button("OK") {}
        } message: {
            Text("Check that the folder is available in Files, then choose it again.")
        }
        .alert("Setup Command Copied", isPresented: $setupCopied) {
            Button("OK") {}
        } message: {
            Text("Start Debian, then open Terminal from the VM menu and sign in. Touch and hold the terminal, choose Paste, and press Return.")
        }
    }
}
