import AppKit
import CryptoKit
import Foundation
import UserNotifications

private let profileDirectory: URL = {
    let env = ProcessInfo.processInfo.environment
    if let path = env["PANEBELL_CONSOLE_PROFILE"] { return URL(fileURLWithPath: path) }
    return FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/PaneBell", isDirectory: true)
}()
private let panebellConfigURL: URL = {
    if let path = ProcessInfo.processInfo.environment["PANEBELL_CONFIG"] {
        return URL(fileURLWithPath: path)
    }
    return FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".config/panebell/config.json")
}()
private let primaryURLScheme = "panebell-console"
private let acceptedURLSchemes: Set<String> = ["panebell-console", "panebell"]
private let bannerGroupPrefix = "panebell"
private let viewSessionSuffix = "__mac"
private let hostViewPrefix = "pb-view-"
private let cleanupMenuTitle = "清理空闲临时窗口…"
private let quitMenuTitle = "退出 PaneBell"
private let sessionsPath = profileDirectory.appendingPathComponent("sessions.txt").path
private let presetsPath = profileDirectory.appendingPathComponent("presets.json").path
private let errorLogPath = profileDirectory.appendingPathComponent("console.log").path
private let maxErrorLogBytes: UInt64 = 1_048_576
private let notificationCooldownSeconds: TimeInterval = 600

struct ConsoleConnection: Decodable {
    let dashboard: URL?
    let helpers: [String: String]?
    let sshHost: String?
    var notificationSound: Bool? = nil
    var excludedProjectIDs: Set<String>? = nil
    var excludedNoticePrefixes: Set<String>? = nil

    enum CodingKeys: String, CodingKey {
        case dashboard
        case helpers
        case sshHost = "ssh_host"
        case notificationSound = "notification_sound"
        case excludedProjectIDs = "excluded_project_ids"
        case excludedNoticePrefixes = "excluded_notice_prefixes"
    }

    static func loadDefault() throws -> ConsoleConnection {
        // Use the same parser as status requests, tmux actions and file helpers.
        guard let script = Bundle.main.url(forResource: "panebell", withExtension: "py") else {
            throw CocoaError(.fileNoSuchFile)
        }
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-B", script.path, "connection"]
        process.environment = consoleEnvironment(pinDestination: false)
        process.standardOutput = output
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileReadCorruptFile) }
        return try JSONDecoder().decode(ConsoleConnection.self, from: data)
    }
}

private var connection = ConsoleConnection(dashboard: nil, helpers: nil, sshHost: "")
private var dashboardURL: URL? { connection.dashboard }
private var apiURL: URL? { dashboardURL?.appendingPathComponent("api/status") }
private var panesURL: URL? { dashboardURL?.appendingPathComponent("api/panes") }

func consoleEnvironment(pinDestination: Bool = true) -> [String: String] {
    var env = ProcessInfo.processInfo.environment
    env["PANEBELL_CONFIG"] = panebellConfigURL.path
    env["PANEBELL_CONSOLE_PROFILE"] = profileDirectory.path
    env["PANEBELL_EXPECTED_HOST"] = pinDestination ? connection.sshHost : nil
    return env
}

func consoleHelper(_ name: String) -> String {
    if let configured = connection.helpers?[name], !configured.isEmpty,
       FileManager.default.isExecutableFile(atPath: configured) {
        return configured
    }
    if name == "notifier" {
        for cand in ["/opt/homebrew/bin/terminal-notifier", "/usr/local/bin/terminal-notifier"] {
            if FileManager.default.isExecutableFile(atPath: cand) { return cand }
        }
        return connection.helpers?[name] ?? ""
    }
    if name == "panebell" {
        if let res = Bundle.main.resourceURL?.appendingPathComponent("panebell.py").path,
           FileManager.default.isReadableFile(atPath: res) {
            return res
        }
    }
    if let bundled = Bundle.main.resourceURL?.appendingPathComponent("helpers/pb-\(name)").path,
       FileManager.default.isExecutableFile(atPath: bundled) {
        return bundled
    }
    return connection.helpers?[name] ?? ""
}

struct WindowPreset {
    let id: String
    let index: Int
    let name: String
    let workingDirectory: String
    var displayName: String? = nil
    var alwaysNew: Bool = false
    let session: String
    let category: String?
    var ensureHelper: String? = nil

    init(
        id: String? = nil,
        index: Int,
        name: String,
        workingDirectory: String,
        displayName: String? = nil,
        alwaysNew: Bool = false,
        session: String,
        ensureHelper: String? = nil,
        category: String? = nil
    ) {
        self.id = id ?? "\(session):\(name)"
        self.index = index
        self.name = name
        self.workingDirectory = workingDirectory
        self.displayName = displayName
        self.alwaysNew = alwaysNew
        self.session = session
        self.ensureHelper = ensureHelper
        self.category = category
    }

    init?(row: [String: Any], session: String) {
        guard let index = row["index"] as? Int, let name = row["name"] as? String,
              let directory = row["working_directory"] as? String else { return nil }
        self.init(id: row["id"] as? String, index: index, name: name, workingDirectory: directory,
                  displayName: row["display_name"] as? String, alwaysNew: row["always_new"] as? Bool ?? false,
                  session: session, ensureHelper: row["ensure_helper"] as? String, category: row["category"] as? String)
    }

    func launchName() -> String {
        guard alwaysNew else { return name }
        let formatter = DateFormatter()
        formatter.dateFormat = "MMdd"
        let dateStamp = formatter.string(from: Date())
        let shortHex = String(UUID().uuidString.prefix(4)).lowercased()
        return "\(name)_\(dateStamp)_\(shortHex)"
    }

    func viewSession(isolated: Bool) -> String {
        guard isolated else { return "\(session)\(viewSessionSuffix)" }
        let slug = name.replacingOccurrences(of: ".", with: "_")
        let shortHex = String(UUID().uuidString.prefix(4)).lowercased()
        return "\(session)\(viewSessionSuffix)-\(slug)-\(shortHex)"
    }
}

struct PresetGroup {
    let session: String
    let menuTitle: String
    let numbered: Bool
    let presets: [WindowPreset]
}

struct PresetCatalog {
    let overflowMinIndex: Int
    let defaultSessions: [String]
    let sessionRoots: [String: String]
    let groups: [PresetGroup]

    func presets(for session: String) -> [WindowPreset] {
        if let found = groups.first(where: { $0.session == session })?.presets, !found.isEmpty {
            return found
        }
        return [temporaryPreset(for: session)]
    }

    func temporaryPreset(for session: String) -> WindowPreset {
        if let existing = groups.first(where: { $0.session == session })?.presets.first(where: { $0.alwaysNew }) {
            return existing
        }
        let root = sessionRoots[session] ?? "/"
        return WindowPreset(
            id: "\(session):\(session)_task",
            index: overflowMinIndex,
            name: "\(session.lowercased())_task",
            workingDirectory: root,
            displayName: "新建临时任务 · \(session)",
            alwaysNew: true,
            session: session
        )
    }

    static let empty = PresetCatalog(overflowMinIndex: 20, defaultSessions: [], sessionRoots: [:], groups: [])

    static func load(from path: String = presetsPath) -> PresetCatalog {
        let fallback = empty
        if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
           let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let rawGroups = root["groups"] as? [[String: Any]] {
            let overflow = max(1, (root["overflow_min_index"] as? Int) ?? 20)
            let defaults = (root["default_sessions"] as? [String])?.filter { !$0.isEmpty } ?? fallback.defaultSessions
            var roots = fallback.sessionRoots
            if let rawRoots = root["session_roots"] as? [String: String] {
                for (k, v) in rawRoots where !k.isEmpty && (v.hasPrefix("/") || v.hasPrefix("~")) {
                    roots[k] = v
                }
            }
            var parsedGroups: [PresetGroup] = []
            for rawGroup in rawGroups {
                guard let session = rawGroup["session"] as? String,
                      let menuTitle = rawGroup["menu_title"] as? String,
                      let rawPresets = rawGroup["presets"] as? [[String: Any]] else { continue }
                let numbered = (rawGroup["numbered"] as? Bool) ?? false
                let items = rawPresets.compactMap { WindowPreset(row: $0, session: session) }
                if !items.isEmpty {
                    parsedGroups.append(PresetGroup(session: session, menuTitle: menuTitle, numbered: numbered, presets: items))
                }
            }
            return PresetCatalog(overflowMinIndex: overflow, defaultSessions: defaults, sessionRoots: roots, groups: parsedGroups)
        }
        return loadFromStandaloneConfig()
    }

    private static func loadFromStandaloneConfig() -> PresetCatalog {
        guard let data = try? Data(contentsOf: panebellConfigURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let projects = root["projects"] as? [[String: Any]], !projects.isEmpty else {
            return empty
        }
        var order: [String] = []
        var bySession: [String: [[String: Any]]] = [:]
        var roots: [String: String] = [:]
        for item in projects {
            guard let session = item["session"] as? String, !session.isEmpty,
                  let path = item["path"] as? String, !path.isEmpty else { continue }
            if bySession[session] == nil { order.append(session) }
            bySession[session, default: []].append(item)
            if roots[session] == nil { roots[session] = path }
        }
        var groups: [PresetGroup] = []
        for session in order {
            let rows = bySession[session] ?? []
            var presets: [WindowPreset] = [
                WindowPreset(
                    id: "\(session):\(session)_task",
                    index: 20,
                    name: "\(session.lowercased())_task",
                    workingDirectory: roots[session] ?? "~",
                    displayName: "新建临时任务 · \(session)",
                    alwaysNew: true,
                    session: session
                )
            ]
            for (idx, row) in rows.enumerated() {
                guard let path = row["path"] as? String else { continue }
                let label = (row["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                let fallbackName = URL(fileURLWithPath: path).lastPathComponent
                let safeName = (label?.isEmpty == false ? label! : fallbackName)
                    .replacingOccurrences(of: " ", with: "-")
                    .filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "." }
                let winName = safeName.isEmpty ? "project-\(idx + 1)" : String(safeName.prefix(24))
                presets.append(WindowPreset(
                    id: "\(session):\(winName)",
                    index: idx + 1,
                    name: winName,
                    workingDirectory: path,
                    displayName: label?.isEmpty == false ? label : nil,
                    alwaysNew: false,
                    session: session
                ))
            }
            groups.append(PresetGroup(session: session, menuTitle: "按需打开 \(session) 窗口", numbered: true, presets: presets))
        }
        return PresetCatalog(overflowMinIndex: 20, defaultSessions: order, sessionRoots: roots, groups: groups)
    }

    func materializeManifestIfMissing(at url: URL) throws {
        guard !FileManager.default.fileExists(atPath: url.path) else { return }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let manifest: [String: Any] = [
            "schema_version": 1,
            "overflow_min_index": overflowMinIndex,
            "default_sessions": defaultSessions,
            "session_roots": sessionRoots,
            "groups": groups.map { group -> [String: Any] in
                [
                    "session": group.session,
                    "menu_title": group.menuTitle,
                    "numbered": group.numbered,
                    "presets": group.presets.map { p -> [String: Any] in
                        var row: [String: Any] = [
                            "id": p.id,
                            "index": p.index,
                            "name": p.name,
                            "working_directory": p.workingDirectory,
                        ]
                        if let dn = p.displayName { row["display_name"] = dn }
                        if p.alwaysNew { row["always_new"] = true }
                        if let cat = p.category { row["category"] = cat }
                        if let helper = p.ensureHelper { row["ensure_helper"] = helper }
                        return row
                    },
                ]
            },
        ]
        let data = try JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: url, options: .atomic)
    }
}

struct WaitingEntry: Equatable {
    let target: String
    let session: String
    let window: Int
    let name: String
    let command: String
    var kind: String = "permission" // "permission" | "reply_confirm" | "input"
    var summary: String = ""
    var preview: [String] = []
    var ageSeconds: Double? = nil

    var isUrgent: Bool {
        if kind == "permission" {
            return (ageSeconds ?? 0) <= 48 * 3600
        }
        if kind == "reply_confirm" {
            return (ageSeconds ?? 0) <= 24 * 3600
        }
        return false
    }

    var ageLabel: String {
        guard let age = ageSeconds, age.isFinite, age >= 0 else { return "" }
        if age < 60 { return " · 刚刚" }
        if age < 3600 { return " · \(Int(age / 60))m前" }
        if age < 86400 { return " · \(Int(age / 3600))h前" }
        return " · \(Int(age / 86400))d前"
    }
}

struct AgentModalDetector {
    private static let eligibleStates: Set<String> = ["active", "running"]
    private static let eligibleCommands: Set<String> = ["agy", "claude", "codex", "node", "python", "python3"]

    private static let borderTrimChars = CharacterSet.whitespacesAndNewlines.union(
        CharacterSet(charactersIn: "│┃╭╮╯╰┌┐┘└├─┼")
    )
    private static let ruleOnlyRe = try! NSRegularExpression(
        pattern: #"^[─━═┄┈╭╮╯╰┌┐┘└├─┼\-_]{4,}$"#
    )
    private static let activeProgressRe = try! NSRegularExpression(
        pattern: #"^(?:[\u2800-\u28FF]\s*(?:Running|Generating|Thinking|Searching|Reading|Editing|\d+/\d+\s+steps)|✔\s*You approved|●\s*(?:Ran|Edited|Explored|Running|Editing)\b|[○▸]\s*(?:Thought for|Running)\b|Worked for \d+)"#,
        options: [.caseInsensitive]
    )
    private static let chromeRe = try! NSRegularExpression(
        pattern: #"^(?:Quota\s*·|\? for shortcuts\b|esc to (?:cancel|interrupt|dismiss)\b|↑/↓\s*(?:to\s+)?Navigate\b|Press enter to confirm\b|●\s*\[\d{2}:\d{2}:\d{2}\].*\brunning$|└\s*Tip:|…\s*\d+\s+more actions)"#,
        options: [.caseInsensitive]
    )
    private static let surveyQuestionRe = try! NSRegularExpression(
        pattern: #"How's the CLI experience so far\?|How is Claude doing this session\?|What went wrong\?\s*Select a category to assist your report:|Mind telling us more\?|Your feedback helps improve (?:Antigravity|Jetski) CLI\.|(?:^|\s)Submit Feedback$"#,
        options: [.caseInsensitive]
    )
    private static let surveyOptionsRe = try! NSRegularExpression(
        pattern: #"\[1\]\s*Good\s+\[2\]\s*Fine\s+\[3\]\s*Bad\s+\[0\]\s*(?:Skip|Dismiss)|1:\s*Bad\s+2:\s*Fine\s+3:\s*Good\s+0:\s*Dismiss"#,
        options: [.caseInsensitive]
    )
    private static let modalQuestionRe = try! NSRegularExpression(
        pattern: #"(?:Allow (?:creation of|access to) this (?:file|URL)|Allow (?:calling this tool|administrator elevation|remote debugging|sandbox bypass for command execution)|Accept this file edit|Grant requested permission|Do you trust the contents)\?"#,
        options: [.caseInsensitive]
    )
    private static let modalChoiceRe = try! NSRegularExpression(
        pattern: #"^[>›]?\s*1\.\s+Yes,\s+(?:allow|accept|grant|elevate|approve|proceed|run)\b"#,
        options: [.caseInsensitive]
    )
    private static let numberedYesNoRe = try! NSRegularExpression(
        pattern: #"^[>›]?\s*[1-9]\.\s+(?:Yes|No)\b"#,
        options: [.caseInsensitive]
    )
    private static let askQuestionRe = try! NSRegularExpression(
        pattern: #"^Question\s+\d+/\d+:"#,
        options: [.caseInsensitive]
    )
    private static let queuedQuestionRe = try! NSRegularExpression(
        pattern: #"^\?\s+([1-9]\d*)\s+questions?(?:\s*[·•]\s*[\dsmhd ]+)?$"#,
        options: [.caseInsensitive]
    )
    private static let answerShortcutRe = try! NSRegularExpression(
        pattern: #"^shift\+(?:←|left)\s+to answer$"#,
        options: [.caseInsensitive]
    )
    private static let submitAllRe = try! NSRegularExpression(
        pattern: #"Submit All\b|^\[?\s*Submit\s*\]?$"#,
        options: [.caseInsensitive]
    )
    private static let navRe = try! NSRegularExpression(
        pattern: #"↑/↓\s*(?:to\s+)?Navigate"#,
        options: [.caseInsensitive]
    )
    private static let battleSessionRe = try! NSRegularExpression(
        pattern: #"You have an active battle session\."#,
        options: [.caseInsensitive]
    )
    private static let multiSpaceRe = try! NSRegularExpression(pattern: #"\s+"#)

    private static func matches(_ re: NSRegularExpression, _ text: String) -> Bool {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return re.firstMatch(in: text, options: [], range: range) != nil
    }

    private static func collapseSpaces(_ text: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return multiSpaceRe.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanLine(_ raw: String) -> String {
        let stripped = raw.trimmingCharacters(in: borderTrimChars)
        if stripped.isEmpty || matches(ruleOnlyRe, stripped) { return "" }
        return stripped
    }

    private static func hasProgressAfter(_ index: Int, in cleanedLines: [String]) -> Bool {
        guard index + 1 < cleanedLines.count else { return false }
        for line in cleanedLines[(index + 1)...] where !line.isEmpty {
            if matches(activeProgressRe, line) { return true }
        }
        return false
    }

    static func normalizePane(_ pane: [String: Any]) -> [String: Any] {
        guard let state = pane["state"] as? String,
              let command = pane["command"] as? String, eligibleCommands.contains(command),
              let tail = pane["tail"] as? [String], !tail.isEmpty else {
            return pane
        }
        let rawLines = tail.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        guard !rawLines.isEmpty else { return pane }

        // Codex can keep working and leave the regular input box visible while
        // a question waits in the footer. Ignore the changing elapsed time.
        if (command == "codex" || command == "node"),
           (eligibleStates.contains(state) || state == "waiting_input"),
           let shortcut = rawLines.indices.suffix(6).last(where: { matches(answerShortcutRe, rawLines[$0]) }),
           shortcut > 0, !hasProgressAfter(shortcut, in: rawLines) {
            let line = rawLines[shortcut - 1]
            if let match = queuedQuestionRe.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)),
               let range = Range(match.range(at: 1), in: line) {
                let summary = "待答复: Codex 有 \(line[range]) 个问题，按 Shift+← 回答"
                var updated = pane
                updated["state"] = "waiting"
                updated["wait_kind"] = "permission"
                updated["queued_question"] = true
                updated["summary"] = summary
                updated["preview"] = [summary]
                return updated
            }
        }
        guard eligibleStates.contains(state) else { return pane }

        // While AGY is streaming or running a tool, InputModel.View keeps a standalone ">" box at the bottom.
        // ProactiveFeedbackModel, FeedbackModel, ToolConfirmationModel, and AskQuestionModel replace InputModel.View.
        if rawLines.suffix(6).contains(where: { $0 == ">" }) {
            return pane
        }

        let cleaned = rawLines.map(cleanLine)

        // Group 1: Satisfaction & feedback surveys (AGY ProactiveFeedbackModel / FeedbackModel, Claude Code session survey).
        var surveyIndices: [Int] = []
        var firstQuestion: String?
        var firstOptions: String?
        for (idx, line) in cleaned.enumerated() where !line.isEmpty {
            let isQ = matches(surveyQuestionRe, line)
            let isO = matches(surveyOptionsRe, line)
            if isQ || isO {
                surveyIndices.append(idx)
                if isQ && firstQuestion == nil { firstQuestion = collapseSpaces(line) }
                if isO && firstOptions == nil { firstOptions = collapseSpaces(line) }
            }
        }
        if let firstIdx = surveyIndices.first, let lastIdx = surveyIndices.last,
           !hasProgressAfter(lastIdx, in: cleaned) {
            let preview = cleaned[firstIdx...]
                .filter { !$0.isEmpty && !matches(chromeRe, $0) }
                .prefix(5)
                .map { String(collapseSpaces($0).prefix(160)) }
            let core: String
            if let q = firstQuestion, let o = firstOptions, q != o {
                core = "\(q) · \(o)"
            } else {
                core = firstQuestion ?? firstOptions ?? preview.first ?? "CLI 满意度调查"
            }
            var updated = pane
            updated["state"] = "waiting"
            updated["wait_kind"] = "permission"
            updated["survey_modal"] = true
            updated["summary"] = String(("待反馈调查: " + core).prefix(140))
            updated["preview"] = preview
            return updated
        }

        // Group 2: Missed AGY interactive permission, question, trust, and battle confirmation modals.
        let hasNav = cleaned.contains { !$0.isEmpty && matches(navRe, $0) }
        let hasBattle = cleaned.contains { !$0.isEmpty && matches(battleSessionRe, $0) }
        let hasProceed = cleaned.contains { $0.range(of: "Proceed?", options: .caseInsensitive) != nil }

        var modalIndices: [Int] = []
        var askLine: String?
        var questionLine: String?
        for (idx, line) in cleaned.enumerated() where !line.isEmpty {
            let isAsk = matches(askQuestionRe, line)
            let isModalQ = matches(modalQuestionRe, line)
            let isChoice = matches(modalChoiceRe, line)
            let isSubmitNav = hasNav && matches(submitAllRe, line)
            let isBattleConfirm = hasBattle && hasProceed && (matches(battleSessionRe, line) || line.range(of: "Proceed?", options: .caseInsensitive) != nil)
            if isAsk || isModalQ || isChoice || isSubmitNav || isBattleConfirm {
                modalIndices.append(idx)
                if isAsk && askLine == nil { askLine = collapseSpaces(line) }
                if (isModalQ || (isBattleConfirm && matches(battleSessionRe, line))) && questionLine == nil {
                    questionLine = collapseSpaces(line)
                }
            }
        }
        if let firstIdx = modalIndices.first, let lastIdx = modalIndices.last,
           !hasProgressAfter(lastIdx, in: cleaned) {
            let startIdx = max(0, firstIdx - 2)
            let preview = cleaned[startIdx...]
                .filter { !$0.isEmpty && !matches(chromeRe, $0) }
                .prefix(6)
                .map { String(collapseSpaces($0).prefix(160)) }
            let summary: String
            if let ask = askLine {
                summary = String(("待答复: " + ask).prefix(140))
            } else if let q = questionLine {
                summary = String(("待批: " + q).prefix(140))
            } else {
                let fallback = preview.first(where: { !matches(numberedYesNoRe, $0) }) ?? preview.first ?? "等待终端确认"
                summary = String(("待批: " + fallback).prefix(140))
            }
            var updated = pane
            updated["state"] = "waiting"
            updated["wait_kind"] = "permission"
            updated["summary"] = summary
            updated["preview"] = preview
            return updated
        }

        return pane
    }

