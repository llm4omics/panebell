import AppKit

private struct PresetError: LocalizedError {
    var errorDescription: String?
    init(_ message: String) { errorDescription = message }
}

// Keep the original JSON dictionaries, including fields used by other clients.
private struct PresetDocument {
    typealias Row = [String: Any]
    struct Entry {
        let group: Int
        let row: Int
        let preset: WindowPreset
    }

    let url: URL
    let original: Data
    let root: Row
    let groups: [Row]
    let entries: [Entry]

    init(url: URL) throws {
        let data = try Data(contentsOf: url)
        guard let root = try JSONSerialization.jsonObject(with: data) as? Row,
              let groups = root["groups"] as? [Row] else { throw CocoaError(.fileReadCorruptFile) }
        var entries: [Entry] = []
        for (g, group) in groups.enumerated() {
            guard let session = group["session"] as? String, let rows = group["presets"] as? [Row],
                  group["menu_title"] is String else { throw CocoaError(.fileReadCorruptFile) }
            for (r, row) in rows.enumerated() {
                guard let preset = WindowPreset(row: row, session: session) else { throw CocoaError(.fileReadCorruptFile) }
                entries.append(Entry(group: g, row: r, preset: preset))
            }
        }
        self.url = url
        self.original = data
        self.root = root
        self.groups = groups
        self.entries = entries
    }

    func write(original entry: Entry?, replacement: WindowPreset?) throws {
        var next = groups
        var record: Row = [:]
        if let entry {
            var rows = next[entry.group]["presets"] as! [Row]
            record = rows.remove(at: entry.row)
            next[entry.group]["presets"] = rows
        }
        if let p = replacement {
            let collision = entries.contains { other in
                if let entry, entry.group == other.group && entry.row == other.row { return false }
                return other.preset.session == p.session && other.preset.name == p.name
            }
            guard !collision else { throw PresetError("这个会话已有同名窗口预设，请修改 tmux 窗口名。") }
            record["id"] = p.id
            record["index"] = p.index
            record["name"] = p.name
            record["working_directory"] = p.workingDirectory
            record["display_name"] = p.displayName
            record["category"] = p.category
            if p.alwaysNew || record["always_new"] != nil { record["always_new"] = p.alwaysNew }
            let target: Int
            if let entry, entry.preset.session == p.session { target = entry.group }
            else if let existing = next.firstIndex(where: { $0["session"] as? String == p.session }) { target = existing }
            else {
                target = next.count
                next.append(["session": p.session, "menu_title": "按需打开 \(p.session) 窗口",
                             "numbered": true, "presets": [Row]()])
            }
            var rows = next[target]["presets"] as! [Row]
            if let entry, entry.group == target { rows.insert(record, at: entry.row) }
            else { rows.append(record) }
            next[target]["presets"] = rows
        }
        var result = root
        result["groups"] = next
        let data = try JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        var coordinationError: NSError?
        var writeError: Error?
        NSFileCoordinator().coordinate(writingItemAt: url, options: .forReplacing, error: &coordinationError) { file in
            do {
                guard try Data(contentsOf: file) == original else {
                    throw PresetError("预设文件已被其他窗口修改。请关闭并重新打开管理窗口，再应用本次修改。")
                }
                try (data + Data([10])).write(to: file, options: .atomic)
            } catch { writeError = error }
        }
        if let error = writeError ?? coordinationError { throw error }
    }
}

final class PresetEditor: NSObject {
    private let document: PresetDocument
    private let picker = NSPopUpButton()
    private let session = NSComboBox()
    private let name = NSTextField()
    private let displayName = NSTextField()
    private let directory = NSTextField()
    private let index = NSTextField()
    private let category = NSTextField()
    private let alwaysNew = NSButton(checkboxWithTitle: "每次新建临时窗口", target: nil, action: nil)
    private let alert = NSAlert()
    private var selection = 0
    private var baseline: [String] = []

