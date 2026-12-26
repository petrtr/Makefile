import AppKit
import SwiftUI

/// Команды меню адресованы главному окну AppKit. Сворачивание и смена проекта
/// не закрывают окно, поэтому отслеживаем willClose, а не исчезновение содержимого.
struct WindowEvents: NSViewRepresentable {
    let id: UUID
    let store: AppStore

    func makeNSView(context: Context) -> Observer {
        Observer(id: id, store: store)
    }

    func updateNSView(_ view: Observer, context: Context) {}

    final class Observer: NSView {
        private static let windows = NSMapTable<NSUUID, NSWindow>.strongToWeakObjects()

        static func window(for id: UUID) -> NSWindow? {
            windows.object(forKey: id as NSUUID)
        }

        private let id: UUID
        private let store: AppStore

        init(id: UUID, store: AppStore) {
            self.id = id
            self.store = store
            super.init(frame: .zero)
        }

        required init?(coder: NSCoder) { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            let center = NotificationCenter.default
            center.removeObserver(self)
            guard let window else { return }
            // При запуске через Finder SwiftUI может создать и окно для URL, и обычное
            // стартовое с тем же ID. Второе не должно закрывать проекты первого.
            if let existing = Self.window(for: id), existing !== window {
                DispatchQueue.main.async { [weak window] in window?.close() }
                return
            }
            Self.windows.setObject(window, forKey: id as NSUUID)
            center.addObserver(self, selector: #selector(activate), name: NSWindow.didBecomeMainNotification, object: window)
            center.addObserver(self, selector: #selector(willClose), name: NSWindow.willCloseNotification, object: window)
            if window.isMainWindow { activate() }
        }

        @objc private func activate() { store.activateWindow(id) }

        @objc private func willClose() {
            Self.windows.removeObject(forKey: id as NSUUID)
            if !AppDelegate.isTerminating { store.closeWindow(id) }
        }
    }
}
