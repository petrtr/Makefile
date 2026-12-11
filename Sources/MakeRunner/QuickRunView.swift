import MakeRunnerCore
import SwiftUI

/// Быстрый запуск (⌘K): набрать часть имени цели и нажать Enter.
/// Несколько имён через пробел запускают цели вместе: `clean build`.
struct QuickRunView: View {
    @ObservedObject var project: MakefileProject
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    @FocusState private var focused: Bool

    private struct Item: Identifiable {
        let id: String
        let request: RunRequest
        let title: String
        let subtitle: String?
    }

    private var items: [Item] {
        let names = project.targets.map(\.name)
        var result: [Item] = []
        // Несколько точных имён — запуск вместе.
        let words = query.split(separator: " ").map(String.init)
        if words.count > 1, words.allSatisfy({ names.contains($0) }) {
            let request = RunRequest(targets: words)
            result.append(Item(id: "multi:" + words.joined(separator: " "), request: request,
                               title: request.displayCommand, subtitle: L("Запустить цели по очереди")))
        }
        // Избранное выше остального при пустом запросе.
        let ordered = query.isEmpty
            ? project.memory.favorites.filter(names.contains) + names.filter { !project.isFavorite($0) }
            : FuzzyMatcher.filter(query, names)
        for name in ordered.prefix(30) {
            let request = project.parameters(for: name)
            result.append(Item(id: name, request: request, title: name,
                               subtitle: project.target(named: name)?.description))
        }
        return result
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                Image(systemName: "play.circle")
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                TextField(L("Цель для запуска (несколько — через пробел)"), text: $query)
                    .textFieldStyle(.plain)
                    .font(.title3)
                    .focused($focused)
                    .onSubmit { if let first = items.first { run(first) } }
                    .accessibilityLabel(L("Цель для запуска"))
            }
            .padding(12)
            Divider()
            if items.isEmpty {
                Text(L("Нет подходящих целей"))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 80)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                            Button { run(item) } label: { row(item, highlighted: index == 0) }
                                .buttonStyle(.plain)
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 320)
            }
            Divider()
            HStack {
                Text(L("Enter — запустить первую, щелчок — любую. Параметры целей учитываются."))
                Spacer()
                Button(L("Отмена")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(10)
        }
        .frame(width: 520)
        .onAppear { focused = true }
    }

    private func row(_ item: Item, highlighted: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 6) {
                Text(item.title)
                    .font(.system(.body, design: .monospaced).weight(.medium))
                if item.request.hasOptions {
                    Text(item.request.displayCommand)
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

    private func run(_ item: Item) {
        dismiss()
        // Окно закрывается до вопроса о подтверждении, иначе тот окажется под ним.
        DispatchQueue.main.async {
            project.selection = item.request.primaryTarget
            project.run(item.request, focusInput: true)
        }
    }
}
