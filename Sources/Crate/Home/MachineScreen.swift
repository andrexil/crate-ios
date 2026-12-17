// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import SwiftUI
import UIKit

/// A VM, full screen. With JIT on it boots in crate and shows either its screen
/// or its console, a terminal on the serial port, with a switch between them.
/// Without JIT it offers to turn it on.
///
/// While the VM runs, the VM's screen or console takes the whole display: no
/// bar, no status bar, and one floating button (MachineMenuButton) whose menu
/// has what the bar has. Its menu leaves full screen for the bar, whose
/// overflow menu goes back; each start opens full screen again.
struct MachineScreen: View {
    let machine: Machine

    @Environment(MachineStore.self) private var store
    @Environment(\.dismiss) private var dismiss
    @Environment(JITSession.self) private var jit
    @Environment(MachineRunner.self) private var runner
    @AppStorage(SettingsKey.jitMethod) private var jitMethod = JITMethod.standard.rawValue

    @State private var confirmingStop = false
    /// Full screen rather than the bar, while the VM runs (`isFullScreen`).
    @State private var fullScreen = true
    @State private var showing = Showing.display
    @State private var showsKeyboard = false
    @State private var hasPicture = false
    /// The guest restarted and the VM is starting again, until the new boot
    /// draws: the display says so.
    @State private var isRestarting = false
    /// `boot` has run once for this screen.
    @State private var bootAttempted = false
    /// Where full screen's button is, so the screenshot's thumbnail goes to
    /// the other bottom corner when the button is in its.
    @AppStorage(SettingsKey.menuCorner) private var menuCorner = MenuCorner.bottomTrailing
    /// How many times the hinge has opened or closed further.
    @State private var folds = 0
    /// iPhone Duo is open: its inner display is the one in use.
    @State private var isOpen = false
    /// For ConsoleView: raised once each fold into the laptop posture.
    @State private var keyboardRequests = 0
    /// Folded like a laptop, as the display or the console last saw: the
    /// console then runs on under the keyboard, for its key row below the
    /// fold (ConsoleHost).
    @State private var foldedLikeLaptop = false
    @State private var keyboardRaisedAtFold: Int?
    /// The last screenshot, shown in the corner for a few seconds.
    @State private var screenshot: Screenshot?
    /// The one whose share sheet is up.
    @State private var sharing: Screenshot?
    /// The display's white flash as a screenshot is taken.
    @State private var flash = false

    /// A message shown after sending or failing to send the iPad clipboard.
    @State private var clipboardMessage = ""
    @State private var showingClipboard = false
    /// The VM's screen, or its console.
    enum Showing: Hashable {
        case display
        case console
    }
    /// Debug builds pretending JIT is on have no code region to run in: they
    /// walk through a pretend boot instead.
    @State private var pretendRunning = false

    private var isThisMachine: Bool { runner.machineID == machine.id }

