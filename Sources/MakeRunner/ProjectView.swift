import AppKit
import MakeRunnerCore
import SwiftUI

/// Окно одного Makefile: список целей слева, подробности справа.
struct ProjectView: View {
    @ObservedObject var project: MakefileProject
    /// Особый пункт списка «Обзор»: сводка по файлу. Имя не может совпасть с целью make.
    static let overviewTag = MakefileProject.overviewTag

    private var selection: String? { project.selection }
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
            VSplitView {
                Group {
                    if let name = selection, name != Self.overviewTag, let target = project.target(named: name) {
                        TargetDetailView(project: project, target: target) { project.selection = $0 }
                    } else {
                        ProjectOverview(project: project)
                    }
                }
                .frame(minHeight: 160)

                if let run = project.activeRun {
                    RunConsoleView(project: project, session: run)
                        .frame(minHeight: 140, idealHeight: 280)
                }
            }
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
        let local = filtered.filter { !$0.fromInclude }
        let included = filtered.filter { $0.fromInclude }
        var result: [TargetGroup] = []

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
                Divider()
                Button("Скопировать команду") {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(project.shellCommand(for: name), forType: .string)
                }
            }
        } primaryAction: { names in
            let targets = names.filter { $0 != Self.overviewTag }.sorted()
            guard !targets.isEmpty else { return }
            // Двойной клик запускает сразу. Enter легко нажать случайно — спрашиваем.
            if NSApp.currentEvent?.type == .keyDown {
                let alert = NSAlert()
                alert.messageText = "Запустить make \(targets.joined(separator: " "))?"
                alert.informativeText = "Enter в списке целей запускает выбранную цель."
                alert.addButton(withTitle: "Запустить")
                alert.addButton(withTitle: "Отмена")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            targets.forEach { project.run($0, focusInput: true) }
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
                  run: project.latestRun(for: target.name))
            .tag(target.name)
    }
}

struct TargetRow: View {
    let target: MakeTarget
    let isDefault: Bool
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

                Text("Выберите цель слева, чтобы увидеть, что она делает.")
                    .foregroundStyle(.secondary)
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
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