    init(url: URL, sessions: [String]) throws {
        document = try PresetDocument(url: url)
        super.init()
        picker.addItem(withTitle: "＋ 新增窗口预设")
        for entry in document.entries {
            let p = entry.preset
            let title = "\(p.session):\(p.index) · \(p.displayName ?? p.name)"
            picker.menu?.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
        }
        let names = sessions + document.groups.compactMap { $0["session"] as? String }
        var seen = Set<String>()
        session.addItems(withObjectValues: names.filter { seen.insert($0).inserted })
        session.completes = true
        picker.target = self
        picker.action = #selector(switchEntry)
        directory.placeholderString = "主机上的绝对目录，例如 /projects/paper-planes"
        name.placeholderString = "例如 paper-planes"
        displayName.placeholderString = "可选，可用中文"
        category.placeholderString = "可选"
        index.toolTip = "创建时优先使用这个编号，已占用时自动分配空位。"
        alert.messageText = "管理按需窗口"
        alert.informativeText = "选择已有预设查看设置，或选择「＋ 新增窗口预设」。启动设置在下次创建窗口时生效。"
        let fields: [(String, NSView)] = [("窗口预设", picker), ("tmux 会话", session), ("首选窗口编号", index),
                                          ("tmux 窗口名", name), ("工作目录", directory), ("菜单显示名", displayName),
                                          ("菜单分类", category), ("", alwaysNew)]
        let grid = NSGridView(views: fields.map { [NSTextField(labelWithString: $0.0), $0.1] })
        grid.column(at: 0).xPlacement = .trailing
        grid.column(at: 1).width = 360
        grid.column(at: 1).xPlacement = .fill
        grid.rowSpacing = 8
        grid.frame.size = grid.fittingSize
        alert.accessoryView = grid
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "删除预设…")
        alert.addButton(withTitle: "取消").keyEquivalent = "\u{1b}"
        showEntry(document.entries.isEmpty ? 0 : 1)
    }

    private var entry: PresetDocument.Entry? { selection == 0 ? nil : document.entries[selection - 1] }
    private var values: [String] {
        [session.stringValue, index.stringValue, name.stringValue, directory.stringValue,
         displayName.stringValue, category.stringValue, alwaysNew.state == .on ? "1" : "0"]
    }

    private func showEntry(_ value: Int) {
        selection = value
        picker.selectItem(at: value)
        let p = entry?.preset
        session.stringValue = p?.session ?? (session.objectValues.first as? String ?? "")
        let used = Set(document.entries.filter { $0.preset.session == session.stringValue }.map { $0.preset.index })
        var free = 1
        while used.contains(free) { free += 1 }
        index.stringValue = String(p?.index ?? free)
        name.stringValue = p?.name ?? ""
        let roots = document.root["session_roots"] as? [String: String]
        directory.stringValue = p?.workingDirectory ?? roots?[session.stringValue] ?? ""
        displayName.stringValue = p?.displayName ?? ""
        category.stringValue = p?.category ?? ""
        alwaysNew.state = p?.alwaysNew == true ? .on : .off
        alert.buttons[1].isEnabled = p != nil
        baseline = values
    }

    @objc private func switchEntry() {
        let next = picker.indexOfSelectedItem
        if next == selection { return }
        if values != baseline {
            let prompt = NSAlert()
            prompt.messageText = "放弃当前未保存的修改？"
            prompt.addButton(withTitle: "继续编辑")
            prompt.addButton(withTitle: "放弃修改")
            if prompt.runModal() != .alertSecondButtonReturn { picker.selectItem(at: selection); return }
        }
        showEntry(next)
    }

    private func save() throws {
        let group = session.stringValue.trimmingCharacters(in: .whitespaces)
        let window = name.stringValue.trimmingCharacters(in: .whitespaces)
        let path = directory.stringValue
        guard group.range(of: #"\A[A-Za-z0-9_-]+\z"#, options: .regularExpression) != nil,
              !group.contains("__mac"), !group.hasPrefix("pb-view-") else {
            throw PresetError("请输入主 tmux 会话名，可用字母、数字、连字符和下划线。")
        }
        guard window.range(of: #"\A[A-Za-z0-9_.-]+\z"#, options: .regularExpression) != nil else {
            throw PresetError("tmux 窗口名可用字母、数字、点、连字符和下划线。中文名称可填在「菜单显示名」。")
        }
        guard path.hasPrefix("/"), path.rangeOfCharacter(from: .controlCharacters) == nil else {
            throw PresetError("工作目录请填写项目主机上的绝对路径。")
        }
        guard let slot = Int32(index.stringValue), slot >= 0 else { throw PresetError("窗口编号需为非负整数。") }
        let label = displayName.stringValue.trimmingCharacters(in: .whitespaces)
        let section = category.stringValue.trimmingCharacters(in: .whitespaces)
        let preset = WindowPreset(id: entry?.preset.id ?? "preset:" + UUID().uuidString.lowercased(),
                                  index: Int(slot), name: window, workingDirectory: path,
                                  displayName: label.isEmpty ? nil : label, alwaysNew: alwaysNew.state == .on,
                                  session: group, category: section.isEmpty ? nil : section)
        try document.write(original: entry, replacement: preset)
    }

    func run() -> Bool {
        NSApp.activate(ignoringOtherApps: true)
        while true {
            let result = alert.runModal()
            do {
                if result == .alertFirstButtonReturn { try save(); return true }
                guard result == .alertSecondButtonReturn, let entry else { return false }
                let confirm = NSAlert()
                confirm.messageText = "删除「\(entry.preset.displayName ?? entry.preset.name)」的按需入口？"
                confirm.informativeText = "已打开的 tmux 窗口和目录中的文件会保留。"
                confirm.addButton(withTitle: "取消")
                confirm.addButton(withTitle: "删除预设")
                if confirm.runModal() == .alertSecondButtonReturn {
                    try document.write(original: entry, replacement: nil)
                    return true
                }
            } catch {
                let message = NSAlert()
                message.messageText = "无法保存窗口预设"
                message.informativeText = error.localizedDescription
                message.runModal()
            }
        }
    }
}

