// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import CoreGraphics
import CrateEngine
import Foundation

/// The VM's screen, between crate's GPU thread and the display view, and the
/// view's input on its way back in.
///
/// crate hands over a frame with the part that changed marked: that part is
/// copied into a buffer of the whole screen, and the main thread is handed a
/// picture of it, a frame at a time however fast they come. Up to two viewers
/// are handed the same picture: the app's own view, and an external display
/// (ExternalDisplay). crate makes frames only while the display is active,
/// which it is while either viewer shows it.
final class DisplayBridge: @unchecked Sendable {
    /// Who's showing the screen.
    enum Viewer: Hashable {
        /// The display view, on the iPhone or iPad itself.
        case app
        /// A connected display, while it shows the VM's screen.
        case external
    }

    private let lock = NSLock()
    /// Main-thread only: cap the guest desktop at 1368 px on the long side,
    /// so fewer pixels are drawn, read back and copied every frame.
    var performanceDisplay = false
    private var machine: OpaquePointer?
    /// The machine's one display.
    private let index: UInt32 = 0

    private var pixels = Data()
    private var width = 0
    private var height = 0
    private var flushScheduled = false
    /// Each viewer's, handed the screen as it is now, or nil once there's none.
    private var sinks: [Viewer: @MainActor (CGImage?) -> Void] = [:]
    private var wantsActive = false
    /// The VM's own size and a few common ones, offered after the preferred
    /// size.
    private var otherModes: [crate_display_mode] = []
    /// The size that fits the view, once it has one.
    private var fitted: crate_display_mode?
    /// The external display's size, while it shows the screen: offered
    /// instead of the view's, which is kept meanwhile for when it goes.
    private var external: crate_display_mode?
    /// What the guest is offered first.
    private var preferred: crate_display_mode? { external ?? fitted }
    /// What the guest was last offered, so the same offer isn't made twice.
    private var offered: crate_display_mode?
    /// See pointerPosition.
    private var lastPointer = CGPoint(x: 0.5, y: 0.5)

    /// For crate_config_add_display; `self` outlives the machine.
    var callbacks: crate_display_callbacks {
        crate_display_callbacks(
            size: MemoryLayout<crate_display_callbacks>.size,
            context: Unmanaged.passUnretained(self).toOpaque(),
            frame: { context, _, frame in
                guard let context, let frame else { return }
                Unmanaged<DisplayBridge>.fromOpaque(context).takeUnretainedValue().take(frame.pointee)
            })
    }

    func attach(machine: OpaquePointer) {
        let active = lock.withLock { () -> Bool in
            self.machine = machine
            return wantsActive
        }
        if active { crate_display_set_active(machine, index, true) }
        offerModes()
    }

    // MARK: - The guest's size

    /// The sizes for a new machine: the external display's first, if one is
    /// showing the screen, or else the one that fits the view, if the view has
    /// been laid out; then `others`, which later offers keep.
    func modes(after others: [crate_display_mode]) -> [crate_display_mode] {
        lock.withLock {
            otherModes = others
            offered = preferred
            return list()
        }
    }

