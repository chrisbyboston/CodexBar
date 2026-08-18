import AppKit

@MainActor
struct SettingsWindowOpener {
    enum Outcome: Equatable {
        case presenter
        case settingsSelector
        case preferencesSelector
        case failed
    }

    private let prepare: @MainActor () -> Void
    private let present: @MainActor () -> Bool
    private let sendAction: @MainActor (Selector) -> Bool

    init(
        prepare: @escaping @MainActor () -> Void = {},
        present: @escaping @MainActor () -> Bool = { false },
        sendAction: @escaping @MainActor (Selector) -> Bool)
    {
        self.prepare = prepare
        self.present = present
        self.sendAction = sendAction
    }

    static func live() -> Self {
        Self(
            prepare: {
                DockIconController.shared.prepareToOpenSettings()
            },
            present: {
                SettingsWindowPresentationRegistry.shared.present()
            },
            sendAction: { selector in
                NSApp.sendAction(selector, to: nil, from: nil)
            })
    }

    func open() -> Outcome {
        self.prepare()
        if self.present() {
            return .presenter
        }
        if self.sendAction(Selector(("showSettingsWindow:"))) {
            return .settingsSelector
        }
        if self.sendAction(Selector(("showPreferencesWindow:"))) {
            return .preferencesSelector
        }
        return .failed
    }
}

@MainActor
protocol SettingsWindowPresenting: AnyObject {
    func presentSettingsWindow() -> Bool
}

@MainActor
final class SettingsWindowPresentationRegistry {
    static let shared = SettingsWindowPresentationRegistry()

    weak var presenter: (any SettingsWindowPresenting)?

    func present() -> Bool {
        self.presenter?.presentSettingsWindow() ?? false
    }
}

@MainActor
final class SettingsWindowPresenter {
    typealias WindowControllerFactory = @MainActor () -> NSWindowController?
    typealias WindowPresentation = @MainActor (NSWindow) -> Void

    private let makeWindowController: WindowControllerFactory
    private let presentWindow: WindowPresentation
    private var windowController: NSWindowController?
    private var window: NSWindow?

    init(
        makeWindowController: @escaping WindowControllerFactory,
        presentWindow: @escaping WindowPresentation = { window in
            DockIconController.shared.registerSettingsWindow(window)
            SettingsWindowStageBehavior.present(window)
        })
    {
        self.makeWindowController = makeWindowController
        self.presentWindow = presentWindow
    }

    @discardableResult
    func present() -> Bool {
        if self.window == nil {
            let windowController = self.makeWindowController()
            self.windowController = windowController
            self.window = windowController?.window
        }
        guard let window else { return false }

        self.presentWindow(window)
        return window.isVisible
    }
}
