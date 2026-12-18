import AppKit
import MakeRunnerCore
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject private var store: AppStore
    @State private var isDropTargeted = false

    var body: some View {
        Group {
            if let project = store.selectedProject {
                ProjectView(project: project)
                    .id(project.id)
            } else {
                WelcomeView()
            }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if store.projects.count > 1 {
                    Picker("Makefile", selection: $store.selectedProjectID) {
                        ForEach(store.projects) { p in
                            Text(p.displayName).tag(Optional(p.id))
                        }
                    }
                    .help(L("Переключить Makefile"))
                }
                Button { store.showOpenPanel() } label: {
                    Label(L("Открыть"), systemImage: "folder")
                }
                .help(L("Открыть Makefile (⌘O)"))
                if let p = store.selectedProject {
                    Button { p.openInTerminal() } label: {
                        Label(L("Терминал"), systemImage: "terminal")
                    }
                    .help(L("Открыть Терминал в папке Makefile (⌥⌘T)"))
                    Button { Task { await p.reload() } } label: {
                        Label(L("Перечитать"), systemImage: "arrow.clockwise")
                    }
                    .help(L("Перечитать Makefile (⌘R)"))
                    Button { store.close(p) } label: {
                        Label(L("Закрыть"), systemImage: "xmark")
                    }
                    .help(store.projects.count > 1 ? L("Закрыть этот Makefile (⌘W)") : L("Закрыть этот Makefile"))
                }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in AppStore.shared.open(url) }
                }
            }
            return true
        }
        .overlay {
            if isDropTargeted {
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder(Color.accentColor, lineWidth: 3)
                    .padding(4)
                    .allowsHitTesting(false)
            }
        }
    }
}

// MARK: - Стартовый экран

struct WelcomeView: View {
    @EnvironmentObject private var store: AppStore

    var body: some View {
        VStack(spacing: 18) {
            Image(systemName: "hammer")
                .font(.system(size: 48))
                .foregroundStyle(.secondary)
            Text("MakeRunner")
                .font(.largeTitle.weight(.semibold))
            Text(L("Перетащите сюда Makefile или папку проекта"))
                .foregroundStyle(.secondary)
            // ⌘O задан в меню «Файл»: второй такой же шорткат здесь конфликтовал бы.
            Button(L("Открыть Makefile…")) { store.showOpenPanel() }
                .controlSize(.large)

            if !store.recent.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text(L("Недавние"))
                        .font(.headline)
                        .padding(.top, 12)
                    ForEach(store.recent, id: \.self) { url in
                        Button {
                            store.open(url)
                        } label: {
                            HStack {
                                Image(systemName: "doc.text")
                                // Папка и имя файла, как в заголовке окна: два Makefile из одной папки различимы.
                                Text("\(url.deletingLastPathComponent().lastPathComponent)/\(url.lastPathComponent)")
                                    .fontWeight(.medium)
                                Text(url.deletingLastPathComponent().path)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                        }
                        .buttonStyle(.link)
                    }
                }
                .frame(maxWidth: 520, alignment: .leading)
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
