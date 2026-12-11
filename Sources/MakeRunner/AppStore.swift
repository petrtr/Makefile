import AppKit
import Foundation
import MakeRunnerCore
import UniformTypeIdentifiers

/// Состояние пробного прогона `make -n` для цели.
enum DryRunState: Equatable {
    case idle
    case running
    case done(output: String, status: Int32)
    case failed(String)
}

/// Один открытый Makefile.
@MainActor
final class MakefileProject: ObservableObject, Identifiable {
    let url: URL
    nonisolated var id: URL { url }

    @Published private(set) var targets: [MakeTarget] = []
    @Published private(set) var variables: [MakeVariable] = []
    @Published private(set) var defaultGoal: String?
    @Published private(set) var includes: [String] = []
    @Published private(set) var isLoading = false
    @Published private(set) var loadError: String?
    @Published private(set) var dryRuns: [String: DryRunState] = [:]
    /// true, если список целей дополнен через `make -p`.
    @Published private(set) var usedMakeDatabase = false
    /// Файл подключает другие файлы, но make для их чтения ещё не разрешён.
    @Published private(set) var databaseNeedsTrust = false
    /// Ошибка `make -p` (таймаут, синтаксическая ошибка в Makefile).
    @Published private(set) var databaseError: String?
    /// Пользователь разрешил make читать этот файл (см. `AppStore.trust`).
    @Published private(set) var isTrusted: Bool

    /// Что выбрано в списке и что введено в поиск — сохраняется при переключении между файлами.
    @Published var selection: String? = MakefileProject.overviewTag
    @Published var search = ""
    /// Особый пункт выбора «Обзор»: имя не может совпасть с целью make.
    nonisolated static let overviewTag = "\u{1}overview"

    /// Растёт при каждой перезагрузке: результаты устаревших запусков отбрасываются.
    private var generation = 0
    private var watcher: FileWatcher?

    /// Запуски целей, новые первыми.
    @Published private(set) var runs: [RunSession] = []
    /// Запуск, показанный в панели вывода.
    @Published var activeRunID: UUID?

    var activeRun: RunSession? { runs.first { $0.id == activeRunID } }
    var hasActiveRuns: Bool { runs.contains { $0.state.isActive || $0.processAlive } }

    var displayName: String {
        "\(url.deletingLastPathComponent().lastPathComponent)/\(url.lastPathComponent)"
    }

    var folder: URL { url.deletingLastPathComponent() }

    init(url: URL, trusted: Bool) {
        self.url = url
        self.isTrusted = trusted
        // Makefile изменили в редакторе — перечитываем сами.
        watcher = FileWatcher(url: url) { [weak self] in
            Task { @MainActor in await self?.reload() }
        }
    }

    /// Закрытие файла: перестаём следить и останавливаем запуски.
    func close() {
        watcher?.stop()
        watcher = nil
        stopAll()
    }

    func target(named name: String) -> MakeTarget? {
        targets.first { $0.name == name }
    }

    func variable(named name: String) -> MakeVariable? {
        variables.last { $0.name == name }
    }

    // MARK: - Запуски

    /// Последний запуск цели (идущий или завершённый).
    func latestRun(for target: String) -> RunSession? {
        runs.first { $0.target == target }
    }

    /// Запускает цель. Если она уже идёт, просто показывает её вывод.
    /// `focusInput` — поставить фокус в поле ответа (явный запуск кнопкой).
    func run(_ target: String, focusInput: Bool = false) {
        if let current = latestRun(for: target), current.state.isActive {
            activeRunID = current.id
            return
        }
        let session = RunSession(target: target, makefile: url)
        session.focusInputOnStart = focusInput
        runs.insert(session, at: 0)
        // Храним не больше 30 завершённых запусков.
        var finished = 0
        runs.removeAll { run in
            guard !run.state.isActive && !run.processAlive else { return false }
            finished += 1
            return finished > 30
        }
        activeRunID = session.id
        session.start()
    }

    func stopAll() {
        runs.filter { $0.state.isActive || $0.processAlive }.forEach { $0.stop() }
    }

    func clearFinishedRuns() {
        runs.removeAll { !$0.state.isActive && !$0.processAlive }
        if activeRun == nil { activeRunID = runs.first?.id }
    }

    // MARK: - Загрузка

    /// Разрешить make читать этот файл и перечитать список целей.
    func trust() {
        AppStore.shared.trust(url)
        isTrusted = true
        Task { await reload() }
    }

