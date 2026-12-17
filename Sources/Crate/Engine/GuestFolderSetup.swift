// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

enum GuestFolderSetup {
    static let command: String? = {
        guard let url = Bundle.main.url(forResource: "SharedFolderSetup", withExtension: "sh"),
              let script = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        // Keep the shell text readable. Quoting the whole script also makes
        // the paste one command without relying on bracketed paste mode.
        return "sh -c '" + script.replacingOccurrences(of: "'", with: "'\"'\"'") + "'"
    }()
}
