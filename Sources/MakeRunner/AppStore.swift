import AppKit
import Foundation
import MakeRunnerCore
import UniformTypeIdentifiers

/// Открытые Makefile, недавние файлы и доверенные файлы.
@MainActor
final class AppStore: ObservableObject {
    static let shared = AppStore()

    @Published private(set) var projects: [MakefileProject] = []
    @Published var selectedProjectID: URL? {
        didSet { saveOpenProjects() }
    }
    @Published private(set) var recent: [URL] = []

    private let recentKey = "recentMakefiles"
    private static let trustedKey = "trustedMakefiles"
    /// Makefile, которым пользователь доверился: make может читать их сам (`make -p`, «Вычислить», `make -n`).
    @Published private(set) var trustedPaths: [String] = []
    /// Порядок, в котором их ищет GNU make.
    private static let makefileNames = ["GNUmakefile", "makefile", "Makefile"]

    var selectedProject: MakefileProject? {
        projects.first { $0.id == selectedProjectID }
    }

    private let openKey = "openMakefiles"
    private let selectedKey = "selectedMakefile"

    /// Изолированная сессия не открывает файлы из настроек и не сохраняет изменения.
    let defaults: UserDefaults?

    init(restoreSession: Bool = true) {
        defaults = restoreSession ? .standard : nil
        guard let defaults else { return }
        RunSession.activityChanged = { RunNotifier.updateDockBadge() }
        trustedPaths = defaults.stringArray(forKey: Self.trustedKey) ?? []
        let paths = defaults.stringArray(forKey: recentKey) ?? []
        recent = paths.map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
        restoreOpenProjects()
    }

    /// Открытые при прошлом выходе файлы на диске, который сейчас не подключён: сохраняются в списке,
    /// чтобы открыться, когда диск снова будет на месте.
    private var unavailableOpenPaths: [String] = []

    /// Открывает файлы, которые были открыты при прошлом выходе. Пропавшие пропускает, но файлы
    /// с отключённого диска (/Volumes/…) оставляет в списке.
    private func restoreOpenProjects() {
        let paths = defaults?.stringArray(forKey: openKey) ?? []
        unavailableOpenPaths = paths.filter { !FileManager.default.fileExists(atPath: $0) && Self.isOnUnmountedVolume($0) }
        for path in paths where FileManager.default.fileExists(atPath: path) {
            let url = URL(fileURLWithPath: path)
            guard !projects.contains(where: { $0.url == url }) else { continue }
            let project = MakefileProject(url: url, store: self)
            projects.append(project)
            Task { await project.reload() }
        }
        let selected = defaults?.string(forKey: selectedKey)
        selectedProjectID = projects.first { $0.url.path == selected }?.id ?? projects.last?.id
    }

    /// Путь на внешнем диске, который сейчас не подключён.
    private static func isOnUnmountedVolume(_ path: String) -> Bool {
        let parts = URL(fileURLWithPath: path).standardizedFileURL.pathComponents
        guard parts.count > 2, parts[1] == "Volumes" else { return false }
        return !FileManager.default.fileExists(atPath: "/Volumes/" + parts[2])
    }

    /// Запоминает открытые файлы и выбранный, чтобы открыть их при следующем запуске.
    private func saveOpenProjects() {
        let open = projects.map(\.url.path)
        defaults?.set(open + unavailableOpenPaths.filter { !open.contains($0) }, forKey: openKey)
        defaults?.set(selectedProject?.url.path, forKey: selectedKey)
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

    /// Открывает Makefile. Если передана папка, ищет в ней Makefile.
    func open(_ input: URL) {
        // Символические ссылки не раскрываем: make запускается в папке ссылки, как в Терминале.
        var url = input.standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            showError(L("Файл не найден"), L("%@ не существует или был перемещён.", url.path))
            recent.removeAll { $0 == url }
            defaults?.set(recent.map(\.path), forKey: recentKey)
            return
        }
        if isDir.boolValue {
            // Сравниваем точные имена: APFS не различает регистр, и fileExists("makefile") верно и для Makefile.
            let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            guard let name = Self.makefileNames.first(where: { names.contains($0) }) else {
                showError(L("В папке нет Makefile"),
                          L("В «%@» нет файла GNUmakefile, makefile или Makefile.", url.lastPathComponent))
                return
            }
            url = url.appendingPathComponent(name)
        }

        if let existing = projects.first(where: { $0.url.path.lowercased() == url.path.lowercased() }) {
            selectedProjectID = existing.id
            if !existing.isLoading { Task { await existing.reload() } }
        } else {
            let project = MakefileProject(url: url, store: self)
            projects.append(project)
            selectedProjectID = project.id
            Task { await project.reload() }
        }
        remember(url)
        saveOpenProjects()
        if defaults != nil { NSDocumentController.shared.noteNewRecentDocumentURL(url) }
    }

    /// Закрывает Makefile; если в нём идут запуски — спрашивает.
    func close(_ project: MakefileProject) {
        if project.hasActiveRuns {
            let alert = NSAlert()
            alert.messageText = L("Остановить запущенные цели?")
            alert.informativeText = L("В «%@» ещё идут команды. При закрытии они будут остановлены.", project.displayName)
            alert.addButton(withTitle: L("Остановить и закрыть"))
            alert.addButton(withTitle: L("Отмена"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        project.close()
        projects.removeAll { $0.id == project.id }
        if selectedProjectID == project.id { selectedProjectID = projects.last?.id }
        saveOpenProjects()
    }

    func showOpenPanel() {
        let panel = NSOpenPanel()
        panel.title = L("Выберите Makefile или папку с ним")
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            panel.urls.forEach(open)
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
