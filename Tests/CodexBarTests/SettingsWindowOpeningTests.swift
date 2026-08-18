import AppKit
import Testing
@testable import CodexBar

@MainActor
struct SettingsWindowOpeningTests {
    private final class PresentationSpy: SettingsWindowPresenting {
        var result = false
        var presentationCount = 0

        func presentSettingsWindow() -> Bool {
            self.presentationCount += 1
            return self.result
        }
    }

    @Test
    func `presentation registry forwards without relying on the application delegate`() {
        let registry = SettingsWindowPresentationRegistry()
        let spy = PresentationSpy()
        spy.result = true
        registry.presenter = spy

        #expect(registry.present())
        #expect(spy.presentationCount == 1)
    }

    @Test
    func `app owned presenter opens first`() {
        var selectors: [String] = []
        var prepareCount = 0
        var presentCount = 0
        let opener = SettingsWindowOpener(
            prepare: { prepareCount += 1 },
            present: {
                presentCount += 1
                return true
            },
            sendAction: { selector in
                selectors.append(NSStringFromSelector(selector))
                return true
            })

        let outcome = opener.open()

        #expect(outcome == .presenter)
        #expect(prepareCount == 1)
        #expect(presentCount == 1)
        #expect(selectors.isEmpty)
    }

    @Test
    func `modern Settings action follows an unavailable presenter`() {
        var selectors: [String] = []
        var prepareCount = 0
        let opener = SettingsWindowOpener(
            prepare: { prepareCount += 1 },
            present: { false },
            sendAction: { selector in
                selectors.append(NSStringFromSelector(selector))
                return true
            })

        let outcome = opener.open()

        #expect(outcome == .settingsSelector)
        #expect(prepareCount == 1)
        #expect(selectors == ["showSettingsWindow:"])
    }

    @Test
    func `legacy Preferences action is the fallback`() {
        var selectors: [String] = []
        let opener = SettingsWindowOpener(
            present: { false },
            sendAction: { selector in
                let name = NSStringFromSelector(selector)
                selectors.append(name)
                return name == "showPreferencesWindow:"
            })

        let outcome = opener.open()

        #expect(outcome == .preferencesSelector)
        #expect(selectors == ["showSettingsWindow:", "showPreferencesWindow:"])
    }

    @Test
    func `unhandled Settings actions report failure`() {
        var selectors: [String] = []
        let opener = SettingsWindowOpener(
            present: { false },
            sendAction: { selector in
                selectors.append(NSStringFromSelector(selector))
                return false
            })

        let outcome = opener.open()

        #expect(outcome == .failed)
        #expect(selectors == ["showSettingsWindow:", "showPreferencesWindow:"])
    }

    @Test
    func `presenter creates one visible window and reopens it after close`() {
        var factoryCount = 0
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false)
        window.isReleasedWhenClosed = false
        let controller = NSWindowController(window: window)
        let presenter = SettingsWindowPresenter(
            makeWindowController: {
                factoryCount += 1
                return controller
            },
            presentWindow: { $0.orderFront(nil) })

        #expect(presenter.present())
        #expect(window.isVisible)
        #expect(factoryCount == 1)

        // AppKit may clear NSWindowController.window when a programmatic window closes.
        // The presenter must retain the actual window rather than relying on that weak lifecycle.
        controller.window = nil
        window.close()
        #expect(!window.isVisible)

        #expect(presenter.present())
        #expect(window.isVisible)
        #expect(factoryCount == 1)
        window.close()
    }

    @Test
    func `presenter reports a missing window`() {
        let presenter = SettingsWindowPresenter(makeWindowController: { nil })

        #expect(!presenter.present())
    }
}
