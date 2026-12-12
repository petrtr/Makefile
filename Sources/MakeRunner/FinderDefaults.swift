import AppKit
import UniformTypeIdentifiers

/// Двойной клик по Makefile в Finder.
///
/// У Makefile и GNUmakefile нет расширения, поэтому назначить приложение «для всех таких файлов»
/// нельзя: Finder считает их просто документами, как и любой файл без расширения. Вместо этого
/// MakeRunner назначает себя для каждого открытого в нём файла (как «Открыть с помощью» без
/// «Изменить всё»), а для файлов *.mk — для всего типа.
@MainActor
enum FinderDefaults {
    /// Ключ настройки: назначать MakeRunner для каждого открытого в нём Makefile.
    static let autoAssignKey = "assignOpenedMakefilesInFinder"

    static var autoAssign: Bool {
        UserDefaults.standard.object(forKey: autoAssignKey) as? Bool ?? true
    }

    /// Пакет приложения. При запуске без .app (swift run) назначать нечего.
    static var appURL: URL? {
        let url = Bundle.main.bundleURL
        return url.pathExtension == "app" ? url : nil
    }

    /// Тип файлов *.mk, как его знает macOS.
    static var mkType: UTType {
        UTType(filenameExtension: "mk", conformingTo: .data) ?? UTType("public.make-source") ?? .data
    }

    /// Вызывается при открытии файла: следующий двойной клик по нему откроет MakeRunner.
    static func noteOpened(_ file: URL) {
        guard autoAssign else { return }
        Task { await assign([file]) }
    }

    /// Назначает MakeRunner для этих файлов. Возвращает, сколько назначено.
    @discardableResult
    static func assign(_ files: [URL]) async -> Int {
        guard let app = appURL else { return 0 }
        var count = 0
        for file in files where FileManager.default.fileExists(atPath: file.path) {
            if isDefault(app, for: file) {
                count += 1
                continue
            }
            // Файл только для чтения или на сетевом диске: Finder откроет его как раньше.
            if (try? await NSWorkspace.shared.setDefaultApplication(at: app, toOpenFileAt: file)) != nil {
                count += 1
            }
        }
        return count
    }

    /// Делает MakeRunner приложением по умолчанию для всех файлов *.mk.
    static func assignMkFiles() async throws {
        guard let app = appURL else { return }
        try await NSWorkspace.shared.setDefaultApplication(at: app, toOpen: mkType)
    }

    /// Открывает ли MakeRunner файлы *.mk по умолчанию.
    static var ownsMkFiles: Bool {
        guard let app = appURL, let current = NSWorkspace.shared.urlForApplication(toOpen: mkType) else { return false }
        return same(app, current)
    }

    /// Имя приложения, которое сейчас открывает *.mk.
    static var mkHandlerName: String? {
        NSWorkspace.shared.urlForApplication(toOpen: mkType).map {
            FileManager.default.displayName(atPath: $0.path)
        }
    }

    private static func isDefault(_ app: URL, for file: URL) -> Bool {
        guard let current = NSWorkspace.shared.urlForApplication(toOpen: file) else { return false }
        return same(app, current)
    }

    private static func same(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.resolvingSymlinksInPath() == b.standardizedFileURL.resolvingSymlinksInPath()
    }
}
