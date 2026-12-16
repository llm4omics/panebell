import AppKit

/// Unlike a terminal prompt, a desktop app's question may have no associated tmux pane.
struct AppActivity: Decodable {
    struct Row: Decodable {
        let agent: String
        let sid: String
        let event: String
        let state: String
        let stamp: Double
    }
    let sampled: Double
    let sources: [String: String]
    let rows: [Row]

    static func decode(_ data: Any?) -> AppActivity? {
        guard let raw = data as? [String: Any], let bytes = try? JSONSerialization.data(withJSONObject: raw),
              let feed = try? JSONDecoder().decode(Self.self, from: bytes),
              feed.sampled.isFinite, feed.rows.count <= 128 else { return nil }
        return feed
    }

    func summary(_ origin: String) -> String {
        ["dsh", "t3code", "opencode"].map { "\($0)_\(origin)=\(sources[$0] ?? "off")" }.joined(separator: " ")
    }

    func merge(origin: String, inbox: inout CompletionInbox, now: Date) {
        guard sampled <= now.timeIntervalSince1970 + 30,
              sampled >= (inbox.appSampled?[origin] ?? 0) else { return }
        var active = Set<String>()
        for row in rows {
            guard ["dsh", "t3code", "opencode"].contains(row.agent), sources[row.agent] == "ready",
                  row.stamp.isFinite, row.stamp > 0, row.stamp <= sampled + 30,
                  [row.sid, row.event].allSatisfy({
                      $0.range(of: #"^[0-9a-f]{32}$"#, options: .regularExpression) != nil
                  }) else { continue }
            let scope = "app/\(origin)/\(row.agent)/\(row.sid)/"
            guard active.insert(scope).inserted else { continue }
            let title: String?
            switch row.state {
            case "question": title = "等待回答"
            case "permission": title = "等待确认"
            case "done": title = "本轮已完成"
            case "error": title = "本轮执行失败"
            case "working", "idle": title = nil
            default: continue
            }
            let waiting = row.state == "question" || row.state == "permission"
            let key = scope + (waiting ? "wait/" : "result/") + row.event
            inbox.unread.removeAll { $0.key.hasPrefix(scope) && $0.key != key }
            let date = Date(timeIntervalSince1970: row.stamp)
            guard let title, date >= inbox.installedAt else { continue }
            let name = row.agent == "dsh" ? "DSH" : row.agent == "opencode" ? "OpenCode" : "T3 Code"
            let location = origin == "mac" ? "Mac" : "主机"
            let detail = waiting ? "请回到\(location)上的 \(name) 处理。关闭此提醒不会提交回答或批准操作。"
                                 : "请在\(location)上的 \(name) 查看详情。"
            inbox.receive(CompletionNotice(key: key, title: "\(name)（\(location)）· \(title)",
                                           detail: detail, date: date), announce: true)
        }
        // Persist the ordering fence only across actual changes, not every poll.
        if !active.isEmpty {
            var last = inbox.appSampled ?? [:]
            last[origin] = sampled
            inbox.appSampled = last
        }
    }

    static func selfTest() -> Bool {
        let now = Date()
        var box = CompletionInbox()
        box.installedAt = now.addingTimeInterval(-60)
        func apply(_ state: String, _ id: Int, origin: String = "mac") {
            let r = Row(agent: "dsh", sid: String(repeating: "a", count: 32),
                        event: String(repeating: String(id), count: 32), state: state,
                        stamp: now.timeIntervalSince1970 - 6 + Double(id))
            AppActivity(sampled: r.stamp, sources: ["dsh": "ready"], rows: [r])
                .merge(origin: origin, inbox: &box, now: now)
        }
        apply("question", 1)
        apply("question", 1)
        guard box.unread.count == 1, box.unread[0].isAppWait else { return false }
        apply("working", 2)
        apply("question", 1)
        guard box.unread.isEmpty else { return false }
        apply("done", 3)
        apply("permission", 1, origin: "host")
        guard box.unread.count == 2, !box.unread[0].isAppWait else { return false }
        box.read(box.unread[0])
        apply("done", 3)
        apply("idle", 2, origin: "host")
        guard box.unread.isEmpty else { return false }
        apply("error", 4)
        guard box.unread.count == 1, box.unread[0].title.contains("失败") else { return false }
        print("PASS independent app sources, waits, dismissal, stale responses and failure")
        return true
    }
}

extension CompletionNotice {
    var isAppWait: Bool { key.hasPrefix("app/") && key.contains("/wait/") }
    var localApp: NSRunningApplication? {
        guard key.hasPrefix("app/mac/dsh/") else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: "com.deepseek.dsh").first
    }
}

