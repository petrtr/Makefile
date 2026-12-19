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
    case running(UUID)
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
    @Published private(set) var evaluated: [String: [String: EvaluatedValue]] = [:]
    /// Показать окно быстрого запуска (⌘K).
    @Published var showQuickRun = false
    /// true, если список целей дополнен через `make -p`.
    @Published private(set) var usedMakeDatabase = false
    /// Цели могут быть вычисляемыми или находиться в подключённых файлах.
    @Published private(set) var databaseNeedsTrust = false
    /// Ошибка `make -p` (таймаут, синтаксическая ошибка в Makefile).
    @Published private(set) var databaseError: String?
    /// make выберет этот файл сам, и в команде для терминала `-f` не нужен.
    private(set) var makeChoosesThisFile = false
    /// Пользователь разрешил make читать этот файл (см. `AppStore.trust`).
    @Published private(set) var isTrusted: Bool

    /// Что выбрано в списке и что введено в поиск — сохраняется при переключении между файлами.
    /// При выборе цели панель вывода переключается на её последний запуск (идущий или завершённый),
    /// а не остаётся на самом свежем запуске другой цели.
    @Published var selection: String? = MakefileProject.overviewTag {
        didSet {
            guard selection != oldValue, let name = selection else { return }
            let run: RunSession?
            if let id = Self.commandID(fromTag: name) {
                run = customCommand(id: id).flatMap { latestRun(forCommand: $0) }
            } else {
                run = latestRun(for: name)
            }
            if let run { activeRunID = run.id }
        }
    }
    @Published var search = ""
    /// Особый пункт выбора «Обзор»: имя не может совпасть с целью make.
    nonisolated static let overviewTag = "\u{1}overview"
    /// Пункт выбора своей команды: `\u{1}cmd:<id>`.
    nonisolated static func commandTag(_ id: UUID) -> String { "\u{1}cmd:" + id.uuidString }
    nonisolated static func commandID(fromTag tag: String) -> UUID? {
        guard tag.hasPrefix("\u{1}cmd:") else { return nil }
        return UUID(uuidString: String(tag.dropFirst("\u{1}cmd:".count)))
    }

    /// Растёт при каждой перезагрузке: результаты устаревших запусков отбрасываются.
    private var generation = 0
    private var isClosed = false
    private var watcher: FileWatcher?
    /// Наблюдение за подключёнными файлами (по полному пути): их цели тоже в списке.
    private var includeWatchers: [String: FileWatcher] = [:]
    /// Содержимое при последней загрузке. Событие записи само по себе ещё не означает правку.
    private var fingerprints: [String: Int] = [:]
    private var pendingChanges = Set<String>()

    /// Избранное, последние параметры и история запусков этого файла (хранятся между запусками приложения).
    @Published private(set) var memory: ProjectMemory

    /// Ширина окна вывода в символах: с ней стартуют новые запуски этого файла.
    var terminalColumns = 120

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

    /// Список открытых файлов и доверенных путей; слабая ссылка: хранилище владеет проектами.
    private weak var store: AppStore?

    init(url: URL, store: AppStore) {
        self.url = url
        self.store = store
        self.isTrusted = store.isTrusted(url)
        self.memory = store.defaults == nil ? ProjectMemory() : ProjectMemoryStore.load(for: url)
        // Makefile изменили в редакторе — перечитываем сами.
        watcher = observe(url)
    }

    /// Закрытие файла: перестаём следить и останавливаем запуски.
    func close() {
        isClosed = true
        generation += 1
        isTrusted = false
        isLoading = false
        watcher?.stop()
        watcher = nil
        watchIncludes([:])
        pendingChanges.removeAll()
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
        runs.first { $0.request.isShell ? $0.request.baseTarget == target : $0.target == target }
    }

    /// Последний запуск сохранённой команды или её текущего черновика.
    func latestRun(forCommand command: CustomCommand) -> RunSession? {
        let draftVersion = commandDrafts[Self.commandTag(command.id)]?.version
        return runs.first {
            guard let version = $0.request.commandVersion else { return false }
            return version == command.version || version == draftVersion
        }
    }

    /// Запускает цель с её последними параметрами. Если она уже идёт, просто показывает её вывод.
    /// `focusInput` — поставить фокус в поле ответа (явный запуск кнопкой);
    /// `askFirst` — спросить подтверждение, даже если для цели оно не включено.
    func run(_ target: String, focusInput: Bool = false, askFirst: Bool = false) {
        run(memory.request(for: target), focusInput: focusInput, askFirst: askFirst)
    }

    /// Запускает цели с переменными и флагами из запроса.
    func run(_ request: RunRequest, focusInput: Bool = false, askFirst: Bool = false) {
        guard !isClosed, let request = resolveRun(request) else { return }
        // Уже идёт запуск тех же целей — показываем его. `clean build` и `clean` — разные запуски.
        if let current = runs.first(where: { $0.state.isActive && $0.request.sameRun(as: request) }) {
            activeRunID = current.id
            return
        }
        let risky = memory.needsConfirmation(for: request)
        if askFirst || risky {
            let alert = NSAlert()
            alert.messageText = L("Запустить %@?", request.isShell ? request.displayCommand : request.redactingSecrets.displayCommand)
            alert.informativeText = risky
                ? L("Для этой цели включено подтверждение перед запуском. Его можно выключить в параметрах запуска цели.")
                : L("Enter в списке целей запускает выбранную цель.")
            alert.addButton(withTitle: L("Запустить"))
            alert.addButton(withTitle: L("Отмена"))
            guard alert.runModal() == .alertFirstButtonReturn else { return }
        }
        let session = RunSession(request: request, makefile: url, columns: terminalColumns)
        session.focusInputOnStart = focusInput
        // Файл могут закрыть, пока команда идёт: история всё равно записывается.
        let url = self.url, name = displayName
        session.onFinish = { [weak self, weak store] run in
            Self.recordHistory(run, url: url, projectName: name, project: self, store: store)
        }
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
        if store?.defaults != nil { RunNotifier.requestAuthorizationIfNeeded() }
    }

    /// Пишет завершённый запуск в историю. Если файл уже закрыт, история пишется прямо в хранилище
    /// (или в заново открытый тот же файл).
    private static func recordHistory(_ run: RunSession, url: URL, projectName: String, project: MakefileProject?,
                                      store: AppStore?) {
        let outcome: RunHistoryEntry.Outcome
        switch run.state {
        case .finished(0): outcome = .succeeded
        case let .finished(code): outcome = .failed(code)
        case .stopped: outcome = .stopped
        case let .failed(message): outcome = .error(message)
        case .starting, .running: return
        }
        let duration = (run.endedAt ?? Date()).timeIntervalSince(run.startedAt)
        if store?.defaults != nil { RunNotifier.runFinished(run, duration: duration, project: projectName) }
        let entry = RunHistoryEntry(request: run.request, startedAt: run.startedAt, duration: duration, outcome: outcome)
        if let open = store?.projects.first(where: { $0.url == url }) ?? project {
            open.updateMemory { $0.record(entry) }
        } else if store?.defaults != nil {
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
        if parameters(for: target) != before {
            dryRuns[target] = nil
            evaluated[target] = nil
        }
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

    // MARK: - Черновики команд

    /// Изменённый, но не сохранённый текст команды: по имени цели или по `commandTag` своей команды.
    /// Живёт, пока открыт файл: можно дописать параметры, запустить и не сохранять.
    @Published private var commandDrafts: [String: CustomCommand] = [:]

    func draft(for key: String) -> String? { commandDrafts[key]?.command }

    private func template(for target: String) -> CustomCommand {
        CustomCommand(basedOn: parameters(for: target), makefile: makeChoosesThisFile ? nil : url.lastPathComponent)
    }

    func localCommand(for target: String) -> String { template(for: target).command }

    /// Запоминает правку; текст, совпадающий с исходным, правкой не считается.
    func setDraft(_ text: String?, for key: String, original: String) {
        guard let text, text != original else {
            if commandDrafts[key] != nil { commandDrafts[key] = nil }
            return
        }
        if draft(for: key) == text { return }
        // Запоминаем имена подстановок при первой правке. Их значения читаются только при запуске.
        var value: CustomCommand
        if let current = commandDrafts[key] {
            value = current
        } else if let id = Self.commandID(fromTag: key) {
            guard let saved = customCommand(id: id) else { return }
            value = saved
        } else {
            value = template(for: key)
        }
        value.update(name: value.name, command: text)
        commandDrafts[key] = value
    }

    /// Текст черновика не попадает в историю. Повтор возможен, пока эта версия доступна.
    func resolveRun(_ request: RunRequest) -> RunRequest? {
        if let saved = memory.resolvingCommand(request) { return saved }
        guard let version = request.commandVersion,
              let (key, draft) = commandDrafts.first(where: { $0.value.version == version }),
              draft.isRunnable else { return nil }
        var result = memory.request(for: draft)
        if Self.commandID(fromTag: key) == nil { result.baseTarget = key }
        return result
    }

    /// Запуск цели с учётом правки: изменённая команда или обычный запуск цели.
    func runTarget(_ name: String, focusInput: Bool = true, askFirst: Bool = false) {
        if let draft = commandDrafts[name] {
            guard draft.isRunnable else { return NSSound.beep() }
            run(draft.request, focusInput: focusInput, askFirst: askFirst)
        } else {
            run(name, focusInput: focusInput, askFirst: askFirst)
        }
    }

    /// Своя команда с несохранённой правкой (если есть).
    func editedCommand(id: UUID) -> CustomCommand? {
        commandDrafts[Self.commandTag(id)] ?? customCommand(id: id)
    }

    /// Сохраняет правку своей команды.
    func saveDraft(ofCommand id: UUID) {
        guard let edited = commandDrafts.removeValue(forKey: Self.commandTag(id)) else { return }
        updateMemory { memory in
            guard let i = memory.customCommands.firstIndex(where: { $0.id == id }) else { return }
            memory.customCommands[i] = edited
        }
    }

    /// Сохраняет правку отдельно, вместе с исходной целью и привязками параметров.
    func saveDraftAsNew(for key: String, name: String) {
        guard var draft = commandDrafts.removeValue(forKey: key) else { return }
        draft.id = UUID()
        draft.name = name
        _ = addCustomCommand(draft)
    }

    // MARK: - Свои команды

    var customCommands: [CustomCommand] { memory.customCommands }

    func customCommand(id: UUID) -> CustomCommand? {
        memory.customCommands.first { $0.id == id }
    }

    /// Добавляет команду и выбирает её в списке.
    @discardableResult
    func addCustomCommand(name: String = "", command: String = "make ") -> CustomCommand {
        addCustomCommand(CustomCommand(name: name, command: command))
    }

    @discardableResult
    func addCustomCommand(basedOn target: String) -> CustomCommand {
        addCustomCommand(template(for: target))
    }

    private func addCustomCommand(_ new: CustomCommand) -> CustomCommand {
        updateMemory { $0.customCommands.append(new) }
        selection = Self.commandTag(new.id)
        return new
    }

    func updateCustomCommand(_ command: CustomCommand) {
        commandDrafts[Self.commandTag(command.id)]?.name = command.name
        updateMemory { memory in
            guard let i = memory.customCommands.firstIndex(where: { $0.id == command.id }) else { return }
            memory.customCommands[i].update(name: command.name, command: command.command)
        }
    }

    func deleteCustomCommand(id: UUID) {
        if selection == Self.commandTag(id) { selection = Self.overviewTag }
        commandDrafts[Self.commandTag(id)] = nil
        updateMemory { $0.customCommands.removeAll { $0.id == id } }
    }

    func runCustomCommand(id: UUID) {
        guard let command = editedCommand(id: id), command.isRunnable else { return NSSound.beep() }
        run(command.request, focusInput: true)
    }

    // MARK: - Терминал и Finder

    /// Открывает папку Makefile в Терминале (или в терминале, выбранном в настройках).
    func openInTerminal() {
        TerminalLauncher.open(folder)
    }

    func revealInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    private func updateMemory(_ change: (inout ProjectMemory) -> Void) {
        var copy = memory
        change(&copy)
        guard copy != memory else { return }
        memory = copy
        // Поле параметра меняет память на каждый символ: на диск пишем не чаще раза в полсекунды.
        if store?.defaults != nil { ProjectMemoryStore.saveSoon(copy, for: url) }
    }

    func stopAll() {
        runs.filter { $0.state.isActive || $0.processAlive }.forEach { $0.stop() }
    }

    func clearFinishedRuns() {
        runs.removeAll { !$0.state.isActive && !$0.processAlive }
        if activeRun == nil { activeRunID = runs.first?.id }
    }

    // MARK: - Загрузка

    /// Разрешить чтение. «Доверять и показать» ждёт именно эту загрузку, поскольку
    /// следующая уже может относиться к другому содержимому или разрешению.
    @discardableResult
    func trust(showCommandsFor target: String? = nil) -> Task<Void, Never>? {
        guard !isClosed else { return nil }
        store?.trust(url)
        isTrusted = true
        let requested = generation
        return Task {
            guard generation == requested else { return }
            let loaded = await reload()
            if loaded, let target { await dryRun(target) }
        }
    }

    /// Доверие сброшено в настройках: больше не запускаем make для чтения файла.
    func revokeTrust() {
        guard isTrusted else { return }
        isTrusted = false
        generation += 1
        watchIncludes([:])
        Task { await reload() }
    }

    /// Возвращает true, если прочитанный файл всё ещё актуален.
    @discardableResult
    func reload() async -> Bool {
        await reload(recheckIncludes: true)
    }

    private func reload(recheckIncludes: Bool) async -> Bool {
        guard !isClosed, !Task.isCancelled else { return false }
        generation += 1
        let myGeneration = generation
        isLoading = true
        defer {
            if generation == myGeneration {
                isLoading = false
                checkPendingChanges()
            }
        }

        let fileURL = url, monitored = recheckIncludes ? Array(includeWatchers.keys) : []
        let (parsedOrNil, chosen, fingerprint, initial) = await Task.detached(priority: .userInitiated) {
            var initial: [String: Int] = [:]
            for path in monitored {
                initial[path] = Self.readText(URL(fileURLWithPath: path))?.hashValue
            }
            let text = Self.readText(fileURL)
            return (text.map(MakefileParser.parse), Self.makeChoosesFile(fileURL), text?.hashValue, initial)
        }.value
        guard generation == myGeneration, !Task.isCancelled else { return false }
        fingerprints[url.path] = fingerprint
        makeChoosesThisFile = chosen
        guard var parsed = parsedOrNil else {
            loadError = L("Не удалось прочитать файл %@", url.lastPathComponent)
            // Идущие пробные прогоны и вычисления отбросят результат (поколение сменилось): сбрасываем их
            // здесь, иначе они навсегда остались бы «в работе».
            dryRuns = [:]
            evaluated = [:]
            return false
        }
        loadError = nil

        // Цели из include-файлов и вычисляемые цели знает только сам make. Но make, читая файл,
        // выполняет `$(shell ...)` и пересобирает подключаемые файлы, то есть запускает их рецепты.
        // Поэтому `make -p` — только после явного разрешения.
        var useDatabase = false
        var dbError: String?
        if isTrusted {
            let db = await MakeDatabase.load(makefile: url)
            guard generation == myGeneration, !Task.isCancelled else { return false }
            useDatabase = db.error == nil
            dbError = db.error
            // Слияние читает include-файлы: не на главном потоке.
            let dir = folder, mainFile = url, before = parsed
            let (merged, files, missing) = await Task.detached(priority: .userInitiated) {
                var merged = before
                // make сам может перезаписать include при чтении. Запоминаем состояние
                // после make, в том числе для файлов, содержащих только переменные.
                var files: [String: Int] = [:]
                var missing = Set<String>()
                DatabaseMerge.merge(db, into: &merged, folder: dir, mainFile: mainFile) { file in
                    let text = Self.readText(file)
                    files[file.standardizedFileURL.path] = text?.hashValue
                    return text
                }
                let paths = Set(db.entries.compactMap(\.sourceFile) + merged.includes)
                for path in paths where !path.contains("$") {
                    let file = URL(fileURLWithPath: path, relativeTo: dir).standardizedFileURL
                    if file.path != mainFile.path, files[file.path] == nil {
                        files[file.path] = Self.readText(file)?.hashValue
                        // FileWatcher переоткроет отсутствующий обязательный include при его появлении.
                        // Для необязательных include без ошибки не запускаем постоянный опрос.
                        if files[file.path] == nil, db.error?.contains(path) == true,
                           !FileManager.default.fileExists(atPath: file.path) {
                            missing.insert(file.path)
                        }
                    }
                }
                return (merged, files, missing)
            }.value
            guard generation == myGeneration, !Task.isCancelled else { return false }
            // Если во время долгого make появилось новое содержимое, он мог прочитать
            // ещё старое. Повторяем один раз: генераторы с меняющейся меткой времени
            // иначе заставили бы повторять чтение бесконечно.
            if recheckIncludes && files.contains(where: { path, current in
                initial[path] != current && fingerprints[path] != nil && fingerprints[path] != current
            }) {
                return await reload(recheckIncludes: false)
            }
            parsed = merged
            watchIncludes(files, missing: missing)
        } else {
            // Без make цели из include-файлов не показываются, и следить за ними незачем.
            watchIncludes([:])
        }

        targets = parsed.targets
        variables = parsed.variables
        defaultGoal = parsed.defaultGoal
        includes = parsed.includes
        usedMakeDatabase = useDatabase
        databaseError = dbError
        databaseNeedsTrust = !isTrusted && (!parsed.includes.isEmpty || parsed.targets.isEmpty)
        dryRuns = [:]
        evaluated = [:]
        return true
    }

    private func observe(_ file: URL) -> FileWatcher {
        FileWatcher(url: file) { [weak self] in
            guard let self, !self.isClosed else { return }
            self.pendingChanges.insert(file.path)
            self.checkPendingChanges()
        }
    }

    /// Во время загрузки собираем события. Сравнение после неё отсеивает записи
    /// самого make и не запускает ещё один make параллельно с предыдущим.
    private func checkPendingChanges() {
        guard !isClosed, !isLoading, !pendingChanges.isEmpty else { return }
        let paths = pendingChanges, known = fingerprints, requested = generation
        pendingChanges.removeAll()
        Task {
            let changed = await Task.detached(priority: .utility) {
                paths.contains { Self.readText(URL(fileURLWithPath: $0))?.hashValue != known[$0] }
            }.value
            if changed, generation == requested { await reload() }
        }
    }

    private func watchIncludes(_ files: [String: Int], missing: Set<String> = []) {
        let wanted = Set(files.keys).union(missing)
        for (path, watcher) in includeWatchers where !wanted.contains(path) {
            watcher.stop()
            includeWatchers[path] = nil
            fingerprints[path] = nil
            pendingChanges.remove(path)
        }
        for path in wanted where path != url.path {
            fingerprints[path] = files[path]
            if includeWatchers[path] == nil {
                includeWatchers[path] = observe(URL(fileURLWithPath: path))
            }
        }
    }

    /// Просит make вычислить значение переменной. make читает Makefile целиком, поэтому только после доверия.
    func evaluate(_ name: String, for target: String) async {
        guard isTrusted else { return }
        let myGeneration = generation
        let token = UUID()
        evaluated[target, default: [:]][name] = .running(token)
        let result = await MakeVariableEvaluator.evaluate(name, makefile: url, variables: parameters(for: target).variables)
        guard isTrusted, generation == myGeneration, evaluated[target]?[name] == .running(token) else { return }
        switch result {
        case let .success(value): evaluated[target]?[name] = .value(value)
        case let .failure(error): evaluated[target]?[name] = .failed(error.localizedDescription)
        }
    }

    /// «Показать команды»: make -n читает Makefile (выполняет `$(shell …)`), поэтому для недоверенного
    /// файла сначала спрашиваем — как для `make -p` и «Вычислить».
    func requestDryRun(_ target: String) {
        guard !isClosed else { return }
        guard !isTrusted else {
            let requested = generation
            Task { if generation == requested { await dryRun(target) } }
            return
        }
        let alert = NSAlert()
        alert.messageText = L("Доверять этому Makefile?")
        alert.informativeText = L("Чтобы показать команды, make прочитает «%@» целиком и выполнит вызовы $(shell …) в нём. После этого make будет читать файл и для списка целей из подключённых файлов. Отозвать доверие можно в настройках.", url.lastPathComponent)
        alert.addButton(withTitle: L("Доверять и показать"))
        alert.addButton(withTitle: L("Отмена"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        trust(showCommandsFor: target)
    }

    /// `make -n` с параметрами запуска цели: показывает команды, не выполняя их.
    /// Внимание: make при этом читает Makefile (`$(shell ...)`, пересборка include)
    /// и выполняет строки с `$(MAKE)` или `+`.
    func dryRun(_ target: String) async {
        guard isTrusted, !isClosed, !Task.isCancelled else { return }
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
        if request.isShell {
            // Все части скрипта выполняются только после успешного перехода в папку.
            let shell = RunSession.commandShell(ProcessInfo.processInfo.environment["SHELL"])
            let args = request.shellArguments(executable: shell).map(Self.shellQuote)
            return "(cd " + Self.shellQuote(folder.path) + " && " + args.joined(separator: " ") + ")"
        }
        var parts = ["make", "-C", Self.shellQuote(folder.path)]
        if !makeChoosesThisFile {
            parts += ["-f", Self.shellQuote(url.lastPathComponent)]
        }
        parts += request.makeArguments.map(Self.shellQuote)
        return parts.joined(separator: " ")
    }

    /// Выберет ли make этот файл сам, без `-f` (GNUmakefile → makefile → Makefile).
    /// Читает папку, поэтому считается при перечитывании файла, а не при каждой перерисовке.
    nonisolated static func makeChoosesFile(_ url: URL) -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)) ?? []
        return ["GNUmakefile", "makefile", "Makefile"].first { names.contains($0) } == url.lastPathComponent
    }

    /// Больше этого Makefile не читается: такой файл — почти наверняка не Makefile.
    nonisolated static let maxFileSize = 10 * 1024 * 1024

    nonisolated static func readText(_ url: URL) -> String? {
        // Только обычный файл разумного размера (ссылки разрешаются): ссылка на /dev/zero съела бы память,
        // а именованный канал навсегда занял бы поток.
        var info = stat()
        guard stat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_size <= Int64(maxFileSize)
        else { return nil }
        return (try? String(contentsOf: url, encoding: .utf8))
            ?? (try? String(contentsOf: url, encoding: .isoLatin1))
    }

    nonisolated static func shellQuote(_ s: String) -> String {
        ShellQuote.quote(s)
    }
}
