import AppKit
import Foundation

// Menus render live session windows in 0ms from cached dashboard snapshots and
// fetch per-project directories off AppKit's main thread via JSON stdin.
final class RemoteFileMenu: NSMenu {
    var request: [String: Any] = [:]
    var loading = false
    var loadedAt: Date?
    var target: String?
    var windowName: String?
    var windowSummary: String = ""
    var windowPreview: [String] = []
    var otherPanes: [[String: Any]] = []
    var presets: [WindowPreset] = []
    var temporaryPreset: WindowPreset?
    var directoryRevision = -1
}

final class ProjectFileMenus: NSObject, NSMenuDelegate {
    private let attachSession: (String, Bool) -> Void
    private let attachTarget: (String, Bool, ProjectShortcut?) -> Void
    private let startPreset: (WindowPreset, Bool) -> Void
    private let renameWindow: (String, String, @escaping () -> Void) -> Void
    var addPinAction: ((NSMenu, ProjectShortcut) -> Void)?
    var addWindowReadAction: ((NSMenu, String, String) -> Void)?
    var onTrackingEnded: (() -> Void)?
    private var directoryRevision = 0
    private var trackingCount = 0
    var isTracking: Bool { trackingCount > 0 }

    private var liveSessionWindows: [String: [[String: Any]]] = [:]
    private var knownPresetIDs: [String: (name: String, paneKeys: Set<String>, id: String)] = [:]
    private var paneKeysByTarget: [String: String] = [:]
    var projectOpened: ((ProjectShortcut) -> Void)?
    private var liveSnapshotUpdatedAt: Date?

    private var helper: String { consoleHelper("files") }

    init(
        attachSession: @escaping (String, Bool) -> Void,
        attachTarget: @escaping (String, Bool, ProjectShortcut?) -> Void,
        startPreset: @escaping (WindowPreset, Bool) -> Void,
        renameWindow: @escaping (String, String, @escaping () -> Void) -> Void = { _, _, _ in }
    ) {
        self.attachSession = attachSession
        self.attachTarget = attachTarget
        self.startPreset = startPreset
        self.renameWindow = renameWindow
        super.init()
    }

    func menuWillOpen(_ menu: NSMenu) { trackingCount += 1 }
    func menuDidClose(_ menu: NSMenu) {
        trackingCount = max(0, trackingCount - 1)
        if trackingCount == 0 {
            let cb = onTrackingEnded
            DispatchQueue.main.async { cb?() }
        }
    }

    private func isOptionPressed() -> Bool {
        NSApp.currentEvent?.modifierFlags.contains(.option) == true
    }

    static func cleanWindowDisplayName(_ raw: String) -> String {
        raw.replacingOccurrences(
            of: #"-[0-9a-f]{8}-[0-9a-f-]{27}$"#,
            with: "",
            options: .regularExpression
        )
    }

    static func windowStatusPriority(_ state: String, waitKind: String = "") -> Int {
        switch state {
        case "waiting": return 6
        case "waiting_input": return waitKind == "reply_confirm" ? 5 : 3
        case "running": return 4
        case "active": return 2
        case "idle": return 1
        case "ended": return 0
        default: return 1
        }
    }

    static func truncateText(_ text: String, maxChars: Int = 58) -> String {
        let single = text.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        guard single.count > maxChars else { return single }
        return String(single.prefix(maxChars - 1)) + "…"
    }

    static func twoLineAttributedTitle(primary: String, subtitle: String?) -> NSAttributedString? {
        guard let rawSub = subtitle?.trimmingCharacters(in: .whitespacesAndNewlines), !rawSub.isEmpty else {
            return nil
        }
        let clipped = truncateText(rawSub, maxChars: 60)
        let out = NSMutableAttributedString(
            string: primary,
            attributes: [.font: NSFont.menuFont(ofSize: 0)]
        )
        out.append(
            NSAttributedString(
                string: "\n   ↳ " + clipped,
                attributes: [
                    .font: NSFont.systemFont(ofSize: 11.5),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ]
            )
        )
        return out
    }

    static func formattedWindowTitle(
        index: Int,
        name: String,
        state: String?,
        command: String?,
        waitKind: String? = nil
    ) -> String {
        let clean = cleanWindowDisplayName(name)
        guard let state, !state.isEmpty else {
            return "\(index) · \(clean)"
        }
        let cmd = (command ?? "").isEmpty ? "" : " (\(command!))"
        switch state {
        case "waiting":
            return "🟡 \(index) · \(clean) · 待确认"
        case "running":
            return "🟢 \(index) · \(clean) · 运行中\(cmd)"
        case "waiting_input":
            if waitKind == "reply_confirm" {
                return "🟠 \(index) · \(clean) · 待拍板\(cmd)"
            }
            return "🔵 \(index) · \(clean) · 待指令\(cmd)"
        case "active":
            return "🟢 \(index) · \(clean)\(cmd)"
        case "ended":
            return "⚪ \(index) · \(clean) · 已结束"
        default:
            return "\(index) · \(clean)"
        }
    }

