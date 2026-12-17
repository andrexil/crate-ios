// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Boot-time settings for the Files folder in a systemd guest with davfs2.
enum GuestFolderMount {
    static let mountPoint = "/mnt/ios"

    /// The endpoint is valid for this VM run. Keep this suffix out of logs.
    static func kernelArgument(endpoint: URL) -> String? {
        guard let url = URLComponents(url: endpoint, resolvingAgainstBaseURL: false),
              url.scheme == "http", url.host == "10.0.2.2",
              let port = url.port, (1...65535).contains(port),
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil
        else { return nil }

        let path = url.percentEncodedPath
        // The server gives each session a hexadecimal token in a single directory.
        guard path.range(of: #"^/[0-9a-f]+/$"#, options: .regularExpression) != nil else { return nil }

        // systemd-fstab-generator splits on ":" and C-unescapes each field.
        let source = #"http\x3a//10.0.2.2\x3a"# + String(port) + path
        let configName = "crate-davfs.conf"
        // The endpoint authorizes by URL. Flush closed files promptly so iOS
        // sees Linux edits while the selected folder is still accessible.
        let config = "ask_auth 0\ndelay_upload 0\ndir_refresh 1\n"
        let credential = "systemd.set_credential_binary=" + configName + ":" + Data(config.utf8).base64EncodedString()
        // Crate's catalog creates the first regular Linux user with UID 1000.
        let options = "rw,nodev,nosuid,noexec,_netdev,nofail,x-systemd.automount,x-systemd.mount-timeout=10s,"
            + "uid=1000,gid=1000,file_mode=0600,dir_mode=0700,conf=/run/credentials/@system/" + configName
        return credential + " systemd.mount-extra=" + source + ":" + mountPoint + ":davfs:" + options
    }
}
