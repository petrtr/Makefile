import AppKit
import MakeRunnerCore
import SwiftUI

/// Окно одного Makefile: список целей слева, подробности справа.
struct ProjectView: View {
    @ObservedObject var project: MakefileProject
    /// Особый пункт списка «Обзор»: сводка по файлу. Имя не может совпасть с целью make.
    static let overviewTag = MakefileProject.overviewTag

    private var selection: String? { project.selection }

    /// Высота панели вывода; запоминается между запусками приложения.
    @AppStorage("consoleHeight") private var consoleHeight: Double = 280

    private func clampedConsoleHeight(total: CGFloat) -> CGFloat {
        min(max(CGFloat(consoleHeight), SplitHandle.minConsole), max(SplitHandle.minConsole, total - SplitHandle.minDetail))
    }
    private var search: String { project.search }

    private var filtered: [MakeTarget] {
        guard !search.isEmpty else { return project.targets }
        return project.targets.filter {
            $0.name.localizedCaseInsensitiveContains(search)
                || ($0.description ?? "").localizedCaseInsensitiveContains(search)
        }
    }

    var body: some View {
        NavigationSplitView {
            sidebar
                .navigationSplitViewColumnWidth(min: 220, ideal: 290, max: 420)
        } detail: {
            GeometryReader { geometry in
                VStack(spacing: 0) {
                    Group {
                        if let name = selection, name != Self.overviewTag, let target = project.target(named: name) {
                            TargetDetailView(project: project, target: target) { project.selection = $0 }
                        } else {
                            ProjectOverview(project: project)
                        }
                    }
                    .frame(maxHeight: .infinity)

                    if let run = project.activeRun {
                        SplitHandle(height: $consoleHeight, total: geometry.size.height)
                        RunConsoleView(project: project, session: run)
                            .frame(height: clampedConsoleHeight(total: geometry.size.height))
                    }
                }
            }
        }
        .sheet(isPresented: $project.showQuickRun) {
            QuickRunView(project: project)
        }
        .navigationTitle(project.displayName)
        .navigationSubtitle(project.url.deletingLastPathComponent().path)
    }

    private struct TargetGroup: Identifiable {
        let id: String
        let title: String
        let targets: [MakeTarget]
    }

    /// Группы в списке: по разделам `##@`, если они есть, иначе «с описанием / без описания».
    private var groups: [TargetGroup] {
        var result: [TargetGroup] = []
        // Избранное — наверху, в порядке добавления; в остальных группах его не повторяем.
        let favorites = project.memory.favorites.compactMap { name in filtered.first { $0.name == name } }
        if !favorites.isEmpty {
            result.append(TargetGroup(id: "favorites", title: "Избранное", targets: favorites))
        }
        let rest = filtered.filter { !project.isFavorite($0.name) }
        let local = rest.filter { !$0.fromInclude }
        let included = rest.filter { $0.fromInclude }

        if local.contains(where: { $0.section != nil }) {
            var order: [String] = []
            var bySection: [String: [MakeTarget]] = [:]
            for t in local {
                let key = t.section ?? "Прочее"
                if bySection[key] == nil { order.append(key) }
                bySection[key, default: []].append(t)
            }
            result += order.map { TargetGroup(id: "section:" + $0, title: $0, targets: bySection[$0] ?? []) }
        } else {
            let documented = local.filter { $0.description != nil }
            let undocumented = local.filter { $0.description == nil }
            if !documented.isEmpty {
                result.append(TargetGroup(id: "documented", title: "Команды", targets: documented))
            }
            if !undocumented.isEmpty {
                result.append(TargetGroup(id: "undocumented",
                                          title: documented.isEmpty ? "Цели" : "Без описания",
                                          targets: undocumented))
            }
        }
        if !included.isEmpty {
            result.append(TargetGroup(id: "included", title: "Из подключённых файлов", targets: included))
        }
        return result
    }

    private var sidebar: some View {
        VStack(spacing: 0) {
            sidebarHeader
            targetList
        }
    }

