import Foundation

public enum PathFormatting {
    /// `/Users/sam/app/src/main.rs` in `/Users/sam/app` → `src/main.rs`; other paths as `short(_:)`.
    public static func relative(_ path: String, to folder: String?) -> String {
        if let folder, !folder.isEmpty, path.hasPrefix(folder + "/") {
            return String(path.dropFirst(folder.count + 1))
        }
        return short(path)
    }

    /// `/Users/sam/code/app` → `~/code/app`.
    public static func short(_ path: String) -> String {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count > 3, parts[1] == "Users" else { return path }
        return "~/" + parts.dropFirst(3).joined(separator: "/")
    }
}
