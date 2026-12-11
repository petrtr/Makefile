import AppKit
import MakeRunnerCore
import SwiftUI

/// Подробности цели: описание, зависимости, переменные, рецепт и пробный прогон.
struct TargetDetailView: View {
    @ObservedObject var project: MakefileProject
    let target: MakeTarget
    let select: (String) -> Void

    /// Переменные, которые имеет смысл задать при запуске: упомянутые в рецепте и зависимостях,
    /// затем все `?=` файла (их обычно и задумывают переопределять).
    private var parameterVariables: [MakeVariable] {
        var names = MakefileParser.referencedVariables(in: target.recipe + target.dependencies)
        for v in project.variables where v.isOverridable && !names.contains(v.name) { names.append(v.name) }
        return names.compactMap { project.variable(named: $0) }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                header
                descriptionBlock

                if !target.dependencies.isEmpty {
                    DetailSection("Сначала выполнит") {
                        dependencies
                    }
                }

                DetailSection("Параметры запуска") {
                    RunParametersView(project: project, target: target.name, candidates: parameterVariables)
                }

                if !target.targetVariables.isEmpty {
                    DetailSection("Переменные только для этой цели") {
                        CodeBlock(lines: target.targetVariables)
                    }
                }

                DetailSection("Рецепт") {
                    if target.recipe.isEmpty {
                        Text("Своих команд нет, цель только запускает зависимости.")
                            .foregroundStyle(.secondary)
                    } else {
                        CodeBlock(lines: target.recipe)
                    }
                }

                DetailSection("Что выполнится") {
                    dryRun
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    // MARK: Части

    private var header: some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(target.name)
                .font(.system(.largeTitle, design: .monospaced).weight(.semibold))
                .textSelection(.enabled)
            if target.name == project.defaultGoal { Badge("по умолчанию", color: .yellow) }
            if target.isPhony { Badge("phony", color: .blue) }
            if let file = target.sourceFile { Badge(file, color: .purple) }
            Spacer()
            Button {
                project.toggleFavorite(target.name)
            } label: {
                let favorite = project.isFavorite(target.name)
                Label(favorite ? "Убрать из избранного" : "В избранное", systemImage: favorite ? "star.fill" : "star")
                    .labelStyle(.iconOnly)
                    .foregroundStyle(favorite ? Color.yellow : Color.secondary)
            }
            .buttonStyle(.borderless)
            .help(project.isFavorite(target.name) ? "Убрать из избранного" : "Добавить в избранное: цель будет наверху списка")
            RunButton(project: project, target: target.name, session: project.latestRun(for: target.name))
            Button {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(project.shellCommand(for: target.name), forType: .string)
            } label: {
                Label("Копировать команду", systemImage: "doc.on.doc")
            }
            .help("Скопировать «\(project.shellCommand(for: target.name))»")
            .accessibilityLabel("Копировать команду")
            Button {
                project.openInEditor(file: target.sourceFile, line: target.line)
            } label: {
                Label("Открыть файл", systemImage: "square.and.pencil")
            }
            .help(target.line.map { "Открыть \(target.sourceFile ?? project.url.lastPathComponent) в редакторе на строке \($0)" }
                  ?? "Открыть \(target.sourceFile ?? project.url.lastPathComponent) в редакторе")
        }
    }

    @ViewBuilder
    private var descriptionBlock: some View {
        if let d = target.description {
            Text(d)
                .font(.title3)
                .textSelection(.enabled)
        } else {
            Text("Описания нет. Его можно добавить комментарием: `\(target.name): ## что делает цель`")
                .foregroundStyle(.secondary)
        }
        if let line = target.line {
            Text("Строка \(line) в \(target.sourceFile ?? project.url.lastPathComponent)")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    private var dependencies: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(target.dependencies, id: \.self) { dep in
                    if let known = project.target(named: dep) {
                        Button {
                            select(known.name)
                        } label: {
                            Text(dep).font(.system(.body, design: .monospaced))
                        }
                        .help(known.description ?? "Перейти к цели")
                    } else {
                        Text(dep)
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .help("Файл или цель без правила")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var dryRun: some View {
        let state = project.dryRuns[target.name] ?? .idle
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button {
                    Task { await project.dryRun(target.name) }
                } label: {
                    Label(state == .idle ? "Показать команды (make -n)" : "Обновить",
                          systemImage: "eye")
                }
                .disabled(state == .running)
                if state == .running { ProgressView().controlSize(.small) }
            }
            switch state {
            case .idle, .running:
                Text("Покажет команды вместе с зависимостями и подставленными переменными, ничего не запуская. Учтите: make всё же выполняет строки с $(MAKE) или + и вызовы $(shell ...) в Makefile.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case let .done(output, status):
                if output.isEmpty {
                    Text("make сообщает, что выполнять нечего (цель уже актуальна).")
                        .foregroundStyle(.secondary)
                } else {
                    CodeBlock(lines: output.components(separatedBy: "\n"))
                }
                if status != 0 {
                    Text("make завершился с кодом \(status)")
                        .font(.caption)
                        .foregroundStyle(.red)
                }
            case let .failed(message):
                Text(message).foregroundStyle(.red)
            }
        }
    }
}

// MARK: - Общие элементы

struct DetailSection<Content: View>: View {
    let title: String
    let content: Content

    init(_ title: String, @ViewBuilder content: () -> Content) {
        self.title = title
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
            content
        }
    }
}

struct CodeBlock: View {
    let lines: [String]

    var body: some View {
        Text(lines.joined(separator: "\n"))
            .font(.system(.body, design: .monospaced))
            .textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(10)
            .background(Color(nsColor: .textBackgroundColor))
            .clipShape(RoundedRectangle(cornerRadius: 6))
            .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.25)))
    }
}

