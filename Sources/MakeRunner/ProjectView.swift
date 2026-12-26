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
    @SceneStorage("consoleHeight") private var consoleHeight: Double =
        UserDefaults.standard.object(forKey: "consoleHeight") as? Double ?? 280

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
                        if let id = selection.flatMap(MakefileProject.commandID(fromTag:)),
                           let command = project.customCommand(id: id) {
                            CustomCommandView(project: project, command: command)
                                .id(id)
                        } else if let name = selection, name != Self.overviewTag, let target = project.target(named: name) {
                            // Своё состояние у каждой цели: набранная, но не добавленная переменная не переезжает.
                            TargetDetailView(project: project, target: target) { project.selection = $0 }
                                .id(target.name)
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
        .onChange(of: consoleHeight) { value in UserDefaults.standard.set(value, forKey: "consoleHeight") }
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
            result.append(TargetGroup(id: "favorites", title: L("Избранное"), targets: favorites))
        }
        let rest = filtered.filter { !project.isFavorite($0.name) }
        let local = rest.filter { !$0.fromInclude }
        let included = rest.filter { $0.fromInclude }

        if local.contains(where: { $0.section != nil }) {
            var order: [String] = []
            var bySection: [String: [MakeTarget]] = [:]
            for t in local {
                let key = t.section ?? L("Прочее")
                if bySection[key] == nil { order.append(key) }
                bySection[key, default: []].append(t)
            }
            result += order.map { TargetGroup(id: "section:" + $0, title: $0, targets: bySection[$0] ?? []) }
        } else {
            let documented = local.filter { $0.description != nil }
            let undocumented = local.filter { $0.description == nil }
            if !documented.isEmpty {
                result.append(TargetGroup(id: "documented", title: L("Команды"), targets: documented))
            }
            if !undocumented.isEmpty {
                result.append(TargetGroup(id: "undocumented",
                                          title: documented.isEmpty ? L("Цели") : L("Без описания"),
                                          targets: undocumented))
            }
        }
        if !included.isEmpty {
            result.append(TargetGroup(id: "included", title: L("Из подключённых файлов"), targets: included))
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
            SearchField(text: $project.search, prompt: L("Поиск цели"))
            if let error = project.databaseError {
                // Список целей неполный: make -p не смог прочитать файл. Подробности — в «Обзоре».
                Button {
                    project.selection = Self.overviewTag
                } label: {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help(L("Список целей может быть неполным: make -p не смог прочитать файл.\n%@", error))
                .accessibilityLabel(L("Список целей может быть неполным"))
            }
            Button {
                project.addCustomCommand()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color.secondary)
                    .frame(width: 22, height: 22)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(L("Добавить свою команду: например, make check с отбором строк вывода через grep и tail"))
            .accessibilityLabel(L("Добавить свою команду"))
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
            .help(L("Обзор Makefile: число целей, переменные, подключённые файлы"))
            .accessibilityLabel(L("Обзор Makefile"))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }

    private var targetList: some View {
        List(selection: $project.selection) {
            if !filteredCommands.isEmpty {
                Section(L("Свои команды")) {
                    ForEach(filteredCommands) { command in
                        CustomCommandRow(command: command, run: project.latestRun(forCommand: command),
                                         isEdited: project.draft(for: MakefileProject.commandTag(command.id)) != nil)
                            .tag(MakefileProject.commandTag(command.id))
                    }
                }
            }
            ForEach(groups) { group in
                Section(group.title) {
                    ForEach(group.targets) { row($0) }
                }
            }
        }
        // Двойной клик или Enter по цели — запуск; правый клик — меню.
        .contextMenu(forSelectionType: String.self) { names in
            if let id = names.first.flatMap(MakefileProject.commandID(fromTag:)),
               let command = project.editedCommand(id: id) {
                Button(L("Запустить «%@»", command.title)) { project.runCustomCommand(id: id) }
                    .disabled(!command.isRunnable)
                if let run = project.latestRun(forCommand: command), run.state.isActive {
                    Button(L("Остановить")) { run.stop() }
                }
                Divider()
                Button(L("Скопировать команду")) {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(project.shellCommand(for: project.memory.request(for: command)), forType: .string)
                }
                Button(L("Открыть в Терминале")) { project.openInTerminal() }
                Divider()
                Button(L("Удалить команду")) { project.deleteCustomCommand(id: id) }
            } else if let name = names.first, name != Self.overviewTag {
                Button(L("Запустить %@", name)) { project.runTarget(name) }
                if let run = project.latestRun(for: name), run.state.isActive {
                    Button(L("Остановить")) { run.stop() }
                }
                Button(project.isFavorite(name) ? L("Убрать из избранного") : L("Добавить в избранное")) {
                    project.toggleFavorite(name)
                }
                Divider()
                Button(L("Скопировать команду")) {
                    let pb = NSPasteboard.general
                    pb.clearContents()
                    pb.setString(project.shellCommand(for: name), forType: .string)
                }
                Button(L("Создать свою команду на основе цели")) {
                    project.addCustomCommand(basedOn: name)
                }
                Divider()
                Button(L("Открыть в Терминале")) { project.openInTerminal() }
            } else if names.isEmpty {
                Button(L("Добавить свою команду")) { project.addCustomCommand() }
                Button(L("Открыть в Терминале")) { project.openInTerminal() }
            }
        } primaryAction: { names in
            // Двойной клик запускает сразу. Enter легко нажать случайно — спрашиваем.
            let viaKeyboard = NSApp.currentEvent?.type == .keyDown
            names.compactMap(MakefileProject.commandID(fromTag:)).forEach { project.runCustomCommand(id: $0) }
            names.filter { $0 != Self.overviewTag && MakefileProject.commandID(fromTag: $0) == nil }.sorted()
                .forEach { project.runTarget($0, askFirst: viaKeyboard) }
        }
        .overlay {
            if project.isLoading && project.targets.isEmpty {
                ProgressView()
            } else if let error = project.loadError, project.targets.isEmpty {
                Text(error).foregroundStyle(.red).padding()
            } else if project.targets.isEmpty && project.customCommands.isEmpty {
                Text(L("Цели не найдены")).foregroundStyle(.secondary)
            }
        }
    }

    /// Свои команды, подходящие под поиск (по названию или тексту команды).
    private var filteredCommands: [CustomCommand] {
        guard !search.isEmpty else { return project.customCommands }
        return project.customCommands.filter {
            $0.title.localizedCaseInsensitiveContains(search) || $0.command.localizedCaseInsensitiveContains(search)
        }
    }

    private func row(_ target: MakeTarget) -> some View {
        TargetRow(target: target, isDefault: target.name == project.defaultGoal,
                  isFavorite: project.isFavorite(target.name),
                  parameters: project.parameters(for: target.name),
                  run: project.latestRun(for: target.name),
                  isEdited: project.draft(for: target.name) != nil)
            .tag(target.name)
    }
}