extension PresetEditor {
    static func selfTest() -> Bool {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        do {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            let url = folder.appendingPathComponent("presets.json")
            let original: [String: Any] = [
                "schema_version": 1, "test_metadata": "keep",
                "groups": [["session": "studio", "menu_title": "Studio", "numbered": true,
                            "presets": [["name": "planes", "index": 2, "working_directory": "/studio",
                                         "ensure_helper": "/sample/start", "extra": "keep"]]]]
            ]
            try JSONSerialization.data(withJSONObject: original).write(to: url)
            func editor() throws -> PresetEditor { try PresetEditor(url: url, sessions: ["studio"]) }
            let ui = try editor()
            guard ui.entry?.preset.id == "studio:planes", ui.directory.stringValue == "/studio",
                  ui.index.stringValue == "2", ui.alert.buttons[1].isEnabled else { return false }
            ui.picker.selectItem(at: 0)
            ui.switchEntry()
            guard ui.entry == nil, !ui.alert.buttons[1].isEnabled else { return false }
            ui.name.stringValue = "palette"
            ui.directory.stringValue = "/studio/纸飞机 A"
            ui.index.stringValue = "7"
            ui.displayName.stringValue = "调色板"
            ui.category.stringValue = "绘画"
            try ui.save()
            let afterAdd = try editor()
            guard let added = afterAdd.document.entries.last?.preset else { return false }
            let catalog = PresetCatalog.load(from: url.path)
            guard catalog.presets(for: "studio").last?.workingDirectory == "/studio/纸飞机 A",
                  added.index == 7, added.displayName == "调色板", added.category == "绘画" else { return false }
            do { try ui.save(); return false } catch is PresetError {}
            afterAdd.showEntry(1)
            afterAdd.directory.stringValue = "relative"
            do { try afterAdd.save(); return false } catch is PresetError {}
            afterAdd.directory.stringValue = "/elsewhere"
            afterAdd.name.stringValue = "palette"
            do { try afterAdd.save(); return false } catch is PresetError {}
            afterAdd.name.stringValue = "paper"
            afterAdd.session.stringValue = "atelier"
            afterAdd.index.stringValue = "0"
            try afterAdd.save()
            let moved = try editor()
            guard moved.document.root["test_metadata"] as? String == "keep",
                  let target = moved.document.entries.first(where: { $0.preset.session == "atelier" }),
                  target.preset.id == "studio:planes", target.preset.index == 0,
                  target.preset.workingDirectory == "/elsewhere", target.preset.ensureHelper == "/sample/start",
                  (moved.document.groups[target.group]["presets"] as? [[String: Any]])?.first?["extra"] as? String == "keep"
            else { return false }
            try moved.document.write(original: target, replacement: nil)
            let remaining = try editor()
            guard remaining.document.entries.map({ $0.preset.id }) == [added.id] else { return false }
            try remaining.document.write(original: remaining.entry, replacement: nil)
            let empty = try editor()
            guard empty.entry == nil, !empty.alert.buttons[1].isEnabled else { return false }
            print("PASS preset editor add, edit, move, delete, settings validation and stale-file protection")
            return true
        } catch {
            fputs("Preset editor check: \(error.localizedDescription)\n", stderr)
            return false
        }
    }
}
