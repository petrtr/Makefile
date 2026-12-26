import AppKit
import Foundation
import MakeRunnerCore
import UniformTypeIdentifiers

/// Файлы в переключателе одного окна. Один проект принадлежит только одному окну.
@MainActor
struct ProjectWindow {
    var projects: [MakefileProject] = []
    var selectedProjectID: URL?

    var selectedProject: MakefileProject? {
        projects.first { $0.id == selectedProjectID }
    }
}

/// Окна с открытыми Makefile, общие списки недавних и доверенных файлов.
@MainActor
final class AppStore: ObservableObject {
    static let shared = AppStore()

    @Published private(set) var activeWindowID = UUID()
    @Published private var windows: [UUID: ProjectWindow] = [:]
    @Published private(set) var recent: [URL] = []

    var projects: [MakefileProject] { windows.values.flatMap(\.projects) }
    var activeWindow: ProjectWindow { window(activeWindowID) }
    var selectedProject: MakefileProject? { activeWindow.selectedProject }

    func window(_ id: UUID) -> ProjectWindow {
        windows[id] ?? ProjectWindow()
    }

    func activateWindow(_ id: UUID) {
        // Система может восстановить и пустое окно, для которого нет сохранённого Makefile.
        if windows[id] == nil { windows[id] = ProjectWindow() }
        let closed = lastClosedWindowID
        lastClosedWindowID = nil
        guard activeWindowID != id else { return }
        activeWindowID = id
        if let closed, closed != id {
            closeWindow(closed)
        } else {
            saveOpenProjects()
        }
    }

    func select(_ projectID: URL?, in id: UUID) {
        guard let projectID, windows[id]?.projects.contains(where: { $0.id == projectID }) == true else { return }
        windows[id]?.selectedProjectID = projectID
        saveOpenProjects()
    }

    private let recentKey = "recentMakefiles"
    private static let trustedKey = "trustedMakefiles"
    /// Makefile, которым пользователь доверился: make может читать их сам (`make -p`, «Вычислить», `make -n`).
    @Published private(set) var trustedPaths: [String] = []
    /// Порядок, в котором их ищет GNU make.
    private static let makefileNames = ["GNUmakefile", "makefile", "Makefile"]

    private let openKey = "openMakefiles"
    private let selectedKey = "selectedMakefile"
    private let windowsKey = "makefileWindows"
    private let selectionsKey = "windowSelections"

    /// Изолированная сессия не открывает файлы из настроек и не сохраняет изменения.
    let defaults: UserDefaults?

    convenience init(restoreSession: Bool = true) {
        self.init(defaults: restoreSession ? .standard : nil)
    }

    init(defaults: UserDefaults?) {
        self.defaults = defaults
        guard let defaults else { return }
        if defaults === UserDefaults.standard { RunSession.activityChanged = { RunNotifier.updateDockBadge() } }
        trustedPaths = defaults.stringArray(forKey: Self.trustedKey) ?? []
        for path in defaults.stringArray(forKey: recentKey) ?? [] {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            if !recent.contains(url), FileManager.default.fileExists(atPath: url.path) { recent.append(url) }
        }
        restoreOpenProjects(from: defaults)
    }

    /// Открытые при прошлом выходе файлы на диске, который сейчас не подключён: сохраняются в списке,
    /// чтобы открыться, когда диск снова будет на месте.
    private var unavailableOpenPaths: [String] = []

    /// Открывает файлы, которые были открыты при прошлом выходе. Пропавшие пропускает, но файлы
    /// с отключённого диска (/Volumes/…) оставляет в списке.
    private func restoreOpenProjects(from defaults: UserDefaults) {
        let paths = defaults.stringArray(forKey: openKey) ?? []
        let groups = defaults.dictionary(forKey: windowsKey) as? [String: String] ?? [:]
        let selected = defaults.string(forKey: selectedKey)
        let selections = defaults.stringArray(forKey: selectionsKey) ?? []
        let fallbackID = activeWindowID
        unavailableOpenPaths = paths.filter { !FileManager.default.fileExists(atPath: $0) && Self.isOnUnmountedVolume($0) }
        for path in paths where FileManager.default.fileExists(atPath: path) {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            guard !projects.contains(where: { $0.url == url }) else { continue }
            let id = groups[path].flatMap(UUID.init(uuidString:)) ?? fallbackID
            let project = MakefileProject(url: url, store: self)
            windows[id, default: ProjectWindow()].projects.append(project)
            if path == selected { activeWindowID = id }
            if path == selected || selections.contains(path) { windows[id]?.selectedProjectID = project.id }
            Task { await project.reload() }
        }
        for id in windows.keys where windows[id]?.selectedProjectID == nil {
            let last = windows[id]?.projects.last?.id
            windows[id]?.selectedProjectID = last
        }
        if windows[activeWindowID] == nil, let id = windows.keys.first { activeWindowID = id }
        if windows.count > 1 { initialWindowID = activeWindowID }
    }

