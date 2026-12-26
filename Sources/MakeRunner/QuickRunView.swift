import AppKit
import MakeRunnerCore
import SwiftUI

/// Быстрый запуск (⌘K): набрать часть имени цели и нажать Enter.
/// Несколько имён через пробел запускают цели вместе: `clean build`.
struct QuickRunView: View {
    @ObservedObject var project: MakefileProject
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var focused: Bool
    /// Выбранная строка: ↑ и ↓ двигают её, Enter запускает.
    @State private var selected = 0
    /// Перехват ↑ и ↓: в поле ввода они иначе двигали бы курсор.
    @State private var keyMonitor: Any?

    struct Item: Identifiable {
        let id: String
        let request: RunRequest
        let title: String
        let subtitle: String?
        /// Своя команда (а не цель make).
        var commandID: UUID?
    }

    private var items: [Item] { Self.items(for: query, in: project) }

    @MainActor
    static func items(for query: String, in project: MakefileProject) -> [Item] {
        let names = project.targets.map(\.name)
        let words = query.split(separator: " ").map(String.init)
        // Несколько имён: первые уже набраны полностью, последнее подбирается по мере ввода.
        if words.count > 1 {
            let leading = Array(words.dropLast())
            guard leading.allSatisfy(names.contains) else { return [] }
            let last = words[words.count - 1]
            let candidates = names.contains(last) ? [last] + FuzzyMatcher.filter(last, names).filter { $0 != last }
                                                  : FuzzyMatcher.filter(last, names)
            return candidates.prefix(30).map { name in
                let request = RunRequest(targets: leading + [name])
                return Item(id: "multi:" + request.targets.joined(separator: " "), request: request,
                            title: request.displayCommand, subtitle: L("Запустить цели по очереди, без параметров"))
            }
        }
        // Избранное выше остального при пустом запросе.
        let ordered = words.isEmpty
            ? project.memory.favorites.filter(names.contains) + names.filter { !project.isFavorite($0) }
            : FuzzyMatcher.filter(words[0], names)
        // Точное имя цели важнее совпадения по фрагменту своей команды.
        let commands = project.customCommands.filter { $0.isRunnable && $0.matches(words.first ?? "") }.map {
            Item(id: "cmd:" + $0.id.uuidString, request: project.memory.request(for: $0), title: $0.title, subtitle: $0.command,
                 commandID: $0.id)
        }
        func targetItem(_ name: String) -> Item {
            Item(id: name, request: project.parameters(for: name), title: name,
                 subtitle: project.target(named: name)?.description)
        }
        if let exact = words.first, names.contains(exact) {
            return [targetItem(exact)] + commands + ordered.filter { $0 != exact }.prefix(29).map(targetItem)
        }
        return commands + ordered.prefix(30).map(targetItem)
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "play.circle")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(L("Цель или своя команда (несколько целей — через пробел)"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit {
                        let list = items
                        if list.indices.contains(selected) { run(list[selected]) } else if let first = list.first { run(first) }
                    }
                    .onChange(of: query) { _ in selected = 0 }
                    .accessibilityLabel(L("Цель для запуска"))
            }
            .padding(12)
            Divider()
            if items.isEmpty {
                Text(L("Нет подходящих целей"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                                Button { run(item) } label: { row(item, highlighted: index == selected) }
                                    .buttonStyle(.plain)
                                    .id(index)
                            }
                        }
                        .padding(6)
                    }
                    .frame(maxHeight: 320)
                    .onChange(of: selected) { index in proxy.scrollTo(index) }
                }
            }
            Divider()
            HStack {
                Text(L("↑ ↓ — выбрать, Enter — запустить, щелчок — любую. У одной цели учитываются её параметры."))
                Spacer()
                Button(L("Отмена")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(10)
        }
        .frame(width: 520)
        .onAppear {
            focused = true
            keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
                // Монитор общий для приложения. Стрелки в соседнем окне должны дойти до него.
                guard event.window?.sheetParent != nil, AppStore.shared.selectedProject === project else { return event }
                switch event.keyCode {
                case 125: moveSelection(1); return nil      // ↓
                case 126: moveSelection(-1); return nil     // ↑
                default: return event
                }
            }
        }
        .onDisappear {
            if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
            keyMonitor = nil
        }
    }

    private func row(_ item: Item, highlighted: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(item.title)
                    .font(.system(.body, design: .monospaced).weight(.medium))
                if item.request.hasOptions {
                    Text(item.request.redactingSecrets.displayCommand)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            if let subtitle = item.subtitle {
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 6).fill(highlighted ? Color.accentColor.opacity(0.18) : .clear))
        .contentShape(Rectangle())
    }

    private func moveSelection(_ delta: Int) {
        let count = items.count
        guard count > 0 else { return }
        selected = min(max(selected + delta, 0), count - 1)
    }

    private func run(_ item: Item) {
        dismiss()
        // Окно закрывается до вопроса о подтверждении, иначе тот окажется под ним.
        DispatchQueue.main.async {
            project.selection = item.commandID.map(MakefileProject.commandTag) ?? item.request.primaryTarget
            project.run(item.request, focusInput: true)
        }
    }
}
