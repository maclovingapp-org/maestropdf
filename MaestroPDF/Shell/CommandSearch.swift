import SwiftUI

/// "Find tools and commands" (⌘K): searches tool groups and registry commands. A floating card like
/// Spotlight: one-line results under section headings, each tool with the same pastel icon as in All
/// tools, the selected row in ink.
struct CommandSearch: View {
    @Environment(AppModel.self) private var model
    @FocusState private var focused: Bool
    @State private var selection = 0

    enum Section: Int {
        case goTo, recent, tools, toolActions, commands

        var title: LocalizedStringKey {
            switch self {
            case .goTo: "Go to"
            case .recent: "Recently used"
            case .tools: "Tools"
            case .toolActions: "In tools"
            case .commands: "Commands"
            }
        }
    }

    struct Result: Identifiable {
        let id: String
        let section: Section
        let title: String
        /// Shown at the right: the tool or menu it belongs to (not for tools themselves).
        let context: String?
        let symbol: String
        /// The tool family's colour; nil for commands (no circle).
        let tint: Pastel?
        let shortcut: String?
        let enabled: Bool
        let run: @MainActor () -> Void
    }

    var body: some View {
        @Bindable var model = model
        let results = self.results
        VStack(spacing: 0) {
            BarSearchField(text: $model.commandSearchText, prompt: String(localized: "Find tools and commands"), focus: $focused) {
                if results.indices.contains(selection), results[selection].enabled { activate(results[selection]) }
            }
            .padding(10)
            Divider()
            ScrollViewReader { reader in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 1) {
                        // One ForEach per section, so every element is one view (a row).
                        ForEach(Self.sections(results), id: \.section) { group in
                            Text(group.section.title)
                                .font(Typography.sectionHeading)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 10)
                                .padding(.top, group.first == 0 ? 4 : 10)
                                .padding(.bottom, 3)
                                .accessibilityAddTraits(.isHeader)
                            ForEach(group.indices, id: \.self) { index in
                                let result = results[index]
                                row(result, selected: index == selection)
                                    .dissolvesAtEdge()
                                    .id(result.id)
                                    .onHover { inside in if inside, result.enabled { selection = index } }
                            }
                        }
                        if results.isEmpty {
                            Text("No tools or commands match.")
                                .font(Typography.body)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity)
                                .padding(20)
                        }
                    }
                    .padding(6)
                }
                .scrollContentBackground(.hidden)
                .frame(maxHeight: 380)
                .onChange(of: selection) { _, new in
                    if results.indices.contains(new) { reader.scrollTo(results[new].id) }
                }
            }
        }
        .frame(width: 540)
        .darkGlass(in: RoundedRectangle(cornerRadius: Metrics.cardRadius + 8, style: .continuous))
        // Focus once the field is in the window; an immediate request can lose to the canvas.
        .task {
            selection = 0
            try? await Task.sleep(for: .milliseconds(60))
            focused = true
        }
        .onChange(of: model.commandSearchText) { _, _ in selection = 0 }
        .onKeyPress(.downArrow) { selection = min(selection + 1, max(results.count - 1, 0)); return .handled }
        .onKeyPress(.upArrow) { selection = max(selection - 1, 0); return .handled }
        .onKeyPress(.escape) { close(); return .handled }
    }

    private func row(_ result: Result, selected: Bool) -> some View {
        Button { activate(result) } label: {
            HStack(spacing: 10) {
                Group {
                    if let tint = result.tint {
                        PastelIcon(symbol: result.symbol, pastel: tint)
                    } else {
                        Image(icon: result.symbol).font(.system(size: 14))
                    }
                }
                .frame(width: Metrics.rowIconCircle, height: Metrics.rowIconCircle)
                Text(result.title)
                    .font(Typography.bodyMedium)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 8)
                if let context = result.context {
                    Text(context)
                        .font(Typography.secondary)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let shortcut = result.shortcut {
                    Text(shortcut)
                        .font(Typography.body.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 34)
            .onInk(selected)
            .background {
                if selected {
                    RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous).fill(Palette.accent)
                }
            }
            .opacity(result.enabled ? 1 : 0.45)
            .contentShape(RoundedRectangle(cornerRadius: Metrics.rowRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!result.enabled)
        .accessibilityLabel(Text(result.context.map { "\(result.title), \($0)" } ?? result.title))
    }

    /// The results grouped by section, in order, as index ranges into the flat list (the list
    /// keyboard selection walks).
    struct SectionGroup {
        let section: Section
        let indices: Range<Int>
        var first: Int { indices.lowerBound }
    }

    static func sections(_ results: [Result]) -> [SectionGroup] {
        var groups: [SectionGroup] = []
        var start = 0
        for index in results.indices where index == results.count - 1 || results[index + 1].section != results[index].section {
            groups.append(SectionGroup(section: results[index].section, indices: start..<(index + 1)))
            start = index + 1
        }
        return groups
    }

    private var results: [Result] {
        let q = model.commandSearchText.trimmingCharacters(in: .whitespaces).lowercased()
        var out: [Result] = []
        // A page number ("12", "p12", "page 12") jumps to that page of the open document.
        if let tab = model.activeTab, let page = PageJump.page(in: q, count: tab.pageCount) {
            out.append(Result(id: "goto:\(page)", section: .goTo, title: String(localized: "Go to page \(page)"),
                              context: String(localized: "of \(tab.pageCount)"), symbol: "number", tint: nil, shortcut: nil, enabled: true) {
                tab.go(to: page - 1)
            })
        }
        // With nothing typed, the tools used last come first.
        let recent = q.isEmpty ? model.recentTools.compactMap { model.group($0) } : []
        for group in recent {
            out.append(Result(id: "recent:\(group.id)", section: .recent, title: group.label, context: nil, symbol: Symbols.name(for: group.icon),
                              tint: Pastel.hue(red: group.hueRed, green: group.hueGreen, blue: group.hueBlue), shortcut: nil, enabled: true) {
                model.selectTool(group.id)
            })
        }
        let alsoMeant = SearchSynonyms.groups(for: q)
        for group in model.toolGroups where q.isEmpty || group.label.lowercased().contains(q) || group.id.contains(q) || alsoMeant.contains(group.id) {
            out.append(Result(id: "tool:\(group.id)", section: .tools, title: group.label, context: nil, symbol: Symbols.name(for: group.icon),
                              tint: Pastel.hue(red: group.hueRed, green: group.hueGreen, blue: group.hueBlue), shortcut: nil, enabled: true) {
                model.selectTool(group.id)
            })
        }
        // The tools' own actions ("Select files to compare"), when searching: they run their
        // command in their tool.
        var listed = Set<String>()
        if !q.isEmpty {
            for group in model.toolGroups {
                for section in group.sections {
                    for item in section.items where item.label.lowercased().contains(q) && listed.insert(item.command).inserted {
                        let command = item.command
                        out.append(Result(id: "item:\(group.id)/\(command)", section: .toolActions, title: item.label, context: group.label,
                                          symbol: Symbols.name(for: item.icon), tint: Pastel.hue(red: group.hueRed, green: group.hueGreen, blue: group.hueBlue),
                                          shortcut: nil, enabled: model.isEnabled(command) && model.router.handles(command)) {
                            model.selectTool(group.id)
                            model.run(command)
                        })
                    }
                }
            }
        }
        for command in model.commands where (q.isEmpty || command.label.lowercased().contains(q) || command.id.contains(q)) && !AppMenuCommands.hidden.contains(command.id) && !listed.contains(command.id) {
            out.append(Result(id: "cmd:\(command.id)", section: .commands, title: command.label, context: command.menu, symbol: Symbols.name(for: command.icon),
                              tint: nil, shortcut: command.shortcut.map(ShortcutFormat.label), enabled: model.isEnabled(command.id) && model.router.handles(command.id)) {
                model.run(command.id)
            })
        }
        return Array(out.prefix(80))
    }

    private func activate(_ result: Result) {
        close()
        result.run()
    }

    private func close() {
        model.showingCommandSearch = false
        model.commandSearchText = ""
        if let previous = model.focusBeforeSearch { NSApp.keyWindow?.makeFirstResponder(previous) }
    }
}

enum ShortcutFormat {
    static func label(_ s: ShortcutInfo) -> String {
        var out = ""
        if s.control { out += "⌃" }
        if s.shift { out += "⇧" }
        if s.command { out += "⌘" }
        return out + s.key.uppercased()
    }
}

/// Everyday words for the tools, so ⌘K finds a tool by what people call the job ("shrink" finds
/// Compress, "join" finds Merge).
enum SearchSynonyms {
    static let words: [String: [String]] = [
        "shrink": ["compress"], "smaller": ["compress"], "reduce": ["compress"], "file size": ["compress"], "optimize": ["compress"],
        "join": ["combine"], "combine": ["combine"], "append": ["combine"], "concatenate": ["combine"],
        "password": ["protect"], "lock": ["protect"], "unlock": ["protect"], "encrypt": ["protect"], "decrypt": ["protect"], "secure": ["protect"],
        "sign": ["fill_sign", "certificate"], "signature": ["fill_sign", "certificate"], "initials": ["fill_sign"],
        "split": ["organize"], "rotate": ["organize"], "reorder": ["organize"], "delete pages": ["organize"], "extract": ["organize"],
        "insert": ["organize"], "crop": ["organize"],
        "ocr": ["scan"], "searchable": ["scan"], "recognize": ["scan"], "scan": ["scan"],
        "black out": ["redact"], "censor": ["redact"], "hide text": ["redact"], "remove hidden": ["redact", "protect"],
        "convert": ["export"], "word": ["export"], "docx": ["export"], "powerpoint": ["export"], "image": ["export"], "jpeg": ["export"], "png": ["export"],
        "annotate": ["comment"], "highlight": ["comment"], "note": ["comment"], "markup": ["comment"],
        "watermark": ["stamp"], "fill": ["fill_sign", "form"], "fields": ["form"],
        "diff": ["compare"], "difference": ["compare"],
    ]

    /// The tool groups `query` names by another word. Short queries (under 3 letters) match none.
    static func groups(for query: String) -> Set<String> {
        let q = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard q.count >= 3 else { return [] }
        return Set(words.filter { $0.key.hasPrefix(q) || q.hasPrefix($0.key) }.flatMap(\.value))
    }
}

/// "12", "p12", "p. 12" or "page 12" in ⌘K: a page of the open document (1-based), when it has one.
enum PageJump {
    static func page(in query: String, count: Int) -> Int? {
        var q = query.trimmingCharacters(in: .whitespaces).lowercased()
        for prefix in ["page", "p.", "p"] where q.hasPrefix(prefix) {
            q = String(q.dropFirst(prefix.count)).trimmingCharacters(in: .whitespaces)
            break
        }
        guard !q.isEmpty, q.allSatisfy(\.isNumber), let n = Int(q), (1...max(count, 1)).contains(n), count > 0 else { return nil }
        return n
    }
}
