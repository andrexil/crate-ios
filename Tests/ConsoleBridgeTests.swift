// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

// Run Tests/test-console-bridge.sh on macOS with the CrateEngine headers.
import CrateEngine
import Foundation

enum AppLog { static let isOn = false }

// The test injects guest output through the real callbacks. It needs no live VM.
@_cdecl("crate_console_write")
func unexpectedInput(_ machine: OpaquePointer?, _ index: UInt32,
                     _ bytes: UnsafePointer<UInt8>?, _ count: Int) -> Int {
    fatalError("Unexpected guest input")
}

@main
enum ConsoleBridgeTests {
    @MainActor
    static func main() async {
        let bridge = ConsoleBridge()
        let capacity = 1 << 20
        var expected = [UInt8]()
        func output(_ bytes: [UInt8]) {
            let callbacks = bridge.callbacks
            bytes.withUnsafeBufferPointer {
                callbacks.output!(callbacks.context, 0, $0.baseAddress, $0.count)
            }
            expected.append(contentsOf: bytes)
        }
        func replay() -> [UInt8] {
            var snapshot: [UInt8]?
            bridge.connect { bytes in
                precondition(snapshot == nil)
                snapshot = bytes
            }
            bridge.disconnect()
            let observed = snapshot ?? []
            precondition(observed.elementsEqual(expected.suffix(capacity)))
            return observed
        }
        func drain() async {
            await withCheckedContinuation { done in
                DispatchQueue.main.async { done.resume() }
            }
        }

        precondition(replay().isEmpty)
        let initial = (0..<(capacity - 1)).map { UInt8(truncatingIfNeeded: $0 % 251) }
        output(initial)
        precondition(replay() == initial)
        output([255])
        let retained = replay()
        for byte: UInt8 in 0..<17 { output([byte]) }
        _ = replay()
        output(Array(initial.dropLast(22)))
        output(Array(0...63)) // One write crosses the end of the backing store.
        _ = replay()
        output(initial + Array(0...127)) // Even a single callback can exceed the limit.
        _ = replay()
        precondition(retained == initial + [255])

        // A new viewer gets the replay once, including output pending for the old one.
        var live = [UInt8]()
        bridge.connect { live.append(contentsOf: $0) }
        precondition(live.elementsEqual(expected.suffix(capacity)))
        live.removeAll()
        output([1, 2])
        output([3])
        await drain()
        precondition(live == [1, 2, 3])
        output([4])
        bridge.disconnect()
        output([5])
        var reconnected = [UInt8]()
        bridge.connect { reconnected.append(contentsOf: $0) }
        await drain()
        precondition(live == [1, 2, 3])
        precondition(reconnected.elementsEqual(expected.suffix(capacity)))

        reconnected.removeAll()
        output([6])
        bridge.reset()
        expected.removeAll()
        output([7])
        await drain()
        precondition(reconnected == [7])
        precondition(replay() == [7])
        print("ConsoleBridge: PASS")
    }
}
