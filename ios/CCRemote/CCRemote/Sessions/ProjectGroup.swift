import CCRemoteCore
import Foundation

/// Sessions of one folder, the way Claude Code's sidebar groups them.
struct ProjectGroup: Identifiable {
    /// The folder's path, or the transcript folder name when no path is recorded.
    let id: String
    let name: String
    let sessions: [SessionInfo]

    /// Groups newest first, by their most recent session.
    static func group(_ sessions: [SessionInfo]) -> [ProjectGroup] {
        var order: [String] = []
        var byFolder: [String: [SessionInfo]] = [:]
        for session in sessions.sorted(by: { $0.updatedAtMs > $1.updatedAtMs }) {
            let key = session.cwd ?? session.project
            if byFolder[key] == nil {
                order.append(key)
            }
            byFolder[key, default: []].append(session)
        }
        return order.map { key in
            let sessions = byFolder[key] ?? []
            return ProjectGroup(id: key, name: sessions.first?.folderName ?? key, sessions: sessions)
        }
    }
}