    /// Путь на внешнем диске, который сейчас не подключён.
    private static func isOnUnmountedVolume(_ path: String) -> Bool {
        let parts = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        guard parts.count > 2, parts[1] == "Volumes" else { return false }
        return !FileManager.default.fileExists(atPath: "/Volumes/" + parts[2])
    }

    /// Запоминает открытые файлы и выбранный, чтобы открыть их при следующем запуске.
    private func saveOpenProjects() {
        guard let defaults else { return }
        var groups: [String: String] = [:]
        for (id, window) in windows {
            for project in window.projects { groups[project.url.path] = id.uuidString }
        }
        var selections = windows.values.compactMap { $0.selectedProjectID?.path }
        let open = projects.map(\.url.path)
        // Пока диск отключён, сохраняем и путь, и его принадлежность к окну.
        if !unavailableOpenPaths.isEmpty {
            let previous = defaults.dictionary(forKey: windowsKey) as? [String: String] ?? [:]
            let selected = defaults.stringArray(forKey: selectionsKey) ?? []
            for path in unavailableOpenPaths {
                groups[path] = previous[path]
                if selected.contains(path) { selections.append(path) }
            }
        }
        // Пустой стартовый экран не должен сбрасывать выбор последнего окна с проектом.
        let previous = defaults.string(forKey: selectedKey).flatMap { selections.contains($0) ? $0 : nil }
        defaults.set(open + unavailableOpenPaths, forKey: openKey)
        defaults.set(selectedProject?.url.path ?? previous ?? selections.first, forKey: selectedKey)
        defaults.set(groups, forKey: windowsKey)
        defaults.set(selections, forKey: selectionsKey)
    }

    // MARK: - Доверие

    func isTrusted(_ url: URL) -> Bool {
        trustedPaths.contains(url.path)
    }

    func trust(_ url: URL) {
        guard !trustedPaths.contains(url.path) else { return }
        trustedPaths.append(url.path)
        defaults?.set(trustedPaths, forKey: Self.trustedKey)
    }

    /// Отзывает доверие к одному файлу; если он открыт, make для него больше не запускается.
    func untrust(_ path: String) {
        trustedPaths.removeAll { $0 == path }
        defaults?.set(trustedPaths, forKey: Self.trustedKey)
        projects.filter { $0.url.path == path }.forEach { $0.revokeTrust() }
    }

    /// Забывает все доверенные файлы, в том числе у открытых: make -p для них больше не запускается.
    func resetTrust() {
        trustedPaths = []
        defaults?.removeObject(forKey: Self.trustedKey)
        projects.forEach { $0.revokeTrust() }
    }

    // MARK: - Открытие и закрытие

    /// Показывает окно с этим идентификатором или создаёт его через WindowGroup.
    var presentWindow: ((UUID) -> Void)?
    private var initialWindowID: UUID?
    private var lastClosedWindowID: UUID?

    func restoreWindows() {
        let initial = initialWindowID.flatMap { windows[$0] == nil ? nil : $0 } ?? activeWindowID
        initialWindowID = nil
        guard windows.count > 1 else { return }
        for id in windows.keys where id != initial { presentWindow?(id) }
        presentWindow?(initial)
    }

    /// ⌘N открывает стартовый экран, не меняя список недавних файлов.
    @discardableResult
    func newWindow() -> UUID {
        let id = UUID()
        windows[id] = ProjectWindow()
        presentWindow?(id)
        return id
    }

    /// Для недавних сначала проверяем путь и ищем уже открытый проект.
    @discardableResult
    func openInNewWindow(_ input: URL) -> UUID? {
        open(input, in: UUID())
    }