    func reload() async {
        generation += 1
        let myGeneration = generation
        isLoading = true
        defer { if generation == myGeneration { isLoading = false } }

        let fileURL = url
        let parsedOrNil: ParsedMakefile? = await Task.detached(priority: .userInitiated) {
            Self.readText(fileURL).map(MakefileParser.parse)
        }.value
        guard generation == myGeneration else { return }
        guard var parsed = parsedOrNil else {
            loadError = "Не удалось прочитать файл \(url.lastPathComponent)"
            return
        }
        loadError = nil

        // Цели из include-файлов и вычисляемые цели знает только сам make. Но make, читая файл,
        // выполняет `$(shell ...)` и пересобирает подключаемые файлы, то есть запускает их рецепты.
        // Поэтому `make -p` — только после явного разрешения.
        var useDatabase = false
        var dbError: String?
        if isTrusted {
            useDatabase = true
            let db = await MakeDatabase.load(makefile: url)
            guard generation == myGeneration else { return }
            dbError = db.error
            merge(db, into: &parsed)
        }

        targets = parsed.targets
        variables = parsed.variables
        defaultGoal = parsed.defaultGoal
        includes = parsed.includes
        usedMakeDatabase = useDatabase
        databaseError = dbError
        databaseNeedsTrust = !isTrusted && !parsed.includes.isEmpty
        dryRuns = [:]
    }

    /// Дополняет разбор текста тем, что знает make.
    private func merge(_ db: MakeDatabase.Result, into parsed: inout ParsedMakefile) {
        if let goal = db.defaultGoal { parsed.defaultGoal = goal }

        var index: [String: Int] = [:]
        for (i, t) in parsed.targets.enumerated() { index[t.name] = i }

        var includeCache: [String: ParsedMakefile] = [:]
        for entry in db.entries {
            if let i = index[entry.name] {
                // Цель уже есть: make точнее знает, phony ли она (`.PHONY: $(LIST)`).
                if entry.isPhony { parsed.targets[i].isPhony = true }
                continue
            }
            let isFromInclude = entry.sourceFile.map { !isMainFile($0) } ?? false
            // Остальное без явного признака — файлы и промежуточные цели, их не показываем.
            guard isFromInclude || entry.isPhony else { continue }

            var target = MakeTarget(
                name: entry.name, dependencies: entry.dependencies, recipe: entry.recipe,
                isPhony: entry.isPhony, line: entry.line, sourceFile: isFromInclude ? entry.sourceFile : nil)

            // Описание и раздел берём из текста include-файла.
            if isFromInclude, let file = entry.sourceFile {
                if includeCache[file] == nil {
                    let fileURL = URL(fileURLWithPath: file, relativeTo: folder)
                    includeCache[file] = Self.readText(fileURL).map(MakefileParser.parse) ?? ParsedMakefile()
                }
                if let doc = includeCache[file]?.targets.first(where: { $0.name == entry.name }) {
                    target.description = doc.description
                    target.section = doc.section
                }
            }
            index[entry.name] = parsed.targets.count
            parsed.targets.append(target)
        }
    }

