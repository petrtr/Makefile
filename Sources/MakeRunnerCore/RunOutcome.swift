import Foundation

/// Чем считать завершение запуска: остановкой пользователем или ошибкой.
public enum RunStopDecision {
    /// Сколько секунд после Ctrl+C выход с ошибкой ещё считается его следствием.
    public static let interruptWindow: TimeInterval = 5

    /// 128 + SIGINT: так завершается процесс, убитый Ctrl+C (make при Ctrl+C завершает себя тем же сигналом).
    public static let interruptedExitCode: Int32 = 130

    /// true — показать «Остановлено», false — «Ошибка, код N» (или успех при коде 0).
    /// - Parameters:
    ///   - stopRequested: пользователь нажал «Стоп» или «Завершить».
    ///   - lastInterrupt: когда в терминал последний раз ушёл Ctrl+C; nil — не уходил.
    ///   - exitedAt: когда завершился make.
    public static func isStopped(exitCode: Int32, stopRequested: Bool, lastInterrupt: Date?, exitedAt: Date) -> Bool {
        guard exitCode != 0 else { return false }
        if stopRequested { return true }
        guard let lastInterrupt else { return false }
        // Команда пережила Ctrl+C и упала намного позже — это её собственная ошибка.
        return exitCode == interruptedExitCode || exitedAt.timeIntervalSince(lastInterrupt) <= interruptWindow
    }
}
