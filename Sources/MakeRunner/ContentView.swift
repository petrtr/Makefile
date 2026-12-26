import AppKit
import MakeRunnerCore
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject private var store: AppStore
    @Environment(\.openWindow) private var openWindow
    @State private var isDropTargeted = false
    let windowID: UUID

    var body: some View {
        let window = store.window(windowID)
        Group {
            if let project = window.selectedProject {
                ProjectView(project: project)
                    .id(project.id)
            } else {
                WelcomeView(windowID: windowID)
            }
        }
        .background(WindowEvents(id: windowID, store: store))
        .onAppear {
            guard store.presentWindow == nil else { return }
            store.presentWindow = { [openWindow] id in openWindow(value: id) }
            DispatchQueue.main.async { store.restoreWindows() }
        }
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                if window.projects.count > 1 {
                    Picker("Makefile", selection: Binding(
                        get: { store.window(windowID).selectedProjectID },
                        set: { store.select($0, in: windowID) }
                    )) {
                        ForEach(window.projects) { p in
                            Text(p.displayName).tag(Optional(p.id))
                        }
                    }
                    .help(L("Переключить Makefile"))
                }
                OpenMakefileMenu(recent: store.recent,
                                 openPanel: { store.showOpenPanel(in: windowID) },
                                 openRecent: { store.openInNewWindow($0) })
                if let p = window.selectedProject {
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
                    .help(window.projects.count > 1 ? L("Закрыть этот Makefile (⌘W)") : L("Закрыть этот Makefile"))
                }
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in store.open(url, in: windowID) }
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

/// Порядок недавних файлов может измениться из другого окна.
struct RecentFileSelection {
    private var url: URL?
    private(set) var scrollRequest = 0

    func selected(in files: [URL]) -> URL? {
        if let url, files.contains(url) { return url }
        return files.first
    }

    mutating func select(_ url: URL) {
        self.url = url
        // На границе списка стрелка возвращает строку в поле зрения даже после ручной прокрутки.
        scrollRequest &+= 1
    }

    mutating func move(by offset: Int, in files: [URL]) {
        guard !files.isEmpty else { url = nil; return }
        let current = url.flatMap { files.firstIndex(of: $0) } ?? 0
        select(files[min(max(0, current + offset), files.count - 1)])
    }
}

struct WelcomeView: View {
    @EnvironmentObject private var store: AppStore
    @State private var selection = RecentFileSelection()
    @State private var keyMonitor: Any?
    let windowID: UUID

    private var selectedFile: URL? { selection.selected(in: store.recent) }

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
            Button(L("Открыть Makefile…")) { store.showOpenPanel(in: windowID) }
                .controlSize(.large)

            if !store.recent.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .firstTextBaseline) {
                        Text(L("Недавние")).font(.headline)
                        Spacer()
                        Text(L("↑ ↓ — выбрать, Enter — открыть"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, 12)
                    ViewThatFits(in: .vertical) {
                        recentFiles
                        ScrollViewReader { proxy in
                            ScrollView { recentFiles.padding(.trailing, 12) }
                                .onAppear { if let selectedFile { proxy.scrollTo(selectedFile) } }
                                .onChange(of: selection.scrollRequest) { _ in
                                    if let selectedFile { proxy.scrollTo(selectedFile) }
                                }
                        }
                    }
                }
                .frame(maxWidth: 520, alignment: .leading)
                .onAppear {
                    selection.move(by: 0, in: store.recent)
                    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown, handler: handleKey)
                }
                .onChange(of: store.recent) { files in selection.move(by: 0, in: files) }
                .onDisappear {
                    if let keyMonitor { NSEvent.removeMonitor(keyMonitor) }
                    keyMonitor = nil
                }
            }
        }
        .padding(40)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func handleKey(_ event: NSEvent) -> NSEvent? {
        guard let window = event.window, window === WindowEvents.Observer.window(for: windowID),
              window.isKeyWindow, window.attachedSheet == nil,
              event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
              let selectedFile else { return event }
        switch event.keyCode {
        case 125: selection.move(by: 1, in: store.recent)   // ↓
        case 126: selection.move(by: -1, in: store.recent)  // ↑
        case 36, 76:  // Return и Enter на цифровой клавиатуре
            if !event.isARepeat { store.open(selectedFile, in: windowID) }
        default: return event
        }
        return nil
    }

    private var recentFiles: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(store.recent, id: \.self) { url in
                let selected = url == selectedFile
                Button {
                    selection.select(url)
                    store.open(url, in: windowID)
                } label: {
                    HStack {
                        Image(systemName: "doc.text")
                            .foregroundStyle(Color.accentColor)
                        // Папка и имя файла, как в заголовке окна: два Makefile из одной папки различимы.
                        Text("\(url.deletingLastPathComponent().lastPathComponent)/\(url.lastPathComponent)")
                            .fontWeight(.medium)
                        Text(url.deletingLastPathComponent().path)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(RoundedRectangle(cornerRadius: 6)
                        .fill(selected ? Color.accentColor.opacity(0.2) : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(selected ? .isSelected : [])
                .id(url)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
