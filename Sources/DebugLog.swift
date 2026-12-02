import Foundation

/// You have no Xcode debugger attached, so print() goes nowhere you can see.
/// Everything important writes here instead, and ContentView shows it.
///
/// This matters most for the intents: they run when your app is not on
/// screen, sometimes when the phone is locked. Without this you cannot tell
/// whether the stop intent ran at all.
enum DebugLog {

    private static let url: URL = {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        return dir.appendingPathComponent("debug.log")
    }()

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    private static let queue = DispatchQueue(label: "debuglog")

    static func write(_ message: String) {
        let line = "\(formatter.string(from: Date()))  \(message)\n"
        print(line, terminator: "")

        queue.sync {
            guard let data = line.data(using: .utf8) else { return }
            if let handle = try? FileHandle(forWritingTo: url) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: data)
            } else {
                try? data.write(to: url)
            }
        }
    }

    static func read() -> String {
        (try? String(contentsOf: url, encoding: .utf8)) ?? "(empty)"
    }

    static func clear() {
        try? FileManager.default.removeItem(at: url)
    }
}
