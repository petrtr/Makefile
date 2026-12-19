import Foundation

/// Следит за файлом: сообщает об изменении (с задержкой, чтобы склеить серию записей).
/// Редакторы часто сохраняют «заменой файла», поэтому после удаления/переименования
/// наблюдение переоткрывается.
@MainActor
final class FileWatcher {
    private let url: URL
    private let onChange: () -> Void
    private var source: DispatchSourceFileSystemObject?
    private var pending: DispatchWorkItem?
    private var stopped = false

    init(url: URL, onChange: @escaping () -> Void) {
        self.url = url
        self.onChange = onChange
        start()
    }

    deinit {
        source?.cancel()
    }

    func stop() {
        stopped = true
        pending?.cancel()
        source?.cancel()
        source = nil
    }

    /// `missing` — прошлая попытка не нашла файл: когда он появится, об этом надо сообщить
    /// (например, после `git checkout` ветки без Makefile и обратно).
    private func start(missing: Bool = false) {
        guard !stopped else { return }
        // O_CLOEXEC: дескриптор наблюдения не должен доставаться запускаемым командам.
        let fd = open(url.path, O_EVTONLY | O_CLOEXEC)
        guard fd >= 0 else {
            // Файл временно отсутствует (сохранение заменой) — попробуем ещё раз.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.start(missing: true) }
            return
        }
        if missing { scheduleChange() }
        let src = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd, eventMask: [.write, .extend, .delete, .rename, .attrib], queue: .main)
        src.setEventHandler { [weak self] in
            guard let self, let src = self.source else { return }
            let flags = src.data
            self.scheduleChange()
            if flags.contains(.delete) || flags.contains(.rename) {
                src.cancel()
                self.source = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.start() }
            }
        }
        src.setCancelHandler { close(fd) }
        source = src
        src.resume()
    }

    private func scheduleChange() {
        pending?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, !self.stopped else { return }
            self.onChange()
        }
        pending = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: item)
    }
}