    /// `make -n target`: показывает команды, не выполняя их.
    /// Внимание: make при этом читает Makefile (`$(shell ...)`, пересборка include)
    /// и выполняет строки с `$(MAKE)` или `+`.
    func dryRun(_ target: String) async {
        let myGeneration = generation
        dryRuns[target] = .running
        let state: DryRunState
        do {
            let r = try await ProcessRunner.make(["-n", target], makefile: url, timeout: 15)
            if r.timedOut {
                state = .failed("make -n не ответил за 15 секунд")
            } else {
                let output = [r.stdout, r.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
                state = .done(output: output.trimmingCharacters(in: .whitespacesAndNewlines), status: r.status)
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
        guard generation == myGeneration else { return }
        dryRuns[target] = state
    }

    // MARK: - Редактор и команды

    /// Открывает Makefile (или include-файл цели) в редакторе, по возможности на нужной строке.
    func openInEditor(file: String? = nil, line: Int? = nil) {
        let fileURL = file.map { URL(fileURLWithPath: $0, relativeTo: folder).standardizedFileURL } ?? url
        EditorLauncher.open(fileURL, line: line)
    }

    /// Команда для терминала, работающая из любой папки.
    func shellCommand(for target: String) -> String {
        var parts = ["make", "-C", Self.shellQuote(folder.path)]
        // `-f` не нужен, только если make и так выберет этот файл (GNUmakefile → makefile → Makefile).
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let chosenByMake = ["GNUmakefile", "makefile", "Makefile"].first { names.contains($0) }
        if url.lastPathComponent != chosenByMake {
            parts += ["-f", Self.shellQuote(url.lastPathComponent)]
        }
        parts.append(Self.shellQuote(target))
        return parts.joined(separator: " ")
    }

    private func isMainFile(_ path: String) -> Bool {
        let candidate = URL(fileURLWithPath: path, relativeTo: folder).standardizedFileURL
        return candidate.path == url.standardizedFileURL.path
            || candidate.resolvingSymlinksInPath().path == url.resolvingSymlinksInPath().path
    }

    nonisolated static func readText(_ url: URL) -> String? {
        (try? String(contentsOf: url, encoding: .utf8))
            ?? (try? String(contentsOf: url, encoding: .isoLatin1))
    }

    nonisolated static func shellQuote(_ s: String) -> String {
        let safe = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./=+:@%")
        if !s.isEmpty && s.unicodeScalars.allSatisfy({ safe.contains($0) }) { return s }
        return "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }
}

/// Открытые Makefile, недавние файлы и доверенные файлы.
@MainActor
final class AppStore: ObservableObject {
    static let shared = AppStore()

    @Published private(set) var projects: [MakefileProject] = []
    @Published var selectedProjectID: URL?
    @Published private(set) var recent: [URL] = []

    private let recentKey = "recentMakefiles"
    private let trustedKey = "trustedMakefiles"
    /// Порядок, в котором их ищет GNU make.
    private static let makefileNames = ["GNUmakefile", "makefile", "Makefile"]

    var selectedProject: MakefileProject? {
        projects.first { $0.id == selectedProjectID }
    }

    var hasActiveRuns: Bool { !RunSession.alive.isEmpty }

    init() {
        let paths = UserDefaults.standard.stringArray(forKey: recentKey) ?? []
        recent = paths.map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }
    }

    // MARK: - Доверие

    func isTrusted(_ url: URL) -> Bool {
        (UserDefaults.standard.stringArray(forKey: trustedKey) ?? []).contains(url.path)
    }

    func trust(_ url: URL) {
        var list = UserDefaults.standard.stringArray(forKey: trustedKey) ?? []
        if !list.contains(url.path) { list.append(url.path) }
        UserDefaults.standard.set(list, forKey: trustedKey)
    }

    // MARK: - Открытие и закрытие

    /// Открывает Makefile. Если передана папка, ищет в ней Makefile.
    func open(_ input: URL) {
        // Символические ссылки не раскрываем: make запускается в папке ссылки, как в Терминале.
        var url = input.standardizedFileURL
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir) else {
            showError("Файл не найден", "\(url.path) не существует или был перемещён.")
            recent.removeAll { $0 == url }
            UserDefaults.standard.set(recent.map(\.path), forKey: recentKey)
            return
        }
        if isDir.boolValue {
            // Сравниваем точные имена: APFS не различает регистр, и fileExists("makefile") верно и для Makefile.
            let names = (try? FileManager.default.contentsOfDirectory(atPath: url.path)) ?? []
            guard let name = Self.makefileNames.first(where: { names.contains($0) }) else {
                showError("В папке нет Makefile",
                          "В «\(url.lastPathComponent)» нет файла GNUmakefile, makefile или Makefile.")
                return
            }
            url = url.appendingPathComponent(name)
        }

        if let existing = projects.first(where: { $0.url.path.lowercased() == url.path.lowercased() }) {
            selectedProjectID = existing.id
            if !existing.isLoading { Task { await existing.reload() } }
        } else {
            let project = MakefileProject(url: url, trusted: isTrusted(url))
            projects.append(project)
            selectedProjectID = project.id
            Task { await project.reload() }
        }
        remember(url)
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
    }

    /// Закрывает Makefile; если в нём идут запуски — спрашивает.
    func close(_ project: MakefileProject) {
        if project.hasActiveRuns {
            let alert = NSAlert()
            alert.messageText = "Остановить запущенные цели?"
            alert.informativeText = "В «\(project.displayName)» ещё идут команды. При закрытии они будут остановлены."
            alert.addButton(withTitle: "Остановить и закрыть")
            alert.addButton(withTitle: "Отмена")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        project.close()
        projects.removeAll { $0.id == project.id }
        if selectedProjectID == project.id { selectedProjectID = projects.last?.id }
    }

    func showOpenPanel() {
        let panel = NSOpenPanel()
        panel.title = "Выберите Makefile или папку с ним"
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
        UserDefaults.standard.set(recent.map(\.path), forKey: recentKey)
    }
}

/// Следит за файлом: сообщает об изменении (с задержкой, чтобы склеить серию записей).
/// Редакторы часто сохраняют «заменой файла», поэтому после удаления/переименования
/// наблюдение переоткрывается.
final class FileWatcher {
    private let url: URL
    private let onChange: () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?
    private var stopped = false

    init(url: URL, onChange: @escaping () -> Void) {
        self.url = url
        self.onChange = onChange
        start()
    }

    deinit {
        source?.cancel()
    }

    func stop() {
        stopped = true
        pending?.cancel()
        source?.cancel()
        source = nil
    }

    private func start() {
        guard !stopped else { return }
        let fd = open(url.path, O_EVTONLY)
        guard fd >= 0 else {
            // Файл временно отсутствует (сохранение заменой) — попробуем ещё раз.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.start() }
            return
        }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .attrib], queue: .main)
        src.setEventHandler { [weak self] in
            guard let self, let src = self.source else { return }
            let flags = src.data
            self.scheduleChange()
            if flags.contains(.delete) || flags.contains(.rename) {
                src.cancel()
                self.source = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.start() }
            }
        }
        src.setCancelHandler { close(fd) }
        source = src
        src.resume()
    }

    private func scheduleChange() {
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.onChange()
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }
}
