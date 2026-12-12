import AppKit
import MakeRunnerCore
import UniformTypeIdentifiers

/// Двойной клик по Makefile в Finder.
///
/// macOS узнаёт Makefile, GNUmakefile и *.mk как тип public.make-source (`mdls -name kMDItemContentType Makefile`),
/// хотя расширения у Makefile нет. По умолчанию этот тип обычно открывает Xcode: он объявляет его при установке.
/// MakeRunner может стать приложением по умолчанию для этого типа, как «Изменить всё» в свойствах файла.
@MainActor
enum FinderDefaults {
    /// Ключ: предложение стать приложением по умолчанию уже показывали.
    private static let offeredKey = "offeredDefaultForMakefiles"

    /// Пакет приложения. При запуске без .app (swift run) назначать нечего.
    static var appURL: URL? {
        let url = Bundle.main.bundleURL
        return url.pathExtension == "app" ? url : nil
    }

    /// Типы Makefile: public.make-source и, если macOS считает *.mk другим типом, ещё и его.
    static var types: [UTType] {
        let make = UTType("public.make-source") ?? .data
        var result = [make]
        if let mk = UTType(filenameExtension: "mk", conformingTo: .data), mk != make { result.append(mk) }
        return result
    }

    /// Открывает ли MakeRunner Makefile по умолчанию.
    static var isDefault: Bool {
        guard let app = appURL else { return false }
        return types.allSatisfy { type in
            NSWorkspace.shared.urlForApplication(toOpen: type).map { same($0, app) } ?? false
        }
    }

    /// Имя приложения, которое сейчас открывает Makefile.
    static var currentHandlerName: String? {
        NSWorkspace.shared.urlForApplication(toOpen: types[0]).map {
            FileManager.default.displayName(atPath: $0.path)
        }
    }

    /// Делает MakeRunner приложением по умолчанию для всех Makefile.
    static func makeDefault() async throws {
        guard let app = appURL else { return }
        for type in types {
            try await NSWorkspace.shared.setDefaultApplication(at: app, toOpen: type)
        }
    }

    /// Один раз после установки спрашивает, открывать ли Makefile в MakeRunner.
    static func offerOnce() {
        guard appURL != nil, !UserDefaults.standard.bool(forKey: offeredKey), !isDefault else { return }
        UserDefaults.standard.set(true, forKey: offeredKey)
        let alert = NSAlert()
        alert.messageText = L("Открывать Makefile в MakeRunner?")
        alert.informativeText = currentHandlerName.map {
            L("Сейчас двойной клик по Makefile в Finder открывает «%@». Изменить это можно и позже в настройках (⌘,).", $0)
        } ?? L("Двойной клик по Makefile в Finder будет открывать MakeRunner. Изменить это можно и позже в настройках (⌘,).")
        alert.addButton(withTitle: L("Открывать в MakeRunner"))
        alert.addButton(withTitle: L("Не сейчас"))
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        Task { try? await makeDefault() }
    }

    private static func same(_ a: URL, _ b: URL) -> Bool {
        a.standardizedFileURL.resolvingSymlinksInPath() == b.standardizedFileURL.resolvingSymlinksInPath()
    }
}
