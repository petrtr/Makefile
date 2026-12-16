import Foundation

/// Переопределение переменной при запуске: `make NAME=value`.
public struct VariableOverride: Codable, Hashable {
    public var name: String
    public var value: String

    public init(name: String, value: String) {
        self.name = name
        self.value = value
    }
}

/// Что запустить: цели, переменные и флаги make. Из этого строится командная строка.
public struct RunRequest: Codable, Hashable {
    /// Цели по порядку; пусто — цель по умолчанию.
    public var targets: [String]
    /// Переменные в порядке добавления. Неправильные имена при запуске пропускаются.
    public var variables: [VariableOverride]
    /// `-B`: пересобрать всё, даже актуальные цели.
    public var alwaysMake: Bool
    /// `-k`: не останавливаться на первой ошибке.
    public var keepGoing: Bool
    /// `-j N`: сколько задач выполнять параллельно; nil или 1 — по одной.
    public var jobs: Int?
    /// Своя команда оболочки вместо make: `make check 2>&1 | grep error: | tail -30`.
    /// Выполняется в папке Makefile; цели, переменные и флаги тогда не используются.
    public var shell: String?
    /// Название своей команды: подпись запуска в списке и имя файла при сохранении вывода.
    public var label: String?
    /// Цель, команду которой дописали перед запуском (`make check` → `make check | tail`): запуск
    /// показывается у этой цели.
    public var baseTarget: String?

    public init(targets: [String], variables: [VariableOverride] = [], alwaysMake: Bool = false,
                keepGoing: Bool = false, jobs: Int? = nil) {
        self.targets = targets
        self.variables = variables
        self.alwaysMake = alwaysMake
        self.keepGoing = keepGoing
        self.jobs = jobs
    }

    /// Запуск своей команды оболочки.
    public init(shell: String, label: String? = nil, baseTarget: String? = nil) {
        self.init(targets: [])
        self.shell = shell
        self.label = label
        self.baseTarget = baseTarget
    }

    /// Запуск своей команды, а не make.
    public var isShell: Bool { shell != nil }

    /// Совпадают ли запуски по существу: те же цели make или та же команда оболочки.
    /// Параметры не учитываются: идущий `make build` и `make -j4 build` — один и тот же запуск цели.
    public func sameRun(as other: RunRequest) -> Bool {
        shell == other.shell && (isShell || targets == other.targets)
    }

    public init(target: String) {
        self.init(targets: [target])
    }

    /// Главная цель — по ней запуск ищется в списке.
    public var primaryTarget: String { targets.first ?? "" }

    /// Переменные, которые реально уйдут в make: с правильным именем, последнее значение побеждает.
    public var effectiveVariables: [VariableOverride] {
        var seen = Set<String>()
        var result: [VariableOverride] = []
        for v in variables.reversed() where Self.isValidVariableName(v.name) && !seen.contains(v.name) {
            seen.insert(v.name)
            result.insert(v, at: 0)
        }
        return result
    }

    /// Аргументы make (после `-f файл`): флаги, затем переменные, затем цели.
    public var makeArguments: [String] {
        var args: [String] = []
        if alwaysMake { args.append("-B") }
        if keepGoing { args.append("-k") }
        if let jobs, jobs > 1 { args.append("-j\(jobs)") }
        args += effectiveVariables.map { "\($0.name)=\($0.value)" }
        args += targets
        return args
    }

    /// Аргументы пробного прогона: те же флаги и переменные, что у запуска, и `-n`.
    public var dryRunArguments: [String] { ["-n"] + makeArguments }

    /// Пробный прогон в том виде, как его набрал бы человек: `make -n PORT=9000 serve`.
    public var dryRunDisplayCommand: String {
        (["make"] + dryRunArguments.map(ShellQuote.quote)).joined(separator: " ")
    }

    /// Есть ли что-то кроме самих целей.
    public var hasOptions: Bool {
        guard !isShell else { return false }
        return alwaysMake || keepGoing || (jobs ?? 1) > 1 || !effectiveVariables.isEmpty
    }

    /// Команда в том виде, как её набрал бы человек: `make -j4 PORT=9000 serve`.
    public var displayCommand: String {
        if let shell { return shell }
        return (["make"] + makeArguments.map(ShellQuote.quote)).joined(separator: " ")
    }

