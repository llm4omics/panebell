import Foundation

// A dashboard group can include many producers and many runs of each producer.
// History rows may omit the group, so keep the registration by project ID.
struct CompletionProjectGroup: Codable, Equatable {
    struct Binding: Codable, Hashable {
        let session: String
        let name: String
    }

    let id: String
    let label: String
    let window: Binding?

    init?(_ row: [String: Any]) {
        guard let id = row["group_id"] as? String,
              !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, id != "other" else { return nil }
        self.id = id
        let text = (row["group_label"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        label = text.flatMap { $0.isEmpty ? nil : $0 } ?? id
        if let fields = row["group_tmux_window"] as? [String: Any],
           let session = fields["session"] as? String, !session.isEmpty,
           let name = fields["name"] as? String, !name.isEmpty {
            window = Binding(session: session, name: name)
        } else {
            window = nil
        }
    }
}

struct CompletionWindows: Equatable {
    struct Window: Hashable {
        let target: String
        let name: String
    }

    private var byPane = [String: Set<Window>]()
    private var byName = [CompletionProjectGroup.Binding: Set<Window>]()

    init(_ panes: [[String: Any]] = []) {
        for row in panes {
            guard let session = row["session"] as? String, !session.isEmpty,
                  !session.contains("__mac"), !session.hasPrefix("pb-view-"),
                  let index = row["window"] as? Int, index >= 0,
                  row["state"] as? String != "ended",
                  let pane = row["task_id"] as? String, !pane.isEmpty else { continue }
            let name = row["name"] as? String ?? ""
            let window = Window(target: "\(session):\(index)", name: name)
            byPane[pane, default: []].insert(window)
            byName[.init(session: session, name: name), default: []].insert(window)
        }
    }

    // Never merge unrelated windows on the basis of a shared title, path or prefix.
    func scope(_ notice: CompletionNotice, groups: [String: CompletionProjectGroup]?) -> CompletionBatch.Scope {
        if notice.key.hasPrefix("app/") { return .single(notice.key) }
        if let project = notice.project, !project.isEmpty {
            guard let group = groups?[project] else { return .project(project) }
            if let binding = group.window, let matches = byName[binding],
               matches.count == 1, let window = matches.first { return .window(window) }
            return .group(group.id)
        }
        if let id = notice.paneID, let matches = byPane[id],
           matches.count == 1, let window = matches.first { return .window(window) }
        return .single(notice.key)
    }
}

struct CompletionBatch {
    enum Scope: Hashable {
        case window(CompletionWindows.Window)
        case group(String)
        case project(String)
        case single(String)
    }

    let scope: Scope
    let label: String
    let entries: [CompletionNotice]

    var subject: String {
        switch scope {
        case .window: return "本窗口"
        case .group: return "本组"
        case .project: return "此任务"
        case .single: return "此条"
        }
    }
}

extension CompletionInbox {
    mutating func updateProjectGroups(_ rows: [[String: Any]]) {
        var groups = projectGroups ?? [:]
        for row in rows {
            guard let id = row["id"] as? String, !id.isEmpty, !Self.excludesProject(id) else { continue }
            groups[id] = CompletionProjectGroup(row)
        }
        projectGroups = groups.isEmpty ? nil : groups
    }

    func batches(in windows: CompletionWindows) -> [CompletionBatch] {
        let rows = unread.filter { !$0.isAppWait }.sorted { ($0.date, $0.key) > ($1.date, $1.key) }
        let grouped = Dictionary(grouping: rows) { windows.scope($0, groups: projectGroups) }
        return grouped.map { scope, entries in
            let label: String
            switch scope {
            case .window(let window):
                label = "窗口 · \(window.target) · " + ProjectFileMenus.cleanWindowDisplayName(window.name)
            case .group(let id):
                let group = entries.first?.project.flatMap { projectGroups?[$0] }
                label = "项目组 · " + (group?.label ?? id)
            case .project(let id):
                label = "任务 · " + id
            case .single:
                label = entries[0].title
            }
            return CompletionBatch(scope: scope, label: label, entries: entries)
        }.sorted {
            let a = $0.entries[0], b = $1.entries[0]
            return (a.date, a.key) > (b.date, b.key)
        }
    }

    // Revalidate the displayed keys. Polls can deliver new results, move a session
    // or reassign a project while the menu or a modal detail panel is open.
    mutating func read(_ batch: CompletionBatch, in windows: CompletionWindows) {
        let keys = Set(batch.entries.map(\.key))
        let groups = projectGroups
        read { !$0.isAppWait && keys.contains($0.key) && windows.scope($0, groups: groups) == batch.scope }
    }
}

// Both transports complete on the main thread. Keep a burst of receipts from
// starting hundreds of HTTP requests or SSH helpers at once. A failed ID stays
// in the persisted inbox until the next refresh, without blocking later IDs.
final class CompletionReadSync {
    private let limit: Int
    private var active = false

    init(limit: Int) { self.limit = limit }

    func drain(pending: @escaping () -> [String],
               send: @escaping (String, @escaping (Bool) -> Void) -> Void,
               commit: @escaping (Set<String>) -> Bool) {
        guard !active else { return }
        active = true
        var attempted = Set<String>()
        func advance() {
            let ids = Array(pending().lazy.filter { !attempted.contains($0) }.prefix(limit))
            guard !ids.isEmpty else { active = false; return }
            attempted.formUnion(ids)
            var remaining = ids.count
            var delivered = Set<String>()
            for id in ids {
                send(id) { ok in
                    if ok { delivered.insert(id) }
                    remaining -= 1
                    guard remaining == 0 else { return }
                    if delivered.isEmpty || commit(delivered) { advance() }
                    else { self.active = false }
                }
            }
        }
        advance()
    }

    static func selfTest() -> Bool {
        let sync = CompletionReadSync(limit: 2)
        var pending = ["a", "b", "c", "d"]
        var requests = [String]()
        var callbacks = [(Bool) -> Void]()
        func start() {
            sync.drain(pending: { pending }, send: { id, reply in
                requests.append(id)
                callbacks.append(reply)
            }, commit: { delivered in
                pending.removeAll { delivered.contains($0) }
                return true
            })
        }
        start()
        pending.append("e")
        start()
        guard requests == ["a", "b"] else { return false }
        callbacks[1](true)
        callbacks[0](false)
        guard requests == ["a", "b", "c", "d"], pending == ["a", "c", "d", "e"] else { return false }
        callbacks[2](true)
        callbacks[3](true)
        guard requests.last == "e" else { return false }
        callbacks[4](true)
        guard pending == ["a"], requests.count == 5 else { return false }
        start()
        guard requests.count == 6, requests.last == "a" else { return false }
        callbacks[5](true)
        print("PASS bounded read delivery, concurrent additions and retry on next refresh")
        return pending.isEmpty
    }
}
