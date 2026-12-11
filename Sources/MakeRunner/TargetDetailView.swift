import AppKit
import MakeRunnerCore
import SwiftUI

/// Подробности цели: описание, зависимости, переменные, рецепт и пробный прогон.
struct TargetDetailView: View {
    @ObservedObject var project: MakefileProject
    let target: MakeTarget
    let select: (String) -> Void

    private var usedVariables: [MakeVariable] {
        MakefileParser.referencedVariables(in: target.recipe + target.dependencies)
            .compactMap { project.variable(named: $0) }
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

                if !usedVariables.isEmpty {
                    DetailSection("Переменные") {
                        VariablesTable(variables: usedVariables)
                    }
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
            RunButton(project: project, target: target.name, session: project.latestRun(for: target.name))
            Button {
                let pb = NSPasteboard.general
                pb.clearContents()
                pb.setString(project.shellCommand(for: target.name), forType: .string)
            } label: {
                Label("Копировать команду", systemImage: "doc.on.doc")
            }
            .help("Скопировать «\(project.shellCommand(for: target.name))»")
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
        .keyboardShortcut(.return, modifiers: .command)
        .help("Запустить make \(target) (⌘↩)")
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
                .keyboardShortcut(.return, modifiers: .command)
                .help("Запустить make \(target) (⌘↩)")
            }
        }
    }
}
