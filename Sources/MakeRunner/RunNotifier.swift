import AppKit
import MakeRunnerCore
@preconcurrency import UserNotifications

/// Уведомления о завершении долгих запусков и значок с числом идущих команд на иконке в Dock.
@MainActor
enum RunNotifier {
    /// Запуски короче этого не заслуживают уведомления.
    static let minimumDuration: TimeInterval = 10

    /// Спрашивает разрешение на уведомления при первом запуске цели, пока приложение на экране:
    /// в момент завершения долгой команды оно обычно в фоне, и запрос там легко пропустить.
    static func requestAuthorizationIfNeeded() {
        guard !authorizationRequested, Bundle.main.bundleIdentifier != nil,
              Bundle.main.bundleURL.pathExtension == "app" else { return }
        authorizationRequested = true
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { _, _ in }
    }

    private static var authorizationRequested = false

    /// Сообщает о завершении, если запуск шёл долго, а пользователь в это время был в другом приложении.
    static func runFinished(_ run: RunSession, duration: TimeInterval, project: String) {
        guard duration >= minimumDuration, !NSApp.isActive else { return }
        NSApp.requestUserAttention(.informationalRequest)
        // Без .app (swift run) центра уведомлений нет: обращение к нему завершило бы приложение.
        guard Bundle.main.bundleIdentifier != nil, Bundle.main.bundleURL.pathExtension == "app" else { return }

        let content = UNMutableNotificationContent()
        content.title = title(for: run.state)
        content.subtitle = project
        content.body = "\(run.redactedCommandLine) · \(RunStatusView.duration(from: run.startedAt, to: run.endedAt ?? Date()))"
        content.sound = .default
        let request = UNNotificationRequest(identifier: run.id.uuidString, content: content, trigger: nil)

        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            switch settings.authorizationStatus {
            case .authorized, .provisional:
                center.add(request)
            case .notDetermined:
                center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    if granted { center.add(request) }
                }
            default:
                break
            }
        }
    }

    private static func title(for state: RunSession.State) -> String {
        switch state {
        case .finished(0): return L("Готово")
        case let .finished(code): return L("Ошибка, код %@", code)
        case .stopped: return L("Остановлено")
        case .failed: return L("Не удалось запустить")
        case .starting, .running: return L("Выполняется")
        }
    }

    /// Число идущих команд на иконке в Dock; пусто, когда ничего не идёт.
    /// Считается по всем живым запускам, в том числе из уже закрытых файлов.
    static func updateDockBadge() {
        let active = RunSession.alive.values.filter { $0.state.isActive }.count
        NSApp.dockTile.badgeLabel = active > 0 ? String(active) : nil
    }
}