    func updateLivePanes(_ panes: [[String: Any]]) {
        paneKeysByTarget.removeAll(keepingCapacity: true)
        var grouped: [String: [Int: [[String: Any]]]] = [:]
        var namesByWin: [String: [Int: String]] = [:]
        for p in panes {
            guard let session = p["session"] as? String,
                  !session.contains("__mac"),
                  !session.hasPrefix("pb-view-"),
                  let winIdx = p["window"] as? Int else { continue }
            grouped[session, default: [:]][winIdx, default: []].append(p)
            if let wname = p["name"] as? String {
                namesByWin[session, default: [:]][winIdx] = wname
            }
        }
        var nextSnapshot: [String: [[String: Any]]] = [:]
        for (session, winMap) in grouped {
            var winList: [[String: Any]] = []
            for idx in winMap.keys.sorted() {
                let rawPanes = winMap[idx] ?? []
                let name = namesByWin[session]?[idx] ?? "window"
                var bestState = "idle"
                var bestWaitKind = ""
                var bestCmd = ""
                var bestSummary = ""
                var bestPreview: [String] = []
                var formattedPanes: [[String: Any]] = []
                for rp in rawPanes {
                    let pIdx = (rp["pane"] as? Int) ?? 0
                    let target = (rp["target"] as? String) ?? "\(session):\(idx).\(pIdx)"
                    let path = (rp["path"] as? String) ?? ""
                    let active = (rp["active"] as? Bool) ?? false
                    let st = (rp["state"] as? String) ?? "idle"
                    let wk = (rp["wait_kind"] as? String) ?? ""
                    let cmd = (rp["command"] as? String) ?? ""
                    let sum = (rp["summary"] as? String) ?? ""
                    let prev = (rp["preview"] as? [String]) ?? ((rp["tail"] as? [String]) ?? [])
                    if Self.windowStatusPriority(st, waitKind: wk) >= Self.windowStatusPriority(bestState, waitKind: bestWaitKind) {
                        bestState = st
                        bestWaitKind = wk
                        bestCmd = cmd
                        bestSummary = sum
                        bestPreview = prev
                    }
                    paneKeysByTarget[target] = rp["task_id"] as? String
                    formattedPanes.append([
                        "target": target,
                        "task_id": rp["task_id"] as? String ?? "",
                        "path": path,
                        "pane": pIdx,
                        "active": active,
                    ])
                }
                let binding = knownPresetIDs["\(session):\(idx)"]
                let keys = Set(rawPanes.compactMap { $0["task_id"] as? String })
                let presetID = binding?.name == name && binding?.paneKeys.isDisjoint(with: keys) == false ? binding!.id : ""
                winList.append([
                    "index": idx,
                    "name": name,
                    "preset_id": presetID,
                    "state": bestState,
                    "wait_kind": bestWaitKind,
                    "command": bestCmd,
                    "summary": bestSummary,
                    "preview": bestPreview,
                    "panes": formattedPanes,
                ])
            }
            nextSnapshot[session] = winList
        }
        liveSessionWindows = nextSnapshot
        liveSnapshotUpdatedAt = Date()
    }

    func shortcut(for target: String) -> ProjectShortcut? {
        let session = String(target.prefix { $0 != ":" })
        guard !session.contains("__mac"), !session.hasPrefix("pb-view-") else { return nil }
        for window in liveSessionWindows[session] ?? [] {
            guard let panes = window["panes"] as? [[String: Any]],
                  let pane = panes.first(where: { ($0["target"] as? String) == target }),
                  let path = pane["path"] as? String else { continue }
            let binding = window["preset_id"] as? String ?? ""
            return ProjectShortcut(session: session, path: path, name: window["name"] as? String ?? "",
                                   paneKey: paneKeysByTarget[target],
                                   presetID: binding.isEmpty ? nil : binding)
        }
        return nil
    }

    func sessionItem(
        _ session: String,
        presets: [WindowPreset] = [],
        temporaryPreset: WindowPreset? = nil
    ) -> NSMenuItem {
        let parent = NSMenuItem(title: session, action: nil, keyEquivalent: "")
        parent.submenu = remoteMenu(
            ["op": "catalog", "session": session],
            presets: presets,
            temporaryPreset: temporaryPreset
        )
        return parent
    }

    private func remoteMenu(
        _ request: [String: Any],
        target: String? = nil,
        windowName: String? = nil,
        windowSummary: String = "",
        windowPreview: [String] = [],
        panes: [[String: Any]] = [],
        presets: [WindowPreset] = [],
        temporaryPreset: WindowPreset? = nil
    ) -> RemoteFileMenu {
        let menu = RemoteFileMenu(title: "")
        menu.autoenablesItems = false
        menu.request = request
        menu.target = target
        menu.windowName = windowName
        menu.windowSummary = windowSummary
        menu.windowPreview = windowPreview
        menu.otherPanes = panes
        menu.presets = presets
        menu.temporaryPreset = temporaryPreset
        menu.delegate = self
        baseline(menu)
        info(menu, "展开时加载…")
        return menu
    }

