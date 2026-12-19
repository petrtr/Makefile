import Foundation

/// Цель Makefile, как её видит пользователь.
public struct MakeTarget: Identifiable, Hashable {
    public var id: String { name }
    public let name: String
    /// Описание из `target: ## текст` или из комментариев над целью.
    public var description: String?
    public var dependencies: [String] = []
    /// Строки рецепта без ведущего таба.
    public var recipe: [String] = []
    public var isPhony = false
    /// Номер строки (с 1) в файле, где описана цель.
    public var line: Int?
    /// Include-файл, где описана цель; nil — основной Makefile.
    public var sourceFile: String?
    /// Раздел из комментария `##@ Название`.
    public var section: String?
    /// Переменные только для этой цели: `target: VAR = value`.
    public var targetVariables: [String] = []
    /// make не знает эту цель: её правило в ветке условия (`ifdef CI`), которая сейчас не выполняется.
    /// Определяется только для доверенных файлов (по базе `make -p`).
    public var unknownToMake = false

    public init(name: String, description: String? = nil, dependencies: [String] = [], recipe: [String] = [],
                isPhony: Bool = false, line: Int? = nil, sourceFile: String? = nil, section: String? = nil,
                targetVariables: [String] = []) {
        self.name = name
        self.description = description
        self.dependencies = dependencies
        self.recipe = recipe
        self.isPhony = isPhony
        self.line = line
        self.sourceFile = sourceFile
        self.section = section
        self.targetVariables = targetVariables
    }

    /// true, если цель пришла из include-файла.
    public var fromInclude: Bool { sourceFile != nil }
}

/// Переменная, которую можно переопределить при запуске (`make VAR=...`).
public struct MakeVariable: Identifiable, Hashable {
    /// Переменная может присваиваться несколько раз (`+=`, ветки ifeq), поэтому id включает строку.
    public var id: String { "\(name)@\(line)" }
    public let name: String
    /// Оператор присваивания: `?=`, `:=`, `=`, `+=` и т.п.
    public let op: String
    public let value: String
    public var description: String?
    public var line: Int
    public init(name: String, op: String, value: String, description: String? = nil, line: Int) {
        self.name = name
        self.op = op
        self.value = value
        self.description = description
        self.line = line
    }

    /// `?=` — значение по умолчанию, его обычно и переопределяют.
    public var isOverridable: Bool { op == "?=" }
}

public struct ParsedMakefile {
    /// У цели может быть отдельное правило в каждой ветке условия. Строка рецепта
    /// из базы make позволяет выбрать объявление и описание активного правила.
    struct Rule {
        let line: Int
        let description: String?
        let section: String?
    }

    typealias Rules = [String: [Rule]]
    var rules = Rules()

    public var targets: [MakeTarget] = []
    public var variables: [MakeVariable] = []
    /// Цель, которая выполнится при запуске `make` без аргументов.
    public var defaultGoal: String?
    /// true, если цель по умолчанию задана явно через `.DEFAULT_GOAL`.
    public var defaultGoalIsExplicit = false
    public var includes: [String] = []

    public init() {}
}
