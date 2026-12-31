import Foundation

enum SignedCacheFixture {
    static func create(_ home: URL, folder: String, id: String, cache: Bool = true) throws {
        let fm = FileManager.default
        let app = home.appending(path: "Applications/\(folder).app")
        let contents = app.appending(path: "Contents")
        try fm.createDirectory(at: contents.appending(path: "MacOS"), withIntermediateDirectories: true)
        try fm.createDirectory(at: home.appending(path: ".Trash"), withIntermediateDirectories: true)
        let info = ["CFBundleIdentifier": id, "CFBundlePackageType": "APPL", "CFBundleExecutable": "Example"]
        try PropertyListEncoder().encode(info).write(to: contents.appending(path: "Info.plist"))
        try fm.copyItem(at: URL(filePath: "/usr/bin/true"), to: contents.appending(path: "MacOS/Example"))
        let sign = Process()
        sign.executableURL = URL(filePath: "/usr/bin/codesign")
        sign.arguments = ["--force", "--sign", "-", "--timestamp=none", app.path]
        try sign.run()
        sign.waitUntilExit()
        guard sign.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        if cache {
            let dir = home.appending(path: "Library/Application Support/\(folder)/GPUCache")
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            for file in ["index", "data_0"] {
                try Data(repeating: 5, count: 4096).write(to: dir.appending(path: file))
            }
        }
    }
}
