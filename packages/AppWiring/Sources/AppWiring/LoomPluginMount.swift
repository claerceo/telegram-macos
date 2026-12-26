import Foundation
import InputDataUI
import LoomCore
import LoomPlugins
import LoomUI
import PlatformServices
import Strings
import SwiftSignalKit
import TelegramContext
import TelegramTheme

public final class PluginMount: LoomScreenLibrary {
    public weak var screen: LoomScreenController?
    private weak var context: (any AppAccountContext)?
    weak var widgets: TelegramLoomPluginAccount?
    private let item: LoomPluginContribution?
    private var session: LoomPluginSession?
    private var widgetView: LoomView?
    private let appearance = MetaDisposable()
    private static let arrowKeys: [KeyboardKey] = [.UpArrow, .DownArrow, .LeftArrow, .RightArrow]
    public private(set) var page: LoomPluginPage?
    public var onEnded: (() -> Void)?

    public init(_ context: any AppAccountContext, item: LoomPluginContribution? = nil, page: LoomPluginPage? = nil) {
        self.context = context
        self.item = item
        self.page = page
    }

    deinit {
        appearance.dispose()
        release()
    }

    public static func binding(_ controller: LoomScreenHost?) -> PluginMount? {
        (controller as? LoomScreenController)?.host()
    }

    public static func emptyPane(_ controller: LoomScreenHost?) -> PluginMount? {
        guard let mount = binding(controller), mount.item?.point == .emptyChat else { return nil }
        return mount
    }

    public func bind(_ screen: inout LoomScreenConfiguration) {
        screen.title = item?.title ?? page?.title
        screen.state = [
            "kind": .string(item?.point.rawValue ?? "page"),
            "keepsInNavigation": page.map { .bool($0.keepsInNavigation) } ?? .null,
            "controlsInset": LoomSkinHost.token("windowControlsInset", screen: "plugin.mount").map(Value.int) ?? .null
        ]
        screen.media = { [weak self] element, _ in self?.content(element) }
    }

    public func attach(_ screen: LoomScreenController) {
        self.screen = screen
        screen.onEvent = { [weak self] event, _ in self?.perform(event) }
        screen.isEmbeddedPage = page?.ownsHeader != false
        screen.isBarReal = page != nil
        guard let page else { return }
        screen._frameRect = page.view.frame
        screen.trailingBarFactory = { [weak page] screen in
            guard let badge = page?.badge else { return nil }
            badge.frame.size.height = screen.barHeight
            return LoomDocumentModalView.HostedControl(view: badge)
        }
        page.onDismiss = { [weak self] in self?.ended() }
        page.onBack = { [weak screen] in
            guard let screen, let navigation = screen.navigationController, navigation.controller === screen else { return }
            navigation.back()
        }
    }

    public func release() {
        session?.cancel()
        page?.close()
    }

    private func content(_ element: Element) -> LoomNativeControl? {
        guard element.style.image == "plugin:content" else { return nil }
        if let widgets, let item {
            if let view = widgetView { return LoomDocumentModalView.HostedControl(view: view) }
            guard let session = try? widgets.runtime.open(item, context: .widget(nil, size: item.widgetSize ?? .medium)) else { return nil }
            guard let view = session.makeView(theme: widgets.themeProvider(), frame: element.frame) else { session.cancel(); return nil }
            self.session = session
            widgetView = view
            appearance.set((themeSignal |> deliverOnMainQueue).start(next: { [weak widgets, weak view] _ in
                if let widgets { view?.theme = LoomPluginRuntime.sandboxedTheme(widgets.themeProvider()) }
            }))
            session.onCancel = { [weak self] in self?.ended() }
            return LoomDocumentModalView.HostedControl(view: view)
        }
        if page == nil, let item, let context, case let .record(insets) = element.style.playback {
            page = TelegramLoomPlugins.existing(context)?.interface.makeTabPage(item, size: element.frame.size, leadingInset: insets["leading"]?.asDouble ?? 0)
            page?.onDismiss = { [weak self] in self?.ended() }
            if page == nil { ended() }
        }
        return page.map { LoomDocumentModalView.HostedControl(view: $0.view) }
    }

    private func ended() {
        page = nil
        session = nil
        widgetView = nil
        appearance.set(nil)
        DispatchQueue.main.async { [weak self] in
            guard let self, self.page == nil, self.session == nil else { return }
            self.screen?.handle("ended")
        }
    }

    private func perform(_ event: String) {
        guard let screen else { return }
        let window: HandlerWindow? = screen.window
        switch event {
        case "route":
            for key in Self.arrowKeys { window?.set(key, nil, with: screen, priority: .high) { [weak self] in self?.page?.routeArrow($0) == true ? .invoked : .rejected } }
        case "stopRouting": for key in Self.arrowKeys { window?.remove(key, of: screen) }
        case "clearPeer": context?.globalPeerHandler.set(.single(nil))
        case "close": release()
        case "checkStack": if screen.navigationController?.stack.firstIndex(of: screen) == nil { release() }
        case "removed": if screen.view.window == nil { release() }
        case "fallback": onEnded?()
        case "dismiss":
            guard let navigation = screen.navigationController, navigation.stack.firstIndex(of: screen) != nil else { return }
            if navigation.controller === screen { navigation.back() } else { navigation.removeImmediately(screen) }
        default: break
        }
    }
}
