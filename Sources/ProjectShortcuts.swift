import AppKit

struct ProjectShortcut: Codable, Equatable {
    let session: String
    let path: String
    var label: String
    var paneKey: String?
    var presetID: String?

    static func isBaseSession(_ session: String) -> Bool {
        session.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil
            && !session.contains("__mac") && !session.hasPrefix("pb-view-")
    }

    var isValid: Bool {
        Self.isBaseSession(session) && path.hasPrefix("/")
            && path.rangeOfCharacter(from: .controlCharacters) == nil
    }

    init?(session: String, path: String, name: String, paneKey: String? = nil, presetID: String? = nil) {
        guard Self.isBaseSession(session), path.hasPrefix("/"),
              path.rangeOfCharacter(from: .controlCharacters) == nil else { return nil }
        self.session = session
        self.path = path
        let temp = name.range(of: #"_[0-9]{4}_[0-9a-fA-F]{4}$"#, options: .regularExpression) != nil
        let base = (path as NSString).lastPathComponent
        self.label = name.isEmpty || temp ? (base.isEmpty ? path : base) : name
        self.paneKey = paneKey.flatMap { value in
            value.range(of: #"^tmux:[0-9]+:%[0-9]+:[0-9]+$"#, options: .regularExpression) == nil ? nil : value
        }
        self.presetID = presetID
    }

    func sameProject(_ other: Self) -> Bool { session == other.session && path == other.path }

    var shellName: String {
        let name = label.replacingOccurrences(of: #"[^A-Za-z0-9_.-]+"#, with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-."))
        return name.isEmpty ? "project" : String(name.prefix(45))
    }
}

struct ProjectShortcuts: Codable, Equatable {
    var recent: [ProjectShortcut] = []
    var pinned: [ProjectShortcut] = []

    enum CodingKeys: String, CodingKey {
        case recent
        case pinned
    }

    init(recent: [ProjectShortcut] = [], pinned: [ProjectShortcut] = []) {
        self.recent = Array(recent.filter({ $0.isValid }).prefix(8))
        self.pinned = pinned.filter({ $0.isValid })
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let decodedRecent = try container.decodeIfPresent([ProjectShortcut].self, forKey: .recent) ?? []
        let decodedPinned = try container.decodeIfPresent([ProjectShortcut].self, forKey: .pinned) ?? []
        self.init(recent: decodedRecent, pinned: decodedPinned)
    }

    func isPinned(_ entry: ProjectShortcut) -> Bool { pinned.contains(where: entry.sameProject) }

    mutating func visited(_ item: ProjectShortcut) {
        var entry = item
        let old = recent.first(where: entry.sameProject) ?? pinned.first(where: entry.sameProject)
        if entry.presetID == nil { entry.presetID = old?.presetID }
        recent.removeAll(where: entry.sameProject)
        recent.insert(entry, at: 0)
        recent = Array(recent.prefix(8))
        if let index = pinned.firstIndex(where: entry.sameProject) { pinned[index] = entry }
    }

    mutating func togglePin(_ entry: ProjectShortcut) {
        if isPinned(entry) { pinned.removeAll(where: entry.sameProject) }
        else { pinned.append(entry) }
    }

    static func selfTest() -> Bool {
        var store = Self()
        let items = (0..<10).map { ProjectShortcut(session: "sketchbook", path: "/p/\($0)", name: "job_1123_abcd")! }
        store.togglePin(items[0])
        items.forEach { store.visited($0) }
        guard store.recent.count == 8, store.recent.first?.label == "9", store.pinned == [items[0]] else { return false }
        store.visited(items[4])
        store.visited(items[4])
        store.togglePin(items[4])
        guard store.recent.count == 8, store.recent.first == items[4],
              store.pinned == [items[0], items[4]],
              let data = try? JSONEncoder().encode(store),
              let restored = try? JSONDecoder().decode(Self.self, from: data),
              store == restored else { return false }
        store.togglePin(items[0])
        guard store.pinned == [items[4]],
              ProjectShortcut(session: "pb-view-i-0123456789abcdef0123456789abcdef-demo0001-sketchbook", path: "/p/1", name: "demo") == nil else { return false }
        let polluted = Data("""
        {"recent":[{"session":"pb-view-i-0123456789abcdef0123456789abcdef-demo0001-sketchbook","path":"/p/bad","label":"bad"},{"session":"sketchbook","path":"/p/ok","label":"ok"}],
         "pinned":[{"session":"sketchbook__mac","path":"/p/mac","label":"mac"},{"session":"sketchbook","path":"/p/pin","label":"pin"}]}
        """.utf8)
        guard let cleaned = try? JSONDecoder().decode(Self.self, from: polluted),
              cleaned.recent.map({ $0.session }) == ["sketchbook"],
              cleaned.pinned.map({ $0.session }) == ["sketchbook"] else { return false }
        return true
    }
}