    static func normalizePanes(_ panes: [[String: Any]]) -> [[String: Any]] {
        panes.map(normalizePane)
    }
}

struct NotificationGate {
    let cooldown: TimeInterval
    private(set) var lastSent: [String: Date] = [:]

    init(cooldown: TimeInterval = notificationCooldownSeconds) {
        self.cooldown = cooldown
    }

    mutating func allow(_ key: String, now: Date = Date()) -> Bool {
        if let prev = lastSent[key], now.timeIntervalSince(prev) < cooldown {
            return false
        }
        if lastSent.count >= 256 {
            lastSent = lastSent.filter { now.timeIntervalSince($0.value) < cooldown }
        }
        lastSent[key] = now
        return true
    }
}

struct WaitingPrompt: Equatable {
    let paneID: String
    let kind: String
    let summary: String
    let queuedQuestion: Bool
    var signalID: String? = nil
}

struct WaitingNotifications {
    private(set) var current = [String: WaitingPrompt]()
    private var viewed = [String: WaitingPrompt]()
    private var gate = NotificationGate()

    var unread: [String: WaitingPrompt] {
        current.filter { viewed[$0.key] != $0.value }
    }

    // Reading a reminder never answers or approves the underlying request.
    mutating func markViewed(_ prompt: WaitingPrompt, at target: String) -> Bool {
        guard current[target] == prompt, viewed[target] != prompt else { return false }
        viewed[target] = prompt
        return true
    }

    mutating func update(_ prompts: [String: WaitingPrompt], notify: Bool) -> [String] {
        viewed = viewed.filter { prompts[$0.key] == $0.value }
        defer { current = prompts }
        guard notify else { return [] }
        var targets: [String] = []
        for (target, prompt) in prompts where current[target] != prompt {
            // A queued footer only carries the count, not a question ID. After
            // it clears, another one-question request is a new interaction.
            if prompt.queuedQuestion || gate.allow("wait:\(target):\(prompt.paneID):\(prompt.kind):\(prompt.signalID ?? prompt.summary)") {
                targets.append(target)
            }
        }
        return targets
    }
}

// Native agent events use opaque identities. No terminal text, paths or commands
// are needed to recognise completion, or to distinguish two identical dialogs.
private struct AgentSignal: Decodable, Equatable {
    let seq: Int64
    let agent: String
    let sid: String
    let state: String
    let event: String
    let pane: String
    let stamp: Double

