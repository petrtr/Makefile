import Foundation

/// Цель Makefile, как её видит пользователь.
struct MakeTarget: Identifiable, Hashable {
    var id: String { name }
    let name: String
    /// Описание из `target: ## текст` или из комментариев над целью.
    var description: String?
    var dependencies: [String] = []
    /// Строки рецепта без ведущего таба.
    var recipe: [String] = []
    var isPhony = false
    /// Номер строки (с 1) в файле, где описана цель.
    var line: Int?
    /// Include-файл, где описана цель; nil — основной Makefile.
    var sourceFile: String?
    /// Раздел из комментария `##@ Название`.
    var section: String?
    /// Переменные только для этой цели: `target: VAR = value`.
    var targetVariables: [String] = []

    /// true, если цель пришла из include-файла.
    var fromInclude: Bool { sourceFile != nil }
}

/// Переменная, которую можно переопределить при запуске (`make VAR=...`).
struct MakeVariable: Identifiable, Hashable {
    /// Переменная может присваиваться несколько раз (`+=`, ветки ifeq), поэтому id включает строку.
    var id: String { "\(name)@\(line)" }
    let name: String
    /// Оператор присваивания: `?=`, `:=`, `=`, `+=` и т.п.
    let op: String
    let value: String
    var description: String?
    var line: Int
    /// `?=` — значение по умолчанию, его обычно и переопределяют.
    var isOverridable: Bool { op == "?=" }
}

struct ParsedMakefile {
    var targets: [MakeTarget] = []
    var variables: [MakeVariable] = []
    /// Цель, которая выполнится при запуске `make` без аргументов.
    var defaultGoal: String?
    /// true, если цель по умолчанию задана явно через `.DEFAULT_GOAL`.
    var defaultGoalIsExplicit = false
    var includes: [String] = []
}
