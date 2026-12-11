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

    public init(targets: [String], variables: [VariableOverride] = [], alwaysMake: Bool = false,
                keepGoing: Bool = false, jobs: Int? = nil) {
        self.targets = targets
        self.variables = variables
        self.alwaysMake = alwaysMake
        self.keepGoing = keepGoing
        self.jobs = jobs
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
        alwaysMake || keepGoing || (jobs ?? 1) > 1 || !effectiveVariables.isEmpty
    }

    /// Команда в том виде, как её набрал бы человек: `make -j4 PORT=9000 serve`.
    public var displayCommand: String {
        (["make"] + makeArguments.map(ShellQuote.quote)).joined(separator: " ")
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
    public var request: RunRequest
    public var startedAt: Date
    public var duration: TimeInterval
    public var outcome: Outcome

    public init(id: UUID = UUID(), request: RunRequest, startedAt: Date, duration: TimeInterval, outcome: Outcome) {
        self.id = id
        self.request = request
        self.startedAt = startedAt
        self.duration = duration
        self.outcome = outcome
    }
}

/// Что приложение помнит об одном Makefile: избранное, последние параметры, история.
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

    public init() {}

    private enum CodingKeys: String, CodingKey {
        case favorites, lastRequests, history, confirmation
    }

    /// Каждое поле необязательно: данные от старых версий приложения читаются без потерь.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        favorites = try c.decodeIfPresent([String].self, forKey: .favorites) ?? []
        lastRequests = try c.decodeIfPresent([String: RunRequest].self, forKey: .lastRequests) ?? [:]
        history = try c.decodeIfPresent([RunHistoryEntry].self, forKey: .history) ?? []
        confirmation = try c.decodeIfPresent([String: Bool].self, forKey: .confirmation) ?? [:]
    }

    /// Цели, которые что-то выкладывают или удаляют: по умолчанию перед ними спрашиваем.
    public static func defaultConfirmation(for target: String) -> Bool {
        let name = target.lowercased()
        let risky = ["deploy", "release", "publish", "prod", "destroy", "drop", "purge", "uninstall", "rollback"]
        return risky.contains { name.contains($0) }
    }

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