    var body: some View {
        NavigationStack {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // On the display the keyboard covers the VM's screen rather
                // than shrinking it: a smaller view would offer the guest a new
                // desktop size, which it keeps once the keyboard goes. The
                // display moves its picture clear of the keyboard itself
                // (DisplayView). The console makes room for it, so the line
                // being typed stays in sight.
                .ignoresSafeArea(.keyboard, edges: showing == .display ? .all : [])
                .overlay(alignment: thumbnailOnTrailing ? .bottomTrailing : .bottomLeading) {
                    if let screenshot { thumbnail(screenshot) }
                }
                .overlay {
                    if isFullScreen { menuButton }
                }
                .background(Color.black.ignoresSafeArea())
                .modifier(MachineTitle(title: "\(machine.name) \(machine.version)"))
                .navigationBarTitleDisplayMode(.inline)
                .toolbar { toolbar }
                .toolbar(isFullScreen ? .hidden : .automatic, for: .navigationBar)
                .statusBarHidden(isFullScreen)
                // The home indicator fades after a moment, as over a video.
                .persistentSystemOverlays(isFullScreen ? .hidden : .automatic)
                .confirmationDialog("Stop \(machine.name)?", isPresented: $confirmingStop,
                                    titleVisibility: .visible) {
                    Button("Stop VM", role: .destructive) { stop() }
                } message: {
                    Text("Anything not saved in \(machine.name) is lost.")
                }
                .sheet(item: $sharing) { shot in
                    ShareSheet(items: [shot.file])
                        .presentationDetents([.medium, .large])
                        .ignoresSafeArea()
                }
                .sensoryFeedback(.impact(weight: .light), trigger: screenshot?.id)
        }
        // A connected display shows the VM's screen while this is up, the
        // console included (ExternalDisplay).
        .background { ExternalDisplayRegistration(bridge: runner.display) }
        .preferredColorScheme(.dark)
        .alert("Shared folder unavailable", isPresented: Binding(
            get: { isThisMachine && runner.folderUnavailable },
            set: { if !$0 { runner.folderUnavailable = false } }
        )) {
            Button("OK") {}
        } message: {
            Text("The VM started without the folder. After shutdown, choose the folder again in VM Settings.")
        }
        .alert("Clipboard", isPresented: $showingClipboard) {
            Button("OK") {}
        } message: {
            Text(clipboardMessage)
        }
        // A VM that stopped, from here or by its guest shutting down, goes
        // back to Home. One that failed stays, to say what went wrong. One
        // whose guest restarted starts again here (MachineRunner), its desktop
        // drawn afresh.
        .onChange(of: runner.phase) { old, phase in
            guard isThisMachine else { return }
            if case .stopped = phase {
                dismiss()
            } else if phase == .starting {
                // A new boot draws afresh: a restart (from running), or Start
                // Again after a failure, which isn't a restart.
                hasPicture = false
                isRestarting = old == .running
            }
        }
        .onChange(of: hasPicture) { _, has in if has { isRestarting = false } }
        .modifier(FollowsHinge(folds: $folds, isOpen: $isOpen))
        .task(id: jit.isOn) { boot() }
        .sheet(isPresented: Bindable(jit).showingSetup) {
            JITSetupView()
                .environment(jit)
                .preferredColorScheme(nil)
        }
    }

    private var isRunning: Bool {
        (isThisMachine && runner.isRunning) || pretendRunning
    }

    /// Full screen applies while the VM runs, and once it has stopped, on the
    /// way back to Home, so the bar doesn't flash in as the screen goes. The
    /// screens for JIT being off and for a failure keep the bar, with Close.
    private var isFullScreen: Bool { fullScreen && (isRunning || hasStopped || isAboutToBoot) }

    /// The screen is opening with JIT on and hasn't booted yet (`boot` runs
    /// once it's up): full screen already, so the bar doesn't flash in as it
    /// slides up.
    private var isAboutToBoot: Bool { jit.isOn && !bootAttempted }

    private var hasStopped: Bool {
        guard isThisMachine, case .stopped = runner.phase else { return false }
        return true
    }