    /// Строка над списком: поиск цели и кнопка «Обзор».
    private var sidebarHeader: some View {
        HStack(spacing: 6) {
            SearchField(text: $project.search, prompt: "Поиск цели")
            Button {
                project.selection = Self.overviewTag
            } label: {
                Image(systemName: selection == Self.overviewTag ? "info.circle.fill" : "info.circle")
                    .font(.system(size: 15))
                    .foregroundStyle(selection == Self.overviewTag ? Color.accentColor : Color.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Обзор Makefile: число целей, переменные, подключённые файлы")
            .accessibilityLabel("Обзор Makefile")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var targetList: some View {
        List(selection: $project.selection) {
            ForEach(groups) { group in
                Section(group.title) {
                    ForEach(group.targets) { row($0) }
                }
            }
        }
        // Двойной клик или Enter по цели — запуск; правый клик — меню.
        .contextMenu(forSelectionType: String.self) { names in
            if let name = names.first, name != Self.overviewTag {
                Button("Запустить \(name)") { project.run(name, focusInput: true) }
                if let run = project.latestRun(for: name), run.state.isActive {
                    Button("Остановить") { run.stop() }
                }
                Button(project.isFavorite(name) ? "Убрать из избранного" : "Добавить в избранное") {
                    project.toggleFavorite(name)
                }
                Divider()
                Button("Скопировать команду") {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(project.shellCommand(for: name), forType: .string)
                }
            }
        } primaryAction: { names in
            // Двойной клик запускает сразу. Enter легко нажать случайно — спрашиваем.
            let viaKeyboard = NSApp.currentEvent?.type == .keyDown
            names.filter { $0 != Self.overviewTag }.sorted()
                .forEach { project.run($0, focusInput: true, askFirst: viaKeyboard) }
        }
        .overlay {
            if project.isLoading && project.targets.isEmpty {
                ProgressView()
            } else if let error = project.loadError, project.targets.isEmpty {
                Text(error).foregroundStyle(.red).padding()
            } else if project.targets.isEmpty {
                Text("Цели не найдены").foregroundStyle(.secondary)
            }
        }
    }

    private func row(_ target: MakeTarget) -> some View {
        TargetRow(target: target, isDefault: target.name == project.defaultGoal,
                  isFavorite: project.isFavorite(target.name),
                  parameters: project.parameters(for: target.name),
                  run: project.latestRun(for: target.name))
            .tag(target.name)
    }
}

struct TargetRow: View {
    let target: MakeTarget
    let isDefault: Bool
    var isFavorite = false
    var parameters: RunRequest?
    var run: RunSession?

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(target.name)
                    .font(.system(.body, design: .monospaced).weight(.medium))
                if isDefault {
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                        .help("Цель по умолчанию: выполняется при запуске make без аргументов")
                }
                if isFavorite {
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(.yellow.opacity(0.7))
                        .accessibilityLabel("В избранном")
                }
                if let parameters, parameters.hasOptions {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help("Запускается с параметрами: \(parameters.displayCommand)")
                        .accessibilityLabel("С параметрами")
                }
                Spacer(minLength: 0)
                if let run { RunBadge(session: run) }
            }
            if let d = target.description {
                Text(d)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Обзор файла

struct ProjectOverview: View {
    @ObservedObject var project: MakefileProject

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(project.url.lastPathComponent)
                        .font(.title.weight(.semibold))
                    Text(project.url.path)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }

                HStack(spacing: 24) {
                    Stat(value: "\(project.targets.count)",
                         label: Plural.ru(project.targets.count, "цель", "цели", "целей"))
                    Stat(value: "\(project.targets.filter { $0.description != nil }.count)", label: "с описанием")
                    Stat(value: "\(project.variables.count)",
                         label: Plural.ru(project.variables.count, "переменная", "переменные", "переменных"))
                    if let goal = project.defaultGoal {
                        Stat(value: goal, label: "по умолчанию", monospaced: true)
                    }
                }

                if let error = project.loadError, !project.targets.isEmpty {
                    // Файл не перечитался (например, удалён), но прежний список ещё полезен.
                    Label(error, systemImage: "exclamationmark.triangle.fill")
                        .font(.callout)
                        .foregroundStyle(.red)
                }
                if project.databaseNeedsTrust {
                    TrustBanner(project: project)
                }
                if let error = project.databaseError {
                    Label {
                        Text("make -p не смог прочитать файл, показаны только цели из текста Makefile.\n\(error)")
                            .textSelection(.enabled)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    .font(.callout)
                }

                if !project.variables.isEmpty {
                    DetailSection("Переменные") {
                        VariablesTable(variables: project.variables)
                    }
                }

                if !project.includes.isEmpty {
                    DetailSection("Подключённые файлы") {
                        CodeBlock(lines: project.includes)
                        if project.usedMakeDatabase {
                            Text("Цели из этих файлов получены через make -p. При этом make читает Makefile, выполняет команды $(shell ...) и может пересобрать подключаемые файлы.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !project.memory.history.isEmpty {
                    DetailSection("Последние запуски") {
                        RunHistoryView(project: project)
                    }
                }

                Text("Выберите цель слева, чтобы увидеть, что она делает.")
                    .foregroundStyle(.secondary)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

/// Последние запуски файла с кнопкой «Повторить».
struct RunHistoryView: View {
    @ObservedObject var project: MakefileProject
    @State private var showAll = false

    var body: some View {
        let history = project.memory.history
        let shown = showAll ? history : Array(history.prefix(10))
        VStack(alignment: .leading, spacing: 6) {
            ForEach(shown) { entry in
                HStack(spacing: 8) {
                    outcomeIcon(entry.outcome)
                    Text(entry.request.displayCommand)
                        .font(.system(.body, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: 8)
                    Text(entry.startedAt.formatted(.relative(presentation: .named)))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text(RunStatusView.duration(from: entry.startedAt,
                                                to: entry.startedAt.addingTimeInterval(entry.duration)))
                        .font(.caption)
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 36, alignment: .trailing)
                    Button {
                        project.run(entry.request, focusInput: true)
                    } label: {
                        Label("Повторить", systemImage: "arrow.clockwise")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .help("Запустить снова: \(entry.request.displayCommand)")
                }
                .accessibilityElement(children: .combine)
            }
            HStack {
                if history.count > shown.count {
                    Button("Показать все (\(history.count))") { showAll = true }
                        .buttonStyle(.link)
                }
                Spacer()
                Button("Очистить историю") { project.clearHistory() }
                    .buttonStyle(.link)
            }
            .font(.caption)
        }
    }

    @ViewBuilder
    private func outcomeIcon(_ outcome: RunHistoryEntry.Outcome) -> some View {
        switch outcome {
        case .succeeded:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("Готово")
        case let .failed(code):
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red).help("Ошибка, код \(code)")
        case .stopped:
            Image(systemName: "stop.circle.fill").foregroundStyle(.orange).help("Остановлено")
        case let .error(message):
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).help(message)
        }
    }
}

/// Предложение разрешить make прочитать файл, чтобы увидеть цели из include-файлов.
struct TrustBanner: View {
    @ObservedObject var project: MakefileProject

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Часть целей может быть в подключённых файлах", systemImage: "questionmark.folder")
                .font(.headline)
            Text("Чтобы их показать, нужно, чтобы make прочитал Makefile. При этом выполняются команды $(shell …) и правила, пересобирающие подключаемые файлы. Разрешайте это только для Makefile, которому доверяете.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button("Доверять и загрузить") { project.trust() }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
    }
}

/// Склонение по числу: 1 цель, 2 цели, 5 целей.
enum Plural {
    static func ru(_ n: Int, _ one: String, _ few: String, _ many: String) -> String {
        let n10 = abs(n) % 10, n100 = abs(n) % 100
        if n10 == 1 && n100 != 11 { return one }
        if (2...4).contains(n10) && !(12...14).contains(n100) { return few }
        return many
    }
}

/// Разделитель между карточкой и панелью вывода: тянется мышью, высота панели сохраняется.
struct SplitHandle: View {
    @Binding var height: Double
    let total: CGFloat
    static let minConsole: CGFloat = 120
    static let minDetail: CGFloat = 140

    @State private var startHeight: Double?

    var body: some View {
        Rectangle()
            .fill(Color(nsColor: .separatorColor))
            .frame(height: 1)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 3)
            .contentShape(Rectangle())
            .onHover { inside in
                if inside { NSCursor.resizeUpDown.push() } else { NSCursor.pop() }
            }
            .gesture(
                DragGesture(minimumDistance: 1, coordinateSpace: .global)
                    .onChanged { value in
                        let start = startHeight ?? height
                        startHeight = start
                        let proposed = start - Double(value.translation.height)
                        height = min(max(proposed, Double(Self.minConsole)), Double(max(Self.minConsole, total - Self.minDetail)))
                    }
                    .onEnded { _ in startHeight = nil }
            )
            .accessibilityElement()
            .accessibilityLabel("Разделитель панели вывода")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: height += 40
                case .decrement: height = max(Double(Self.minConsole), height - 40)
                @unknown default: break
                }
            }
    }
}

private struct Stat: View {
    let value: String
    let label: String
    var monospaced = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value)
                .font(monospaced ? .system(.title2, design: .monospaced) : .title2)
                .fontWeight(.semibold)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }
}

/// Значок последнего запуска цели в списке.
struct RunBadge: View {
    @ObservedObject var session: RunSession

    var body: some View {
        switch session.state {
        case .starting, .running:
            ProgressView().controlSize(.mini)
        case .finished(0):
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.caption)
        case .finished, .failed:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red).font(.caption)
        case .stopped:
            Image(systemName: "stop.circle.fill").foregroundStyle(.orange).font(.caption)
        }
    }
}

/// Нативное поле поиска macOS (с лупой и крестиком очистки).
struct SearchField: NSViewRepresentable {
    @Binding var text: String
    var prompt: String

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        init(text: Binding<String>) { self.text = text }

        func controlTextDidChange(_ note: Notification) {
            guard let field = note.object as? NSSearchField else { return }
            text.wrappedValue = field.stringValue
        }

        /// Крестик очистки и Enter приходят как action.
        @objc func changed(_ sender: NSSearchField) {
            text.wrappedValue = sender.stringValue
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        field.placeholderString = prompt
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.changed(_:))
        field.sendsSearchStringImmediately = true
        field.controlSize = .regular
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = $text
        if field.stringValue != text { field.stringValue = text }
    }
}