struct VariablesTable: View {
    let variables: [MakeVariable]

    var body: some View {
        Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 6) {
            ForEach(variables) { v in
                GridRow {
                    Text(v.name)
                        .font(.system(.body, design: .monospaced).weight(.medium))
                    Text(v.op)
                        .font(.system(.body, design: .monospaced))
                        .foregroundStyle(.secondary)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(v.value.isEmpty ? "(пусто)" : v.value)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                        if let d = v.description {
                            Text(d).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
    }
}

struct Badge: View {
    let text: String
    let color: Color

    init(_ text: String, color: Color) {
        self.text = text
        self.color = color
    }

    var body: some View {
        Text(text)
            .font(.caption.weight(.medium))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(color.opacity(0.18))
            .foregroundStyle(color)
            .clipShape(Capsule())
    }
}

/// «Запустить» / «Стоп» для цели. Отдельный вид, чтобы следить за состоянием запуска.
private struct RunButton: View {
    @ObservedObject var project: MakefileProject
    let target: String
    let session: RunSession?

    var body: some View {
        if let session {
            Inner(project: project, target: target, session: session)
        } else {
            startButton
        }
    }

    private var startButton: some View {
        Button {
            project.run(target, focusInput: true)
        } label: {
            Label("Запустить", systemImage: "play.fill")
        }
        .buttonStyle(.borderedProminent)
        .help("Запустить \(project.parameters(for: target).displayCommand) (⌘↩)")
    }

    private struct Inner: View {
        let project: MakefileProject
        let target: String
        @ObservedObject var session: RunSession

        var body: some View {
            if session.state.isActive {
                Button {
                    session.stop()
                } label: {
                    Label("Стоп", systemImage: "stop.fill")
                }
                .buttonStyle(.borderedProminent)
                .tint(.red)
                .help("Остановить, как Ctrl+C")
            } else {
                Button {
                    project.run(target, focusInput: true)
                } label: {
                    Label("Запустить", systemImage: "play.fill")
                }
                .buttonStyle(.borderedProminent)
                .help("Запустить \(project.parameters(for: target).displayCommand) (⌘↩)")
            }
        }
    }
}

/// Переменные и флаги, с которыми запускается цель. Значения сохраняются сразу.
struct RunParametersView: View {
    @ObservedObject var project: MakefileProject
    let target: String
    let candidates: [MakeVariable]

    @State private var newName = ""
    @State private var newValue = ""

    private var request: RunRequest { project.parameters(for: target) }

    /// Переменные, добавленные вручную (их нет среди известных).
    private var custom: [VariableOverride] {
        let known = Set(candidates.map(\.name))
        return request.variables.filter { !known.contains($0.name) }
    }

    private func update(_ change: (inout RunRequest) -> Void) {
        var r = request
        change(&r)
        project.setParameters(r, for: target)
    }

    /// Поле известной переменной: пусто — значение из Makefile.
    private func knownBinding(_ name: String) -> Binding<String> {
        Binding(get: { request.value(for: name) ?? "" },
                set: { value in update { $0.setValue(value.isEmpty ? nil : value, for: name) } })
    }

    /// Поле добавленной вручную переменной: пустое значение тоже значение (`NAME=`).
    private func customBinding(_ name: String) -> Binding<String> {
        Binding(get: { request.value(for: name) ?? "" },
                set: { value in update { $0.setValue(value, for: name) } })
    }

    private var canAdd: Bool {
        let name = newName.trimmingCharacters(in: .whitespaces)
        return RunRequest.isValidVariableName(name) && request.value(for: name) == nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if !candidates.isEmpty || !custom.isEmpty {
                Grid(alignment: .leadingFirstTextBaseline, horizontalSpacing: 12, verticalSpacing: 8) {
                    ForEach(candidates) { v in
                        GridRow {
                            Text(v.name)
                                .font(.system(.body, design: .monospaced).weight(.medium))
                            TextField(v.value.isEmpty ? "(пусто)" : v.value, text: knownBinding(v.name))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                                .frame(minWidth: 140, maxWidth: 260)
                                .accessibilityLabel("Значение \(v.name)")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(v.description ?? "по умолчанию \(v.op) \(v.value.isEmpty ? "(пусто)" : v.value)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(2)
                                evaluation(v.name)
                            }
                        }
                    }
                    ForEach(custom, id: \.name) { o in
                        GridRow {
                            Text(o.name)
                                .font(.system(.body, design: .monospaced).weight(.medium))
                                .foregroundStyle(RunRequest.isValidVariableName(o.name) ? Color.primary : Color.red)
                            TextField("значение", text: customBinding(o.name))
                                .textFieldStyle(.roundedBorder)
                                .font(.system(.body, design: .monospaced))
                                .frame(minWidth: 140, maxWidth: 260)
                                .accessibilityLabel("Значение \(o.name)")
                            Button {
                                update { $0.setValue(nil, for: o.name) }
                            } label: {
                                Label("Убрать \(o.name)", systemImage: "minus.circle")
                                    .labelStyle(.iconOnly)
                            }
                            .buttonStyle(.borderless)
                            .help("Убрать переменную")
                        }
                    }
                }
            }

            HStack(spacing: 6) {
                TextField("ИМЯ", text: $newName)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .frame(width: 130)
                    .accessibilityLabel("Имя новой переменной")
                Text("=").foregroundStyle(.secondary)
                TextField("значение", text: $newValue)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(.body, design: .monospaced))
                    .frame(maxWidth: 220)
                    .accessibilityLabel("Значение новой переменной")
                    .onSubmit(add)
                Button("Добавить", action: add)
                    .disabled(!canAdd)
            }

            VStack(alignment: .leading, spacing: 4) {
                Toggle("Пересобрать всё, даже актуальное (-B)", isOn: Binding(
                    get: { request.alwaysMake }, set: { v in update { $0.alwaysMake = v } }))
                Toggle("Не останавливаться на первой ошибке (-k)", isOn: Binding(
                    get: { request.keepGoing }, set: { v in update { $0.keepGoing = v } }))
                Stepper(value: Binding(get: { request.jobs ?? 1 },
                                       set: { v in update { $0.jobs = v > 1 ? v : nil } }),
                        in: 1...64) {
                    Text((request.jobs ?? 1) > 1
                         ? "Параллельно: \(request.jobs ?? 1) задач (-j\(request.jobs ?? 1))"
                         : "Задачи по одной (без -j)")
                }
            }

            HStack(alignment: .firstTextBaseline) {
                Text(request.displayCommand)
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color(nsColor: .textBackgroundColor))
                    .clipShape(RoundedRectangle(cornerRadius: 5))
                Spacer()
                if request.hasOptions || !request.variables.isEmpty {
                    Button("Сбросить") { project.setParameters(request.withoutOptions, for: target) }
                        .help("Запускать без переменных и флагов")
                }
            }
            Toggle("Спрашивать подтверждение перед запуском", isOn: Binding(
                get: { project.needsConfirmation(target) },
                set: { project.setNeedsConfirmation($0, for: target) }))
                .help("Для целей вроде deploy и release включено по умолчанию")
            Text("Параметры запоминаются для этой цели и действуют при каждом её запуске, в том числе двойным щелчком в списке.")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
    }

    /// «= значение», вычисленное make; кнопка видна только для доверенных файлов.
    @ViewBuilder
    private func evaluation(_ name: String) -> some View {
        switch project.evaluated[name] {
        case .running:
            ProgressView().controlSize(.mini)
        case let .value(value):
            Text("= " + (value.isEmpty ? "(пусто)" : value))
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .lineLimit(3)
                .help("Значение, которое make подставит сейчас")
        case let .failed(message):
            Text(message).font(.caption).foregroundStyle(.red).lineLimit(2)
        case nil:
            if project.isTrusted {
                Button("Вычислить") { Task { await project.evaluate(name) } }
                    .buttonStyle(.link)
                    .font(.caption)
                    .help("Спросить у make итоговое значение (с подстановкой $(…) и include)")
            }
        }
    }

    private func add() {
        let name = newName.trimmingCharacters(in: .whitespaces)
        guard canAdd else { return }
        update { $0.setValue(newValue, for: name) }
        newName = ""
        newValue = ""
    }
}