    /// The system's toolbar, so it goes where iOS puts bars: along the top on
    /// most iPhones, down the side on iPhone Duo's outer display and its inner
    /// one in landscape. Stop (confirmed, since the VM loses whatever its guest
    /// hasn't saved) or Close comes first, as navigation does; then the switch
    /// between the VM's screen and its console, and the keyboard. Short of
    /// room, as down the side with the keyboard up, the keyboard is the last
    /// to go into the overflow menu: it's the one used all the time. A
    /// screenshot, used now and then, is always in that menu, as is going
    /// back to full screen.
    @ToolbarContentBuilder
    private var toolbar: some ToolbarContent {
        if isRunning {
            ToolbarItem(placement: .cancellationAction) {
                Button("Stop", systemImage: "stop.fill") { confirmingStop = true }
            }
            ToolbarItemGroup(placement: .primaryAction) {
                Toggle("Display", systemImage: "display", isOn: shows(.display))
                Toggle("Terminal", systemImage: "apple.terminal", isOn: shows(.console))
            }
            if showing == .display {
                if #available(iOS 27.0, *) {
                    keyboardItem.visibilityPriority(.high)
                    ToolbarOverflowMenu {
                        screenshotButton
                        fullScreenButton
                    }
                } else {
                    keyboardItem
                    ToolbarItem(placement: .secondaryAction) { screenshotButton }
                    ToolbarItem(placement: .secondaryAction) { fullScreenButton }
                }
            } else if #available(iOS 27.0, *) {
                ToolbarOverflowMenu { fullScreenButton }
            } else {
                ToolbarItem(placement: .secondaryAction) { fullScreenButton }
            }
        } else {
            ToolbarItem(placement: .cancellationAction) {
                Button("Close", systemImage: "xmark") { dismiss() }
            }
        }
    }

    private var keyboardItem: some ToolbarContent {
        ToolbarItem(placement: .primaryAction) {
            Toggle("Keyboard", systemImage: "keyboard", isOn: $showsKeyboard)
        }
    }

    private var screenshotButton: some View {
        Button("Take Screenshot", systemImage: "camera.viewfinder", action: takeScreenshot)
            .disabled(!hasPicture)
    }

    private var fullScreenButton: some View {
        Button("Full Screen", systemImage: "arrow.up.left.and.arrow.down.right") {
            withAnimation { fullScreen = true }
        }
    }

    /// Full screen's one control, in a corner of the safe area or, with
    /// iPhone Duo folded like a laptop, of the part of it above the fold,
    /// where the VM's screen is.
    private var menuButton: some View {
        GeometryReader { proxy in
            let open = Self.aboveFold(in: proxy, after: folds)
            MachineMenuButton(area: open ?? CGRect(origin: .zero, size: proxy.size)) {
                menuItems
            }
        }
    }

    /// What the bar has, in full screen's menu. A menu from a button near the
    /// bottom lists them upwards, so Stop is furthest from the finger there.
    @ViewBuilder
    private var menuItems: some View {
        Button("Exit Full Screen", systemImage: "arrow.down.right.and.arrow.up.left") {
            withAnimation { fullScreen = false }
        }
        if showing == .display {
            Button(showsKeyboard ? "Hide Keyboard" : "Show Keyboard",
                   systemImage: showsKeyboard ? "keyboard.chevron.compact.down" : "keyboard") {
                showsKeyboard.toggle()
            }
            screenshotButton
            Button("Paste iPad Clipboard", systemImage: "doc.on.clipboard") { pasteClipboard() }
                .disabled(!runner.isRunning)
            Button("Terminal", systemImage: "apple.terminal") { showing = .console }
        } else {
            Button("Desktop", systemImage: "display") { showing = .display }
        }
        Divider()
        Button("Stop VM", systemImage: "stop.fill", role: .destructive) { confirmingStop = true }
    }

    /// Reads text from the iPad clipboard and publishes it to the running VM,
    /// where the guest helper puts it on Debian's clipboard.
    private func pasteClipboard() {
        guard let text = UIPasteboard.general.string, !text.isEmpty else {
            clipboardMessage = "The iPad clipboard has no text. Copy some text first, then try again."
            showingClipboard = true
            return
        }
        guard text.utf8.count <= 4 << 20 else {
            clipboardMessage = "That clipboard text is over 4 MB. Copy a smaller selection."
            showingClipboard = true
            return
        }
        if runner.sendClipboard(text) {
            clipboardMessage = "Sent the iPad clipboard to \(machine.name). Wait a second, then paste in Debian."
        } else {
            clipboardMessage = "The VM has no shared folder session. Select a folder in VM Settings → Shared Folder and start the VM first."
        }
        showingClipboard = true
    }

    /// The display's screen as it is now, into Photos, with a flash over the
    /// display and the picture in the corner for a few seconds, to share.
    private func takeScreenshot() {
        guard let image = runner.display.snapshot() else { return }
        flash = true
        Task {
            try? await Task.sleep(for: .milliseconds(60))
            withAnimation(.easeOut(duration: 0.4)) { flash = false }
        }
        Task {
            guard var shot = await Screenshot.make(image, of: machine.name) else { return }
            shot.saved = await shot.saveToPhotos()
            AppLog.write("screenshot: \(image.width)x\(image.height), \(shot.saved ? "in Photos" : "not in Photos")")
            withAnimation(.snappy) { screenshot = shot }
            try? await Task.sleep(for: .seconds(5))
            if screenshot?.id == shot.id { withAnimation(.snappy) { screenshot = nil } }
        }
    }

    /// The last screenshot, small: tapping it shares it.
    private func thumbnail(_ shot: Screenshot) -> some View {
        Button {
            sharing = shot
            withAnimation(.snappy) { screenshot = nil }
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                Image(uiImage: shot.image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 132)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(.white.opacity(0.9), lineWidth: 2)
                    }
                    .shadow(radius: 8)
                Text(shot.saved ? "Saved to Photos" : "Tap to Share")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.ultraThinMaterial, in: Capsule())
            }
        }
        .buttonStyle(.plain)
        .padding(16)
        .transition(.move(edge: thumbnailOnTrailing ? .trailing : .leading).combined(with: .opacity))
        .accessibilityLabel(shot.saved ? "Screenshot, saved to Photos. Share" : "Screenshot. Share")
    }

    /// On while `view` shows; turning it on shows it.
    private func shows(_ view: Showing) -> Binding<Bool> {
        Binding(get: { showing == view }, set: { if $0 { showing = view } })
    }

    @ViewBuilder
    private var content: some View {
        if !jit.isOn {
            centered { needsJIT }
        } else if jit.region == nil {
            if !pretendRunning {
                pretendBoot
            } else if showing == .display {
                display
            } else {
                console
            }
        } else if isThisMachine {
            switch runner.phase {
            case .idle, .starting, .running:
                if showing == .display {
                    display
                } else {
                    console
                }
            case .stopped:
                // Back to Home (onChange of the phase).
                Color.black
            case .failed(let message):
                centered { failed(message) }
            }
        } else if runner.isRunning {
            centered {
                Text("Another VM is running. Stop it first: crate runs one VM at a time.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
            }
        } else {
            centered { ProgressView().controlSize(.large) }
        }
    }

    /// The VM's screen. With iPhone Duo folded like a laptop it sits above the
    /// fold, as wide as the display, and the keyboard, when it's up, below.
    /// In full screen it goes to every edge of the display, under the camera
    /// too.
    private var display: some View {
        GeometryReader { proxy in
            let open = Self.aboveFold(in: proxy, after: folds)
            DisplayView(bridge: runner.display, showsKeyboard: $showsKeyboard,
                        hasPicture: $hasPicture, openRegion: open,
                        keysTop: Self.laptopFold(in: proxy, after: folds)?.maxY,
                        touchscreenEnabled: machine.usesTouchscreen,
                        performanceDisplay: machine.usesPerformanceDisplay)
                .onChange(of: open) { _, open in
                    foldedLikeLaptop = open != nil
                    Self.log(open, in: proxy.size)
                }
        }
        // The keyboard covers the desktop rather than resizing it, which the
        // guest would redo its layout for.
        .ignoresSafeArea(.keyboard)
        .modifier(UnderSideBar(isOn: isOpen && machine.isFullWidthInLandscape))
        // Every region: the keyboard's too, which takes the home indicator's
        // strip while it's up, so the view keeps its size under it.
        .ignoresSafeArea(.all, edges: isFullScreen ? .all : [])
        .overlay {
            Color.white
                .opacity(flash ? 0.7 : 0)
                .ignoresSafeArea(.all, edges: isFullScreen ? .all : [])
                .allowsHitTesting(false)
        }
        .overlay {
            if !hasPicture {
                VStack(spacing: 12) {
                    ProgressView().controlSize(.large)
                    Text(isRestarting ? "Restarting \(machine.name)…" : "Starting the desktop…")
                        .font(.headline)
                    Text("The terminal shows the boot.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    /// The console. With iPhone Duo folded like a laptop it sits above the
    /// fold, and the keyboard comes up below it as the iPhone folds; put
    /// away, it stays away until the next fold.
    private var console: some View {
        GeometryReader { proxy in
            let open = Self.aboveFold(in: proxy, after: folds)
            ConsoleView(bridge: runner.console, keyboardRequests: keyboardRequests,
                        openHeight: open?.height,
                        keysTop: Self.laptopFold(in: proxy, after: folds)?.maxY)
                .onChange(of: open, initial: true) { _, open in
                    foldedLikeLaptop = open != nil
                    Self.log(open, in: proxy.size)
                    if open != nil, keyboardRaisedAtFold != folds {
                        keyboardRaisedAtFold = folds
                        keyboardRequests += 1
                    }
                }
        }
        .ignoresSafeArea(.keyboard, edges: foldedLikeLaptop ? .bottom : [])
    }

    /// With iPhone Duo half open like a laptop (the fold across the view),
    /// the part above the fold, where the VM's screen or console goes, the
    /// keyboard below. Nil otherwise, including half open like a book: then
    /// they span the fold, the smaller change. `folds` is read so this is
    /// asked again each time the hinge moves.
    private static func aboveFold(in proxy: GeometryProxy, after folds: Int) -> CGRect? {
        // With the keyboard up the view may already end above it.
        laptopFold(in: proxy, after: folds).map {
            CGRect(x: 0, y: 0, width: proxy.size.width, height: min($0.minY, proxy.size.height))
        }
    }

    /// The fold itself, across the view, with iPhone Duo half open like a
    /// laptop; nil otherwise.
    private static func laptopFold(in proxy: GeometryProxy, after folds: Int) -> CGRect? {
        guard #available(iOS 27.1, *) else { return nil }
        for fold in proxy.reservedRegions(kind: .division) where fold.isActive {
            let frame = fold.frame
            if frame.width > frame.height, frame.minY > proxy.size.height / 4 {
                return frame
            }
        }
        return nil
    }

    /// The fold, for the log: the simulator can't fold, so a fold on the
    /// device is checked from there.
    private static func log(_ open: CGRect?, in size: CGSize) {
        AppLog.write(open.map { "fold: \(Int($0.height)) of \(Int(size.height)) pt above it" }
                     ?? "fold: none across, \(Int(size.width))x\(Int(size.height)) pt")
    }

    private func centered(@ViewBuilder _ content: () -> some View) -> some View {
        content()
            .padding(24)
            .frame(maxWidth: 380)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var needsJIT: some View {
        VStack(spacing: 14) {
            Image(systemName: "bolt.slash.fill")
                .font(.system(size: 44))
                .foregroundStyle(.yellow)
            Text("JIT Is Off")
                .font(.title2.bold())
            Text("crate needs JIT to run \(machine.name). Turn it on, then the VM starts.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button {
                Task { await jit.turnOn(JITMethod(rawValue: jitMethod) ?? .standard) }
            } label: {
                if jit.isTurningOn {
                    ProgressView().frame(maxWidth: .infinity)
                } else {
                    Label("Turn On JIT", systemImage: "bolt.fill")
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
            .disabled(jit.isTurningOn)
        }
        .padding(24)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
    }

    /// What went wrong, if the VM failed, with Start Again.
    private func failed(_ message: String) -> some View {
        VStack(spacing: 14) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 40))
                .foregroundStyle(.orange)
            Text(message)
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
            Button {
                fullScreen = true
                boot()
            } label: {
                Label("Start Again", systemImage: "play.fill")
                    .font(.headline)
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .buttonBorderShape(.capsule)
            .controlSize(.large)
        }
    }

    /// Debug builds pretending JIT is on: a pretend boot, over the screenshot
    /// the display then shows as the VM's screen.
    private var pretendBoot: some View {
        ZStack {
            MachineScreenshot(machine: machine)
                .aspectRatio(4 / 3, contentMode: .fit)
                .padding()
                .opacity(0.3)
                .blur(radius: 6)
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.large)
                Text("Starting \(machine.name)…")
                    .font(.headline)
            }
        }
    }

    /// The thumbnail's corner: the bottom-left one, unless full screen's
    /// button is there.
    private var thumbnailOnTrailing: Bool {
        isFullScreen && menuCorner == .bottomLeading
    }

    private func boot() {
        guard jit.isOn else { return }
        bootAttempted = true
        guard let region = jit.region else {
            Task {
                try? await Task.sleep(for: .seconds(1.5))
                #if DEBUG
                if let name = machine.screenshot, let image = UIImage(named: name)?.cgImage {
                    runner.display.pretend(image)
                }
                runner.console.pretend("\r\nDebian GNU/Linux 13 debian ttyAMA0\r\n\r\ndebian login: ")
                #endif
                withAnimation { pretendRunning = true }
            }
            return
        }
        // Already running this VM (the screen reopened), or another one.
        guard !runner.isRunning else { return }
        runner.start(machine, region: region, budget: jit.budget)
        store.markStarted(machine)
    }

    /// The screen as it is goes to the VM's card first: what was showing
    /// when it stopped is its preview on Home.
    private func stop() {
        savePreview()
        if pretendRunning {
            pretendRunning = false
            dismiss()
            return
        }
        runner.stop()
    }

    private func savePreview() {
        guard let image = runner.display.snapshot() else { return }
        let machine = machine, store = store
        Task {
            if await MachinePreview.save(image, to: GuestFiles(for: machine).preview) {
                store.previewSaved(machine)
            }
        }
    }
}

/// Follows iPhone Duo's hinge: counts its changes, so what reads the reserved
/// regions is asked again as the fold comes and goes, and says whether it's
/// open.
private struct FollowsHinge: ViewModifier {
    @Binding var folds: Int
    @Binding var isOpen: Bool

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *) {
            content.modifier(HingeReader(folds: $folds, isOpen: $isOpen))
        } else {
            content
        }
    }
}

@available(iOS 27.1, *)
private struct HingeReader: ViewModifier {
    @Binding var folds: Int
    @Binding var isOpen: Bool
    @State private var status: DeviceHinge.Status?

    func body(content: Content) -> some View {
        content.onHingeChange { _, new in
            // No hinge means this view stopped getting updates as it moves,
            // not that the hinge went: compared with the last one there was.
            guard let hinge = new.hinge, hinge.status != status else { return }
            status = hinge.status
            isOpen = hinge.status != .closed
            AppLog.write("hinge: \(hinge.status)")
            folds += 1
        }
    }
}

/// With iPhone Duo open and the bars down the side (its inner display in
/// landscape), the VM's screen runs on under them to the display's edge, the
/// bar's buttons over it: the guide allows the full width for a screen that
/// doesn't scroll. Not when it's closed: the outer display's camera is in
/// that column.
private struct UnderSideBar: ViewModifier {
    let isOn: Bool

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *) {
            content.modifier(UnderVerticalBar(isOn: isOn))
        } else {
            content
        }
    }
}

@available(iOS 27.1, *)
private struct UnderVerticalBar: ViewModifier {
    let isOn: Bool
    @Environment(\.toolbarVerticalEdge) private var verticalEdge

    func body(content: Content) -> some View {
        content.ignoresSafeArea(.container, edges: edges)
    }

    private var edges: Edge.Set {
        guard isOn, let verticalEdge else { return [] }
        return verticalEdge == .leading ? .leading : .trailing
    }
}

/// The VM's name as the title, except where iOS puts the bars down the side,
/// on iPhone Duo: a title there is a strip of its own across the top, height
/// the VM's screen and console need more.
private struct MachineTitle: ViewModifier {
    let title: String

    func body(content: Content) -> some View {
        if #available(iOS 27.1, *) {
            content.modifier(TitleUnlessBarsVertical(title: title))
        } else {
            content.navigationTitle(title)
        }
    }
}

@available(iOS 27.1, *)
private struct TitleUnlessBarsVertical: ViewModifier {
    let title: String
    @Environment(\.toolbarVerticalEdge) private var verticalEdge

    func body(content: Content) -> some View {
        content
            .navigationTitle(title)
            .toolbar(removing: verticalEdge == nil ? nil : .title)
    }
}