    /// Значение переопределённой переменной или nil.
    public func value(for name: String) -> String? {
        variables.last { $0.name == name }?.value
    }

    /// Задать значение переменной; nil убирает переопределение.
    public mutating func setValue(_ value: String?, for name: String) {
        if let value {
            if let i = variables.lastIndex(where: { $0.name == name }) {
                variables[i].value = value
            } else {
                variables.append(VariableOverride(name: name, value: value))
            }
        } else {
            variables.removeAll { $0.name == name }
        }
    }

    /// Те же цели без переменных и флагов.
    public var withoutOptions: RunRequest { RunRequest(targets: targets) }

    /// Похоже ли имя на секрет: TOKEN, PASSWORD, SECRET, KEY и т.п. как слово имени
    /// (`GITHUB_TOKEN`, `db-password`, `AWS_SECRET_ACCESS_KEY`, `authToken`) или конец слова
    /// (`DBPASSWORD`, `AUTHTOKEN`). Их значения не пишутся в историю и не показываются в уведомлениях.
    public static func isSecretVariable(_ name: String) -> Bool {
        nameWords(name).contains { word in
            secretWords.contains(word) || secretSuffixes.contains { word.hasSuffix($0) }
        }
    }

    private static let secretWords: Set<String> = [
        "token", "password", "passwd", "pass", "secret", "key", "apikey", "credential", "credentials",
        "auth",
    ]
    /// Окончания слитных имён. Короткие `key` и `pass` сюда не входят: `monkey`, `bypass` — не секреты.
    private static let secretSuffixes = ["token", "password", "passwd", "secret", "apikey", "credential", "credentials"]

    /// Тот же запрос, но значения секретных переменных заменены на «•••»: для уведомлений и журналов.
    public var redactingSecrets: RunRequest {
        var shown = self
        for i in shown.variables.indices
        where Self.isSecretVariable(shown.variables[i].name) && !shown.variables[i].value.isEmpty {
            shown.variables[i].value = "•••"
        }
        return shown
    }

    /// Имя переменной, которое make поймёт в `NAME=value` из командной строки.
    /// make разрешает в именах почти всё (`image-tag`, `app.name`, `ПОРТ`), поэтому отсекаем только то,
    /// что меняет смысл аргумента: начальный `-` (флаг), пробелы, `=`, `:`, `#`, `$`, скобки,
    /// и `+`, `?`, `!` в конце (`A+=x` — это добавление к A, а `A!=cmd` выполняет команду).
    public static func isValidVariableName(_ name: String) -> Bool {
        guard !name.isEmpty, !name.hasPrefix("-") else { return false }
        if let last = name.last, "+?!".contains(last) { return false }
        return name.unicodeScalars.allSatisfy { c in
            !forbiddenInName.contains(c) && !CharacterSet.whitespacesAndNewlines.contains(c)
                && !CharacterSet.controlCharacters.contains(c)
        }
    }

    private static let forbiddenInName = CharacterSet(charactersIn: "=:#$(){}\\")

    private enum CodingKeys: String, CodingKey {
        case targets, variables, alwaysMake, keepGoing, jobs, shell, label, baseTarget
    }

    /// Каждое поле необязательно: новое поле в будущей версии не сделает сохранённые параметры нечитаемыми.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        targets = try c.decodeIfPresent([String].self, forKey: .targets) ?? []
        variables = try c.decodeIfPresent([VariableOverride].self, forKey: .variables) ?? []
        alwaysMake = try c.decodeIfPresent(Bool.self, forKey: .alwaysMake) ?? false
        keepGoing = try c.decodeIfPresent(Bool.self, forKey: .keepGoing) ?? false
        jobs = try c.decodeIfPresent(Int.self, forKey: .jobs)
        shell = try c.decodeIfPresent(String.self, forKey: .shell)
        label = try c.decodeIfPresent(String.self, forKey: .label)
        baseTarget = try c.decodeIfPresent(String.self, forKey: .baseTarget)
    }
}