/// Use the existing menu refresh cycle. Idle clients perform only a metadata check.
final class LocalActivityReader {
    private var busy = false
    private var previous: [String: Date]?
    private let fm = FileManager.default
    private let home = FileManager.default.homeDirectoryForCurrentUser
    private let env = ProcessInfo.processInfo.environment
    private var base: URL {
        if let path = env["PANEBELL_STATE_DIR"] { return URL(fileURLWithPath: path) }
        return home.appendingPathComponent(".local/state/panebell")
    }
    private var config: URL { base.appendingPathComponent("app-sources.json") }

    private func changes() -> [String: Date]? {
        guard let bytes = try? Data(contentsOf: config),
              let enabled = try? JSONDecoder().decode([String: Double].self, from: bytes) else { return nil }
        var files = [config]
        if enabled["opencode"] != nil { files.append(base.appendingPathComponent("opencode")) }
        if enabled["dsh"] != nil {
            let root = env["DSH_HOME"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".dsh")
            if let it = fm.enumerator(at: root.appendingPathComponent("sessions"),
                                      includingPropertiesForKeys: [.contentModificationDateKey],
                                      options: [.skipsHiddenFiles]) {
                for case let url as URL in it {
                    if it.level > 3 { it.skipDescendants(); continue }
                    if url.lastPathComponent.hasPrefix("session") &&
                       (url.path.hasSuffix(".jsonl.zstd") || url.path.hasSuffix(".jsonl")) { files.append(url) }
                }
            }
        }
        if enabled["t3code"] != nil {
            let root = env["T3CODE_HOME"].map { URL(fileURLWithPath: $0) } ?? home.appendingPathComponent(".t3")
            for name in ["statev2.sqlite", "state.sqlite"] {
                for suffix in ["", "-wal"] { files.append(root.appendingPathComponent("userdata/" + name + suffix)) }
            }
        }
        var snapshot = [String: Date]()
        for url in files { snapshot[url.path] = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate }
        return snapshot
    }

    func read(force: Bool = false) -> AppActivity? {
        guard let key = changes(), force || key != previous,
              let script = Bundle.main.resourceURL?.appendingPathComponent("host/app-activity.cjs"),
              let node = [home.appendingPathComponent(".local/bin/node").path, "/opt/homebrew/bin/node",
                          "/usr/local/bin/node", "/usr/bin/node"].first(where: fm.isExecutableFile(atPath:))
        else { return nil }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: node)
        process.arguments = ["--no-warnings", script.path]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return nil }
        let watchdog = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 4, execute: watchdog)
        let bytes = out.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        watchdog.cancel()
        guard process.terminationStatus == 0, let packet = try? JSONDecoder().decode(AppActivity.self, from: bytes)
        else { return nil }
        if !packet.sources.values.contains("unavailable") { previous = key }
        return packet
    }

    func refresh(_ handle: @escaping (AppActivity) -> Void) {
        guard !busy else { return }
        busy = true
        DispatchQueue.global(qos: .utility).async {
            let feed = self.read()
            DispatchQueue.main.async {
                self.busy = false
                if let feed { handle(feed) }
            }
        }
    }
}
