// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Run Tests/test-display-bridge.sh on an Apple silicon Mac.
import CoreGraphics
import CrateEngine
import Foundation

enum AppLog { static func write(_ text: String) {} }

@main @MainActor enum DisplayBridgeTests {
    static func main() async {
        let bridge = DisplayBridge()
        var app: CGImage?
        var external: CGImage?
        bridge.connect(.app) { app = $0 }
        bridge.connect(.external) { external = $0 }
        var retained: [(CGImage, [UInt8])] = []
        var expected = [UInt8]()
        for (index, values) in [
            (17, 9, 80, 2, 2, 1, 1),
            (17, 9, 80, 1, 2, 7, 3),
            (17, 9, 68, 15, 8, 10, 3),
            (17, 9, 68, 0, 0, 17, 9),
            (13, 5, 52, 0, 0, 0, 0),
            (13, 5, 60, 9, 3, 2, 2),
        ].enumerated() {
            let (w, h, stride, x, y, dw, dh) = values
            var input = (0..<(stride * h)).map { UInt8(truncatingIfNeeded: $0 * 31 + (index + 1) * 23) }
            let resized = expected.count != w * h * 4
            if resized { expected = .init(repeating: 0, count: w * h * 4) }
            for row in 0..<h {
                for column in 0..<(w * 4) {
                    if resized || ((y..<(y + dh)).contains(row) && (x..<(x + dw)).contains(column / 4)) {
                        expected[row * w * 4 + column] = input[row * stride + column]
                    }
                }
            }
            input.withUnsafeBufferPointer { bytes in
                var f = crate_frame(
                    width: UInt32(w), height: UInt32(h), stride: UInt32(stride), pixels: bytes.baseAddress,
                    dirty_x: UInt32(x), dirty_y: UInt32(y), dirty_width: UInt32(dw), dirty_height: UInt32(dh))
                let callbacks = bridge.callbacks
                callbacks.frame!(callbacks.context, 0, &f)
            }
            _ = input.withUnsafeMutableBytes { buf in
                buf.initializeMemory(as: UInt8.self, repeating: 0xF0)
            }
            await withCheckedContinuation { c in DispatchQueue.main.async { c.resume() } }
            precondition(app != nil && app === external && app!.width == w && app!.height == h)
            retained.append((app!, expected))
            retained.append((bridge.snapshot()!, expected))
            for (image, ref) in retained {
                precondition((image.dataProvider!.data! as Data) == Data(ref))
            }
            if index == 3 {
                bridge.disconnect(.app)
                app = nil
                bridge.connect(.app) { app = $0 }
                precondition((app!.dataProvider!.data! as Data) == Data(expected))
            }
        }
        bridge.reset()
        precondition(bridge.snapshot() == nil && app == nil && external == nil)
        print(
            "PASS stride, clipping, resize, two viewers, callback source lifetime, reconnect, retained snapshots, reset"
        )
    }
}