    private func shortName(_ path: String) -> String {
        let name = (path as NSString).lastPathComponent
        return name.isEmpty ? path : name
    }

    private func terminalAction(_ menu: RemoteFileMenu) {
        if let target = menu.target {
            if !menu.windowPreview.isEmpty {
                for line in menu.windowPreview.suffix(3) {
                    info(menu, "💬 " + Self.truncateText(line, maxChars: 64))
                    menu.items.last?.toolTip = menu.windowPreview.joined(separator: "\n")
                }
                menu.addItem(.separator())
            } else if !menu.windowSummary.isEmpty {
                info(menu, "💬 " + Self.truncateText(menu.windowSummary, maxChars: 64))
                menu.addItem(.separator())
            }
            var destination: [String: Any] = ["target": target]
            destination["project"] = shortcut(for: target)
            action(menu, "进入终端", #selector(enterTarget(_:)), destination)
            menu.items.last?.toolTip = "聚焦或打开此会话的 Mac 视图标签页（按住 ⌥ Option 点击可在新窗口并排打开）"
            action(menu, "在新窗口并排打开终端", #selector(enterTargetIsolated(_:)), destination)
            menu.items.last?.toolTip = "创建独立 Grouped Session 视图窗口，可与同会话其他窗口左右分屏对照；关闭窗口自动释放视图"
            if let entry = shortcut(for: target) {
                addPinAction?(menu, entry)
            }
            if let name = menu.windowName { addWindowReadAction?(menu, target, name) }
            action(
                menu,
                "重命名此窗口…",
                #selector(promptRenameWindow(_:)),
                ["target": target, "name": Self.cleanWindowDisplayName(menu.windowName ?? "")]
            )
            menu.items.last?.toolTip = "修改此 tmux 窗口的显示名称（保留原有预设身份与后台进程）"
            menu.addItem(.separator())
        }
    }

    private func baseline(_ menu: RemoteFileMenu) {
        menu.removeAllItems()
        if let session = menu.request["session"] as? String {
            action(menu, "进入 tmux 会话", #selector(enterSession(_:)), ["session": session])
            menu.items.last?.toolTip = "按住 ⌥ Option 点击可在独立新窗口打开此会话视图"
            if let temp = menu.temporaryPreset {
                action(menu, temp.displayName ?? "新建临时任务 · \(session)", #selector(launchPreset(_:)), temp)
                menu.items.last?.toolTip = "在此会话新建独立临时任务窗口（自动分配 ≥20 空位）。\n" + temp.workingDirectory
            }
            menu.addItem(.separator())
        } else if let path = menu.request["path"] as? String, menu.request["op"] as? String == "roots" {
            terminalAction(menu)
            action(menu, "打开工作目录 · " + shortName(path), #selector(openFolder(_:)), ["path": path])
            menu.items.last?.toolTip = path
            action(menu, "在 VS Code 打开目录 · " + shortName(path), #selector(openVSCode(_:)), ["path": path])
            menu.items.last?.toolTip = "通过 VS Code Remote-SSH 打开 " + path
            action(menu, "复制远端路径", #selector(copyLinuxPath(_:)), ["path": path])
            menu.items.last?.toolTip = path
        } else if let path = menu.request["path"] as? String, menu.request["op"] as? String == "list" {
            action(menu, "在 Finder 打开本目录", #selector(openFolder(_:)), ["path": path])
            menu.items.last?.toolTip = path
            action(menu, "在 VS Code 打开本目录", #selector(openVSCode(_:)), ["path": path])
            menu.items.last?.toolTip = "通过 VS Code Remote-SSH 打开 " + path
            action(menu, "复制本目录路径", #selector(copyLinuxPath(_:)), ["path": path])
            menu.items.last?.toolTip = path
            menu.addItem(.separator())
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard let menu = menu as? RemoteFileMenu else { return }

        // Optimization 1: 0ms instant session menu from cached /api/status snapshot!
        if menu.request["op"] as? String == "catalog",
           let session = menu.request["session"] as? String,
           let snapDate = liveSnapshotUpdatedAt,
           Date().timeIntervalSince(snapDate) < 45,
           let cachedWins = liveSessionWindows[session] {
            populate(menu, ["ok": true, "windows": cachedWins])
            // Refresh @preset_id metadata silently in background at most every 20s without blanking UI
            if !menu.loading, menu.loadedAt == nil || Date().timeIntervalSince(menu.loadedAt!) >= 20 {
                menu.loading = true
                request(menu.request) { [weak self, weak menu] result in
                    guard let self, let menu else { return }
                    menu.loading = false
                    menu.loadedAt = Date()
                    if result["ok"] as? Bool == true {
                        self.mergeCatalogMetadata(session: session, catalogResult: result)
                        if let merged = self.liveSessionWindows[session] {
                            self.populate(menu, ["ok": true, "windows": merged])
                        } else {
                            self.populate(menu, result)
                        }
                    }
                }
            }
            return
        }

        guard !menu.loading else { return }
        if let date = menu.loadedAt, Date().timeIntervalSince(date) < 8,
           menu.request["op"] as? String != "roots" || menu.directoryRevision == directoryRevision { return }
        let revision = directoryRevision
        menu.loading = true
        baseline(menu)
        info(menu, "正在读取…")
        request(menu.request) { [weak self, weak menu] result in
            guard let self, let menu else { return }
            menu.loading = false
            menu.loadedAt = Date()
            menu.directoryRevision = revision
            if let session = menu.request["session"] as? String, result["ok"] as? Bool == true {
                self.mergeCatalogMetadata(session: session, catalogResult: result)
            }
            self.populate(menu, result)
        }
    }

    private func mergeCatalogMetadata(session: String, catalogResult: [String: Any]) {
        guard let windows = catalogResult["windows"] as? [[String: Any]] else { return }
        var stateByIdx: [Int: [String: Any]] = [:]
        for existing in liveSessionWindows[session] ?? [] {
            if let idx = existing["index"] as? Int {
                stateByIdx[idx] = existing
            }
        }
        var updated: [[String: Any]] = []
        for var win in windows {
            if let idx = win["index"] as? Int {
                if let pid = win["preset_id"] as? String, !pid.isEmpty {
                    let targets = (win["panes"] as? [[String: Any]] ?? []).compactMap { $0["target"] as? String }
                    knownPresetIDs["\(session):\(idx)"] = (win["name"] as? String ?? "",
                        Set(targets.compactMap { paneKeysByTarget[$0] }), pid)
                } else {
                    knownPresetIDs.removeValue(forKey: "\(session):\(idx)")
                }
                if win["state"] == nil, let cached = stateByIdx[idx] {
                    for key in ["state", "wait_kind", "command", "summary", "preview"] {
                        if let val = cached[key] { win[key] = val }
                    }
                }
            }
            updated.append(win)
        }
        liveSessionWindows[session] = updated
    }

    func populate(_ menu: RemoteFileMenu, _ result: [String: Any]) {
        baseline(menu)
        guard result["ok"] as? Bool == true else {
            let message = result["error"] as? String ?? "未知错误"
            info(menu, "读取失败（悬停查看原因）")
            menu.items.last?.toolTip = message
            action(menu, "重新读取", #selector(retry(_:)), NSNull())
            if !menu.presets.isEmpty {
                addPresets(menu, presets: menu.presets, title: "启动/进入预设（状态未确认）")
            }
            return
        }
        switch menu.request["op"] as? String {
        case "catalog":
            let windows = result["windows"] as? [[String: Any]] ?? []
            if windows.isEmpty { info(menu, "当前没有此会话的窗口") }
            for window in windows {
                let index = window["index"] as? Int ?? 0
                let name = window["name"] as? String ?? "window"
                let state = window["state"] as? String
                let waitKind = window["wait_kind"] as? String
                let command = window["command"] as? String
                let summary = (window["summary"] as? String) ?? ""
                let preview = (window["preview"] as? [String]) ?? []
                let panes = window["panes"] as? [[String: Any]] ?? []
                guard let current = panes.first(where: { $0["active"] as? Bool == true }) ?? panes.first,
                      let path = current["path"] as? String,
                      let target = current["target"] as? String else { continue }
                let submenu = remoteMenu(
                    ["op": "roots", "path": path],
                    target: target,
                    windowName: name,
                    windowSummary: summary,
                    windowPreview: preview,
                    panes: panes.filter { $0["target"] as? String != target }
                )
                let title = Self.formattedWindowTitle(index: index, name: name, state: state, command: command, waitKind: waitKind)
                let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
                if state == "waiting" || state == "waiting_input" {
                    item.attributedTitle = Self.twoLineAttributedTitle(primary: title, subtitle: summary)
                }
                let tipBody = preview.isEmpty ? summary : preview.joined(separator: "\n")
                item.toolTip = tipBody.isEmpty ? path : (tipBody + "\n\n目录: " + path)
                item.submenu = submenu
                menu.addItem(item)
            }
            let presetIDs = Set(windows.compactMap { $0["preset_id"] as? String }.filter { !$0.isEmpty })
            let names = Set(windows.compactMap { $0["name"] as? String })
            let hasPinnedTemp = menu.temporaryPreset != nil
            let missing = menu.presets.filter {
                ($0.alwaysNew && !hasPinnedTemp) || (!$0.alwaysNew && !presetIDs.contains($0.id) && !names.contains($0.name))
            }
            if !missing.isEmpty { addPresets(menu, presets: missing, title: "启动预设窗口…") }
        case "roots":
            populateRoots(menu, result)
        case "list":
            let entries = result["directories"] as? [[String: Any]] ?? []
            for entry in entries {
                let label = entry["label"] as? String ?? "目录"
                let path = entry["linux_path"] as? String ?? ""
                if entry["available"] as? Bool == true {
                    let child = branch(menu, label, ["op": "list", "path": path, "hidden": menu.request["hidden"] as? Bool ?? false])
                    child.toolTip = path + "\nMac: " + (entry["mac_path"] as? String ?? "")
                } else {
                    info(menu, label + "（不可用）")
                    menu.items.last?.toolTip = entry["error"] as? String
                }
            }
            if entries.isEmpty { info(menu, "没有子文件夹") }
            if let offset = result["next_offset"] as? Int {
                var next = menu.request
                next["offset"] = offset
                branch(menu, "更多目录（第 \(offset + 1) 项起）", next)
            }
            menu.addItem(.separator())
            if menu.request["hidden"] as? Bool != true {
                var hidden = menu.request
                hidden["hidden"] = true
                hidden["offset"] = 0
                branch(menu, "浏览全部目录（含隐藏目录）", hidden)
            }
            action(menu, "刷新此列表", #selector(retry(_:)), NSNull())
        default: break
        }
    }

    private func addPresets(_ menu: NSMenu, presets: [WindowPreset], title: String) {
        menu.addItem(.separator())
        menu.addItem(presetItem(presets, title: title))
    }

    func presetItem(_ presets: [WindowPreset], title: String, numbered: Bool = false) -> NSMenuItem {
        let submenu = NSMenu(title: title)
        submenu.autoenablesItems = false
        submenu.delegate = self
        var categoryMenus: [String: NSMenu] = [:]
        for preset in presets {
            let destination: NSMenu
            if let category = preset.category, !category.isEmpty {
                if let existing = categoryMenus[category] {
                    destination = existing
                } else {
                    destination = NSMenu(title: category)
                    destination.autoenablesItems = false
                    destination.delegate = self
                    let item = submenu.addItem(withTitle: category, action: nil, keyEquivalent: "")
                    item.submenu = destination
                    categoryMenus[category] = destination
                }
            } else {
                destination = submenu
            }
            let label = preset.displayName ?? preset.name
            let itemTitle = numbered && !preset.alwaysNew ? "\(preset.index) · \(label)" : label
            action(destination, itemTitle, #selector(launchPreset(_:)), preset)
            let baseTip = preset.alwaysNew
                ? "每次点击新建独立临时任务窗口（自动分配 ≥20 空位，不抢占固定预设编号）。\n"
                : "已有窗口（按 @preset_id 或窗口名）则直接聚焦；缺失则按需创建（会话缺失亦自动拉起）。\n按住 ⌥ Option 点击可在独立新窗口并排打开。\n"
            destination.items.last?.toolTip = baseTip + preset.workingDirectory
        }
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    private func folderAction(_ menu: NSMenu, title: String, entry: [String: Any]) {
        let path = entry["linux_path"] as? String ?? ""
        if entry["available"] as? Bool == true {
            action(menu, title, #selector(openFolder(_:)), ["path": path])
            menu.items.last?.toolTip = path + "\nMac: " + (entry["mac_path"] as? String ?? "")
        } else {
            info(menu, title + "（不可用）")
            menu.items.last?.toolTip = entry["error"] as? String ?? path
        }
    }

    private func populateRoots(_ menu: RemoteFileMenu, _ result: [String: Any]) {
        let entries = result["directories"] as? [[String: Any]] ?? []
        guard let current = entries.first(where: { $0["source"] as? String == "current" }),
              let currentPath = current["linux_path"] as? String,
              let project = result["project"] as? String else {
            info(menu, "目录信息不完整")
            action(menu, "重新读取", #selector(retry(_:)), NSNull())
            return
        }
        menu.removeAllItems()
        terminalAction(menu)
        if currentPath == project {
            folderAction(menu, title: "打开项目目录 · " + shortName(project), entry: current)
        } else {
            folderAction(menu, title: "打开工作目录 · " + shortName(currentPath), entry: current)
            if let root = entries.first(where: { $0["linux_path"] as? String == project }) {
                folderAction(menu, title: "打开项目目录 · " + shortName(project), entry: root)
            }
        }
        action(menu, "在 VS Code 打开项目 · " + shortName(project), #selector(openVSCode(_:)), ["path": project])
        menu.items.last?.toolTip = "通过 VS Code Remote-SSH 打开 " + project
        action(menu, "复制远端路径", #selector(copyLinuxPath(_:)), ["path": currentPath])
        menu.items.last?.toolTip = currentPath

        let priority = ["registered": 0, "project-config": 1, "symlink": 2]
        let extra = entries.filter { entry in
            let path = entry["linux_path"] as? String ?? ""
            return path != currentPath && path != project
        }.sorted { left, right in
            let a = priority[left["source"] as? String ?? ""] ?? 3
            let b = priority[right["source"] as? String ?? ""] ?? 3
            if a != b { return a < b }
            return (left["label"] as? String ?? "").localizedStandardCompare(right["label"] as? String ?? "") == .orderedAscending
        }
        if !extra.isEmpty {
            menu.addItem(.separator())
            for entry in extra.prefix(6) {
                folderAction(menu, title: entry["label"] as? String ?? "目录", entry: entry)
            }
            if extra.count > 6 {
                let more = NSMenu(title: "更多目录入口")
                more.autoenablesItems = false
                more.delegate = self
                for entry in extra.dropFirst(6) {
                    folderAction(more, title: entry["label"] as? String ?? "目录", entry: entry)
                }
                let item = NSMenuItem(title: "更多目录入口", action: nil, keyEquivalent: "")
                item.submenu = more
                menu.addItem(item)
            }
        }
        menu.addItem(.separator())
        let browse = NSMenu(title: "浏览子目录")
        browse.autoenablesItems = false
        browse.delegate = self
        for entry in entries where entry["available"] as? Bool == true {
            guard let path = entry["linux_path"] as? String else { continue }
            let title = path == currentPath ? "工作目录 · " + shortName(path) :
                path == project ? "项目目录 · " + shortName(path) : entry["label"] as? String ?? shortName(path)
            branch(browse, title, ["op": "list", "path": path])
        }
        for pane in menu.otherPanes {
            guard let path = pane["path"] as? String else { continue }
            branch(browse, "pane \(pane["pane"] as? Int ?? 0) · " + shortName(path), ["op": "list", "path": path])
        }
        let item = NSMenuItem(title: "浏览子目录", action: nil, keyEquivalent: "")
        item.submenu = browse
        menu.addItem(item)
        action(menu, "管理目录入口…", #selector(addRoot(_:)), ["project": project])
        action(menu, "刷新目录入口", #selector(retry(_:)), NSNull())
    }

    @objc private func launchPreset(_ sender: NSMenuItem) {
        guard let preset = sender.representedObject as? WindowPreset else { return }
        startPreset(preset, isOptionPressed())
    }

    @discardableResult
    private func branch(_ menu: NSMenu, _ title: String, _ payload: [String: Any]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = remoteMenu(payload)
        menu.addItem(item)
        return item
    }

    private func action(_ menu: NSMenu, _ title: String, _ selector: Selector, _ value: Any) {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: "")
        item.target = self
        item.representedObject = value
        menu.addItem(item)
    }

    private func info(_ menu: NSMenu, _ title: String) {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        menu.addItem(item)
    }

    @objc private func enterSession(_ sender: NSMenuItem) {
        guard let values = sender.representedObject as? [String: String], let session = values["session"] else { return }
        attachSession(session, isOptionPressed())
    }
    @objc private func enterTarget(_ sender: NSMenuItem) {
        guard let values = sender.representedObject as? [String: Any], let target = values["target"] as? String else { return }
        attachTarget(target, isOptionPressed(), values["project"] as? ProjectShortcut)
    }
    @objc private func enterTargetIsolated(_ sender: NSMenuItem) {
        guard let values = sender.representedObject as? [String: Any], let target = values["target"] as? String else { return }
        attachTarget(target, true, values["project"] as? ProjectShortcut)
    }
    @objc private func promptRenameWindow(_ sender: NSMenuItem) {
        guard let values = sender.representedObject as? [String: String],
              let target = values["target"] else { return }
        let currentName = values["name"] ?? ""
        let alert = NSAlert()
        alert.messageText = "重命名 tmux 窗口"
        alert.informativeText = "目标：\(target)\n请输入新的窗口名称（1~48 位中英文、数字、下划线、点或连字符）："
        alert.addButton(withTitle: "保存名称")
        alert.addButton(withTitle: "取消")
        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 26))
        input.stringValue = currentName
        input.placeholderString = "例如：route_fix 或 审稿回复"
        alert.accessoryView = input
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = input
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let newName = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !newName.isEmpty, newName != currentName else { return }
        renameWindow(target, newName) { [weak self] in
            self?.liveSnapshotUpdatedAt = nil
        }
    }
    @objc private func openFolder(_ sender: NSMenuItem) {
        guard let values = sender.representedObject as? [String: String], let path = values["path"] else { return }
        let entry = (sender.menu as? RemoteFileMenu)?.target.flatMap { shortcut(for: $0) }
        request(["op": "open", "path": path, "mode": "finder"]) { [weak self] result in
            if result["ok"] as? Bool == true, let entry { self?.projectOpened?(entry) }
            if result["ok"] as? Bool != true { self?.showError(result["error"] as? String ?? "打开失败") }
        }
    }
    @objc private func openVSCode(_ sender: NSMenuItem) {
        guard let values = sender.representedObject as? [String: String], let path = values["path"] else { return }
        let entry = (sender.menu as? RemoteFileMenu)?.target.flatMap { shortcut(for: $0) }
        request(["op": "open", "path": path, "mode": "code"]) { [weak self] result in
            if result["ok"] as? Bool == true, let entry { self?.projectOpened?(entry) }
            if result["ok"] as? Bool != true { self?.showError(result["error"] as? String ?? "VS Code 打开失败") }
        }
    }
    @objc private func copyLinuxPath(_ sender: NSMenuItem) {
        guard let values = sender.representedObject as? [String: String], let path = values["path"] else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(path, forType: .string)
    }
    @objc private func retry(_ sender: NSMenuItem) {
        guard let menu = sender.menu as? RemoteFileMenu else { return }
        menu.loadedAt = nil
        liveSnapshotUpdatedAt = nil
        menuNeedsUpdate(menu)
    }
    @objc private func addRoot(_ sender: NSMenuItem) {
        guard let values = sender.representedObject as? [String: String], let project = values["project"] else { return }
        let alert = NSAlert()
        alert.messageText = "管理项目目录入口"
        alert.informativeText = "填写 远程或 Mac 挂载 目录路径和名称。新路径会添加入口；已登记的路径会更新名称。同项目的窗口共用这些入口。\n项目：\(project)"
        alert.addButton(withTitle: "保存入口")
        alert.addButton(withTitle: "取消")
        let container = NSView(frame: NSRect(x: 0, y: 0, width: 480, height: 65))
        let path = NSTextField(frame: NSRect(x: 0, y: 35, width: 480, height: 24))
        path.placeholderString = "目录路径，例如 /projects/paper-planes"
        let label = NSTextField(frame: NSRect(x: 0, y: 0, width: 480, height: 24))
        label.placeholderString = "显示名称（可选），例如 原始数据 / 分析结果"
        container.addSubview(path)
        container.addSubview(label)
        alert.accessoryView = container
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let value = path.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return }
        request(["op": "associate", "project": project, "path": value, "label": label.stringValue]) { [weak self] result in
            guard let self else { return }
            if result["ok"] as? Bool != true {
                self.showError(result["error"] as? String ?? "登记失败")
            } else {
                self.directoryRevision += 1
                (sender.menu as? RemoteFileMenu)?.loadedAt = nil
                let done = NSAlert()
                done.messageText = "目录入口已保存"
                done.informativeText = "再次展开窗口菜单即可直接打开。此设置适用于同项目的所有 tmux 窗口。"
                done.runModal()
            }
        }
    }

    private func showError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "文件入口暂不可用"
        alert.informativeText = message
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }

    private func request(_ payload: [String: Any], completion: @escaping ([String: Any]) -> Void) {
        let executable = helper
        DispatchQueue.global(qos: .userInitiated).async {
            let process = Process()
            let input = Pipe(), output = Pipe(), errors = Pipe()
            process.executableURL = URL(fileURLWithPath: executable)
            process.environment = consoleEnvironment()
            process.arguments = ["--request"]
            process.standardInput = input
            process.standardOutput = output
            process.standardError = errors
            var result: [String: Any]
            do {
                let data = try JSONSerialization.data(withJSONObject: payload)
                try process.run()
                let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 40, execute: timeout)
                input.fileHandleForWriting.write(data)
                try? input.fileHandleForWriting.close()

                var response = Data()
                var diagnostic = Data()
                let group = DispatchGroup()
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    response = output.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                group.enter()
                DispatchQueue.global(qos: .utility).async {
                    diagnostic = errors.fileHandleForReading.readDataToEndOfFile()
                    group.leave()
                }
                process.waitUntilExit()
                timeout.cancel()
                group.wait()

                result = (try? JSONSerialization.jsonObject(with: response) as? [String: Any]) ??
                    ["ok": false, "error": String(data: diagnostic, encoding: .utf8) ?? "文件入口未返回有效响应"]
            } catch {
                result = ["ok": false, "error": error.localizedDescription]
            }
            RunLoop.main.perform(inModes: [.default, .eventTracking, .modalPanel]) { completion(result) }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    static func selfTest() -> Bool {
        _ = NSApplication.shared
        var launched: [(String, Bool)] = []
        var attachedTargets: [(String, Bool)] = []
        let owner = ProjectFileMenus(
            attachSession: { _, _ in },
            attachTarget: { target, isolated, _ in attachedTargets.append((target, isolated)) },
            startPreset: { launched.append(($0.name, $1)) }
        )
        let presets = [
            WindowPreset(id: "sketchbook:dashboard", index: 1, name: "dashboard", workingDirectory: "/project", session: "sketchbook"),
            WindowPreset(id: "sketchbook:network", index: 14, name: "network", workingDirectory: "/net", session: "sketchbook"),
            WindowPreset(id: "sketchbook:academic", index: 6, name: "paper-folding", workingDirectory: "/academic", session: "sketchbook"),
        ]

        // Verify 0ms live snapshot rendering + status badges + UUID stripping!
        owner.updateLivePanes([
            ["session": "sketchbook", "window": 15, "name": "sketchbook_task-911d06fd-27ee-4a43-a038-b7809e007ba7", "pane": 0, "target": "sketchbook:15.0", "path": "/project", "active": true, "state": "waiting", "command": "agy"],
            ["session": "sketchbook__mac", "window": 15, "name": "ignored", "pane": 0, "target": "sketchbook__mac:15.0", "path": "/project", "active": true, "state": "waiting", "command": "agy"],
            ["session": "pb-view-i-0123456789abcdef0123456789abcdef-demo0001-sketchbook", "window": 0, "name": "ignored-view", "pane": 0, "target": "pb-view-i-0123456789abcdef0123456789abcdef-demo0001-sketchbook:0.0", "path": "/project", "active": true, "state": "waiting", "command": "agy"],
        ])
        guard owner.liveSessionWindows["pb-view-i-0123456789abcdef0123456789abcdef-demo0001-sketchbook"] == nil,
              owner.shortcut(for: "pb-view-i-0123456789abcdef0123456789abcdef-demo0001-sketchbook:0.0") == nil else { return false }
        guard let snapMenu = owner.sessionItem("sketchbook", presets: presets).submenu as? RemoteFileMenu else { return false }
        // Calling populate via cached snapshot check:
        guard let cached = owner.liveSessionWindows["sketchbook"], cached.count == 1 else { return false }
        owner.populate(snapMenu, ["ok": true, "windows": cached])
        guard snapMenu.items.contains(where: { $0.title == "🟡 15 · sketchbook_task · 待确认" }) else { return false }

        guard let menu = owner.sessionItem("sketchbook", presets: presets).submenu as? RemoteFileMenu else { return false }
        owner.populate(menu, ["ok": true, "windows": [
            ["index": 31, "name": "dashboard", "preset_id": "", "panes": [["target": "sketchbook:31.0", "path": "/project/analysis", "active": true]]],
            ["index": 14, "name": "agy-renamed", "preset_id": "sketchbook:network", "state": "running", "command": "agy", "panes": [["target": "sketchbook:14.0", "path": "/net", "active": true]]],
        ]])
        guard let window = menu.items.first(where: { $0.title == "31 · dashboard" })?.submenu as? RemoteFileMenu,
              menu.items.contains(where: { $0.title == "🟢 14 · agy-renamed · 运行中 (agy)" }),
              window.items.first?.title == "进入终端",
              window.items.contains(where: { $0.title == "在新窗口并排打开终端" }),
              window.items.contains(where: { $0.title == "重命名此窗口…" }),
              let missing = menu.items.first(where: { $0.title == "启动预设窗口…" })?.submenu,
              missing.items.map({ $0.title }) == ["paper-folding"] else { return false }

        owner.launchPreset(missing.items[0])
        guard launched.map({ $0.0 }) == ["paper-folding"] else { return false }

        if let isoItem = window.items.first(where: { $0.title == "在新窗口并排打开终端" }) {
            window.performActionForItem(at: window.index(of: isoItem))
        }
        guard attachedTargets.count == 1, attachedTargets[0].0 == "sketchbook:31.0", attachedTargets[0].1 == true else { return false }

        func entry(_ path: String, _ source: String, _ label: String, available: Bool = true) -> [String: Any] {
            ["linux_path": path, "mac_path": "/sample-mount" + path, "source": source, "label": label, "available": available]
        }
        owner.populate(window, ["ok": true, "project": "/project", "directories": [
            entry("/project/analysis", "current", "当前目录"),
            entry("/project", "project", "项目根目录"),
            entry("/pool/中文 结果", "registered", "分析结果"),
            entry("/offline", "registered", "离线数据", available: false),
        ]])
        guard window.items.contains(where: { $0.title == "打开工作目录 · analysis" }),
              window.items.contains(where: { $0.title == "打开项目目录 · project" }),
              window.items.contains(where: { $0.title == "在 VS Code 打开项目 · project" }),
              window.items.contains(where: { $0.title == "复制远端路径" }),
              window.items.contains(where: { $0.title == "分析结果" }),
              window.items.contains(where: { $0.title == "离线数据（不可用）" && !$0.isEnabled }),
              window.items.contains(where: { $0.title == "浏览子目录" && $0.submenu != nil }) else { return false }

        owner.populate(menu, ["ok": false, "error": "offline"])
        guard menu.items.contains(where: { $0.title == "进入 tmux 会话" }),
              menu.items.first(where: { $0.title == "启动/进入预设（状态未确认）" })?.submenu?.items.count == 3 else { return false }

        print("PASS 0ms live snapshot, status badges, rename/VSCode/copy actions, @preset_id dedup, and offline fallback")
        return true
    }
}
