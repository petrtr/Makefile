import AppKit
import Foundation
import MakeRunnerCore
import UniformTypeIdentifiers

/// Состояние пробного прогона `make -n` для цели.
enum DryRunState: Equatable {
    case idle
    case running
    /// `command` — что именно запускалось: `make -n PORT=9000 serve`.
    case done(command: String, output: String, status: Int32)
    case failed(String)
}

/// Значение переменной, вычисленное make.
enum EvaluatedValue: Equatable {
    case running
    case value(String)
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
    /// Значения переменных, вычисленные make (только для доверенных файлов).
    @Published private(set) var evaluated: [String: EvaluatedValue] = [:]
    /// Показать окно быстрого запуска (⌘K).
    @Published var showQuickRun = false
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
    /// Наблюдение за подключёнными файлами (по полному пути): их цели тоже в списке.
    private var includeWatchers: [String: FileWatcher] = [:]

    /// Избранное, последние параметры и история запусков этого файла (хранятся между запусками приложения).
    @Published private(set) var memory: ProjectMemory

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
        self.memory = ProjectMemoryStore.load(for: url)
        // Makefile изменили в редакторе — перечитываем сами.
        watcher = FileWatcher(url: url) { [weak self] in
            Task { @MainActor in await self?.reload() }
        }
    }

    /// Закрытие файла: перестаём следить и останавливаем запуски.
    func close() {
        watcher?.stop()
        watcher = nil
        watchIncludes([])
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

    /// Запускает цель с её последними параметрами. Если она уже идёт, просто показывает её вывод.
    /// `focusInput` — поставить фокус в поле ответа (явный запуск кнопкой);
    /// `askFirst` — спросить подтверждение, даже если для цели оно не включено.
    func run(_ target: String, focusInput: Bool = false, askFirst: Bool = false) {
        run(memory.request(for: target), focusInput: focusInput, askFirst: askFirst)
    }

    /// Запускает цели с переменными и флагами из запроса.
    func run(_ request: RunRequest, focusInput: Bool = false, askFirst: Bool = false) {
        if let current = latestRun(for: request.primaryTarget), current.state.isActive {
            activeRunID = current.id
            return
        }
        if askFirst || request.targets.contains(where: memory.needsConfirmation) {
            let alert = NSAlert()
            alert.messageText = L("Запустить %@?", request.displayCommand)
            alert.informativeText = request.targets.contains(where: memory.needsConfirmation)
                ? L("Для этой цели включено подтверждение перед запуском. Его можно выключить в параметрах запуска цели.")
                : L("Enter в списке целей запускает выбранную цель.")
            alert.addButton(withTitle: L("Запустить"))
            alert.addButton(withTitle: L("Отмена"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        let session = RunSession(request: request, makefile: url)
        session.focusInputOnStart = focusInput
        // Файл могут закрыть, пока команда идёт: история всё равно записывается.
        let url = self.url, name = displayName
        session.onFinish = { [weak self] run in Self.recordHistory(run, url: url, projectName: name, project: self) }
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
        RunNotifier.requestAuthorizationIfNeeded()
    }

    /// Пишет завершённый запуск в историю. Если файл уже закрыт, история пишется прямо в хранилище
    /// (или в заново открытый тот же файл).
    private static func recordHistory(_ run: RunSession, url: URL, projectName: String, project: MakefileProject?) {
        let outcome: RunHistoryEntry.Outcome
        switch run.state {
        case .finished(0): outcome = .succeeded
        case let .finished(code): outcome = .failed(code)
        case .stopped: outcome = .stopped
        case let .failed(message): outcome = .error(message)
        case .starting, .running: return
        }
        let duration = (run.endedAt ?? Date()).timeIntervalSince(run.startedAt)
        RunNotifier.runFinished(run, duration: duration, project: projectName)
        let entry = RunHistoryEntry(request: run.request, startedAt: run.startedAt, duration: duration, outcome: outcome)
        if let open = AppStore.shared.projects.first(where: { $0.url == url }) ?? project {
            open.updateMemory { $0.record(entry) }
        } else {
            var memory = ProjectMemoryStore.load(for: url)
            memory.record(entry)
            ProjectMemoryStore.save(memory, for: url)
        }
    }

    // MARK: - Параметры, избранное, история

    /// Параметры, с которыми цель запустится: последние заданные или без параметров.
    func parameters(for target: String) -> RunRequest {
        memory.request(for: target)
    }

    func setParameters(_ request: RunRequest, for target: String) {
        let before = parameters(for: target)
        updateMemory { $0.setRequest(request, for: target) }
        // Показанный пробный прогон сделан с прежними параметрами: убираем его.
        if parameters(for: target) != before { dryRuns[target] = nil }
    }

    func isFavorite(_ target: String) -> Bool { memory.isFavorite(target) }

    func needsConfirmation(_ target: String) -> Bool { memory.needsConfirmation(target) }

    func setNeedsConfirmation(_ value: Bool, for target: String) {
        updateMemory { $0.setNeedsConfirmation(value, for: target) }
    }

    func toggleFavorite(_ target: String) {
        updateMemory { $0.toggleFavorite(target) }
    }

    func clearHistory() {
        updateMemory { $0.history.removeAll() }
    }

    private func updateMemory(_ change: (inout ProjectMemory) -> Void) {
        var copy = memory
        change(&copy)
        guard copy != memory else { return }
        memory = copy
        // Поле параметра меняет память на каждый символ: на диск пишем не чаще раза в полсекунды.
        ProjectMemoryStore.saveSoon(copy, for: url)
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

    /// Доверие сброшено в настройках: больше не запускаем make для чтения файла.
    func revokeTrust() {
        guard isTrusted else { return }
        isTrusted = false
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
            loadError = L("Не удалось прочитать файл %@", url.lastPathComponent)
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
            // Слияние читает include-файлы: не на главном потоке.
            let dir = folder, mainFile = url, before = parsed
            parsed = await Task.detached(priority: .userInitiated) {
                var merged = before
                DatabaseMerge.merge(db, into: &merged, folder: dir, mainFile: mainFile, readText: Self.readText)
                return merged
            }.value
            guard generation == myGeneration else { return }
            watchIncludes(db.entries.compactMap(\.sourceFile) + parsed.includes)
        } else {
            // Без make цели из include-файлов не показываются, и следить за ними незачем.
            watchIncludes([])
        }

        targets = parsed.targets
        variables = parsed.variables
        defaultGoal = parsed.defaultGoal
        includes = parsed.includes
        usedMakeDatabase = useDatabase
        databaseError = dbError
        databaseNeedsTrust = !isTrusted && !parsed.includes.isEmpty
        dryRuns = [:]
        evaluated = [:]
    }

    /// Следит за подключёнными файлами: их правка тоже перечитывает список целей.
    /// Пути с `$(...)` пропускаются: make сообщает их уже вычисленными в `sourceFile` базы.
    private func watchIncludes(_ paths: [String]) {
        let main = url.standardizedFileURL.path
        var wanted = Set<String>()
        for path in paths where !path.contains("$") {
            let full = URL(fileURLWithPath: path, relativeTo: folder).standardizedFileURL.path
            if full != main && FileManager.default.fileExists(atPath: full) { wanted.insert(full) }
        }
        for (path, watcher) in includeWatchers where !wanted.contains(path) {
            watcher.stop()
            includeWatchers[path] = nil
        }
        for path in wanted where includeWatchers[path] == nil {
            includeWatchers[path] = FileWatcher(url: URL(fileURLWithPath: path)) { [weak self] in
                Task { @MainActor in await self?.reload() }
            }
        }
    }

    /// Просит make вычислить значение переменной. make читает Makefile целиком, поэтому только после доверия.
    func evaluate(_ name: String) async {
        guard isTrusted else { return }
        let myGeneration = generation
        evaluated[name] = .running
        let result = await MakeVariableEvaluator.evaluate(name, makefile: url)
        guard generation == myGeneration else { return }
        switch result {
        case let .success(value): evaluated[name] = .value(value)
        case let .failure(error): evaluated[name] = .failed(error.localizedDescription)
        }
    }

    /// «Показать команды»: make -n читает Makefile (выполняет `$(shell …)`), поэтому для недоверенного
    /// файла сначала спрашиваем — как для `make -p` и «Вычислить».
    func requestDryRun(_ target: String) {
        guard !isTrusted else {
            Task { await dryRun(target) }
            return
        }
        let alert = NSAlert()
        alert.messageText = L("Доверять этому Makefile?")
        alert.informativeText = L("Чтобы показать команды, make прочитает «%@» целиком и выполнит вызовы $(shell …) в нём. После этого make будет читать файл и для списка целей из подключённых файлов. Отозвать доверие можно в настройках.", url.lastPathComponent)
        alert.addButton(withTitle: L("Доверять и показать"))
        alert.addButton(withTitle: L("Отмена"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        AppStore.shared.trust(url)
        isTrusted = true
        // Сначала перечитать (перечитывание сбрасывает показанные прогоны), потом прогон.
        Task {
            await reload()
            await dryRun(target)
        }
    }

    /// `make -n` с параметрами запуска цели: показывает команды, не выполняя их.
    /// Внимание: make при этом читает Makefile (`$(shell ...)`, пересборка include)
    /// и выполняет строки с `$(MAKE)` или `+`.
    func dryRun(_ target: String) async {
        let myGeneration = generation
        let request = parameters(for: target)
        dryRuns[target] = .running
        let state: DryRunState
        do {
            let r = try await ProcessRunner.make(request.dryRunArguments, makefile: url, timeout: 15)
            if r.timedOut {
                state = .failed(L("make -n не ответил за 15 секунд"))
            } else {
                let output = [r.stdout, r.stderr].filter { !$0.isEmpty }.joined(separator: "\n")
                state = .done(command: request.dryRunDisplayCommand,
                              output: output.trimmingCharacters(in: .whitespacesAndNewlines), status: r.status)
            }
        } catch {
            state = .failed(error.localizedDescription)
        }
        // Файл перечитан или параметры поменялись, пока шёл прогон: результат уже не про них.
        guard generation == myGeneration, parameters(for: target) == request, dryRuns[target] == .running else { return }
        dryRuns[target] = state
    }

    // MARK: - Редактор и команды

    /// Открывает Makefile (или include-файл цели) в редакторе, по возможности на нужной строке.
    func openInEditor(file: String? = nil, line: Int? = nil) {
        let fileURL = file.map { URL(fileURLWithPath: $0, relativeTo: folder).standardizedFileURL } ?? url
        EditorLauncher.open(fileURL, line: line)
    }

    /// Команда для терминала с параметрами цели, работающая из любой папки.
    func shellCommand(for target: String) -> String {
        shellCommand(for: parameters(for: target))
    }

    /// Команда для терминала, работающая из любой папки.
    func shellCommand(for request: RunRequest) -> String {
        var parts = ["make", "-C", Self.shellQuote(folder.path)]
        // `-f` не нужен, только если make и так выберет этот файл (GNUmakefile → makefile → Makefile).
        let names = (try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []
        let chosenByMake = ["GNUmakefile", "makefile", "Makefile"].first { names.contains($0) }
        if url.lastPathComponent != chosenByMake {
            parts += ["-f", Self.shellQuote(url.lastPathComponent)]
        }
        parts += request.makeArguments.map(Self.shellQuote)
        return parts.joined(separator: " ")
    }

    nonisolated static func readText(_ url: URL) -> String? {
        (try? String(contentsOf: url, encoding: .utf8))
            ?? (try? String(contentsOf: url, encoding: .isoLatin1))
    }

    nonisolated static func shellQuote(_ s: String) -> String {
        ShellQuote.quote(s)
    }
}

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

    var hasActiveRuns: Bool { !RunSession.alive.isEmpty }

    private let openKey = "openMakefiles"
    private let selectedKey = "selectedMakefile"

    init() {
        RunSession.activityChanged = { RunNotifier.updateDockBadge() }
        trustedPaths = UserDefaults.standard.stringArray(forKey: Self.trustedKey) ?? []
        let paths = UserDefaults.standard.stringArray(forKey: recentKey) ?? []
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
        let paths = UserDefaults.standard.stringArray(forKey: openKey) ?? []
        unavailableOpenPaths = paths.filter { !FileManager.default.fileExists(atPath: $0) && Self.isOnUnmountedVolume($0) }
        for path in paths where FileManager.default.fileExists(atPath: path) {
            let url = URL(fileURLWithPath: path)
            guard !projects.contains(where: { $0.url == url }) else { continue }
            let project = MakefileProject(url: url, trusted: isTrusted(url))
            projects.append(project)
            Task { await project.reload() }
        }
        let selected = UserDefaults.standard.string(forKey: selectedKey)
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
        UserDefaults.standard.set(open + unavailableOpenPaths.filter { !open.contains($0) }, forKey: openKey)
        UserDefaults.standard.set(selectedProject?.url.path, forKey: selectedKey)
    }

    // MARK: - Доверие

    func isTrusted(_ url: URL) -> Bool {
        trustedPaths.contains(url.path)
    }

    func trust(_ url: URL) {
        guard !trustedPaths.contains(url.path) else { return }
        trustedPaths.append(url.path)
        UserDefaults.standard.set(trustedPaths, forKey: Self.trustedKey)
    }

    /// Отзывает доверие к одному файлу; если он открыт, make для него больше не запускается.
    func untrust(_ path: String) {
        trustedPaths.removeAll { $0 == path }
        UserDefaults.standard.set(trustedPaths, forKey: Self.trustedKey)
        projects.filter { $0.url.path == path }.forEach { $0.revokeTrust() }
    }

    /// Забывает все доверенные файлы, в том числе у открытых: make -p для них больше не запускается.
    func resetTrust() {
        trustedPaths = []
        UserDefaults.standard.removeObject(forKey: Self.trustedKey)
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
            UserDefaults.standard.set(recent.map(\.path), forKey: recentKey)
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
            let project = MakefileProject(url: url, trusted: isTrusted(url))
            projects.append(project)
            selectedProjectID = project.id
            Task { await project.reload() }
        }
        remember(url)
        saveOpenProjects()
        NSDocumentController.shared.noteNewRecentDocumentURL(url)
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
        UserDefaults.standard.set(recent.map(\.path), forKey: recentKey)
    }
}

/// Хранит `ProjectMemory` каждого Makefile в настройках приложения (по пути к файлу).
enum ProjectMemoryStore {
    private static let key = "projectMemory"
    /// Ещё не записанные изменения (по пути к файлу). Только на главном потоке.
    private static var pending: [String: ProjectMemory] = [:]
    private static var flushScheduled = false

    static func load(for url: URL) -> ProjectMemory {
        if let memory = pending[url.path] { return memory }
        let all = UserDefaults.standard.dictionary(forKey: key) as? [String: Data] ?? [:]
        guard let data = all[url.path],
              let memory = try? JSONDecoder().decode(ProjectMemory.self, from: data) else { return ProjectMemory() }
        return memory
    }

    static func save(_ memory: ProjectMemory, for url: URL) {
        pending[url.path] = memory
        flushPending()
    }

    /// Запишет через полсекунды вместе с другими изменениями. Только на главном потоке.
    static func saveSoon(_ memory: ProjectMemory, for url: URL) {
        pending[url.path] = memory
        guard !flushScheduled else { return }
        flushScheduled = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { flushPending() }
    }

    /// Записывает отложенные изменения сейчас (например, при выходе). Только на главном потоке.
    static func flushPending() {
        flushScheduled = false
        guard !pending.isEmpty else { return }
        var all = UserDefaults.standard.dictionary(forKey: key) as? [String: Data] ?? [:]
        for (path, memory) in pending { all[path] = try? JSONEncoder().encode(memory) }
        pending = [:]
        UserDefaults.standard.set(all, forKey: key)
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
        // O_CLOEXEC: дескриптор наблюдения не должен доставаться запускаемым командам.
        let fd = open(url.path, O_EVTONLY | O_CLOEXEC)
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
