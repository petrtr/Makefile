import Foundation
import MakeRunnerCore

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