/// Строка своей команды в списке: название и сама команда.
struct CustomCommandRow: View {
    let command: CustomCommand
    var run: RunSession?
    var isEdited = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Image(systemName: "terminal")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                Text(command.title)
                    .font(.body.weight(.medium))
                    .lineLimit(1)
                if isEdited { EditedMark() }
                Spacer(minLength: 0)
                if let run { RunBadge(session: run) }
            }
            if !command.name.trimmingCharacters(in: .whitespaces).isEmpty {
                Text(command.command)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
        }
        .padding(.vertical, 2)
    }
}

/// Пометка в списке: команда изменена и не сохранена.
struct EditedMark: View {
    var body: some View {
        Image(systemName: "pencil.circle.fill")
            .font(.caption2)
            .foregroundStyle(.orange)
            .help(L("Команда изменена и не сохранена"))
            .accessibilityLabel(L("Изменена"))
    }
}

struct TargetRow: View {
    let target: MakeTarget
    let isDefault: Bool
    var isFavorite = false
    var parameters: RunRequest?
    var run: RunSession?
    var isEdited = false

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(target.name)
                    .font(.system(.body, design: .monospaced).weight(.medium))
                    .foregroundStyle(target.unknownToMake ? Color.secondary : Color.primary)
                if target.unknownToMake {
                    Image(systemName: "nosign")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help(L("make сейчас не знает эту цель: её правило в ветке условия, которая не выполняется"))
                        .accessibilityLabel(L("Неактивна"))
                }
                if isDefault {
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(.yellow)
                        .help(L("Цель по умолчанию: выполняется при запуске make без аргументов"))
                }
                if isFavorite {
                    Image(systemName: "star.fill")
                        .font(.caption2)
                        .foregroundStyle(.yellow.opacity(0.7))
                        .accessibilityLabel(L("В избранном"))
                }
                if isEdited { EditedMark() }
                if let parameters, parameters.hasOptions {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .help(L("Запускается с параметрами: %@", parameters.displayCommand))
                        .accessibilityLabel(L("С параметрами"))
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
                         label: Plural.word(project.targets.count, L("цель|цели|целей")))
                    Stat(value: "\(project.targets.filter { $0.description != nil }.count)", label: L("с описанием"))
                    Stat(value: "\(project.variables.count)",
                         label: Plural.word(project.variables.count, L("переменная|переменные|переменных")))
                    if let goal = project.defaultGoal {
                        Stat(value: goal, label: L("по умолчанию"), monospaced: true)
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
                        Text(L("make -p не смог прочитать файл, показаны только цели из текста Makefile.\n%@", error))
                            .textSelection(.enabled)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                    }
                    .font(.callout)
                }

                if !project.variables.isEmpty {
                    DetailSection(L("Переменные")) {
                        VariablesTable(variables: project.variables)
                    }
                }

                if !project.includes.isEmpty {
                    DetailSection(L("Подключённые файлы")) {
                        CodeBlock(lines: project.includes)
                        if project.usedMakeDatabase {
                            Text(L("Цели из этих файлов получены через make -p. При этом make читает Makefile, выполняет команды $(shell ...) и может пересобрать подключаемые файлы."))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }

                if !project.memory.history.isEmpty {
                    DetailSection(L("Последние запуски")) {
                        RunHistoryView(project: project)
                    }
                }

                Text(L("Выберите цель слева, чтобы увидеть, что она делает."))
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
                let request = entry.request.isShell ? project.resolveRun(entry.request) : project.memory.repeatRequest(for: entry)
                HStack(spacing: 8) {
                    outcomeIcon(entry.outcome)
                    Text(project.memory.historyTitle(for: entry))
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
                        if let request { project.run(request, focusInput: true) }
                    } label: {
                        Label(L("Повторить"), systemImage: "arrow.clockwise")
                            .labelStyle(.iconOnly)
                    }
                    .buttonStyle(.borderless)
                    .disabled(request == nil)
                    .help(request == nil ? L("Исходная команда изменена или удалена") : L("Запустить снова: %@", entry.displayCommand))
                }
                .accessibilityElement(children: .combine)
            }
            HStack {
                if history.count > shown.count {
                    Button(L("Показать все (%@)", history.count)) { showAll = true }
                        .buttonStyle(.link)
                }
                Spacer()
                Button(L("Очистить историю")) { project.clearHistory() }
                    .buttonStyle(.link)
            }
            .font(.caption)
        }
    }

    @ViewBuilder
    private func outcomeIcon(_ outcome: RunHistoryEntry.Outcome) -> some View {
        switch outcome {
        case .succeeded:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help(L("Готово"))
        case let .failed(code):
            Image(systemName: "xmark.circle.fill").foregroundStyle(.red).help(L("Ошибка, код %@", code))
        case .stopped:
            Image(systemName: "stop.circle.fill").foregroundStyle(.orange).help(L("Остановлено"))
        case let .error(message):
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.red).help(message)
        }
    }
}

/// Разрешение на чтение вычисляемых целей и подключённых файлов.
struct TrustBanner: View {
    @ObservedObject var project: MakefileProject

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label(project.includes.isEmpty ? L("Имена целей могут вычисляться при чтении Makefile")
                                           : L("Часть целей может быть в подключённых файлах"),
                  systemImage: "questionmark.folder")
                .font(.headline)
            Text(L("Чтобы их показать, нужно, чтобы make прочитал Makefile. При этом выполняются команды $(shell …) и правила, пересобирающие подключаемые файлы. Разрешайте это только для Makefile, которому доверяете. Доверие запоминается для этого пути: если файл потом изменится (git pull, другая ветка), make прочитает уже новую версию. Отозвать доверие можно в настройках."))
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Button(L("Доверять и загрузить")) { project.trust() }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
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
            .accessibilityLabel(L("Разделитель панели вывода"))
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