    /// The view is `points` big, in a window `window` big: the guest is offered
    /// a desktop of the view's shape in landscape, and switches to it if it
    /// follows its display's preferred mode, as a guest does by default.
    ///
    /// In portrait it gets the desktop it had in landscape in a window this
    /// size, remembered (or, before there's been one, the portrait view's sides
    /// swapped), so turning the iPhone changes nothing: the desktop sits
    /// letterboxed. Folding it, a window of another size, offers a new one.
    ///
    /// Without a window, `points` is all there is to fill (iPhone Duo folded
    /// like a laptop, the desktop above the fold): it gets that shape, and
    /// nothing is remembered, so unfolding brings back the desktop it had.
    @MainActor
    func fit(_ points: CGSize, window: CGSize?) {
        let mode: crate_display_mode
        let performance = performanceDisplay
        if let window {
            let key = "display.landscape.\(performance ? "fast." : "")\(Int(max(window.width, window.height)))x\(Int(min(window.width, window.height)))"
            if points.width >= points.height {
                guard let fitted = Self.mode(fitting: points, performance: performance) else { return }
                UserDefaults.standard.set([Int(fitted.width), Int(fitted.height)], forKey: key)
                mode = fitted
            } else if let saved = UserDefaults.standard.array(forKey: key) as? [Int], saved.count == 2 {
                mode = crate_display_mode(width: UInt32(saved[0]), height: UInt32(saved[1]))
            } else {
                guard let swapped = Self.mode(fitting: points, performance: performance) else { return }
                mode = swapped
            }
        } else {
            guard let fitted = Self.mode(fitting: points, performance: performance) else { return }
            mode = fitted
        }
        // Rotating or folding lays the view out more than once on the way:
        // only the size it settles on is offered.
        pendingFit?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            let (changed, deferred) = lock.withLock { () -> (Bool, Bool) in
                guard self.fitted?.width != mode.width || self.fitted?.height != mode.height else { return (false, false) }
                self.fitted = mode
                return (true, self.external != nil)
            }
            guard changed else { return }
            AppLog.write("display: \(mode.width)x\(mode.height) fits \(Int(points.width))x\(Int(points.height)) pt"
                         + (deferred ? ", offered once the external display goes" : ""))
            offerModes()
        }
        pendingFit = work
        // The first size goes at once, so a booting machine starts at it.
        let first = lock.withLock { fitted == nil }
        DispatchQueue.main.asyncAfter(deadline: .now() + (first ? 0 : 0.4), execute: work)
    }
    @MainActor private var pendingFit: DispatchWorkItem?

    /// While an external display shows the screen, the guest is offered a
    /// desktop of the display's shape and size (`pixels`, its own) instead of
    /// the view's: the iPhone or iPad is then only where the person points and
    /// types. The view's latest size is kept meanwhile, and offered again once
    /// the display goes (nil).
    @MainActor
    func fitExternal(_ pixels: CGSize?) {
        let mode = pixels.flatMap(Self.mode(forPixels:))
        let (changed, view) = lock.withLock { () -> (Bool, crate_display_mode?) in
            guard external?.width != mode?.width || external?.height != mode?.height else { return (false, nil) }
            external = mode
            return (true, fitted)
        }
        guard changed else { return }
        if let mode, let pixels {
            AppLog.write("display: \(mode.width)x\(mode.height) fits the external display's \(Int(pixels.width))x\(Int(pixels.height)) px")
        } else if let view {
            AppLog.write("display: \(view.width)x\(view.height) fits the view again")
        }
        // A display can connect, go and come back within a moment as it
        // settles (the Simulator's does): only where it ends up is offered.
        pendingExternal?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.offerModes() }
        pendingExternal = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4, execute: work)
    }
    @MainActor private var pendingExternal: DispatchWorkItem?

    /// A guest pixel for each point, so the desktop's text is the size of the
    /// app's, but at least 600 pixels on the short side, where a desktop's
    /// windows start to fit, and at most 2560 on the long one. Multiples of 8.
    /// Always landscape: a desktop is laid out for it, and in a portrait view
    /// it sits letterboxed, the same desktop as with the iPhone on its side.
    nonisolated static func mode(fitting points: CGSize, performance: Bool = false) -> crate_display_mode? {
        let short = min(points.width, points.height), long = max(points.width, points.height)
        guard short >= 100 else { return nil }
        let natural = min(max(1, 600 / short), 2560 / long)
        let scale = performance ? min(natural, 1368 / long) : natural
        return landscape(long: long, short: short, scale: scale)
    }

    /// An external display's own pixels, a guest pixel each, but at most 2560
    /// on the long side: each frame shown is read back from the GPU and copied,
    /// which at 4K costs far more than it shows. Multiples of 8, landscape.
    nonisolated static func mode(forPixels pixels: CGSize) -> crate_display_mode? {
        let short = min(pixels.width, pixels.height), long = max(pixels.width, pixels.height)
        guard short >= 100 else { return nil }
        return landscape(long: long, short: short, scale: min(1, 2560 / long))
    }

    private nonisolated static func landscape(long: CGFloat, short: CGFloat, scale: CGFloat) -> crate_display_mode {
        let round8 = { (v: CGFloat) in UInt32(max(8, (v * scale / 8).rounded() * 8)) }
        return crate_display_mode(width: round8(long), height: round8(short))
    }

    /// The preferred size first, then the others.
    private func list() -> [crate_display_mode] {
        guard let preferred else { return otherModes }
        return [preferred] + otherModes.filter { $0.width != preferred.width || $0.height != preferred.height }
    }

    /// Tells a running machine about a new preferred size.
    private func offerModes() {
        let offer = lock.withLock { () -> (OpaquePointer, [crate_display_mode])? in
            guard let machine, let preferred, !otherModes.isEmpty,
                  offered?.width != preferred.width || offered?.height != preferred.height else { return nil }
            offered = preferred
            return (machine, list())
        }
        // Outside the lock, which crate's GPU thread takes to hand over frames.
        if let (machine, modes) = offer {
            crate_display_set_modes(machine, index, modes, modes.count)
        }
    }

    /// The VM stopped: its screen goes too, so an external display still
    /// showing it, or one connected later, doesn't show a VM that's gone.
    @MainActor
    func detach() {
        lock.withLock { machine = nil }
        forgetScreen()
    }

    /// A new boot: forget the last one's screen, so a VM that never shows its
    /// display isn't taken for one showing another's.
    @MainActor
    func reset() {
        forgetScreen()
    }

    @MainActor
    private func forgetScreen() {
        let sinks = lock.withLock { () -> [@MainActor (CGImage?) -> Void] in
            pixels = Data()
            width = 0
            height = 0
            return Array(self.sinks.values)
        }
        for sink in sinks { sink(nil) }
    }

    // MARK: - The viewers' side, on the main thread

    /// Starts handing `viewer`'s `sink` pictures, and asks crate for frames if
    /// it's the first.
    @MainActor
    func connect(_ viewer: Viewer, _ sink: @escaping @MainActor (CGImage?) -> Void) {
        let machine = lock.withLock { () -> OpaquePointer? in
            let first = sinks.isEmpty
            sinks[viewer] = sink
            wantsActive = true
            return first ? self.machine : nil
        }
        if let machine { crate_display_set_active(machine, index, true) }
        if let image = picture() { sink(image) }
        if viewer == .external { onExternalChange?(true) }
    }

    /// Stops the frames once nothing shows them: they cost a copy each.
    @MainActor
    func disconnect(_ viewer: Viewer) {
        let (removed, machine) = lock.withLock { () -> (Bool, OpaquePointer?) in
            guard sinks.removeValue(forKey: viewer) != nil else { return (false, nil) }
            guard sinks.isEmpty else { return (true, nil) }
            wantsActive = false
            return (true, self.machine)
        }
        if let machine { crate_display_set_active(machine, index, false) }
        if removed, viewer == .external { onExternalChange?(false) }
    }

    /// Whether an external display shows the screen now.
    @MainActor
    var isShownExternally: Bool {
        lock.withLock { sinks[.external] != nil }
    }

    /// The app's view, told when an external display starts or stops showing
    /// the screen: meanwhile it's a trackpad for the pointer there.
    @MainActor var onExternalChange: ((Bool) -> Void)?

    /// The screen's size in pixels, once a frame has come.
    var size: CGSize {
        lock.withLock { CGSize(width: width, height: height) }
    }

    // Input, for the machine's virtio keyboard and tablet.

    func key(_ code: UInt16, down: Bool) {
        lock.withLock {
            guard let machine else { return }
            crate_input_key(machine, code, down)
        }
    }

    /// `x` and `y` from 0 to 1 across the screen.
    func pointer(x: Double, y: Double, buttons: UInt32) {
        let x = max(0, min(1, x)), y = max(0, min(1, y))
        let scale = 32767.0
        lock.withLock {
            lastPointer = CGPoint(x: x, y: y)
            guard let machine else { return }
            crate_input_pointer(machine, UInt32(x * scale), UInt32(y * scale), buttons)
        }
    }

    /// Where the guest's pointer was last put, 0 to 1 across the screen each
    /// way: kept here, which outlives the display view, so a trackpad carries
    /// on from where the pointer is after the view is made again.
    var pointerPosition: CGPoint {
        lock.withLock { lastPointer }
    }

    /// The fingers down on the direct touchscreen now: stable ids 0 to 9,
    /// positions 0 to 1 across the screen; an empty list lifts every finger.
    func touch(_ contacts: [(id: Int, x: Double, y: Double)]) {
        let points = contacts.map { contact -> crate_touch_point in
            let x = max(0, min(1, contact.x)), y = max(0, min(1, contact.y))
            return crate_touch_point(id: UInt32(contact.id), x: UInt32(x * 32767), y: UInt32(y * 32767))
        }
        lock.withLock {
            guard let machine else { return }
            if points.isEmpty {
                crate_input_touch(machine, nil, 0)
            } else {
                points.withUnsafeBufferPointer { buffer in
                    crate_input_touch(machine, buffer.baseAddress, buffer.count)
                }
            }
        }
    }

    /// The pen on the stylus tablet: positions 0 to 1 across the screen,
    /// pressure 0 to 1, tilt components in -9000 to 9000, and whether the tip
    /// touches the screen.
    func pen(x: Double, y: Double, pressure: Double, tiltX: Int, tiltY: Int, touching: Bool) {
        let x = max(0, min(1, x)), y = max(0, min(1, y))
        let pressure = UInt32(max(0, min(1, pressure)) * 4095)
        let tiltX = Int32(max(-9000, min(9000, tiltX)))
        let tiltY = Int32(max(-9000, min(9000, tiltY)))
        lock.withLock {
            guard let machine else { return }
            crate_input_pen(machine, UInt32(x * 32767), UInt32(y * 32767),
                            pressure, tiltX, tiltY, touching)
        }
    }

    func scroll(dx: Int32, dy: Int32) {
        lock.withLock {
            guard let machine else { return }
            crate_input_scroll(machine, dx, dy)
        }
    }

    // MARK: - crate's side, on the GPU's thread

    private func take(_ frame: crate_frame) {
        guard let source = frame.pixels else { return }
        lock.withLock {
            let w = Int(frame.width), h = Int(frame.height)
            let stride = Int(frame.stride)
            guard w > 0, h > 0, stride >= w * 4, h <= Int.max / stride else { return }
            let resized = w != width || h != height
            let x = resized ? 0 : Int(frame.dirty_x)
            let y = resized ? 0 : Int(frame.dirty_y)
            let columns = resized ? w : min(Int(frame.dirty_width), w - x)
            let rows = resized ? h : min(Int(frame.dirty_height), h - y)
            guard columns > 0, rows > 0 else { return }
            if resized {
                width = w
                height = h
                AppLog.write("display: \(w)x\(h)")
            }
            if columns == w && rows == h && stride == w * 4 {
                // A whole frame replaces the old one in one copy.
                pixels = Data(bytes: source, count: stride * h)
            } else {
                if resized { pixels = Data(count: w * h * 4) }
                pixels.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                    guard let base = buffer.baseAddress else { return }
                    for row in y..<(y + rows) {
                        let from = source.advanced(by: row * stride + x * 4)
                        let to = base.advanced(by: (row * w + x) * 4)
                        to.copyMemory(from: from, byteCount: columns * 4)
                    }
                }
            }
            guard !sinks.isEmpty, !flushScheduled else { return }
            flushScheduled = true
            DispatchQueue.main.async { self.flush() }
        }
    }

    /// Both viewers receive the same immutable picture.
    @MainActor
    private func flush() {
        let sinks = lock.withLock { () -> [@MainActor (CGImage?) -> Void] in
            flushScheduled = false
            return Array(self.sinks.values)
        }
        guard !sinks.isEmpty, let image = picture() else { return }
        for sink in sinks { sink(image) }
    }

    /// The screen so far, at the guest's own size: what a screenshot is of.
    func snapshot() -> CGImage? { picture() }

    #if DEBUG
    /// Debug builds pretending JIT is on: `image` as the screen, so the
    /// display can be tried without a VM. It goes to any viewer already
    /// showing the screen, as a frame would: an external display is.
    @MainActor
    func pretend(_ image: CGImage) {
        defer { flush() }
        lock.withLock {
            width = image.width
            height = image.height
            pixels = Data(count: width * height * 4)
            pixels.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) in
                let context = CGContext(data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                                        bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
                context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
            }
        }
    }
    #endif

    /// Capture the dimensions and pixels together. Data's value semantics
    /// let the GPU thread keep drawing while a viewer holds this picture.
    private func picture() -> CGImage? {
        let (data, width, height) = lock.withLock { (pixels, self.width, self.height) }
        guard width > 0, height > 0, let provider = CGDataProvider(data: data as CFData) else { return nil }
        // Red, green, blue, unused: as crate lays a pixel out.
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
