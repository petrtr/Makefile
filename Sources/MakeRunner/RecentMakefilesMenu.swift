import Foundation
import MakeRunnerCore
import SwiftUI

/// Папка открывает диалог выбора файла, стрелка рядом — меню недавних.
struct OpenMakefileMenu: View {
    let recent: [URL]
    let openPanel: () -> Void
    let openRecent: (URL) -> Void

    var body: some View {
        Menu {
            Button(L("Открыть Makefile…"), action: openPanel)
            Section(L("Открыть в новом окне")) {
                RecentMakefileItems(recent: recent, openRecent: openRecent)
            }
        } label: {
            Label(L("Открыть"), systemImage: "folder")
        } primaryAction: {
            openPanel()
        }
        .menuIndicator(.visible)
        .menuOrder(.fixed)
        .help(L("Открыть Makefile (⌘O)"))
    }
}

struct RecentMakefilesMenu: View {
    let recent: [URL]
    let openRecent: (URL) -> Void

    var body: some View {
        Menu(L("Открыть недавний в новом окне")) {
            RecentMakefileItems(recent: recent, openRecent: openRecent)
        }
        .disabled(recent.isEmpty)
    }
}

private struct RecentMakefileItems: View {
    let recent: [URL]
    let openRecent: (URL) -> Void

    var body: some View {
        if recent.isEmpty {
            Text(L("Нет недавних файлов"))
        }
        ForEach(recent, id: \.self) { url in
            Button(title(for: url)) { openRecent(url) }
        }
    }

    /// Обычно хватает «папка/файл». У одноимённых проектов показываем путь.
    private func title(for url: URL) -> String {
        let suffix = url.pathComponents.suffix(2)
        if suffix.first == "/" || recent.contains(where: { $0 != url && $0.pathComponents.suffix(2) == suffix }) {
            return (url.path as NSString).abbreviatingWithTildeInPath
        }
        return suffix.joined(separator: "/")
    }
}