    /// Возвращает окно, которому принадлежит файл. Папку раскрывает до Makefile.
    @discardableResult
    func open(_ input: URL, in windowID: UUID) -> UUID? {
        // Символические ссылки не раскрываем: make запускается в папке ссылки, как в Терминале.
        var url = input.standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            showError(L("Файл не найден"), L("%@ не существует или был перемещён.", url.path))
            recent.removeAll { $0 == url }
            defaults?.set(recent.map(\.path), forKey: recentKey)
            return nil
        }
        if isDir.boolValue {
            // Сравниваем точные имена: APFS не различает регистр, и fileExists("makefile") верно и для Makefile.
            let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            guard let name = Self.makefileNames.first(where: { names.contains($0) }) else {
                showError(L("В папке нет Makefile"),
                          L("В «%@» нет файла GNUmakefile, makefile или Makefile.", url.lastPathComponent))
                return nil
            }
            url = url.appendingPathComponent(name)
        }

        let owner: UUID
        if let existing = projects.first(where: { $0.url.path.lowercased() == url.path.lowercased() }),
           let id = ownerID(of: existing) {
            owner = id
            url = existing.url
            if id == windowID && !existing.isLoading { Task { await existing.reload() } }
        } else {
            owner = windowID
            let project = MakefileProject(url: url, store: self)
            windows[owner, default: ProjectWindow()].projects.append(project)
            Task { await project.reload() }
        }
        windows[owner]?.selectedProjectID = url
        // Запрос из Finder при запуске может прийти до первого onAppear.
        if initialWindowID != nil { initialWindowID = owner }
        unavailableOpenPaths.removeAll { $0 == url.path }
        remember(url)
        saveOpenProjects()
        if defaults === UserDefaults.standard { NSDocumentController.shared.noteNewRecentDocumentURL(url) }
        if owner != windowID || owner != activeWindowID { presentWindow?(owner) }
        return owner
    }

    private func ownerID(of project: MakefileProject) -> UUID? {
        windows.first { $0.value.projects.contains { $0 === project } }?.key
    }

    /// При выходе сохраняем последнее окно до подтверждения. Если остались настройки
    /// и пользователь откроет другое окно, завершим закрытие при его активации.
    func closeWindow(_ id: UUID) {
        guard windows[id] != nil else { return }
        guard windows.count > 1 else {
            lastClosedWindowID = id
            return
        }
        guard let removed = windows.removeValue(forKey: id) else { return }
        if activeWindowID == id, let next = windows.keys.first { activeWindowID = next }
        // Идущие команды нельзя останавливать без подтверждения или оставлять без консоли.
        for project in removed.projects {
            if project.hasActiveRuns {
                windows[activeWindowID]?.projects.append(project)
                if selectedProject == nil { windows[activeWindowID]?.selectedProjectID = project.id }
            } else {
                project.close()
            }
        }
        saveOpenProjects()
    }

    /// Закрывает Makefile; если в нём идут запуски — спрашивает.
    func close(_ project: MakefileProject) {
        guard let id = ownerID(of: project) else { return }
        if project.hasActiveRuns {
            let alert = NSAlert()
            alert.messageText = L("Остановить запущенные цели?")
            alert.informativeText = L("В «%@» ещё идут команды. При закрытии они будут остановлены.", project.displayName)
            alert.addButton(withTitle: L("Остановить и закрыть"))
            alert.addButton(withTitle: L("Отмена"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        project.close()
        var remaining = window(id)
        remaining.projects.removeAll { $0 === project }
        if remaining.selectedProjectID == project.id { remaining.selectedProjectID = remaining.projects.last?.id }
        windows[id] = remaining
        saveOpenProjects()
    }

    func showOpenPanel(in windowID: UUID) {
        let panel = NSOpenPanel()
        panel.title = L("Выберите Makefile или папку с ним")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        for url in panel.urls {
            // ⌘O доступно и из настроек, когда последнее окно проекта уже закрыто.
            if open(url, in: windowID) == windowID, WindowEvents.Observer.window(for: windowID) == nil {
                presentWindow?(windowID)
            }
        }
    }

    private func showError(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = text
        alert.runModal()
    }

    private func remember(_ url: URL) {
        recent.removeAll { $0 == url }
        recent.insert(url, at: 0)
        recent = Array(recent.prefix(10))
        defaults?.set(recent.map(\.path), forKey: recentKey)
    }
}