/// Слова имени: разделители — всё, кроме букв и цифр, и переход от строчной буквы к заглавной.
/// `release-prod` → release, prod; `deployProd` → deploy, prod; `API_TOKEN` → api, token.
func nameWords(_ name: String) -> [String] {
    var words: [String] = []
    var current = ""
    var previousLower = false
    for c in name {
        if !(c.isLetter || c.isNumber) {
            if !current.isEmpty { words.append(current.lowercased()); current = "" }
            previousLower = false
            continue
        }
        if c.isUppercase && previousLower && !current.isEmpty {
            words.append(current.lowercased())
            current = ""
        }
        current.append(c)
        previousLower = c.isLowercase
    }
    if !current.isEmpty { words.append(current.lowercased()) }
    return words
}

/// Кавычки для показа команды в терминальном виде.
public enum ShellQuote {
    private static let safe = CharacterSet(
        charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-_./=+:@%,")

    public static func quote(_ s: String) -> String {
        if !s.isEmpty && s.unicodeScalars.allSatisfy({ safe.contains($0) }) { return s }
        return "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }
}

/// Запись в истории запусков.
public struct RunHistoryEntry: Codable, Hashable, Identifiable {
    public enum Outcome: Codable, Hashable {
        case succeeded
        case failed(Int32)
        case stopped
        case error(String)
    }

    public var id: UUID
    /// Что запускалось; значения секретных переменных (см. `RunRequest.isSecretVariable`) пустые.
    public var request: RunRequest
    public var startedAt: Date
    public var duration: TimeInterval
    public var outcome: Outcome
    /// Переменные, значения которых не сохранены. nil в записях старых версий.
    public var redactedVariables: [String]?

    /// Значения секретных переменных в запись не попадают: история хранится открытым текстом.
    public init(id: UUID = UUID(), request: RunRequest, startedAt: Date, duration: TimeInterval, outcome: Outcome) {
        self.id = id
        var stored = request
        var redacted: [String] = []
        for i in stored.variables.indices where RunRequest.isSecretVariable(stored.variables[i].name)
            && !stored.variables[i].value.isEmpty {
            stored.variables[i].value = ""
            if !redacted.contains(stored.variables[i].name) { redacted.append(stored.variables[i].name) }
        }
        self.request = stored
        self.startedAt = startedAt
        self.duration = duration
        self.outcome = outcome
        self.redactedVariables = redacted.isEmpty ? nil : redacted
    }

    /// Та же запись с вычищенными значениями секретов: для записей, сохранённых до появления вычистки
    /// или до расширения списка секретных имён.
    public func scrubbed() -> RunHistoryEntry {
        var entry = RunHistoryEntry(id: id, request: request, startedAt: startedAt, duration: duration, outcome: outcome)
        let old = redactedVariables ?? []
        let merged = old + (entry.redactedVariables ?? []).filter { !old.contains($0) }
        entry.redactedVariables = merged.isEmpty ? nil : merged
        return entry
    }

    public var hasRedactedVariables: Bool { !(redactedVariables ?? []).isEmpty }

    /// Команда для показа: вместо несохранённых значений — «•••».
    public var displayCommand: String {
        var shown = request
        for i in shown.variables.indices where redactedVariables?.contains(shown.variables[i].name) == true {
            shown.variables[i].value = "•••"
        }
        return shown.displayCommand
    }

    /// Запрос для повторного запуска: несохранённые значения берутся из текущих параметров цели,
    /// а переменные, которых там нет, не передаются.
    public func repeatRequest(current: RunRequest) -> RunRequest {
        guard let redacted = redactedVariables, !redacted.isEmpty else { return request }
        var result = request
        result.variables = result.variables.compactMap { v in
            guard redacted.contains(v.name) else { return v }
            return current.value(for: v.name).map { VariableOverride(name: v.name, value: $0) }
        }
        return result
    }
}

/// Своя команда оболочки, сохранённая для Makefile: `make check 2>&1 | grep error: | tail -30`.
public struct CustomCommand: Codable, Hashable, Identifiable {
    public var id: UUID
    public var name: String
    public var command: String

    public init(id: UUID = UUID(), name: String, command: String) {
        self.id = id
        self.name = name
        self.command = command
    }

    /// Название для показа: если пустое — сама команда.
    public var title: String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? command.trimmingCharacters(in: .whitespacesAndNewlines) : trimmed
    }

    /// Есть ли что запускать.
    public var isRunnable: Bool { !command.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    /// Запрос на запуск этой команды.
    public var request: RunRequest { RunRequest(shell: command, label: title) }
}

/// Что приложение помнит об одном Makefile: избранное, последние параметры, история, свои команды.
public struct ProjectMemory: Codable, Equatable {
    public static let historyLimit = 50

    public var favorites: [String] = []
    /// Последние параметры запуска по имени цели.
    public var lastRequests: [String: RunRequest] = [:]
    /// Новые запуски первыми.
    public var history: [RunHistoryEntry] = []
    /// Спрашивать ли перед запуском цели — только то, что пользователь поменял сам.
    /// Для остальных целей действует `defaultConfirmation(for:)`.
    public var confirmation: [String: Bool] = [:]
    /// Свои команды оболочки в порядке добавления.
    public var customCommands: [CustomCommand] = []

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case favorites, lastRequests, history, confirmation, customCommands
    }

    /// Каждое поле необязательно: данные от старых версий приложения читаются без потерь.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        favorites = try c.decodeIfPresent([String].self, forKey: .favorites) ?? []
        lastRequests = try c.decodeIfPresent([String: RunRequest].self, forKey: .lastRequests) ?? [:]
        // Запись, которую не удалось прочитать, пропускается, а не обнуляет всю историю. Записи старых
        // версий могли сохранить значения секретов: вычищаем их при чтении.
        history = (try c.decodeIfPresent([Lossy<RunHistoryEntry>].self, forKey: .history) ?? [])
            .compactMap { $0.value?.scrubbed() }
        confirmation = try c.decodeIfPresent([String: Bool].self, forKey: .confirmation) ?? [:]
        customCommands = (try c.decodeIfPresent([Lossy<CustomCommand>].self, forKey: .customCommands) ?? [])
            .compactMap(\.value)
    }