    var valid: Bool {
        seq > 0 && stamp.isFinite && stamp > 0
            && agent.range(of: #"^[a-z][a-z0-9_-]{0,31}$"#, options: .regularExpression) != nil
            && sid.range(of: #"^[a-f0-9]{32}$"#, options: .regularExpression) != nil
            && event.range(of: #"^[a-zA-Z0-9_.-]{1,128}$"#, options: .regularExpression) != nil
            && (pane.isEmpty || pane.range(of: #"^tmux:\d+:%\d+:\d+$"#, options: .regularExpression) != nil)
            && ["ready", "working", "permission", "question", "done", "error", "idle", "closed"].contains(state)
    }
    var label: String {
        ["claude": "Claude Code", "opencode": "OpenCode", "dsh": "DSH"][agent]
            ?? (agent.prefix(1).uppercased() + agent.dropFirst())
    }
    var scope: String { "agent/\(agent)/\(sid)/" }
    var key: String { scope + event }
    var waiting: Bool { state == "permission" || state == "question" }
    var finished: Bool { state == "done" || state == "error" }
    var prompt: String { state == "permission" ? "\(label) 等待确认" : "\(label) 等待回答" }
}

private struct AgentSignals {
    private(set) var rows: [AgentSignal] = []

    func piCoverage(_ panes: [[String: Any]]) -> (connected: Int, missing: Int) {
        let expected = Set(panes.compactMap { p in
            (p["command"] as? String) == "pi" ? p["task_id"] as? String : nil
        })
        let bound = Set(rows.filter { $0.agent == "pi" && !$0.pane.isEmpty }.map(\.pane))
        let live = Set(panes.compactMap { $0["task_id"] as? String })
        return (bound.intersection(live).count, expected.subtracting(bound).count)
    }

    func pairingReport(_ panes: [[String: Any]]) -> String {
        let (connected, missing) = piCoverage(panes)
        let live = Set(panes.compactMap { $0["task_id"] as? String })
        let adapters = ["claude", "opencode"].map { agent in
            let count = rows.filter { $0.agent == agent && live.contains($0.pane) }.count
            return "\(agent)_connected=\(count)"
        }
        return "pi_connected=\(connected) pi_without_events=\(missing)" +
            (missing == 0 ? "" : " (check the Pi extension and /reload)") + " " + adapters.joined(separator: " ")
    }

    mutating func update(_ root: [String: Any]) {
        guard let raw = root["agent_signals_v1"] as? [[String: Any]], raw.count <= 128,
              let data = try? JSONSerialization.data(withJSONObject: raw),
              let next = try? JSONDecoder().decode([AgentSignal].self, from: data),
              next.allSatisfy({ $0.valid }), Set(next.map(\.scope)).count == next.count else { return }
        // A cached full status response can arrive after a newer fast pane response.
        let newest = next.map(\.seq).max() ?? 0
        guard newest >= (rows.map(\.seq).max() ?? 0) else { return }
        rows = next.sorted { $0.seq > $1.seq }
    }

    func applying(to panes: [[String: Any]]) -> [[String: Any]] {
        guard !rows.isEmpty else { return panes }
        return panes.map { pane in
            guard let id = pane["task_id"] as? String, !id.isEmpty,
                  let signal = rows.first(where: { $0.pane == id }),
                  pane["state"] as? String != "ended" else { return pane }
            var p = pane
            p.removeValue(forKey: "reply_completion")
            p.removeValue(forKey: "queued_question")
            p["agent_signal_id"] = signal.key
            if signal.waiting {
                p["state"] = "waiting"
                p["wait_kind"] = "permission"
                p["summary"] = signal.prompt
                p["preview"] = [signal.prompt]
                p["activity_age_seconds"] = max(0, Date().timeIntervalSince1970 - signal.stamp)
            } else {
                // A stale terminal redraw must not resurrect an answered prompt.
                p["state"] = signal.state == "working" ? "running" : "waiting_input"
                p["wait_kind"] = signal.state == "working" ? "" : "input"
            }
            return p
        }
    }

    func ingest(into inbox: inout CompletionInbox, panes: [[String: Any]], now: Date) {
        for row in rows {
            let date = Date(timeIntervalSince1970: row.stamp)
            guard date <= now.addingTimeInterval(30) else { continue }
            inbox.unread.removeAll { $0.key.hasPrefix(row.scope) && $0.key != row.key && $0.date <= date }
            guard row.finished, date >= inbox.installedAt else { continue }
            let target = panes.first { ($0["task_id"] as? String) == row.pane }?["target"] as? String
            let detail = target.map { "终端窗口 · " + $0 } ?? "原窗口已关闭，仍保留本次提醒。"
            let title = row.label + (row.state == "done" ? " · 本轮回复已就绪" : " · 本轮执行失败")
            let notice = CompletionNotice(key: row.key, title: title, detail: detail, date: date,
                                          paneID: row.pane.isEmpty ? nil : row.pane)
            // A resumed session can move to a different pane without creating a new result.
            if let index = inbox.unread.firstIndex(where: { $0.key == row.key }) {
                inbox.unread[index] = notice
            } else {
                inbox.receive(notice, announce: true)
            }
        }
    }
}

struct CompletionNotice: Codable, Equatable {
    let key: String
    let title: String
    let detail: String
    let date: Date
    var project: String? = nil
    var token: String? = nil
    var paneID: String? = nil
    var agentSession: String? = nil
}

private struct ReplyPosition: Codable, Comparable {
    let date: Date
    let key: String

    static func < (lhs: Self, rhs: Self) -> Bool {
        (lhs.date, lhs.key) < (rhs.date, rhs.key)
    }
}

struct CompletionInbox: Codable, Equatable {
    var installedAt = Date()
    var receiptCursor: Int?
    var appSampled: [String: Double]?
    var hasProjectBaseline = false
    var seen = Set<String>()
    var activeRuns = [String: String]()
    var unread = [CompletionNotice]()
    var latestRuns = [String: String]()
    var recoverRuns = [String: String]()
    var historyChecked = [String: Date]()
    var projectGroups: [String: CompletionProjectGroup]?

    // Optional so existing profiles decode. Keep the newest position even after a manual read.
    fileprivate var latestReplies: [String: ReplyPosition]?
    // Keyed by completion_id -> project_id (compatible with legacy profiles).
    var pendingAcks: [String: String]?
    // Standalone panebell.py SQLite event IDs awaiting remote read sync.
    var pendingEventReads: Set<String>?

    mutating func compactReplies() {
        var latest = latestReplies ?? [:]
        for notice in unread {
            guard let session = notice.agentSession, !session.isEmpty else { continue }
            let position = ReplyPosition(date: notice.date, key: notice.key)
            latest[session] = max(latest[session] ?? position, position)
        }
        unread.removeAll { notice in
            guard let session = notice.agentSession, let newest = latest[session] else { return false }
            return newest.key != notice.key
        }
        latestReplies = latest
    }

    static func excludesProject(_ id: String) -> Bool {
        !id.isEmpty && connection.excludedProjectIDs?.contains(id) == true
    }

    static func excludesKey(_ key: String) -> Bool {
        connection.excludedNoticePrefixes?.contains { !$0.isEmpty && key.hasPrefix($0) } == true
    }

    mutating func removeExcludedNotices() {
        let excluded = Set(unread.filter { Self.excludesProject($0.project ?? "") }.map { $0.key })
        unread.removeAll { Self.excludesKey($0.key) || excluded.contains($0.key) }
        seen = seen.filter { !Self.excludesKey($0) && !excluded.contains($0) }
        for id in connection.excludedProjectIDs ?? [] where !id.isEmpty {
            activeRuns.removeValue(forKey: id)
            latestRuns.removeValue(forKey: id)
            recoverRuns.removeValue(forKey: id)
            historyChecked.removeValue(forKey: id)
            projectGroups?.removeValue(forKey: id)
        }
        if projectGroups?.isEmpty == true { projectGroups = nil }
        if var acks = pendingAcks {
            acks = acks.filter { !Self.excludesProject($0.value) }
            pendingAcks = acks.isEmpty ? nil : acks
        }
    }

    mutating func receive(_ notice: CompletionNotice, announce: Bool) {
        guard !Self.excludesProject(notice.project ?? ""), !Self.excludesKey(notice.key) else { return }
        guard seen.insert(notice.key).inserted else {
            if let pane = notice.paneID, !pane.isEmpty,
               let index = unread.firstIndex(where: { $0.key == notice.key && ($0.paneID ?? "").isEmpty }) {
                unread[index].paneID = pane
            }
            return
        }
        guard announce else { return }
        unread.append(notice)
    }

    mutating func read(_ notice: CompletionNotice) {
        read { $0.key == notice.key }
    }

    mutating func read(where selected: (CompletionNotice) -> Bool) {
        var acks = pendingAcks ?? [:]
        var reads = pendingEventReads ?? []
        unread.removeAll { notice in
            guard selected(notice) else { return false }
            if let token = notice.token {
                if let project = notice.project { acks[token] = project }
                else if notice.key.hasPrefix("event/") { reads.insert(token) }
            }
            return true
        }
        pendingAcks = acks.isEmpty ? nil : acks
        pendingEventReads = reads.isEmpty ? nil : reads
    }

    mutating func ingestStandaloneEvents(_ events: [[String: Any]], now: Date) {
        for ev in events {
            guard let id = ev["id"] as? String, !id.isEmpty else { continue }
            if pendingEventReads?.contains(id) == true { continue }
            let name = (ev["name"] as? String)?.isEmpty == false ? (ev["name"] as! String) : id
            let summary = (ev["summary"] as? String) ?? ""
            let pane = (ev["pane"] as? String)
            let date = (ev["stamp"] as? Double).map { Date(timeIntervalSince1970: $0) } ?? now
            receive(
                CompletionNotice(
                    key: "event/" + id,
                    title: name + " · 已完成",
                    detail: summary,
                    date: date,
                    token: id,
                    paneID: (pane?.isEmpty == false) ? pane : nil
                ),
                announce: true
            )
        }
    }

    mutating func ingest(projects: [[String: Any]]?, panes: [[String: Any]], now: Date, history: Bool = false) {
        if let projects {
            // Refresh old unread results too, even when the current run is still active.
            if !history { updateProjectGroups(projects) }
            for row in projects {
                guard let id = row["id"] as? String, !Self.excludesProject(id) else { continue }
                let run = row["run_id"] as? String
                if !history, let run, !run.isEmpty, latestRuns[id] != run {
                    if hasProjectBaseline { recoverRuns[id] = run }
                    latestRuns[id] = run
                }
                let state = row["state"] as? String
                if state == "running" || state == "queued" {
                    activeRuns[id] = run
                }
                guard state == "complete", let token = row["completion_id"] as? String else { continue }
                let key = "project/" + token
                if row["acknowledged"] as? Bool == true {
                    seen.insert(key)
                    unread.removeAll { $0.key == key }
                    if var acks = pendingAcks, acks.removeValue(forKey: token) != nil {
                        pendingAcks = acks.isEmpty ? nil : acks
                    }
                    continue
                }
                guard row["awaiting_ack"] as? Bool == true, !seen.contains(key) else { continue }
                let finished = Self.timestamp(row["finished_at"] as? String)
                let tracked = run != nil && activeRuns[id] == run
                let fresh = finished.map { $0 >= installedAt && $0 <= now.addingTimeInterval(30) } ?? tracked
                let stage = row["stage_label"] as? String ?? ""
                let details = row["detail"] as? String ?? ""
                var lines = [stage, details == stage ? "" : details]
                if let failed = row["failed"] as? Int, failed > 0 { lines.append("失败条目：\(failed)") }
                if let run { lines.append("运行：\(run)") }
                receive(CompletionNotice(key: key, title: (row["label"] as? String ?? id) + " · 运行结束",
                                         detail: lines.filter { !$0.isEmpty }.joined(separator: "\n"), date: finished ?? now,
                                         project: id, token: token), announce: hasProjectBaseline && fresh)
                if tracked { activeRuns.removeValue(forKey: id) }
            }
            hasProjectBaseline = true
        }
        for pane in panes {
            guard let event = pane["reply_completion"] as? [String: Any],
                  let id = event["id"] as? String, let at = event["at"] as? Double,
                  let sid = event["session_id"] as? String, let paneID = pane["task_id"] as? String,
                  let detail = event["summary"] as? String else { continue }
            let date = Date(timeIntervalSince1970: at)
            guard date >= installedAt, date <= now.addingTimeInterval(30) else { continue }
            let label = pane["name"] as? String ?? "AI"
            let notice = CompletionNotice(key: "reply/" + id, title: label + " · 本轮回复已就绪",
                                          detail: detail, date: date, paneID: paneID, agentSession: sid)
            let isSurveyWaiting = (pane["survey_modal"] as? Bool) == true
            let isModalWaiting = (pane["state"] as? String) == "waiting"
            if isSurveyWaiting {
                // Live survey alert already badges PB·1 and notifies; mark seen so dismissing
                // with [0] Skip neither double-counts PB·2 nor fires a delayed duplicate banner.
                receive(notice, announce: false)
            } else if !isModalWaiting {
                receive(notice, announce: true)
            }
        }
        compactReplies()
    }

    static func timestamp(_ value: String?) -> Date? {
        guard let value else { return nil }
        let format = ISO8601DateFormatter()
        format.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = format.date(from: value) { return date }
        format.formatOptions = [.withInternetDateTime]
        return format.date(from: value)
    }
}

private struct TerminalFocus {
    let guiPane: Int?
    let window: String?
    let split: String?

    func moved(from previous: Self?) -> Bool {
        guard let previous else { return false }
        if let guiPane, let previousGUI = previous.guiPane, guiPane != previousGUI { return true }
        guard let window, let previousWindow = previous.window else { return false }
        if window != previousWindow { return true }
        // Losing and recovering a snapshot does not count as a visit.
        guard let split, let previousSplit = previous.split else { return false }
        return split != previousSplit
    }
}

// A WezTerm tab identifies a tmux window. Only its one active, live split can be read.
private struct TerminalVisit {
    let target: String
    let paneID: String
    let signalID: String?
    private let sessionHash: String?
    private let reply: [String: Any]?

    init?(window: String, panes: [[String: Any]]) {
        let active = panes.filter {
            ($0["target"] as? String)?.hasPrefix(window + ".") == true &&
                $0["active"] as? Bool == true && $0["state"] as? String != "ended"
        }
        guard active.count == 1, let row = active.first,
              let target = row["target"] as? String,
              target.range(of: #"^[A-Za-z0-9_-]+:[0-9]+\.[0-9]+$"#, options: .regularExpression) != nil,
              let id = row["task_id"] as? String,
              id.range(of: #"^tmux:[0-9]+:%[0-9]+:[0-9]+$"#, options: .regularExpression) != nil else { return nil }
        self.target = target
        paneID = id
        signalID = row["agent_signal_id"] as? String
        sessionHash = row["focused_session_sha256"] as? String
        reply = row["reply_completion"] as? [String: Any]
    }

    func matches(_ notice: CompletionNotice) -> Bool {
        guard notice.paneID == paneID, notice.project == nil else { return false }
        if notice.key.hasPrefix("event/") { return true }
        if notice.key.hasPrefix("agent/") { return notice.key == signalID }
        guard let sid = notice.agentSession, !sid.isEmpty,
              let tool = ["codex", "agy"].first(where: { notice.key.hasPrefix("reply/\($0):\(sid):") })
        else { return false }
        // A shell may have launched a different conversation in the same split.
        if let sessionHash {
            let digest = SHA256.hash(data: Data("\(tool):\(sid)".utf8))
            return digest.map { String(format: "%02x", $0) }.joined() == sessionHash
        }
        return reply?["id"] as? String == String(notice.key.dropFirst("reply/".count)) &&
            reply?["session_id"] as? String == sid
    }
}

struct CommandResult {
    let exitCode: Int32
    let stdout: String
    let stderr: String
    let timedOut: Bool
}

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    private var consoleItem: NSStatusItem!
    private var timer: Timer?
    private var fastPaneTimer: Timer?
    private var isRefreshingStatus = false
    private var isRefreshingPanes = false
    private var pendingConsoleRebuild = false
    private var pendingWaitingEntries: [WaitingEntry]? = nil
    private var lastPanesSyncedAt: Date?
    private var lastLivePanes: [[String: Any]] = []
    private var completionWindows = CompletionWindows()
    private var displayedWindowBatches = [CompletionWindows.Window: CompletionBatch]()
    private var failures = 0
    private var initialized = false
    private var waitingNotifications = WaitingNotifications()
    private var agentSignals = AgentSignals()
    private let localActivity = LocalActivityReader()
    private var hasRemoteHost: Bool { dashboardURL != nil || !(connection.sshHost ?? "").isEmpty }
    private var unpairedPiCount = 0
    private let inboxFile = profileDirectory.appendingPathComponent("completion-inbox.json")
    private var unlockRetries = [String: () -> Void]()
    private var inbox = CompletionInbox()
    private var inboxAvailable = true
    private var historyInFlight = false
    private var receiptsInFlight = false
    private let projectReadSync = CompletionReadSync(limit: 4)
    private let eventReadSync = CompletionReadSync(limit: 2)
    private var checkingReplies = false
    private var pendingReplyBanners = Set<String>()
    private let bannerRemovalQueue = DispatchQueue(label: "panebell.console.remove-banners")
    private var latestReplyTargets = [String: String]()
    private var currentProjects = [String: String]()
    private var lastConsoleBadgeKey = ""
    private var lastSessionsMtime: Date?
    private var lastPresetsMtime: Date?
    private var currentWaitingEntries: [WaitingEntry] = []
    private var shortcuts = ProjectShortcuts()
    private var focusRequest: URLSessionDataTask?
    private var focusGeneration = 0
    private var observedFocus: TerminalFocus?
    private var visitGeneration = 0
    private var probingVisit = false
    private var catalog = PresetCatalog.load()
    private let isoFormatter = ISO8601DateFormatter()
    private let logQueue = DispatchQueue(label: "org.panebell.console.log")

    private lazy var fileMenus = ProjectFileMenus(
        attachSession: { [weak self] session, isolated in self?.openTerminalSession(session, isolated: isolated) },
        attachTarget: { [weak self] target, isolated, entry in self?.openTerminalTarget(target, isolated: isolated, entry: entry) },
        startPreset: { [weak self] preset, isolated in self?.openPreset(preset, isolated: isolated) },
        renameWindow: { [weak self] target, newName, done in self?.renameRemoteWindow(target, newName: newName, completion: done) }
    )

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        catalog = PresetCatalog.load()
        ensureSessionsFile()
        loadInbox()
        if let data = UserDefaults.standard.data(forKey: Self.shortcutsPreference)
            ?? (try? Data(contentsOf: profileDirectory.appendingPathComponent("shortcuts.json"))),
           let saved = try? JSONDecoder().decode(ProjectShortcuts.self, from: data) { shortcuts = saved }
        fileMenus.projectOpened = { [weak self] entry in self?.updateShortcuts { $0.visited(entry) } }
        fileMenus.addPinAction = { [weak self] menu, entry in self?.addPinAction(menu, entry) }
        fileMenus.addWindowReadAction = { [weak self] menu, target, name in
            self?.addWindowReadAction(menu, target: target, name: name)
        }

        if consoleHelper("notifier").isEmpty, Bundle.main.bundleIdentifier != nil {
            let center = UNUserNotificationCenter.current()
            center.delegate = self
            center.requestAuthorization(options: connection.notificationSound == true ? [.alert, .sound] : [.alert]) { _, _ in }
        }

        consoleItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        consoleItem.isVisible = true
        setConsoleBadge(waitingCount: 0)
        consoleItem.button?.toolTip = "PaneBell 终端控制台（按住 ⌥ Option 点击可在新窗口并排打开）"
        rebuildConsoleMenuIfNeeded(force: true)

        fileMenus.onTrackingEnded = { [weak self] in
            guard let self else { return }
            if self.pendingConsoleRebuild {
                let latest = self.pendingWaitingEntries
                self.pendingConsoleRebuild = false
                self.pendingWaitingEntries = nil
                self.rebuildConsoleMenuIfNeeded(force: true, waitingEntries: latest)
            }
            if let last = self.lastPanesSyncedAt, Date().timeIntervalSince(last) >= 1.2 {
                self.refreshPanes()
            }
        }

        NSWorkspace.shared.notificationCenter.addObserver(
            self,
            selector: #selector(handleWorkspaceAppSwitch(_:)),
            name: NSWorkspace.didActivateApplicationNotification,
            object: nil
        )

        if dashboardURL != nil {
            refreshPanes()
            refresh()
            timer = Timer.scheduledTimer(timeInterval: 15, target: self, selector: #selector(refresh), userInfo: nil, repeats: true)
            fastPaneTimer = Timer.scheduledTimer(timeInterval: 2.0, target: self, selector: #selector(refreshPanes), userInfo: nil, repeats: true)
        } else {
            refreshPanes()
            fastPaneTimer = Timer.scheduledTimer(timeInterval: 4.0, target: self, selector: #selector(refreshPanes), userInfo: nil, repeats: true)
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler present: @escaping (UNNotificationPresentationOptions) -> Void) {
        // A detail panel can make PaneBell frontmost while another session needs attention.
        present(notification.request.content.sound == nil ? [.banner, .list] : [.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse, withCompletionHandler completionHandler: @escaping () -> Void) {
        if let raw = response.notification.request.content.userInfo["openURL"] as? String,
           let url = URL(string: raw) {
            DispatchQueue.main.async { [weak self] in
                self?.application(NSApp, open: [url])
            }
        }
        completionHandler()
    }

    @objc private func handleWorkspaceAppSwitch(_ notification: Notification) {
        let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        checkTerminalVisit(entered: app?.bundleIdentifier == "com.github.wez.wezterm")
        // Sync immediately when switching apps (e.g. right after approving a prompt in WezTerm)
        refreshPanes()
        scheduleBurstPaneRefresh(delays: [1.0, 2.2])
    }

    private func scheduleBurstPaneRefresh(delays: [TimeInterval] = [0.8, 1.8, 3.2]) {
        for delay in delays {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.refreshPanes()
            }
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            guard let scheme = url.scheme, acceptedURLSchemes.contains(scheme) else { continue }
            if url.host == "open" {
                let parts = url.pathComponents.dropFirst()
                guard let value = parts.last, parts.count <= 2 else { continue }
                let mode = parts.count == 2 ? parts.first : nil
                if mode == "session" || mode == "temp" {
                    guard configuredSessions().contains(value) else { continue }
                    if mode == "session" { openTerminalSession(value, isolated: false) }
                    else { openPreset(catalog.temporaryPreset(for: value), isolated: false) }
                } else if mode == nil || mode == "side",
                          let preset = catalog.groups.flatMap({ $0.presets }).first(where: { $0.id == value }) {
                    openPreset(preset, isolated: mode == "side")
                }
                continue
            }
            if url.host == "unlocked" {
                if let retry = unlockRetries.removeValue(forKey: url.lastPathComponent) { retry() }
                continue
            }
            if url.host == "focused-window" {
                if let target = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "target" })?.value {
                    recordFocusedWindow(target)
                }
                continue
            }
            if url.host == "opened-preset" {
                let fields = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
                let id = fields.first { $0.name == "id" }?.value
                let pane = fields.first { $0.name == "pane" }?.value
                if let preset = catalog.groups.flatMap({ $0.presets }).first(where: { $0.id == id }),
                   let entry = ProjectShortcut(session: preset.session, path: preset.workingDirectory,
                       name: preset.alwaysNew ? "" : (preset.displayName ?? preset.name), paneKey: pane,
                       presetID: preset.alwaysNew ? nil : preset.id) {
                    updateShortcuts { $0.visited(entry) }
                }
                continue
            }
            if url.host == "completion" {
                let key = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "key" }?.value
                if let notice = inbox.unread.first(where: { $0.key == key }) { showCompletion(notice) }
                continue
            }
            guard url.host == "tmux" else { continue }
            let target = url.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                .removingPercentEncoding ?? ""
            if let key = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "signal" })?.value,
               waitingNotifications.current[target]?.signalID != key { continue }
            logDiagnostic("notification callback target=\(target)")
            openTerminalTarget(target, isolated: false)
        }
    }

    private func loadInbox() {
        do {
            inbox = try JSONDecoder().decode(CompletionInbox.self, from: Data(contentsOf: inboxFile))
            var migrated = inbox
            migrated.removeExcludedNotices()
            migrated.compactReplies()
            if migrated != inbox { _ = saveInbox(migrated) }
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: inboxFile.path)
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
            _ = saveInbox(inbox)
        } catch {
            inboxAvailable = false
            logDiagnostic("completion inbox unreadable: \(error.localizedDescription)")
        }
    }

    private func removeBanners(_ ids: [String]) {
        guard !ids.isEmpty else { return }
        let notifier = consoleHelper("notifier")
        if !notifier.isEmpty && FileManager.default.isExecutableFile(atPath: notifier) {
            bannerRemovalQueue.async {
                for id in ids {
                    let process = Process()
                    process.executableURL = URL(fileURLWithPath: notifier)
                    process.arguments = ["-remove", id]
                    process.standardOutput = FileHandle.nullDevice
                    if (try? process.run()) != nil { process.waitUntilExit() }
                }
            }
        } else if Bundle.main.bundleIdentifier != nil {
            UNUserNotificationCenter.current().removeDeliveredNotifications(withIdentifiers: ids)
        }
    }

    @discardableResult private func saveInbox(_ next: CompletionInbox) -> Bool {
        do {
            try FileManager.default.createDirectory(at: inboxFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            let temp = inboxFile.deletingLastPathComponent().appendingPathComponent(".inbox-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temp) }
            let data = try JSONEncoder().encode(next)
            guard FileManager.default.createFile(atPath: temp.path, contents: data, attributes: [.posixPermissions: 0o600]),
                  Darwin.rename(temp.path, inboxFile.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
            let remaining = Set(next.unread.map { $0.key })
            let removed = inbox.unread.map { $0.key }.filter { !remaining.contains($0) }
            inbox = next
            if !removed.isEmpty {
                pendingReplyBanners.subtract(removed)
                removeBanners(removed.map { "\(bannerGroupPrefix)-done-" + $0 })
            }
            return true
        } catch {
            logDiagnostic("completion inbox write failed: \(error.localizedDescription)")
            return false
        }
    }

    private func updateInbox(_ root: [String: Any], panes: [[String: Any]]) {
        guard inboxAvailable else { return }
        let progress = root["project_progress"] as? [String: Any]
        let projects = progress?["state"] as? String == "ready" ? progress?["projects"] as? [[String: Any]] : nil
        if let projects {
            currentProjects.removeAll()
            for project in projects {
                if let id = project["id"] as? String, !CompletionInbox.excludesProject(id), let token = project["completion_id"] as? String {
                    currentProjects[id] = token
                }
            }
        }
        latestReplyTargets.removeAll()
        for pane in panes {
            if let paneID = pane["task_id"] as? String, let reply = pane["reply_completion"] as? [String: Any],
               let sid = reply["session_id"] as? String, let target = pane["target"] as? String {
                latestReplyTargets[paneID + "/" + sid] = target
            }
        }
        var next = inbox
        next.ingest(projects: projects, panes: panes, now: Date())
        if next != inbox {
            let newItems = next.unread.filter { !inbox.seen.contains($0.key) }
            let menuChanged = next.unread != inbox.unread || next.projectGroups != inbox.projectGroups
            guard saveInbox(next) else { return }
            if menuChanged {
                refreshCompletionMenu()
                announceCompletions(newItems)
            }
        }
        recoverCompletions()
        recoverReplies()
        checkReplyActivity()
        syncCompletionAcks()
    }

    private func ingestAgentSignals(_ root: [String: Any], panes: [[String: Any]]) {
        if let feed = AppActivity.decode(root["app_activity_v1"]) {
            ingestAppActivity(feed, origin: hasRemoteHost ? "host" : "mac")
        }
        agentSignals.update(root)
        guard inboxAvailable, !agentSignals.rows.isEmpty else { return }
        var next = inbox
        agentSignals.ingest(into: &next, panes: panes, now: Date())
        guard next != inbox else { return }
        let added = next.unread.filter { !inbox.seen.contains($0.key) }
        guard saveInbox(next) else { return }
        refreshCompletionMenu()
        announceCompletions(added)
    }

    private func ingestAppActivity(_ feed: AppActivity, origin: String) {
        guard inboxAvailable else { return }
        var next = inbox
        feed.merge(origin: origin, inbox: &next, now: Date())
        guard next != inbox else { return }
        let added = next.unread.filter { !inbox.seen.contains($0.key) }
        guard saveInbox(next) else { return }
        refreshCompletionMenu()
        announceCompletions(added)
    }

    private func syncCompletionAcks() {
        guard let baseURL = dashboardURL, inbox.pendingAcks != nil else { return }
        let url = baseURL.appendingPathComponent("api/project-progress/ack")
        projectReadSync.drain(pending: {
            Array((self.inbox.pendingAcks ?? [:]).keys)
        }, send: { token, finish in
            guard let project = self.inbox.pendingAcks?[token] else { finish(true); return }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.timeoutInterval = 5
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: [
                "project_id": project,
                "completion_id": token,
            ])
            URLSession.shared.dataTask(with: request) { _, response, _ in
                DispatchQueue.main.async {
                    let status = (response as? HTTPURLResponse)?.statusCode
                    // A newer run or a removed project has no server-side receipt to update.
                    finish([200, 404, 409].contains(status ?? 0))
                }
            }.resume()
        }, commit: { delivered in
            var next = self.inbox
            for token in delivered { next.pendingAcks?.removeValue(forKey: token) }
            if next.pendingAcks?.isEmpty == true { next.pendingAcks = nil }
            return next == self.inbox || self.saveInbox(next)
        })
    }

    private func announceCompletions(_ items: [CompletionNotice]) {
        pendingReplyBanners.formUnion(items.filter { $0.agentSession != nil }.map { $0.key })
        announce(items.filter { $0.agentSession == nil })
    }

    private func announce(_ items: [CompletionNotice]) {
        guard let first = items.first else { return }
        notify(items.count == 1 ? first.title : "\(items.count) 项新提醒",
               items.count == 1 ? String(first.detail.prefix(110)) : "点菜单栏橙色角标查看所有未读结果",
               completionKey: first.key)
    }

    private func checkReplyActivity() {
        let replies = inbox.unread.filter { $0.agentSession != nil }
        guard !checkingReplies, !replies.isEmpty else { return }
        let stamps = Dictionary(uniqueKeysWithValues: replies.map { ($0.key, $0.date.timeIntervalSince1970) })
        guard let input = try? JSONEncoder().encode(stamps) else { return }
        checkingReplies = true
        runCommandAsync(consoleHelper("connection"), ["rpc", "remote_reply_activity.py"], input: input) { res in
            self.checkingReplies = false
            if res.exitCode == 0,
               let handled = try? JSONDecoder().decode([String].self, from: Data(res.stdout.utf8)) {
                let obsolete = Set(handled).intersection(stamps.keys)
                var next = self.inbox
                next.unread.removeAll { obsolete.contains($0.key) }
                if next != self.inbox, self.saveInbox(next) { self.refreshCompletionMenu() }
            }
            let checkedBanners = self.pendingReplyBanners.intersection(stamps.keys)
            self.pendingReplyBanners.subtract(checkedBanners)
            self.announce(self.inbox.unread.filter { checkedBanners.contains($0.key) })
            if !self.pendingReplyBanners.isEmpty { self.checkReplyActivity() }
        }
    }

    private func syncStandaloneEventReads() {
        let script = consoleHelper("panebell")
        guard !script.isEmpty, inbox.pendingEventReads != nil else { return }
        eventReadSync.drain(pending: {
            Array(self.inbox.pendingEventReads ?? [])
        }, send: { id, finish in
            guard let input = try? JSONSerialization.data(withJSONObject: ["action": "read", "id": id]) else {
                finish(false)
                return
            }
            self.runCommandAsync("/usr/bin/python3", ["-B", script, "request"], timeout: 10, input: input) { res in
                finish(res.exitCode == 0)
            }
        }, commit: { delivered in
            var next = self.inbox
            next.pendingEventReads?.subtract(delivered)
            if next.pendingEventReads?.isEmpty == true { next.pendingEventReads = nil }
            return next == self.inbox || self.saveInbox(next)
        })
    }

    private func recoverReplies() {
        guard let baseURL = dashboardURL, !receiptsInFlight else { return }
        var query = URLComponents(url: baseURL.appendingPathComponent("api/reply-receipts"), resolvingAgainstBaseURL: false)
        let after = inbox.receiptCursor ?? 0
        query?.queryItems = [URLQueryItem(name: "after", value: String(after)),
                             URLQueryItem(name: "since", value: String(inbox.installedAt.timeIntervalSince1970))]
        guard let url = query?.url else { return }
        receiptsInFlight = true
        URLSession.shared.dataTask(with: URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 8)) {
            [weak self] data, response, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.receiptsInFlight = false
                guard (response as? HTTPURLResponse)?.statusCode == 200, let data,
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rows = obj["events"] as? [[String: Any]], let cursor = obj["cursor"] as? Int,
                      cursor > after else { return }
                let panes: [[String: Any]] = rows.map { ["name": $0["name"] ?? "Codex",
                    "task_id": $0["task_id"] ?? "", "reply_completion": $0] }
                var next = self.inbox
                next.ingest(projects: nil, panes: panes, now: Date())
                next.receiptCursor = cursor
                let added = next.unread.filter { !self.inbox.seen.contains($0.key) }
                guard self.saveInbox(next), !added.isEmpty else { return }
                self.refreshCompletionMenu()
                self.announceCompletions(added)
                self.checkReplyActivity()
            }
        }.resume()
    }

    private func recoverCompletions() {
        guard let baseURL = dashboardURL, !historyInFlight, let (project, run) = inbox.recoverRuns.sorted(by: { $0.key < $1.key }).first else { return }
        let started = Date()
        let since = inbox.historyChecked[project] ?? inbox.installedAt
        var query = URLComponents(url: baseURL.appendingPathComponent("api/project-completions"), resolvingAgainstBaseURL: false)
        query?.queryItems = [URLQueryItem(name: "project", value: project),
                             URLQueryItem(name: "since", value: String(since.timeIntervalSince1970))]
        guard let url = query?.url else { return }
        historyInFlight = true
        var request = URLRequest(url: url)
        request.timeoutInterval = 8
        URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                self.historyInFlight = false
                guard (response as? HTTPURLResponse)?.statusCode == 200, let data,
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let rows = root["projects"] as? [[String: Any]] else { return }
                var next = self.inbox
                next.ingest(projects: rows, panes: [], now: Date(), history: true)
                if next.recoverRuns[project] == run {
                    next.recoverRuns.removeValue(forKey: project)
                    next.historyChecked[project] = started
                }
                let newItems = next.unread.filter { !self.inbox.seen.contains($0.key) }
                guard self.saveInbox(next) else { return }
                self.refreshCompletionMenu()
                if let first = newItems.first {
                    self.notify("补收 \(newItems.count) 项完成结果", first.title, completionKey: first.key)
                }
            }
        }.resume()
    }

    private func refreshCompletionMenu() {
        setConsoleBadge(waitingCount: waitingNotifications.unread.count)
        rebuildConsoleMenuIfNeeded(force: true, waitingEntries: pendingWaitingEntries ?? currentWaitingEntries)
    }

    private func addCompletionItems(_ menu: NSMenu) {
        displayedWindowBatches.removeAll(keepingCapacity: true)
        if !inboxAvailable { addInfo(menu, "未读记录暂时不可读取"); return }
        guard !inbox.unread.isEmpty else { return }
        let waiting = inbox.unread.filter(\.isAppWait)
        if !waiting.isEmpty {
            addInfo(menu, "待处理 · 应用（\(waiting.count)）")
            for entry in waiting.sorted(by: { $0.date > $1.date }) { addNoticeItem(entry, to: menu) }
            menu.addItem(.separator())
        }
        let count = inbox.unread.count - waiting.count
        guard count > 0 else { return }
        addInfo(menu, "✓ 新完成 · 未读（\(count)）")
        let batches = inbox.batches(in: completionWindows)
        for batch in batches {
            // Directory submenus can be populated again while AppKit is tracking
            // the menu. Keep their selection frozen with the top-level menu.
            if case .window(let window) = batch.scope { displayedWindowBatches[window] = batch }
            guard batch.entries.count > 1 else { continue }
            let title = ProjectFileMenus.truncateText(batch.label, maxChars: 48) + "（\(batch.entries.count)）"
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.attributedTitle = ProjectFileMenus.twoLineAttributedTitle(primary: title, subtitle: batch.entries.first?.title)
            let submenu = NSMenu(title: title)
            submenu.delegate = fileMenus
            addBatchAction(batch, to: submenu)
            submenu.addItem(.separator())
            for entry in batch.entries { addNoticeItem(entry, to: submenu) }
            item.submenu = submenu
            menu.addItem(item)
        }
        for batch in batches where batch.entries.count == 1 { addNoticeItem(batch.entries[0], to: menu) }
        menu.addItem(.separator())
    }

    private func addWindowReadAction(_ menu: NSMenu, target: String, name: String) {
        let window = CompletionWindows.Window(target: String(target.prefix { $0 != "." }), name: name)
        if let batch = displayedWindowBatches[window] { addBatchAction(batch, to: menu) }
    }

    private func addBatchAction(_ batch: CompletionBatch, to menu: NSMenu) {
        let title = "确认\(batch.subject)全部完成提醒（\(batch.entries.count) 条）"
        let item = NSMenuItem(title: title, action: #selector(readBatch(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = batch
        item.toolTip = "\(batch.label)\n只标记这里列出的完成提醒，保留待授权、待回答和新到的提醒。"
        menu.addItem(item)
    }

    @objc private func readBatch(_ item: NSMenuItem) {
        if let batch = item.representedObject as? CompletionBatch { markBatchRead(batch) }
    }

    private func markBatchRead(_ batch: CompletionBatch) {
        var next = inbox
        next.read(batch, in: completionWindows)
        commitReads(next)
    }

    private func addNoticeItem(_ entry: CompletionNotice, to menu: NSMenu) {
        let shortTitle = ProjectFileMenus.truncateText(entry.title, maxChars: 64)
        let item = NSMenuItem(title: shortTitle, action: #selector(openCompletion(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = entry.key
        item.attributedTitle = ProjectFileMenus.twoLineAttributedTitle(primary: shortTitle, subtitle: String(entry.detail.prefix(100)))
        item.toolTip = ProjectFileMenus.truncateText(entry.detail, maxChars: 180)
        menu.addItem(item)
    }

    @objc private func openCompletion(_ item: NSMenuItem) {
        if let key = item.representedObject as? String, let entry = inbox.unread.first(where: { $0.key == key }) {
            showCompletion(entry)
        }
    }

    private func markRead(_ entry: CompletionNotice) {
        var next = inbox
        next.read(entry)
        commitReads(next)
    }

    private func commitReads(_ next: CompletionInbox) {
        guard next != inbox else { return }
        if saveInbox(next) {
            refreshCompletionMenu()
            syncCompletionAcks()
            syncStandaloneEventReads()
        } else {
            _ = NoticePanel(title: "无法保存已读状态", detail: "提醒仍保留在收件箱中，请稍后重试。",
                            destination: nil, laterTitle: nil).run()
        }
    }

    private func showCompletion(_ entry: CompletionNotice) {
        let replyTarget = latestReplyTargets[(entry.paneID ?? "") + "/" + (entry.agentSession ?? "")]
        let liveEventTarget = entry.paneID.flatMap { pid in
            lastLivePanes.first(where: {
                ($0["task_id"] as? String) == pid &&
                (!entry.key.hasPrefix("agent/") || ($0["agent_signal_id"] as? String) == entry.key)
            })?["target"] as? String
        }
        let target = replyTarget ?? liveEventTarget
        let currentProject = dashboardURL != nil && entry.project.flatMap { currentProjects[$0] } == entry.token && entry.project != nil
        let app = entry.localApp
        let destination = app != nil ? "打开 DSH" : target != nil ? "打开原窗口" : currentProject ? "打开项目" : nil
        let batch = inbox.batches(in: completionWindows).first {
            $0.entries.count > 1 && $0.entries.contains(where: { $0.key == entry.key })
        }
        let batchTitle = batch.map { "确认\($0.subject) \($0.entries.count) 条" }
        let detail = (batch.map { $0.label + "\n\n" } ?? "") + entry.detail
        let action = NoticePanel(title: entry.title, detail: detail, destination: destination,
                                 batchTitle: batchTitle).run()
        if action == .batch, let batch { markBatchRead(batch); return }
        if action == .read { markRead(entry); return }
        guard action == .open else { return }
        if let app {
            if app.activate(options: [.activateAllWindows]), !entry.isAppWait { markRead(entry) }
            return
        }
        if let target {
            if dashboardURL != nil && replyTarget != nil {
                // The menu may have stayed open while a window was renamed or reused.
                openVerifiedReply(entry)
            } else {
                openTerminalTarget(target, isolated: false) { [weak self] in self?.markRead(entry) }
            }
        } else if currentProject, let id = entry.project, let baseURL = dashboardURL {
            var url = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)
            url?.fragment = "projects/project-" + id
            if let url = url?.url, NSWorkspace.shared.open(url) { markRead(entry) }
        }
    }

    private func openVerifiedReply(_ entry: CompletionNotice) {
        guard let apiURL else {
            if let pid = entry.paneID,
               let target = lastLivePanes.first(where: { ($0["task_id"] as? String) == pid })?["target"] as? String {
                openTerminalTarget(target, isolated: false) { [weak self] in self?.markRead(entry) }
            } else {
                showWindowOpenFailure("此回复的原窗口已关闭、已切换会话或暂时无法核实。未读摘要仍保留。")
            }
            return
        }
        var request = URLRequest(url: apiURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 8
        URLSession.shared.dataTask(with: request) { [weak self] data, _, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                guard let data, let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let panes = root["panes"] as? [[String: Any]],
                      let pane = panes.first(where: {
                          ($0["task_id"] as? String) == entry.paneID
                              && (($0["reply_completion"] as? [String: Any])?["session_id"] as? String) == entry.agentSession
                      }), let target = pane["target"] as? String else {
                    self.showWindowOpenFailure("此回复的原窗口已关闭、已切换会话或暂时无法核实。未读摘要仍保留。")
                    return
                }
                self.openTerminalTarget(target, isolated: false) { [weak self] in self?.markRead(entry) }
            }
        }.resume()
    }

    private func fileModificationDate(_ path: String) -> Date? {
        (try? FileManager.default.attributesOfItem(atPath: path))?[.modificationDate] as? Date
    }

    private func rebuildConsoleMenuIfNeeded(force: Bool = false, waitingEntries: [WaitingEntry]? = nil) {
        let nextWaiting = waitingEntries ?? currentWaitingEntries
        let waitingChanged = nextWaiting != currentWaitingEntries
        if fileMenus.isTracking {
            if force || waitingChanged {
                pendingConsoleRebuild = true
                pendingWaitingEntries = nextWaiting
            }
            return
        }
        let sMtime = fileModificationDate(sessionsPath)
        let pMtime = fileModificationDate(presetsPath)
        guard force || sMtime != lastSessionsMtime || pMtime != lastPresetsMtime || waitingChanged else { return }
        lastSessionsMtime = sMtime
        lastPresetsMtime = pMtime
        currentWaitingEntries = nextWaiting
        pendingConsoleRebuild = false
        pendingWaitingEntries = nil
        catalog = PresetCatalog.load()
        buildConsoleMenu()
    }

    private func setConsoleBadge(waitingCount: Int) {
        guard consoleItem != nil else { return }
        let total = waitingCount + inbox.unread.count
        let text = total > 0 ? "PB·\(total)" : "PB"
        let key = "\(text)|\(waitingCount > 0)"
        guard key != lastConsoleBadgeKey else { return }
        lastConsoleBadgeKey = key
        let font = NSFont.monospacedSystemFont(ofSize: 13, weight: .semibold)
        if total > 0 {
            consoleItem.button?.attributedTitle = NSAttributedString(
                string: text,
                attributes: [.foregroundColor: NSColor.systemOrange, .font: font]
            )
        } else {
            consoleItem.button?.attributedTitle = NSAttributedString(
                string: text,
                attributes: [.font: font]
            )
        }
    }

    @objc private func refresh() {
        guard let apiURL else {
            fetchStandaloneSnapshot()
            return
        }
        guard !isRefreshingStatus else { return }
        isRefreshingStatus = true
        rebuildConsoleMenuIfNeeded(force: false)
        var request = URLRequest(url: apiURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 8
        URLSession.shared.dataTask(with: request) { [weak self] data, response, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRefreshingStatus = false
                guard error == nil,
                      let data,
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                    let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                    self.logDiagnostic("refresh failed status=\(status) bytes=\(data?.count ?? 0) error=\(error?.localizedDescription ?? "JSON parse failed")")
                    self.handleFailure()
                    return
                }
                let reconnected = self.failures >= 2
                self.failures = 0
                self.render(root)
                if reconnected { self.rebuildConsoleMenuIfNeeded(force: true) }
            }
        }.resume()
    }

    @objc private func refreshPanes() {
        if hasRemoteHost {
            localActivity.refresh { [weak self] feed in self?.ingestAppActivity(feed, origin: "mac") }
        }
        guard let panesURL else {
            fetchStandaloneSnapshot()
            return
        }
        guard !isRefreshingPanes, !isRefreshingStatus else { return }
        isRefreshingPanes = true
        var request = URLRequest(url: panesURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 3.0
        URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            DispatchQueue.main.async {
                guard let self else { return }
                self.isRefreshingPanes = false
                guard error == nil,
                      let data,
                      let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let panes = root["panes"] as? [[String: Any]] else {
                    return
                }
                self.ingestAgentSignals(root, panes: panes)
                _ = self.applyPanesSnapshot(panes, notifyIfInitialized: self.initialized)
            }
        }.resume()
    }

    private func fetchStandaloneSnapshot() {
        guard !isRefreshingPanes, !isRefreshingStatus else { return }
        let script = consoleHelper("panebell")
        guard !script.isEmpty else { return }
        isRefreshingPanes = true
        rebuildConsoleMenuIfNeeded(force: false)
        let input = Data(#"{"action":"console_snapshot"}"#.utf8)
        runCommandAsync("/usr/bin/python3", ["-B", script, "request"], timeout: 10, input: input) { [weak self] res in
            guard let self else { return }
            self.isRefreshingPanes = false
            guard res.exitCode == 0,
                  let data = res.stdout.data(using: .utf8),
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rawPanes = root["panes"] as? [[String: Any]] else {
                self.handleFailure()
                return
            }
            let reconnected = self.failures >= 2
            self.failures = 0
            let panes = AgentModalDetector.normalizePanes(rawPanes)
            self.ingestAgentSignals(root, panes: panes)
            if self.inboxAvailable, let events = root["standalone_completions"] as? [[String: Any]] {
                var next = self.inbox
                next.ingestStandaloneEvents(events, now: Date())
                if next != self.inbox {
                    let newItems = next.unread.filter { !self.inbox.seen.contains($0.key) }
                    let menuChanged = next.unread != self.inbox.unread
                    if self.saveInbox(next), menuChanged {
                        self.refreshCompletionMenu()
                        self.announceCompletions(newItems)
                    }
                }
                self.syncStandaloneEventReads()
            }
            _ = self.applyPanesSnapshot(panes, notifyIfInitialized: self.initialized)
            if !self.initialized || reconnected {
                self.initialized = true
                self.rebuildConsoleMenuIfNeeded(force: true)
            }
        }
    }

    private func handleFailure() {
        failures += 1
        if failures >= 2 { rebuildConsoleMenuIfNeeded(force: true) }
    }

    @discardableResult
    private func applyPanesSnapshot(_ rawPanes: [[String: Any]], notifyIfInitialized: Bool) -> Set<String> {
        let panes = agentSignals.applying(to: AgentModalDetector.normalizePanes(rawPanes))
        let missing = agentSignals.piCoverage(panes).missing
        let coverageChanged = unpairedPiCount != missing
        unpairedPiCount = missing
        lastLivePanes = panes
        let windows = CompletionWindows(panes)
        let windowsChanged = windows != completionWindows && !inbox.unread.isEmpty
        completionWindows = windows
        lastPanesSyncedAt = Date()
        fileMenus.updateLivePanes(panes)

        var waitingEntries: [WaitingEntry] = []
        var waitingPromptsByTarget: [String: WaitingPrompt] = [:]
        var waitingSummaryByTarget: [String: String] = [:]
        for p in panes {
            let st = (p["state"] as? String) ?? ""
            guard st == "waiting" || st == "waiting_input",
                  let target = p["target"] as? String,
                  let session = p["session"] as? String,
                  !session.contains("__mac"),
                  !session.hasPrefix(hostViewPrefix) else { continue }
            let win = (p["window"] as? Int) ?? 0
            let name = ProjectFileMenus.cleanWindowDisplayName((p["name"] as? String) ?? "window")
            let cmd = (p["command"] as? String) ?? ""
            let rawKind = (p["wait_kind"] as? String) ?? ""
            let kind = st == "waiting" ? "permission" : (rawKind.isEmpty ? "input" : rawKind)
            let tailLines = (p["tail"] as? [String]) ?? []
            let summary = ((p["summary"] as? String) ?? tailLines.last ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let preview = (p["preview"] as? [String]) ?? Array(tailLines.suffix(5))
            let age = p["activity_age_seconds"] as? Double
            let entry = WaitingEntry(
                target: target,
                session: session,
                window: win,
                name: name,
                command: cmd,
                kind: kind,
                summary: summary,
                preview: preview,
                ageSeconds: age
            )
            waitingEntries.append(entry)
            if entry.isUrgent {
                waitingPromptsByTarget[target] = WaitingPrompt(
                    paneID: p["task_id"] as? String ?? target, kind: kind, summary: summary,
                    queuedQuestion: p["queued_question"] as? Bool == true,
                    signalID: p["agent_signal_id"] as? String
                )
                let prefix = kind == "permission" ? "" : "[待拍板] "
                waitingSummaryByTarget[target] = summary.isEmpty
                    ? "\(session):\(win) · \(name)"
                    : "\(session):\(win) · \(name) — \(prefix)\(ProjectFileMenus.truncateText(summary, maxChars: 72))"
            }
        }
        waitingEntries.sort { lhs, rhs in
            let lPri = lhs.kind == "permission" ? 0 : (lhs.kind == "reply_confirm" ? 1 : 2)
            let rPri = rhs.kind == "permission" ? 0 : (rhs.kind == "reply_confirm" ? 1 : 2)
            if lPri != rPri { return lPri < rPri }
            let lAge = lhs.ageSeconds ?? Double.greatestFiniteMagnitude
            let rAge = rhs.ageSeconds ?? Double.greatestFiniteMagnitude
            if abs(lAge - rAge) > 1 { return lAge < rAge }
            return (lhs.session, lhs.window, lhs.target) < (rhs.session, rhs.window, rhs.target)
        }
        if notifyIfInitialized {
            let cleared = waitingNotifications.unread.compactMap { target, old -> String? in
                guard waitingPromptsByTarget[target] == nil || old.signalID != waitingPromptsByTarget[target]?.signalID
                else { return nil }
                return "\(bannerGroupPrefix)-wait-" + (old.signalID ?? target)
            }
            removeBanners(cleared)
        }
        let previousUnread = waitingNotifications.unread
        let newlyWaiting = waitingNotifications.update(waitingPromptsByTarget, notify: notifyIfInitialized)

        // Always update menu bar badge immediately (even while menu is open)
        setConsoleBadge(waitingCount: waitingNotifications.unread.count)
        rebuildConsoleMenuIfNeeded(force: windowsChanged || coverageChanged || previousUnread != waitingNotifications.unread,
                                   waitingEntries: waitingEntries)

        for target in newlyWaiting {
            notifyWaitingTargetIfNeeded(target, message: waitingSummaryByTarget[target] ?? target)
        }
        checkTerminalVisit()
        return Set(waitingPromptsByTarget.keys)
    }

    private func render(_ root: [String: Any]) {
        guard let rawPanes = root["panes"] as? [[String: Any]] else { handleFailure(); return }
        ingestAgentSignals(root, panes: rawPanes)
        let panes = agentSignals.applying(to: AgentModalDetector.normalizePanes(rawPanes))
        updateInbox(root, panes: panes)
        _ = applyPanesSnapshot(panes, notifyIfInitialized: initialized)
        if !initialized { initialized = true; rebuildConsoleMenuIfNeeded(force: true) }
    }

    private func notifyWaitingTargetIfNeeded(_ target: String, message: String) {
        // The hidden splits of the same tab still need banners.
        let prompt = waitingNotifications.current[target]
        let title = prompt?.signalID == nil ? "tmux 待授权 / 待拍板" : (prompt?.summary ?? "终端等待操作")
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier == "com.github.wez.wezterm" else {
            notify(title, message, tmuxTarget: target)
            return
        }
        let winKey = String(target.split(separator: ".").first ?? Substring(target))
        let pid = app.processIdentifier
        let args = ["frontmost", "--assume-frontmost", "--frontmost-pid", String(pid)]
        runCommandAsync(consoleHelper("terminal"), args, timeout: 4) { [weak self] res in
            guard let self, self.waitingNotifications.unread[target] == prompt else { return }
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == pid, res.exitCode == 0,
               let data = res.stdout.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (obj["frontmost"] as? Bool) == true,
               let activeTargets = obj["targets"] as? [String],
               activeTargets == [winKey], obj["verified_target"] as? String == winKey,
               TerminalVisit(window: winKey, panes: self.lastLivePanes)?.target == target {
                self.logDiagnostic("suppressed notification for frontmost active target=\(target)")
                return
            }
            self.notify(title, message, tmuxTarget: target)
        }
    }

    private func buildConsoleMenu() {
        let menu = NSMenu()
        menu.delegate = fileMenus
        if !initialized || failures >= 2 {
            addInfo(menu, failures >= 2 ? "连接中断 · 显示上次收到的状态" : "正在读取终端状态…")
        } else if unpairedPiCount > 0 {
            addInfo(menu, "\(unpairedPiCount) 个 Pi 窗口未接入提醒 · 请检查扩展或执行 /reload")
        }
        addSessionActions(menu, waitingEntries: currentWaitingEntries)
        menu.addItem(.separator())
        addAction(menu, "打开全部控制台", #selector(openConsole))
        addAction(menu, "刷新", #selector(refresh))
        addAction(menu, quitMenuTitle, #selector(quit))
        consoleItem.menu = menu
    }

    private func makeWaitingMenuItem(_ entry: WaitingEntry) -> NSMenuItem {
        let cmdSuffix = entry.command.isEmpty ? "" : " (\(entry.command))"
        let badge = entry.kind == "permission" ? "🟡" : (entry.kind == "reply_confirm" ? "🟠" : "🔵")
        let primary = "\(badge) \(entry.session) · \(entry.window) · \(entry.name)\(cmdSuffix)\(entry.ageLabel)"
        let item = NSMenuItem(
            title: primary,
            action: #selector(openWaitingItem(_:)),
            keyEquivalent: ""
        )
        item.target = self
        item.representedObject = entry.target
        item.attributedTitle = ProjectFileMenus.twoLineAttributedTitle(primary: primary, subtitle: entry.summary)
        let tipLines = entry.preview.isEmpty ? (entry.summary.isEmpty ? [] : [entry.summary]) : entry.preview
        let actionHint = "点击直接跳转（按住 ⌥ Option 点击在新窗口并排打开）"
        item.toolTip = tipLines.isEmpty ? actionHint : (tipLines.joined(separator: "\n") + "\n\n" + actionHint)
        return item
    }

    // Activation and the optional WezTerm callback catch immediate visits. A pane
    // refresh also catches switches inside an already focused tmux client.
    private func checkTerminalVisit(entered: Bool = false, hint: String? = nil) {
        guard fastPaneTimer != nil else { return }
        let waiting = waitingNotifications.unread
        let live = Set(lastLivePanes.compactMap { $0["task_id"] as? String })
        let notices = inbox.unread.filter { live.contains($0.paneID ?? "") }
        guard !waiting.isEmpty || !notices.isEmpty,
              let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier == "com.github.wez.wezterm" else {
            visitGeneration += 1
            probingVisit = false
            observedFocus = nil
            return
        }
        guard entered || !probingVisit else { return }
        visitGeneration += 1
        let generation = visitGeneration
        probingVisit = true
        let pid = app.processIdentifier
        let args = ["frontmost", "--assume-frontmost", "--frontmost-pid", String(pid)]
        runCommandAsync(consoleHelper("terminal"), args, timeout: 4) { [weak self] res in
            guard let self, generation == self.visitGeneration else { return }
            self.probingVisit = false
            guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                  res.exitCode == 0, !res.timedOut,
                  let obj = try? JSONSerialization.jsonObject(with: Data(res.stdout.utf8)) as? [String: Any],
                  obj["frontmost"] as? Bool == true else { return }
            let guiPane = obj["foreground_pane_id"] as? Int
            guard let window = obj["verified_target"] as? String,
                  obj["targets"] as? [String] == [window] else {
                if let guiPane, guiPane != self.observedFocus?.guiPane {
                    self.observedFocus = TerminalFocus(guiPane: guiPane, window: nil, split: nil)
                }
                return
            }
            guard hint == nil || hint == window else { return }
            let visit = TerminalVisit(window: window, panes: self.lastLivePanes)
            let focus = TerminalFocus(guiPane: guiPane, window: window, split: visit?.target)
            let previous = self.observedFocus
            self.observedFocus = focus
            // Startup and a new arrival in a stationary tab are not visits.
            guard entered || focus.moved(from: previous), let visit else { return }
            let keys = Set(notices.filter { $0.paneID == visit.paneID }.map(\.key))
            let prompt = waiting[visit.target]
            guard !keys.isEmpty || prompt?.paneID == visit.paneID else { return }
            guard let panesURL else {
                self.readVisit(visit, keys: keys, prompt: prompt)
                return
            }
            // Confirm the live split and conversation without asking for a transcript.
            var query = URLComponents(url: panesURL, resolvingAgainstBaseURL: false)
            query?.queryItems = [URLQueryItem(name: "focused", value: visit.paneID)]
            guard let url = query?.url else { return }
            self.probingVisit = true
            let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 4)
            URLSession.shared.dataTask(with: request) { [weak self] data, response, _ in
                DispatchQueue.main.async {
                    guard let self, generation == self.visitGeneration else { return }
                    self.probingVisit = false
                    guard NSWorkspace.shared.frontmostApplication?.processIdentifier == pid,
                          (response as? HTTPURLResponse)?.statusCode == 200, let data,
                          let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let rows = root["panes"] as? [[String: Any]] else { return }
                    var signals = self.agentSignals
                    signals.update(root)
                    guard let confirmed = TerminalVisit(window: window, panes: signals.applying(to: rows)),
                          confirmed.paneID == visit.paneID, confirmed.target == visit.target else { return }
                    self.readVisit(confirmed, keys: keys, prompt: prompt)
                }
            }.resume()
        }
    }

    private func readVisit(_ visit: TerminalVisit, keys: Set<String>, prompt: WaitingPrompt?) {
        var changed = false
        if let prompt, prompt.paneID == visit.paneID, prompt.signalID == visit.signalID,
           waitingNotifications.markViewed(prompt, at: visit.target) {
            removeBanners(["\(bannerGroupPrefix)-wait-" + (prompt.signalID ?? visit.target)])
            changed = true
        }
        var next = inbox
        next.read { keys.contains($0.key) && visit.matches($0) }
        if next != inbox, saveInbox(next) {
            syncStandaloneEventReads()
            changed = true
        }
        if changed { refreshCompletionMenu() }
    }

    private func recordFocusedWindow(_ target: String) {
        guard target.range(of: #"^[A-Za-z0-9_-]+:[0-9]+$"#, options: .regularExpression) != nil,
              !target.hasPrefix(hostViewPrefix) else { return }
        checkTerminalVisit(entered: true, hint: target)
        guard let panesURL else {
            if let pane = lastLivePanes.first(where: {
                ($0["target"] as? String)?.hasPrefix(target + ".") == true && $0["active"] as? Bool == true
            }), let session = pane["session"] as? String, let path = pane["path"] as? String,
               let entry = ProjectShortcut(session: session, path: path, name: pane["name"] as? String ?? "",
                                           paneKey: pane["task_id"] as? String) {
                updateShortcuts { $0.visited(entry) }
            }
            return
        }
        focusRequest?.cancel()
        focusGeneration += 1
        let generation = focusGeneration
        var request = URLRequest(url: panesURL)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.timeoutInterval = 4
        focusRequest = URLSession.shared.dataTask(with: request) { [weak self] data, _, error in
            guard error == nil, let data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let panes = root["panes"] as? [[String: Any]],
                  let pane = panes.first(where: {
                      ($0["target"] as? String)?.hasPrefix(target + ".") == true && $0["active"] as? Bool == true
                  }), let session = pane["session"] as? String, let path = pane["path"] as? String,
                  let entry = ProjectShortcut(session: session, path: path, name: pane["name"] as? String ?? "",
                                              paneKey: pane["task_id"] as? String) else { return }
            DispatchQueue.main.async {
                guard let self, self.focusGeneration == generation else { return }
                self.updateShortcuts { $0.visited(entry) }
            }
        }
        focusRequest?.resume()
    }

    private static let shortcutsPreference = "ProjectShortcuts.v1"

    private func updateShortcuts(_ edit: (inout ProjectShortcuts) -> Void) {
        var next = shortcuts
        edit(&next)
        guard next != shortcuts, let data = try? JSONEncoder().encode(next) else { return }
        focusGeneration += 1
        focusRequest?.cancel()
        UserDefaults.standard.set(data, forKey: Self.shortcutsPreference)
        shortcuts = next
        rebuildConsoleMenuIfNeeded(force: true, waitingEntries: pendingWaitingEntries ?? currentWaitingEntries)
    }

    private func addPinAction(_ menu: NSMenu, _ entry: ProjectShortcut) {
        let item = NSMenuItem(title: shortcuts.isPinned(entry) ? "取消固定" : "固定到菜单",
                              action: #selector(togglePin(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = entry
        item.toolTip = entry.path
        menu.addItem(item)
    }

    @objc private func togglePin(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? ProjectShortcut else { return }
        updateShortcuts { $0.togglePin(entry) }
    }

    private func addShortcuts(_ menu: NSMenu, title: String, entries: [ProjectShortcut], pinned: Bool) {
        let list = NSMenu(title: title)
        list.delegate = fileMenus
        if entries.isEmpty {
            addInfo(list, pinned ? "从窗口菜单选择「固定到菜单」" : "打开项目窗口后会显示在这里")
        } else {
            let manage = NSMenu(title: pinned ? "取消固定" : "固定到菜单")
            manage.delegate = fileMenus
            for entry in entries {
                let name = entry.label + " · " + entry.session
                let item = NSMenuItem(title: name, action: #selector(openShortcut(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = entry
                item.toolTip = entry.path
                list.addItem(item)
                if pinned || !shortcuts.isPinned(entry) {
                    let pin = NSMenuItem(title: name, action: #selector(togglePin(_:)), keyEquivalent: "")
                    pin.target = self
                    pin.representedObject = entry
                    pin.toolTip = entry.path
                    manage.addItem(pin)
                }
            }
            if !manage.items.isEmpty {
                list.addItem(.separator())
                let item = NSMenuItem(title: manage.title + "…", action: nil, keyEquivalent: "")
                item.submenu = manage
                list.addItem(item)
            }
        }
        let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        parent.submenu = list
        menu.addItem(parent)
    }

    private func recipe(for entry: ProjectShortcut) -> WindowPreset? {
        let recipes = catalog.presets(for: entry.session).filter { !$0.alwaysNew }
        if let id = entry.presetID, let recipe = recipes.first(where: { $0.id == id }) { return recipe }
        return recipes.first { $0.name == entry.label && $0.workingDirectory == entry.path }
    }

    @objc private func openShortcut(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? ProjectShortcut else { return }
        let preset = recipe(for: entry) ?? WindowPreset(index: catalog.overflowMinIndex, name: entry.shellName,
                                                          workingDirectory: entry.path, session: entry.session)
        openPreset(preset, isolated: NSApp.currentEvent?.modifierFlags.contains(.option) == true, saved: entry)
    }

    private func choosePane(_ rows: [[String: Any]], for entry: ProjectShortcut) -> String? {
        let select = NSPopUpButton(frame: NSRect(x: 0, y: 0, width: 380, height: 26), pullsDown: false)
        for row in rows {
            guard let win = row["window"] as? Int, let pane = row["pane"] as? Int,
                  let name = row["name"] as? String, let key = row["key"] as? String else { continue }
            select.addItem(withTitle: "\(entry.session):\(win).\(pane) · \(name)")
            select.lastItem?.representedObject = key
        }
        guard select.numberOfItems > 0 else { return nil }
        let alert = NSAlert()
        alert.messageText = "选择要进入的窗口"
        alert.informativeText = ProjectFileMenus.truncateText(entry.path, maxChars: 160)
        select.toolTip = entry.path
        alert.accessoryView = select
        alert.addButton(withTitle: "进入")
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertFirstButtonReturn ? select.selectedItem?.representedObject as? String : nil
    }

    func addSessionActions(_ menu: NSMenu, waitingEntries: [WaitingEntry] = []) {
        let unread = waitingNotifications.unread
        let urgentEntries = waitingEntries.filter {
            $0.isUrgent && (waitingNotifications.current[$0.target] == nil || unread[$0.target] != nil)
        }
        let stoppedEntries = waitingEntries.filter { !$0.isUrgent }
        let recentStopped = stoppedEntries.filter { ($0.ageSeconds ?? Double.greatestFiniteMagnitude) <= 24 * 3600 }
        let olderStopped = stoppedEntries.filter { ($0.ageSeconds ?? Double.greatestFiniteMagnitude) > 24 * 3600 }

        if !urgentEntries.isEmpty {
            addInfo(menu, "⏳ 待授权 / 待拍板（\(urgentEntries.count)）")
            for entry in urgentEntries {
                menu.addItem(makeWaitingMenuItem(entry))
            }
            menu.addItem(.separator())
        }

        addCompletionItems(menu)

        if !recentStopped.isEmpty || !olderStopped.isEmpty {
            let stoppedMenu = NSMenu(title: "已停下等指令")
            stoppedMenu.autoenablesItems = false
            stoppedMenu.delegate = fileMenus
            if !recentStopped.isEmpty {
                addInfo(stoppedMenu, "24 小时内完结 / 停下（\(recentStopped.count)）")
                for entry in recentStopped {
                    stoppedMenu.addItem(makeWaitingMenuItem(entry))
                }
            }
            if !olderStopped.isEmpty {
                if !recentStopped.isEmpty { stoppedMenu.addItem(.separator()) }
                let olderMenu = NSMenu(title: "较早停下的窗口")
                olderMenu.autoenablesItems = false
                olderMenu.delegate = fileMenus
                for entry in olderStopped {
                    olderMenu.addItem(makeWaitingMenuItem(entry))
                }
                let olderItem = NSMenuItem(title: "较早停下的窗口（\(olderStopped.count)）", action: nil, keyEquivalent: "")
                olderItem.submenu = olderMenu
                stoppedMenu.addItem(olderItem)
            }
            let title = recentStopped.isEmpty
                ? "🔵 已停下等指令（共 \(olderStopped.count) 个较早窗口）"
                : "🔵 已停下等指令 · 近期 \(recentStopped.count) 个"
            let parent = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            parent.submenu = stoppedMenu
            menu.addItem(parent)
            menu.addItem(.separator())
        }

        addShortcuts(menu, title: "已固定", entries: shortcuts.pinned, pinned: true)
        addShortcuts(menu, title: "最近打开", entries: shortcuts.recent, pinned: false)
        menu.addItem(.separator())

        let sessionNames = configuredSessions()
        if sessionNames.isEmpty {
            addInfo(menu, "未配置快速进入会话")
        }
        for session in sessionNames {
            menu.addItem(
                fileMenus.sessionItem(
                    session,
                    presets: catalog.presets(for: session),
                    temporaryPreset: catalog.temporaryPreset(for: session)
                )
            )
        }
        menu.addItem(.separator())
        let groupedSessions = Set(catalog.groups.map { $0.session })
        for group in catalog.groups {
            menu.addItem(fileMenus.presetItem(group.presets, title: group.menuTitle, numbered: group.numbered))
        }
        for extraSession in sessionNames where !groupedSessions.contains(extraSession) {
            menu.addItem(
                fileMenus.presetItem(
                    catalog.presets(for: extraSession),
                    title: "按需打开 \(extraSession) 窗口",
                    numbered: false
                )
            )
        }
        menu.addItem(.separator())
        addAction(menu, cleanupMenuTitle, #selector(cleanIdleTemporaryWindows))
        addAction(menu, "管理按需窗口…", #selector(managePresets))
        addAction(menu, "重新加载预设配置", #selector(reloadPresets))
        addAction(menu, "编辑快速进入列表…", #selector(editSessions))
    }

    @objc private func openWaitingItem(_ sender: NSMenuItem) {
        guard let target = sender.representedObject as? String else { return }
        let isolated = NSApp.currentEvent?.modifierFlags.contains(.option) == true
        openTerminalTarget(target, isolated: isolated)
    }

    @objc private func managePresets() {
        do {
            let url = URL(fileURLWithPath: presetsPath)
            try catalog.materializeManifestIfMissing(at: url)
            let editor = try PresetEditor(url: url, sessions: configuredSessions())
            if editor.run() { rebuildConsoleMenuIfNeeded(force: true) }
        } catch {
            showWindowOpenFailure(error.localizedDescription)
        }
    }

    @objc private func reloadPresets() {
        rebuildConsoleMenuIfNeeded(force: true)
    }

    @objc private func cleanIdleTemporaryWindows() {
        runCommandAsync(consoleHelper("tmux-ctl"), ["list-idle-temp"], timeout: 12) { [weak self] res in
            guard let self else { return }
            guard res.exitCode == 0,
                  let data = res.stdout.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (obj["ok"] as? Bool) == true,
                  let windows = obj["windows"] as? [[String: Any]] else {
                self.showWindowOpenFailure("读取临时窗口状态失败：\(res.stdout.isEmpty ? res.stderr : res.stdout)")
                return
            }

            if windows.isEmpty {
                let info = NSAlert()
                info.messageText = "没有可清理的空闲临时窗口"
                info.informativeText = "所有正在运行程序、含有子进程、固定预设或当前正在查看的窗口均已自动保护。"
                NSApp.activate(ignoringOtherApps: true)
                info.runModal()
                return
            }

            let lines = windows.map { w -> String in
                let sess = (w["session"] as? String) ?? "?"
                let idx = (w["window_index"] as? Int) ?? 0
                let name = ProjectFileMenus.cleanWindowDisplayName((w["window_name"] as? String) ?? "window")
                let path = (w["path"] as? String) ?? ""
                return "• \(sess):\(idx) · \(name)（\(path)）"
            }
            let wids = windows.compactMap { $0["window_id"] as? String }

            let confirm = NoticePanel(title: "确认关闭 \(wids.count) 个纯空闲临时窗口？",
                                      detail: "以下窗口均为单窗格、纯空闲 Shell 且无任何子进程。\n\n" + lines.joined(separator: "\n"),
                                      destination: nil, readTitle: "确认关闭", laterTitle: "取消")
            guard confirm.run() == .read else { return }

            self.runCommandAsync(consoleHelper("tmux-ctl"), ["close-idle-temp"] + wids, timeout: 12) { [weak self] closeRes in
                guard let self else { return }
                self.refresh()
                if closeRes.exitCode != 0 {
                    self.showWindowOpenFailure("部分临时窗口未能关闭：\(closeRes.stdout)")
                }
            }
        }
    }

    private func renameRemoteWindow(_ target: String, newName: String, completion: @escaping () -> Void) {
        runCommandAsync(consoleHelper("tmux-ctl"), ["rename", target, newName], timeout: 10) { [weak self] res in
            guard let self else { return }
            if res.exitCode == 0 {
                self.logDiagnostic("renamed window target=\(target) newName=\(newName)")
                completion()
                self.refresh()
            } else {
                let detail: String
                if let data = res.stdout.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let err = obj["error"] as? String {
                    detail = err
                } else {
                    detail = res.stderr.isEmpty ? res.stdout : res.stderr
                }
                self.showWindowOpenFailure("窗口重命名失败：\(detail)")
            }
        }
    }

    private static func completionBatchSelfTest() -> Bool {
        func failure(_ line: Int = #line) -> Bool {
            print("FAIL grouped completions at line \(line)")
            return false
        }
        let start = Date(timeIntervalSince1970: 100)
        let owner = AppDelegate()
        owner.inbox = CompletionInbox(installedAt: start)
        owner.inbox.hasProjectBaseline = true
        func project(_ id: String, _ group: String, _ token: String) -> [String: Any] {
            ["id": id, "group_id": group, "group_label": "Paper Planes", "label": "Fold",
             "state": "complete", "completion_id": token, "awaiting_ack": true,
             "finished_at": "1970-01-01T00:01:41Z"]
        }
        let now = start.addingTimeInterval(2)
        // A pre-upgrade inbox has no groups. The history endpoint has no group metadata either.
        for i in 0..<240 {
            let id = i.isMultiple(of: 2) ? "fold" : "paint"
            owner.inbox.receive(CompletionNotice(key: "project/r\(i)", title: "Fold", detail: "", date: start,
                                                 project: id, token: "r\(i)"), announce: true)
        }
        var history = project("paint", "planes", "past")
        history.removeValue(forKey: "group_id")
        owner.inbox.ingest(projects: [history], panes: [], now: now, history: true)
        guard let old = try? JSONEncoder().encode(owner.inbox),
              let legacy = try? JSONDecoder().decode(CompletionInbox.self, from: old),
              legacy.projectGroups == nil else { return failure() }
        owner.inbox = legacy
        let rows = [project("fold", "planes", "r0"), project("paint", "planes", "r1"),
                    project("fold_extra", "atlas", "other"), project("a", "other", "a"),
                    project("b", "other", "b")]
        owner.inbox.ingest(projects: rows, panes: [], now: now)
        let wait = CompletionNotice(key: "app/mac/example/wait/1", title: "Fold", detail: "", date: start)
        owner.inbox.receive(wait, announce: true)
        let menu = NSMenu()
        owner.addCompletionItems(menu)
        guard menu.items.first?.title == "待处理 · 应用（1）",
              menu.items[1].action == #selector(openCompletion(_:)),
              let sub = menu.items.first(where: { $0.title.hasPrefix("项目组 · Paper Planes（241）") })?.submenu,
              sub.items.count == 243, let item = sub.items.first,
              item.action == #selector(readBatch(_:)), item.keyEquivalent.isEmpty,
              sub.items[2].action == #selector(openCompletion(_:)),
              let selection = item.representedObject as? CompletionBatch,
              let data = try? JSONEncoder().encode(owner.inbox),
              var restored = try? JSONDecoder().decode(CompletionInbox.self, from: data),
              restored.batches(in: CompletionWindows()).count == 4 else { return failure() }
        // A reassigned producer and a new run must survive the open menu.
        var reassigned = restored
        reassigned.ingest(projects: [project("paint", "atlas", "r1")], panes: [], now: now)
        reassigned.read(selection, in: CompletionWindows())
        guard reassigned.pendingAcks?.count == 120, reassigned.pendingAcks?["past"] == nil else { return failure() }
        let latest = project("fold", "planes", "new")
        restored.ingest(projects: [latest], panes: [], now: now)
        restored.read(selection, in: CompletionWindows())
        let saved = restored
        restored.read(selection, in: CompletionWindows())
        restored.ingest(projects: rows + [latest], panes: [], now: now)
        restored.ingest(projects: [history], panes: [], now: now, history: true)
        guard saved == restored, restored.pendingAcks?.count == 241, restored.pendingAcks?["past"] == "paint",
              Set(restored.unread.map(\.key)) == ["project/other", "project/a", "project/b", wait.key, "project/new"]
        else { return failure() }

        func pane(_ id: Int, _ session: String, _ index: Int) -> [String: Any] {
            ["session": session, "window": index, "name": "Paper", "task_id": "tmux:9:%\(id):10"]
        }
        let panes = [pane(1, "studio", 1), pane(2, "studio", 1), pane(3, "studio", 10), pane(4, "book", 1)]
        let windows = CompletionWindows(panes)
        var box = CompletionInbox(installedAt: start)
        box.hasProjectBaseline = true
        func event(_ id: Int) -> [String: Any] { ["id": "e\(id)", "pane": "tmux:9:%\(id):10"] }
        box.ingestStandaloneEvents((1...5).map(event), now: now)
        box.receive(CompletionNotice(key: "reply/message", title: "Paper", detail: "", date: start,
                                     paneID: "tmux:9:%2:10", agentSession: "fold"), announce: true)
        var bound = project("draw", "drawings", "draw")
        bound["group_tmux_window"] = ["session": "studio", "name": "Paper"]
        box.ingest(projects: [bound], panes: [], now: now)
        let target = CompletionWindows.Window(target: "studio:1", name: "Paper")
        owner.completionWindows = windows
        owner.inbox = box
        owner.addCompletionItems(NSMenu())
        owner.inbox.receive(CompletionNotice(key: "event/new", title: "Later", detail: "", date: now,
                                             token: "new", paneID: "tmux:9:%1:10"), announce: true)
        let liveMenu = NSMenu()
        owner.addWindowReadAction(liveMenu, target: "studio:1.2", name: "Paper")
        guard let batch = liveMenu.items.first?.representedObject as? CompletionBatch,
              batch.scope == .window(target), liveMenu.items.first?.action == #selector(readBatch(_:)),
              batch.entries.count == 3 else { return failure() } // Ambiguous name stays in its project group.
        owner.inbox.read(batch, in: windows)
        guard owner.inbox.unread.contains(where: { $0.key == "event/new" }) else { return failure() }
        var moved = box
        moved.read(batch, in: CompletionWindows([panes[0], pane(2, "studio", 8)]))
        guard moved.pendingEventReads == ["e1"], moved.unread.count == 6 else { return failure() }
        let unique = CompletionWindows([panes[0], panes[1], panes[3]])
        guard let linked = box.batches(in: unique).first(where: { $0.scope == .window(target) }),
              linked.entries.count == 4 else { return failure() }
        box.read(linked, in: unique)
        box.ingestStandaloneEvents((1...5).reversed().map(event), now: now)
        guard box.pendingEventReads == ["e1", "e2"], box.pendingAcks == ["draw": "draw"],
              Set(box.unread.map(\.key)) == ["event/e3", "event/e4", "event/e5"] else { return failure() }
        print("PASS 241 grouped completions, legacy/history replay, stale menus, split and project isolation")
        return true
    }

    private static func completionInboxSelfTest() -> Bool {
        let start = Date(timeIntervalSince1970: 100)
        var store = CompletionInbox(installedAt: start)
        func project(_ token: String, _ state: String) -> [String: Any] {
            ["id": "p", "run_id": token, "label": "P", "state": state, "completion_id": token, "awaiting_ack": true]
        }
        let row1 = project("run1", "complete"), row2 = project("run2", "complete")
        store.ingest(projects: [project("old", "complete")], panes: [], now: start)
        store.ingest(projects: [project("run1", "running")], panes: [], now: start)
        store.ingest(projects: [row1], panes: [], now: start)
        store.ingest(projects: [row1], panes: [], now: start)
        let idle: [String: Any] = ["state": "waiting_input", "name": "old window"]
        store.ingest(projects: [project("run2", "running")], panes: [idle], now: start)
        store.ingest(projects: [row2], panes: [idle], now: start)
        guard store.unread.map({ $0.token }) == ["run1", "run2"],
              let data = try? JSONEncoder().encode(store),
              var restored = try? JSONDecoder().decode(CompletionInbox.self, from: data),
              restored == store else { return false }
        restored.read(restored.unread[0])
        guard restored.unread.map({ $0.token }) == ["run2"],
              restored.pendingAcks?["run1"] == "p" else { return false }
        var ack1 = row1
        ack1["acknowledged"] = true
        var ack = row2
        ack["acknowledged"] = true
        let reply: [String: Any] = ["task_id": "pane", "name": "demo", "reply_completion":
            ["id": "turn", "at": 101.0, "session_id": "s", "summary": "OK"] as [String: Any]]
        restored.ingest(projects: [ack1, ack], panes: [reply, reply], now: start.addingTimeInterval(1))
        guard restored.unread.count == 1, restored.unread.first?.agentSession == "s",
              restored.pendingAcks == nil else { return false }
        let owner = AppDelegate()
        owner.inbox = restored
        let menu = NSMenu()
        owner.addCompletionItems(menu)
        guard menu.items.first?.title == "✓ 新完成 · 未读（1）",
              menu.items[1].action == #selector(openCompletion(_:)) else { return false }
        owner.consoleItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        defer { NSStatusBar.system.removeStatusItem(owner.consoleItem) }
        owner.setConsoleBadge(waitingCount: 2)
        guard owner.consoleItem.button?.attributedTitle.string == "PB·3" else { return false }
        owner.inbox.read(restored.unread[0])
        owner.setConsoleBadge(waitingCount: 2)
        guard owner.consoleItem.button?.attributedTitle.string == "PB·2" else { return false }
        // Upgrade a piled-up inbox, then replay older receipts after the latest was read.
        let newest = CompletionNotice(key: "reply/latest", title: "", detail: "", date: start.addingTimeInterval(5),
                                      paneID: "moved", agentSession: "s")
        let other = CompletionNotice(key: "reply/other", title: "", detail: "", date: start,
                                     paneID: "pane", agentSession: "another")
        var legacy = CompletionInbox(installedAt: start)
        legacy.receive(newest, announce: true)
        legacy.receive(other, announce: true)
        legacy.receive(restored.unread[0], announce: true)
        guard let legacyData = try? JSONEncoder().encode(legacy),
              var upgraded = try? JSONDecoder().decode(CompletionInbox.self, from: legacyData) else { return false }
        upgraded.compactReplies()
        guard upgraded.unread == [newest, other] else { return false }
        upgraded.read(newest)
        guard let saved = try? JSONEncoder().encode(upgraded),
              var replay = try? JSONDecoder().decode(CompletionInbox.self, from: saved) else { return false }
        var late = reply
        late["reply_completion"] = ["id": "late", "at": 104.0, "session_id": "s", "summary": "earlier"]
        replay.ingest(projects: nil, panes: [late], now: start.addingTimeInterval(6))
        guard replay.unread == [other], replay.seen.contains("reply/late") else { return false }
        var historic = project("gap", "complete")
        historic["finished_at"] = "1970-01-01T00:01:41Z"
        restored.ingest(projects: [historic, historic], panes: [], now: start.addingTimeInterval(2), history: true)
        let expected = restored
        let projectID = "paper-planes-archive"
        var archived = project("origami-run", "complete")
        archived["id"] = projectID
        for (key, project) in [("origami/sample", nil), ("project/origami-run", Optional(projectID))] {
            restored.receive(CompletionNotice(key: key, title: "Sample", detail: "", date: start, project: project),
                             announce: true)
        }
        restored.recoverRuns[projectID] = "origami-run"
        restored.removeExcludedNotices()
        guard restored.unread.count == expected.unread.count + 2 else { return false }
        let original = connection
        defer { connection = original }
        connection.excludedProjectIDs = [projectID]
        connection.excludedNoticePrefixes = ["origami/", ""]
        restored.removeExcludedNotices()
        restored.ingest(projects: [archived], panes: [], now: start, history: true)
        restored.updateProjectGroups([archived])
        restored.receive(CompletionNotice(key: "origami/new", title: "Sample", detail: "", date: start), announce: true)
        return restored == expected && restored.unread.contains(where: { $0.key == "reply/turn" })

    }

    private static func agentModalSelfTest() -> Bool {
        let start = Date(timeIntervalSince1970: 200)
        func samplePane(state: String, command: String = "agy", tail: [String], extra: [String: Any] = [:]) -> [String: Any] {
            var row: [String: Any] = [
                "target": "sketchbook:5.0",
                "task_id": "tmux:90:%5:500",
                "session": "sketchbook",
                "window": 5,
                "name": "paper-planes",
                "command": command,
                "path": "/project/demo",
                "state": state,
                "wait_kind": "",
                "tail": tail,
                "activity_age_seconds": 3.0,
            ]
            for (k, v) in extra { row[k] = v }
            return row
        }

        // 1. AGY satisfaction survey (bordered + active, and unbordered + running with background task).
        let replyPayload: [String: Any] = ["id": "agy:demo:20", "at": 201.0, "session_id": "demo", "summary": "Finished draft."]
        let borderedSurvey = samplePane(
            state: "active",
            tail: [
                "╭──────────────────────────────────────────────────────╮",
                "│ How's the CLI experience so far? Help us improve:    │",
                "│ [1] Good  [2] Fine  [3] Bad  [0] Skip                │",
                "╰──────────────────────────────────────────────────────╯",
                "? for shortcuts   accept-edits · Gemini · high",
                "Quota · Gem 5h 90.0%",
            ],
            extra: ["reply_completion": replyPayload]
        )
        let bgSurvey = samplePane(
            state: "running",
            tail: [
                "How's the CLI experience so far? Help us improve:",
                "[1] Good  [2] Fine  [3] Bad  [0] Skip",
                "● [05:15:49] python3 worker.py running",
                "? for shortcuts   1 task(s) · /tasks",
            ]
        )
        let normBordered = AgentModalDetector.normalizePane(borderedSurvey)
        let normBg = AgentModalDetector.normalizePane(bgSurvey)
        guard normBordered["state"] as? String == "waiting",
              normBordered["wait_kind"] as? String == "permission",
              normBordered["survey_modal"] as? Bool == true,
              (normBordered["summary"] as? String)?.hasPrefix("待反馈调查:") == true,
              normBg["state"] as? String == "waiting",
              normBg["survey_modal"] as? Bool == true else { return false }

        // 2. Survey receipt coordination: zero PB·2 double-count while survey is up, zero delayed banner after [0] Skip.
        var inbox = CompletionInbox(installedAt: start)
        inbox.ingest(projects: nil, panes: [normBordered], now: start.addingTimeInterval(2))
        guard inbox.unread.isEmpty, inbox.seen.contains("reply/agy:demo:20") else { return false }
        let afterSkip = samplePane(
            state: "waiting_input",
            tail: ["Finished draft.", ">", "? for shortcuts"],
            extra: ["reply_completion": replyPayload]
        )
        inbox.ingest(projects: nil, panes: AgentModalDetector.normalizePanes([afterSkip]), now: start.addingTimeInterval(7))
        guard inbox.unread.isEmpty else { return false }

        // 3. FeedbackModel, Claude survey, AGY file creation confirmation, and AskQuestionModel.
        let agyFeedback = AgentModalDetector.normalizePane(samplePane(
            state: "running",
            tail: [
                "What went wrong? Select a category to assist your report:",
                "1. Incorrect output",
                "esc to cancel",
            ]
        ))
        let claudeSurvey = AgentModalDetector.normalizePane(samplePane(
            state: "active",
            command: "claude",
            tail: [
                "How is Claude doing this session? (optional)",
                "1: Bad    2: Fine    3: Good    0: Dismiss",
            ]
        ))
        let fileCreate = AgentModalDetector.normalizePane(samplePane(
            state: "running",
            tail: [
                "Create file",
                "/project/demo/VERSION  +1",
                "Allow creation of this file?",
                "> 1. Yes, allow creation",
                "  2. No, deny creation",
                "  ↑/↓ Navigate · f full diff",
                "esc to cancel",
            ]
        ))
        let askQuestion = AgentModalDetector.normalizePane(samplePane(
            state: "running",
            tail: [
                "Question 1/2: Choose mode",
                "1. Fast (Recommended)",
                "2. Strict",
                "Submit All",
                "↑/↓ Navigate · enter Submit",
                "esc to cancel",
            ]
        ))
        guard agyFeedback["state"] as? String == "waiting",
              agyFeedback["survey_modal"] as? Bool == true,
              claudeSurvey["state"] as? String == "waiting",
              claudeSurvey["survey_modal"] as? Bool == true,
              fileCreate["state"] as? String == "waiting",
              fileCreate["survey_modal"] == nil,
              (fileCreate["summary"] as? String)?.contains("Allow creation of this file?") == true,
              askQuestion["state"] as? String == "waiting",
              (askQuestion["summary"] as? String)?.hasPrefix("待答复:") == true else { return false }

        // 4. False-positive guards: normal waiting_input, streaming with standalone ">", and post-approval progress.
        let quotedAtInput = AgentModalDetector.normalizePane(samplePane(
            state: "waiting_input",
            tail: [
                "已支持识别 How's the CLI experience so far? 与 Allow creation of this file?",
                ">",
                "? for shortcuts",
            ]
        ))
        let streamingWithPrompt = AgentModalDetector.normalizePane(samplePane(
            state: "running",
            tail: [
                "How's the CLI experience so far?",
                "────────",
                ">",
                "────────",
                "esc to cancel",
            ]
        ))
        let resolvedApproval = AgentModalDetector.normalizePane(samplePane(
            state: "running",
            tail: [
                "Allow creation of this file?",
                "> 1. Yes, allow creation",
                "● Edited 1 file (demo.txt)",
                "esc to cancel",
            ]
        ))
        guard quotedAtInput["state"] as? String == "waiting_input",
              streamingWithPrompt["state"] as? String == "running",
              resolvedApproval["state"] as? String == "running" else { return false }

        // Codex can queue a question without stopping work or hiding the input box.
        let queued = [
            "◦ Working (3m 12s • esc to interrupt)", "• Queued follow-up inputs",
            "? 1 question · 8s", "shift+← to answer", "› Ask Codex to do anything",
            "← for agents · ? for shortcuts"
        ]
        let activeQuestion = samplePane(state: "running", command: "codex", tail: queued)
        let detected = AgentModalDetector.normalizePane(activeQuestion)
        var later = queued
        later[2] = "? 1 question"
        let idleQuestion = AgentModalDetector.normalizePane(samplePane(
            state: "waiting_input", command: "node", tail: later
        ))
        guard detected["state"] as? String == "waiting",
              detected["queued_question"] as? Bool == true,
              let summary = detected["summary"] as? String, summary.contains("Shift+←"),
              idleQuestion["summary"] as? String == summary else { return false }
        let reviewing = samplePane(state: "running", command: "codex", tail: [
            "• Reviewing approval request (30s • esc to interrupt)", "› Ask Codex to do anything"
        ])
        for pane in [
            reviewing, samplePane(state: "ended", command: "codex", tail: queued),
            samplePane(state: "running", command: "agy", tail: queued),
            samplePane(state: "running", command: "codex", tail: ["? 1 question", "›"]),
            samplePane(state: "running", command: "codex", tail: ["shift+← to answer", "›"]),
            samplePane(state: "running", command: "codex", tail: queued + ["● Ran a command"])
        ] {
            guard AgentModalDetector.normalizePane(pane)["state"] as? String != "waiting" else { return false }
        }
        let owner = AppDelegate()
        owner.consoleItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        defer { NSStatusBar.system.removeStatusItem(owner.consoleItem) }
        var privateViewQuestion = activeQuestion
        privateViewQuestion["session"] = "pb-view-i-0123456789abcdef0123456789abcdef-demo0001-sketchbook"
        privateViewQuestion["target"] = "pb-view-i-0123456789abcdef0123456789abcdef-demo0001-sketchbook:0.0"
        guard owner.applyPanesSnapshot([activeQuestion], notifyIfInitialized: false) == ["sketchbook:5.0"],
              owner.consoleItem.button?.attributedTitle.string == "PB·1",
              owner.applyPanesSnapshot([privateViewQuestion], notifyIfInitialized: false).isEmpty,
              owner.consoleItem.button?.attributedTitle.string == "PB",
              owner.applyPanesSnapshot([reviewing], notifyIfInitialized: false).isEmpty,
              owner.consoleItem.button?.attributedTitle.string == "PB" else { return false }

        var alerts = WaitingNotifications()
        let key = "sketchbook:5.0"
        func prompt(_ text: String, queued: Bool = false) -> [String: WaitingPrompt] {
            [key: WaitingPrompt(paneID: "pane", kind: "permission", summary: text, queuedQuestion: queued)]
        }
        guard alerts.update(prompt("Approve A"), notify: false).isEmpty,
              alerts.update(prompt("Approve A"), notify: true).isEmpty,
              alerts.update(prompt("Approve B"), notify: true) == [key],
              alerts.update([:], notify: true).isEmpty,
              alerts.update(prompt("Approve B"), notify: true).isEmpty,
              alerts.update(prompt(summary, queued: true), notify: true) == [key],
              alerts.update(prompt(summary, queued: true), notify: true).isEmpty,
              alerts.update([:], notify: true).isEmpty,
              alerts.update(prompt(summary, queued: true), notify: true) == [key] else { return false }
        print("PASS queued Codex questions, approval transitions and badge recovery")
        return true
    }

    private static func terminalVisitSelfTest() -> Bool {
        let window = "sketchbook:5"
        let target = window + ".0"
        let current = TerminalFocus(guiPane: 7, window: window, split: target)
        let other = TerminalFocus(guiPane: 3, window: nil, split: nil)
        guard !current.moved(from: nil), !current.moved(from: current), current.moved(from: other),
              !current.moved(from: TerminalFocus(guiPane: 7, window: window, split: nil)),
              current.moved(from: TerminalFocus(guiPane: 7, window: window, split: window + ".1")),
              current.moved(from: TerminalFocus(guiPane: 7, window: "sketchbook:6", split: nil))
        else { return false }

        let id = "tmux:80:%3:201"
        let second = "tmux:80:%4:202"
        let digest = SHA256.hash(data: Data("codex:paper".utf8)).map { String(format: "%02x", $0) }.joined()
        var row: [String: Any] = ["task_id": id, "target": target, "active": true,
                                  "state": "running", "focused_session_sha256": digest]
        var side: [String: Any] = ["task_id": second, "target": window + ".1", "active": false]
        func entry(_ key: String, _ session: String? = nil, pane: String? = nil) -> CompletionNotice {
            CompletionNotice(key: key, title: "Paper", detail: "", date: Date(),
                             paneID: pane ?? id, agentSession: session)
        }
        guard let visit = TerminalVisit(window: window, panes: [row, side]),
              visit.matches(entry("reply/codex:paper:one", "paper")),
              !visit.matches(entry("reply/codex:atlas:one", "atlas")),
              !visit.matches(entry("reply/agy:paper:one", "paper")),
              !visit.matches(entry("reply/codex:paper:one", "paper", pane: second)),
              !visit.matches(entry("app/mac/dsh/paper")), !visit.matches(entry("project/paper")),
              visit.matches(entry("event/one")), !visit.matches(entry("event/two", pane: second))
        else { return false }
        side["active"] = true
        row.removeValue(forKey: "focused_session_sha256")
        row["agent_signal_id"] = "agent/pi/paper/a"
        guard TerminalVisit(window: window, panes: [row, side]) == nil,
              let native = TerminalVisit(window: window, panes: [row]),
              native.matches(entry("agent/pi/paper/a")), !native.matches(entry("agent/pi/paper/b")),
              !native.matches(entry("reply/codex:paper:one", "paper")) else { return false }
        row["state"] = "ended"
        guard TerminalVisit(window: window, panes: [row]) == nil else { return false }

        var waiting = WaitingNotifications()
        let question = WaitingPrompt(paneID: id, kind: "permission", summary: "Approve?",
                                     queuedQuestion: false, signalID: "agent/pi/paper/a")
        var replacement = question
        replacement.signalID = "agent/pi/paper/b"
        guard waiting.update([target: question], notify: true) == [target],
              waiting.markViewed(question, at: target),
              waiting.update([target: question], notify: true).isEmpty,
              waiting.unread.isEmpty, waiting.current[target] == question,
              waiting.update([target: replacement], notify: true) == [target],
              !waiting.markViewed(question, at: target), waiting.unread[target] == replacement,
              waiting.markViewed(replacement, at: target), waiting.update([:], notify: true).isEmpty,
              waiting.update([target: replacement], notify: false).isEmpty, waiting.unread[target] == replacement
        else { return false }
        print("PASS direct visits, split isolation, session identity and independent prompt reads")
        return true
    }

    private static func agentSignalSelfTest() -> Bool {
        let now = Date()
        let target = "sketchbook:2.0"
        let pane: [String: Any] = ["command": "pi", "state": "active", "session": "sketchbook",
                                  "task_id": "tmux:10:%2:33", "target": target, "window": 2, "name": "Paper Planes"]
        func packet(_ seq: Int, _ state: String, paneID: String = "tmux:10:%2:33",
                    event: Int? = nil) -> [String: Any] {
            let row: [String: Any] = ["agent": "pi", "sid": String(repeating: "a", count: 32),
                                     "state": state, "event": "evt-\(event ?? seq)", "stamp": now.timeIntervalSince1970,
                                     "seq": seq, "pane": paneID]
            return ["agent_signals_v1": [row]]
        }
        let owner = AppDelegate()
        owner.consoleItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        defer { NSStatusBar.system.removeStatusItem(owner.consoleItem) }
        owner.inbox.installedAt = now.addingTimeInterval(-1)
        func apply(_ root: [String: Any]) -> String {
            owner.agentSignals.update(root)
            owner.agentSignals.ingest(into: &owner.inbox, panes: [pane], now: now)
            _ = owner.applyPanesSnapshot([pane], notifyIfInitialized: false)
            return owner.consoleItem.button?.attributedTitle.string ?? ""
        }
        guard owner.agentSignals.piCoverage([pane]).missing == 1,
              apply(packet(1, "ready")) == "PB", owner.unpairedPiCount == 0,
              apply(packet(2, "question")) == "PB·1",
              owner.waitingNotifications.current[target]?.summary == "Pi 等待回答",
              apply(packet(3, "working")) == "PB",
              apply(packet(2, "question")) == "PB",
              apply(packet(4, "permission")) == "PB·1",
              apply(packet(5, "idle")) == "PB",
              apply(packet(6, "question", paneID: "tmux:10:%2:55")) == "PB", owner.unpairedPiCount == 1,
              apply(packet(7, "done")) == "PB·1", apply(packet(7, "done")) == "PB·1",
              owner.inbox.unread.count == 1, owner.inbox.seen.count == 1,
              apply(packet(8, "done", paneID: "tmux:10:%3:55", event: 7)) == "PB·1",
              owner.inbox.unread.first?.paneID == "tmux:10:%3:55", owner.inbox.seen.count == 1,
              apply(packet(9, "working")) == "PB",
              apply(packet(10, "error", paneID: "")) == "PB·1",
              let failed = owner.inbox.unread.first, failed.title.contains("失败"), failed.paneID == nil
        else { return false }
        owner.inbox.read(failed)
        guard apply(packet(10, "error", paneID: "")) == "PB" else { return false }
        print("PASS native agent prompts, offline completion, failure, stale snapshots and acknowledgement")
        return true
    }

    static func consoleMenuSelfTest() -> Bool {
        _ = NSApplication.shared
        guard ProjectShortcuts.selfTest(), completionInboxSelfTest() else {
            print("FAIL shortcuts or single completion inbox")
            return false
        }
        guard completionBatchSelfTest(),
              CompletionReadSync.selfTest(), agentModalSelfTest(),
              agentSignalSelfTest(), terminalVisitSelfTest(), PresetEditor.selfTest() else { return false }
        let shortcutOwner = AppDelegate()
        let example = ProjectShortcut(session: "review", path: "/tmp/example", name: "demo")!
        shortcutOwner.shortcuts.visited(example)
        shortcutOwner.shortcuts.togglePin(example)
        let shortcutMenu = NSMenu()
        shortcutOwner.addSessionActions(shortcutMenu)
        guard let pinned = shortcutMenu.items.first(where: { $0.title == "已固定" })?.submenu,
              let recent = shortcutMenu.items.first(where: { $0.title == "最近打开" })?.submenu,
              pinned.items.first?.action == #selector(openShortcut(_:)),
              recent.items.first?.representedObject as? ProjectShortcut == example,
              pinned.items.last?.submenu?.items.first?.action == #selector(togglePin(_:)) else { return false }
        let owner = AppDelegate()
        owner.catalog = PresetCatalog.empty
        let sampleWaiting = [
            WaitingEntry(
                target: "sketchbook:10.0",
                session: "sketchbook",
                window: 10,
                name: "sketch-task",
                command: "agy",
                kind: "permission",
                summary: "待批: python3 deploy.py --apply",
                preview: ["Requesting permission for:", "python3 deploy.py --apply"],
                ageSeconds: 15
            ),
            WaitingEntry(
                target: "lantern:5.0",
                session: "lantern",
                window: 5,
                name: "lantern-atlas",
                command: "agy",
                kind: "reply_confirm",
                summary: "请确认是否发布灯笼地图的新配色。",
                preview: ["请确认是否发布灯笼地图的新配色。"],
                ageSeconds: 180
            ),
            WaitingEntry(
                target: "origami:0.0",
                session: "origami",
                window: 0,
                name: "paper-planes",
                command: "agy",
                kind: "input",
                summary: "3. 预览三种纸飞机折法。",
                preview: ["3. 预览三种纸飞机折法。"],
                ageSeconds: 600
            ),
        ]
        let menu = NSMenu()
        owner.addSessionActions(menu, waitingEntries: sampleWaiting)

        guard menu.items.first?.title == "⏳ 待授权 / 待拍板（2）",
              menu.items.count > 2,
              menu.items[1].title.hasPrefix("🟡 sketchbook · 10 · sketch-task (agy) · 刚刚"),
              menu.items[1].attributedTitle?.string.contains("待批: python3 deploy.py --apply") == true,
              menu.items[2].title.hasPrefix("🟠 lantern · 5 · lantern-atlas (agy) · 3m前"),
              menu.items[2].attributedTitle?.string.contains("请确认是否发布灯笼地图") == true,
              let stoppedSub = menu.items.first(where: { $0.title == "🔵 已停下等指令 · 近期 1 个" })?.submenu,
              stoppedSub.items.contains(where: { $0.title.hasPrefix("🔵 origami · 0 · paper-planes (agy)") }),
              menu.items.contains(where: { $0.title == cleanupMenuTitle })
        else { return false }

        // Test notification cooldown gate
        var gate = NotificationGate(cooldown: 600)
        let t0 = Date()
        guard gate.allow("wait:sketchbook:10.0", now: t0),
              !gate.allow("wait:sketchbook:10.0", now: t0.addingTimeInterval(30)),
              gate.allow("wait:sketchbook:10.0", now: t0.addingTimeInterval(601))
        else { return false }

        print("PASS top waiting section, notification cooldown gate, idle cleanup entry, and all-session preset groups")
        return true
    }

    static func checkPairing() throws {
        func read(_ url: URL) throws -> [String: Any] {
            let data = try Data(contentsOf: url)
            guard let value = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            return value
        }
        let owner = AppDelegate()
        owner.consoleItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        defer { NSStatusBar.system.removeStatusItem(owner.consoleItem) }
        if FileManager.default.fileExists(atPath: owner.inboxFile.path) {
            owner.inbox = try JSONDecoder().decode(CompletionInbox.self, from: Data(contentsOf: owner.inboxFile))
            owner.inbox.removeExcludedNotices()
        }
        if let baseURL = dashboardURL, let apiURL, let panesURL {
            let snapshot = try read(apiURL)
            let fast = try read(panesURL)
            var query = URLComponents(url: baseURL.appendingPathComponent("api/reply-receipts"),
                                      resolvingAgainstBaseURL: false)!
            query.queryItems = [URLQueryItem(name: "after", value: "0"),
                                URLQueryItem(name: "since", value: String(Date().timeIntervalSince1970))]
            let receipts = try read(query.url!)
            guard let panes = fast["panes"] as? [[String: Any]],
                  snapshot["panes"] is [[String: Any]], receipts["events"] is [[String: Any]],
                  receipts["cursor"] is Int else { throw CocoaError(.fileReadCorruptFile) }
            if let progress = snapshot["project_progress"] as? [String: Any],
               progress["state"] as? String == "ready", let rows = progress["projects"] as? [[String: Any]] {
                owner.inbox.updateProjectGroups(rows)
            }
            owner.agentSignals.update(fast)
            let waiting = owner.applyPanesSnapshot(panes, notifyIfInitialized: false)
            print(owner.agentSignals.pairingReport(panes))
            if let host = AppActivity.decode(fast["app_activity_v1"]) { print(host.summary("host")) }
            if let mac = owner.localActivity.read(force: true) { print(mac.summary("mac")) }
            owner.rebuildConsoleMenuIfNeeded(force: true)
            let counts = owner.inbox.batches(in: owner.completionWindows).map { $0.entries.count }.filter { $0 > 1 }
            print("completion_groups=\(counts.count) grouped_unread=\(counts.reduce(0, +)) largest_group=\(counts.max() ?? 0)")
            guard owner.consoleItem.menu?.item(withTitle: "管理按需窗口…")?.action == #selector(managePresets),
                  owner.consoleItem.menu?.item(withTitle: quitMenuTitle) != nil else {
                throw CocoaError(.fileReadCorruptFile)
            }
            print("PASS live panes=\(panes.count) waiting=\(waiting.count) unread=\(owner.inbox.unread.count) sessions=\(owner.configuredSessions().count) preset_groups=\(owner.catalog.groups.count) receipt_feed=ok")
            return
        }
        let script = consoleHelper("panebell")
        let proc = Process()
        let inPipe = Pipe(), outPipe = Pipe()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        proc.arguments = ["-B", script, "request"]
        proc.environment = consoleEnvironment()
        proc.standardInput = inPipe
        proc.standardOutput = outPipe
        try proc.run()
        inPipe.fileHandleForWriting.write(Data(#"{"action":"console_snapshot"}"#.utf8))
        inPipe.fileHandleForWriting.closeFile()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0,
              let root = try? JSONSerialization.jsonObject(with: outData) as? [String: Any],
              let panes = root["panes"] as? [[String: Any]] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        owner.agentSignals.update(root)
        let waiting = owner.applyPanesSnapshot(panes, notifyIfInitialized: false)
        print(owner.agentSignals.pairingReport(panes))
        if let feed = AppActivity.decode(root["app_activity_v1"]) {
            print(feed.summary(owner.hasRemoteHost ? "host" : "mac"))
        }
        if owner.hasRemoteHost, let mac = owner.localActivity.read(force: true) { print(mac.summary("mac")) }
        owner.rebuildConsoleMenuIfNeeded(force: true)
        guard owner.consoleItem.menu?.item(withTitle: "管理按需窗口…")?.action == #selector(managePresets),
              owner.consoleItem.menu?.item(withTitle: quitMenuTitle) != nil else {
            throw CocoaError(.fileReadCorruptFile)
        }
        print("PASS standalone panes=\(panes.count) waiting=\(waiting.count) unread=\(owner.inbox.unread.count) sessions=\(owner.configuredSessions().count) preset_groups=\(owner.catalog.groups.count)")
    }

    private func ensureSessionsFile() {
        let fileManager = FileManager.default
        guard !fileManager.fileExists(atPath: sessionsPath) else { return }
        let directory = (sessionsPath as NSString).deletingLastPathComponent
        try? fileManager.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try? (catalog.defaultSessions.joined(separator: "\n") + "\n").write(toFile: sessionsPath, atomically: true, encoding: .utf8)
    }

    private func configuredSessions() -> [String] {
        guard let contents = try? String(contentsOfFile: sessionsPath, encoding: .utf8) else {
            return catalog.defaultSessions
        }
        var result: [String] = []
        var seen = Set<String>()
        for rawLine in contents.components(separatedBy: .newlines) {
            let name = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, !name.hasPrefix("#"), isValidSessionName(name), seen.insert(name).inserted else { continue }
            result.append(name)
        }
        return result
    }

    private func isValidSessionName(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil
            && !name.hasPrefix(hostViewPrefix) && !name.contains(viewSessionSuffix)
    }

    private func addInfo(_ menu: NSMenu, _ title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
    }

    private func addAction(_ menu: NSMenu, _ title: String, _ action: Selector) {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
    }

    @objc private func openConsole() {
        for session in configuredSessions() { openTerminalSession(session, isolated: false) }
    }

    @objc private func editSessions() {
        ensureSessionsFile()
        let current = (try? String(contentsOfFile: sessionsPath, encoding: .utf8)) ?? ""
        let alert = NSAlert()
        alert.messageText = "编辑快速进入列表"
        alert.informativeText = "每行填写一个 tmux 会话名。可新增、删除或调整顺序；名称只可包含字母、数字、下划线和连字符。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")

        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 210))
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder
        let textView = NSTextView(frame: scrollView.bounds)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.font = NSFont.monospacedSystemFont(ofSize: 13, weight: .regular)
        textView.string = current
        scrollView.documentView = textView
        alert.accessoryView = scrollView

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        let lines = textView.string.components(separatedBy: .newlines)
        let invalidNames = lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") && !isValidSessionName($0) }
        guard invalidNames.isEmpty else {
            _ = NoticePanel(title: "会话名称格式不正确", detail: invalidNames.joined(separator: "、"),
                            destination: nil, laterTitle: nil).run()
            return
        }

        do {
            let normalized = lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            try (normalized.isEmpty ? "" : normalized + "\n").write(toFile: sessionsPath, atomically: true, encoding: .utf8)
            rebuildConsoleMenuIfNeeded(force: true)
        } catch {
            _ = NoticePanel(title: "无法保存快速进入列表", detail: error.localizedDescription,
                            destination: nil, laterTitle: nil).run()
        }
    }

    private func openPreset(_ preset: WindowPreset, isolated: Bool, saved: ProjectShortcut? = nil,
                                   selectedPane: String? = nil, exactPane: Bool = false, allowUnlock: Bool = true, onOpened: (() -> Void)? = nil) {
        withTerminalView(session: preset.session, isolated: isolated, newView: preset.viewSession(isolated: isolated)) { view in
            self.ensurePreset(preset, viewSession: view, isolated: isolated, saved: saved, selectedPane: selectedPane,
                              exactPane: exactPane, allowUnlock: allowUnlock, onOpened: onOpened)
        }
    }

    private func ensurePreset(_ preset: WindowPreset, viewSession: String, isolated: Bool, saved: ProjectShortcut?,
                              selectedPane: String?, exactPane: Bool, allowUnlock: Bool, onOpened: (() -> Void)?) {
        let session = preset.session
        let index = String(preset.index)
        let name = preset.launchName()
        let workingDirectory = saved?.path ?? preset.workingDirectory

        var ensureArgs = [
            session, index, name, workingDirectory,
            "--view-session", viewSession,
            "--overflow-min", String(catalog.overflowMinIndex),
        ]
        if saved == nil || saved.flatMap({ recipe(for: $0) }) != nil {
            ensureArgs += ["--preset-id", preset.id]
        }
        if let saved {
            ensureArgs.append("--by-directory")
            if let key = saved.paneKey, !key.isEmpty { ensureArgs += ["--original-pane", key] }
            if exactPane { ensureArgs.append("--exact-pane") }
            if let selectedPane { ensureArgs += ["--selected-pane", selectedPane] }
        }
        if preset.alwaysNew { ensureArgs.append("--always-new") }
        if let helper = preset.ensureHelper, !helper.isEmpty {
            ensureArgs += ["--ensure-helper", helper]
        }

        runCommandAsync(consoleHelper("ensure-window"), ensureArgs + ["--json"], timeout: 15) { [weak self] res in
            guard let self else { return }
            if res.exitCode == 0,
               let data = res.stdout.data(using: .utf8),
               let payload = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if let saved, let choices = payload["choices"] as? [[String: Any]] {
                    if let key = self.choosePane(choices, for: saved) {
                        self.openPreset(preset, isolated: isolated, saved: saved, selectedPane: key, onOpened: onOpened)
                    }
                    return
                }
                guard let viewTarget = payload["view_target"] as? String else {
                    self.showWindowOpenFailure("远端未返回可打开的窗口。")
                    return
                }
                var visited = saved ?? ProjectShortcut(session: session, path: workingDirectory,
                    name: preset.alwaysNew ? "" : (preset.displayName ?? name),
                    presetID: preset.alwaysNew ? nil : preset.id)
                visited?.paneKey = payload["pane_key"] as? String
                let viewAttached = (payload["view_attached"] as? Bool) ?? false
                self.logDiagnostic("ensured preset=\(preset.id) viewTarget=\(viewTarget) attached=\(viewAttached) isolated=\(isolated)")
                self.launchOrFocusTerminal(
                    sessionKey: viewSession,
                    isolated: isolated,
                    command: [consoleHelper("attach-target"), viewTarget, "--direct", "--base-session", session],
                    onOpened: { [weak self] in
                        if let visited { self?.updateShortcuts { $0.visited(visited) } }
                        onOpened?()
                    }
                )
                return
            }

            if allowUnlock && res.exitCode == 255 && !res.timedOut {
                let prompt = NoticePanel(title: "SSH 连接失败", detail: res.stderr.trimmingCharacters(in: .whitespacesAndNewlines),
                                         destination: nil, readTitle: "解锁并重试", laterTitle: "取消")
                guard prompt.run() == .read else { return }
                let ticket = UUID().uuidString
                self.unlockRetries[ticket] = { [weak self] in
                    self?.openPreset(preset, isolated: isolated, saved: saved, selectedPane: selectedPane,
                                             exactPane: exactPane, allowUnlock: false, onOpened: onOpened)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 180) { [weak self] in self?.unlockRetries.removeValue(forKey: ticket) }
                self.launchOrFocusTerminal(sessionKey: "unlock-" + ticket, isolated: true,
                    command: [consoleHelper("connection"), "unlock", ticket])
                return
            }

            let detail = res.timedOut ? "连接 项目主机 超时（15 秒），请检查 Tailscale / 网络连接。" :
                (res.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "退出码 \(res.exitCode)" : res.stderr.trimmingCharacters(in: .whitespacesAndNewlines))
            self.logDiagnostic("ensure failed preset=\(preset.id) code=\(res.exitCode) detail=\(detail)")
            self.showWindowOpenFailure(detail)
        }
    }

    private func showWindowOpenFailure(_ detail: String) {
        _ = NoticePanel(title: "操作未能完成", detail: detail, destination: nil, laterTitle: nil).run()
    }

    private func openTerminalSession(_ session: String, isolated: Bool) {
        guard isValidSessionName(session) else { return }
        let shortHex = String(UUID().uuidString.prefix(4)).lowercased()
        withTerminalView(session: session, isolated: isolated, newView: "\(session)\(viewSessionSuffix)-s-\(shortHex)") { view in
            self.launchOrFocusTerminal(sessionKey: view, isolated: isolated,
                command: [consoleHelper("attach"), view] + (view == session ? ["--direct"] : []))
        }
    }

    private func withTerminalView(session: String, isolated: Bool, newView: String, perform: @escaping (String) -> Void) {
        if isolated {
            perform(newView)
            return
        }
        runCommandAsync(consoleHelper("terminal"), ["resolve", "--session-key", session], timeout: 12) { result in
            guard result.exitCode == 0,
                  let data = result.stdout.data(using: .utf8),
                  let reply = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let view = reply["view"] as? String,
                  [session, session + "__mac", session + "__mac-trial"].contains(view) else {
                self.showWindowOpenFailure("无法确认当前会话的终端窗口，请重试。")
                return
            }
            perform(view)
        }
    }

    private func openTerminalTarget(_ target: String, isolated: Bool, entry: ProjectShortcut? = nil, onOpened: (() -> Void)? = nil) {
        guard target.range(of: #"^[A-Za-z0-9_-]+:[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil,
              !target.hasPrefix(hostViewPrefix) else {
            logDiagnostic("ignored invalid tmux target: \(target)")
            return
        }
        let project = entry ?? fileMenus.shortcut(for: target)
        if let project, let key = project.paneKey {
            let preset = recipe(for: project) ?? WindowPreset(index: catalog.overflowMinIndex, name: project.shellName,
                                                                workingDirectory: project.path, session: project.session)
            openPreset(preset, isolated: isolated, saved: project, selectedPane: key, exactPane: true, onOpened: onOpened)
            return
        }
        let didOpen = { [weak self] in
            if let project { self?.updateShortcuts { $0.visited(project) } }
            onOpened?()
        }
        let rawSession = String(target.prefix { $0 != ":" })
        let winSpec = String(target.drop { $0 != ":" }.dropFirst())
        let baseSession = rawSession.components(separatedBy: "__mac").first ?? rawSession
        let shortHex = String(UUID().uuidString.prefix(4)).lowercased()
        withTerminalView(session: baseSession, isolated: isolated, newView: "\(baseSession)\(viewSessionSuffix)-w-\(shortHex)") { view in
            let viewTarget = "\(view):\(winSpec)"
            let open = {
                self.launchOrFocusTerminal(sessionKey: view, isolated: isolated,
                    command: [consoleHelper("attach-target"), viewTarget, "--direct", "--base-session", baseSession],
                    onOpened: didOpen)
            }
            if isolated {
                open()
            } else {
                self.runCommandAsync(consoleHelper("select-target"), [viewTarget], timeout: 10) { _ in open() }
            }
        }
    }

    private func launchOrFocusTerminal(sessionKey: String, isolated: Bool, command: [String], onOpened: (() -> Void)? = nil) {
        var args = ["open", "--session-key", sessionKey]
        if isolated { args.append("--new-window") }
        args.append("--")
        args.append(contentsOf: command)

        runCommandAsync(consoleHelper("terminal"), args, timeout: 12) { [weak self] res in
            guard let self else { return }
            if res.exitCode != 0 {
                let rawErr = (res.stdout.isEmpty ? res.stderr : res.stdout).trimmingCharacters(in: .whitespacesAndNewlines)
                let errText = res.timedOut
                    ? (rawErr.isEmpty ? "终端控制响应超时（12 秒）" : "终端控制响应超时：\(rawErr)")
                    : (rawErr.isEmpty ? "退出码 \(res.exitCode)" : rawErr)
                self.logDiagnostic("terminal helper failed (\(res.exitCode)) timedOut=\(res.timedOut): \(errText)")
                self.showWindowOpenFailure("本地终端启动失败：\(errText)")
            } else {
                self.logDiagnostic("terminal dispatched key=\(sessionKey) result=\(res.stdout.trimmingCharacters(in: .whitespacesAndNewlines))")
                onOpened?()
                self.scheduleBurstPaneRefresh(delays: [1.0, 2.2, 4.0])
            }
        }
    }

    @objc private func quit() { NSApplication.shared.terminate(nil) }

    private func run(_ executable: String, _ arguments: [String] = []) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.environment = consoleEnvironment()
        process.arguments = arguments
        try? process.run()
    }

    private func runCommandAsync(
        _ executable: String,
        _ arguments: [String],
        timeout: TimeInterval = 15,
        input: Data? = nil,
        completion: @escaping (CommandResult) -> Void
    ) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let process = Process()
            let outPipe = Pipe()
            let errPipe = Pipe()
            process.executableURL = URL(fileURLWithPath: executable)
            process.environment = consoleEnvironment()
            process.arguments = arguments
            process.standardOutput = outPipe
            process.standardError = errPipe
            let stdin = input.map { _ in Pipe() }
            if let stdin { process.standardInput = stdin }

            var outData = Data()
            var errData = Data()
            let readGroup = DispatchGroup()

            readGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                readGroup.leave()
            }
            readGroup.enter()
            DispatchQueue.global(qos: .utility).async {
                errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                readGroup.leave()
            }

            var timedOut = false
            let watchdog = DispatchWorkItem {
                if process.isRunning {
                    timedOut = true
                    process.terminate()
                }
            }

            do {
                try process.run()
                DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: watchdog)
                if let input, let stdin {
                    try? stdin.fileHandleForWriting.write(contentsOf: input)
                    try? stdin.fileHandleForWriting.close()
                }
                process.waitUntilExit()
                watchdog.cancel()
                readGroup.wait()
            } catch {
                watchdog.cancel()
                self?.logDiagnostic("failed to run \(executable): \(error.localizedDescription)")
                let fail = CommandResult(exitCode: 127, stdout: "", stderr: error.localizedDescription, timedOut: false)
                DispatchQueue.main.async { completion(fail) }
                return
            }

            let stdout = String(data: outData, encoding: .utf8) ?? ""
            let stderr = String(data: errData, encoding: .utf8) ?? ""
            let res = CommandResult(exitCode: process.terminationStatus, stdout: stdout, stderr: stderr, timedOut: timedOut)
            DispatchQueue.main.async { completion(res) }
        }
    }

    private func notify(_ title: String, _ body: String, tmuxTarget: String? = nil, completionKey: String? = nil) {
        let groupID: String
        let openURLString: String?
        if let completionKey {
            var callback = URLComponents()
            callback.scheme = primaryURLScheme
            callback.host = "completion"
            callback.queryItems = [URLQueryItem(name: "key", value: completionKey)]
            guard let url = callback.url else { return }
            groupID = "\(bannerGroupPrefix)-done-" + completionKey
            openURLString = url.absoluteString
        } else if let tmuxTarget {
            guard tmuxTarget.range(of: #"^[A-Za-z0-9_-]+:[0-9]+(\.[0-9]+)?$"#, options: .regularExpression) != nil,
                  !tmuxTarget.hasPrefix(hostViewPrefix) else {
                logDiagnostic("ignored invalid notification target: \(tmuxTarget)")
                return
            }
            let encodedTarget = tmuxTarget.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? tmuxTarget
            let key = waitingNotifications.current[tmuxTarget]?.signalID
            groupID = "\(bannerGroupPrefix)-wait-" + (key ?? tmuxTarget)
            openURLString = "\(primaryURLScheme)://tmux/\(encodedTarget)" + (key.map { "?signal=" + $0 } ?? "")
        } else {
            groupID = "\(bannerGroupPrefix)-info-\(UUID().uuidString)"
            openURLString = dashboardURL?.absoluteString
        }

        let notifier = consoleHelper("notifier")
        if !notifier.isEmpty && FileManager.default.isExecutableFile(atPath: notifier) {
            var arguments = ["-title", title, "-message", body, "-group", groupID]
            if connection.notificationSound == true { arguments += ["-sound", "default"] }
            if let openURLString { arguments += ["-open", openURLString] }
            run(notifier, arguments)
            logDiagnostic("notification submitted title=\(title) target=\(tmuxTarget ?? "none")")
            return
        }
        guard Bundle.main.bundleIdentifier != nil else { return }
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        if connection.notificationSound == true { content.sound = .default }
        if let openURLString { content.userInfo = ["openURL": openURLString] }
        let req = UNNotificationRequest(identifier: groupID, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req, withCompletionHandler: nil)
        logDiagnostic("native notification submitted title=\(title) target=\(tmuxTarget ?? "none")")
    }

    private func logDiagnostic(_ message: String) {
        let timestamp = isoFormatter.string(from: Date())
        let line = "\(timestamp) \(message)\n"
        logQueue.async {
            let fm = FileManager.default
            if let attrs = try? fm.attributesOfItem(atPath: errorLogPath),
               let size = attrs[.size] as? UInt64,
               size >= maxErrorLogBytes {
                let rotated = errorLogPath + ".1"
                if fm.fileExists(atPath: rotated) {
                    _ = try? fm.replaceItemAt(URL(fileURLWithPath: rotated), withItemAt: URL(fileURLWithPath: errorLogPath))
                } else {
                    try? fm.moveItem(atPath: errorLogPath, toPath: rotated)
                }
            }
            if let handle = FileHandle(forWritingAtPath: errorLogPath) {
                handle.seekToEndOfFile()
                if let data = line.data(using: .utf8) {
                    handle.write(data)
                }
                try? handle.close()
            } else {
                fm.createFile(atPath: errorLogPath, contents: line.data(using: .utf8))
            }
        }
    }
}

final class DemoController: NSObject, NSApplicationDelegate {
    private var statusItem: NSStatusItem!
    private let window = NSWindow(
        contentRect: NSRect(x: 0, y: 0, width: 420, height: 145),
        styleMask: [.titled, .closable],
        backing: .buffered,
        defer: false
    )
    private let label = NSTextField(wrappingLabelWithString: "Colour list: teal, amber, teal. Allow the duplicate check?")
    private var inbox = CompletionInbox()
    private var approved = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        window.title = "Paper Planes · Demo"
        window.isReleasedWhenClosed = false
        label.frame = NSRect(x: 20, y: 62, width: 380, height: 60)
        let button = NSButton(title: "Allow check", target: self, action: #selector(approve(_:)))
        button.frame = NSRect(x: 20, y: 15, width: 130, height: 32)
        window.contentView?.addSubview(label)
        window.contentView?.addSubview(button)
        window.center()
        rebuild()
    }

    private func rebuild() {
        let menu = NSMenu()
        let count = approved ? inbox.unread.count : 1
        statusItem.button?.title = count > 0 ? "PaneBell Demo · \(count)" : "PaneBell Demo"
        if !approved {
            let wait = NSMenuItem(title: "Waiting for you (1)", action: nil, keyEquivalent: "")
            let sub = NSMenu(title: "Waiting for you")
            let open = NSMenuItem(title: "Paper Planes", action: #selector(showWindow), keyEquivalent: "")
            open.target = self
            sub.addItem(open)
            wait.submenu = sub
            menu.addItem(wait)
        } else if let first = inbox.unread.first {
            let done = NSMenuItem(title: "Unread completions (\(inbox.unread.count))", action: nil, keyEquivalent: "")
            let sub = NSMenu(title: "Unread completions")
            let readItem = NSMenuItem(title: first.title, action: #selector(readResult), keyEquivalent: "")
            readItem.target = self
            sub.addItem(readItem)
            done.submenu = sub
            menu.addItem(done)
        }
        let openItem = NSMenuItem(title: "Open Paper Planes", action: #selector(showWindow), keyEquivalent: "")
        openItem.target = self
        menu.addItem(openItem)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Demo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quit.target = NSApp
        menu.addItem(quit)
        statusItem.menu = menu
    }

    @objc private func showWindow() {
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }

    @objc private func approve(_ sender: NSButton) {
        guard !approved else { return }
        let colors = ["teal", "amber", "teal"]
        let summary = "\(colors.count) entries, \(colors.count - Set(colors).count) duplicate."
        inbox.receive(
            CompletionNotice(key: "demo/paper-planes", title: "Paper Planes", detail: summary, date: Date()),
            announce: true
        )
        approved = true
        label.stringValue = summary
        sender.isEnabled = false
        rebuild()
    }

    @objc private func readResult() {
        guard let first = inbox.unread.first else { return }
        if NoticePanel(title: first.title, detail: first.detail, destination: nil,
                       readTitle: "Mark as read", laterTitle: "Close").run() == .read {
            inbox.read(first)
            rebuild()
        }
    }

    static func selfTest() -> Bool {
        _ = NSApplication.shared
        let demo = DemoController()
        demo.applicationDidFinishLaunching(Notification(name: NSApplication.didFinishLaunchingNotification))
        defer { NSStatusBar.system.removeStatusItem(demo.statusItem) }
        guard demo.statusItem.menu?.items.first?.title == "Waiting for you (1)" else { return false }
        demo.approve(NSButton())
        guard let first = demo.inbox.unread.first,
              first.detail == "3 entries, 1 duplicate.",
              demo.statusItem.menu?.items.first?.title == "Unread completions (1)" else { return false }
        demo.inbox.read(first)
        demo.rebuild()
        return demo.inbox.unread.isEmpty
    }

    static func run(selfTest: Bool) {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        if selfTest {
            let ok = Self.selfTest()
            if ok { print("PASS memory-only demo approval, unread receipt, and acknowledgement") }
            exit(ok ? 0 : 1)
        }
        let demo = DemoController()
        app.delegate = demo
        withExtendedLifetime(demo) { app.run() }
    }
}

@main
private struct Main {
    static func main() {
        if CommandLine.arguments.contains("--self-test") {
            let ok = ProjectFileMenus.selfTest() && ProjectShortcuts.selfTest() && AppDelegate.consoleMenuSelfTest() && DemoController.selfTest()
                && NoticePanel.selfTest() && AppActivity.selfTest()
            exit(ok ? 0 : 1)
        }
        if CommandLine.arguments.contains("--layout-self-test") {
            NSApplication.shared.setActivationPolicy(.accessory)
            exit(NoticePanel.selfTest(interactive: true) ? 0 : 1)
        }
        if CommandLine.arguments.contains("--demo") || CommandLine.arguments.contains("--demo-self-test") {
            DemoController.run(selfTest: CommandLine.arguments.contains("--demo-self-test"))
            return
        }
        do {
            connection = try ConsoleConnection.loadDefault()
        } catch {
            let message = "Check config.json and connection.json. SSH destinations must agree."
            fputs("PaneBell: \(message) \(error.localizedDescription)\n", stderr)
            if !CommandLine.arguments.contains("--check-pairing") {
                _ = NSApplication.shared
                let alert = NSAlert()
                alert.messageText = "PaneBell connection error"
                alert.informativeText = message
                alert.runModal()
            }
            exit(1)
        }
        if CommandLine.arguments.contains("--check-pairing") {
            _ = NSApplication.shared
            do { try AppDelegate.checkPairing() } catch {
                fputs("Pairing check failed: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
            return
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
        withExtendedLifetime(delegate) {}
    }
}