    /// Цели, которые что-то выкладывают или удаляют: по умолчанию перед ними спрашиваем.
    /// Сравниваются слова имени (`release-prod`, `db:drop`, `deployProd`), а не подстроки:
    /// `product-build`, `reproduce` и `dropdown` подтверждения не требуют.
    public static func defaultConfirmation(for target: String) -> Bool {
        words(of: target).contains { riskyWords.contains($0) }
    }

    private static let riskyWords: Set<String> = [
        "deploy", "deployment", "release", "publish", "prod", "production", "destroy", "drop", "purge",
        "uninstall", "rollback",
    ]

    /// Слова имени (см. `nameWords`).
    static func words(of name: String) -> [String] { nameWords(name) }

    /// Спрашивать ли перед запуском цели.
    public func needsConfirmation(_ target: String) -> Bool {
        confirmation[target] ?? Self.defaultConfirmation(for: target)
    }

    public mutating func setNeedsConfirmation(_ value: Bool, for target: String) {
        confirmation[target] = value == Self.defaultConfirmation(for: target) ? nil : value
    }

    public func isFavorite(_ target: String) -> Bool { favorites.contains(target) }

    public mutating func toggleFavorite(_ target: String) {
        if let i = favorites.firstIndex(of: target) { favorites.remove(at: i) } else { favorites.append(target) }
    }

    /// Параметры для цели: последние сохранённые или пустые.
    public func request(for target: String) -> RunRequest {
        lastRequests[target] ?? RunRequest(target: target)
    }

    /// Запоминает параметры; запрос без параметров не хранится.
    public mutating func setRequest(_ request: RunRequest, for target: String) {
        lastRequests[target] = request.hasOptions || request.variables.contains(where: { !$0.name.isEmpty })
            ? request : nil
    }

    public mutating func record(_ entry: RunHistoryEntry) {
        history.insert(entry, at: 0)
        if history.count > Self.historyLimit { history.removeLast(history.count - Self.historyLimit) }
    }
}

/// Элемент массива, который при ошибке чтения становится nil, а не роняет весь массив.
struct Lossy<Value: Decodable>: Decodable {
    let value: Value?

    init(from decoder: Decoder) throws {
        value = try? decoder.singleValueContainer().decode(Value.self)
    }
}
