import ChatCore
import ChatListUI
import FeatureNavigation
import FeatureScreensUI
import Foundation
import InputDataUI
import Localization
import LoomCore
import LoomPlugins
import LoomUI
import PlatformServices
import Postbox
import SwiftSignalKit
import TelegramContext
import TelegramCore
import TelegramTheme

protocol LoomPluginPanes: AnyObject {
    var pluginColumns: (left: PlatformHost, right: PlatformHost) { get }
    func refreshPlugins()
}

extension TelegramLoomPlugins {
    public static func refreshHooks() {
        let points = service?.runtime.activePoints ?? []
        ChatPluginHooks.messageMenu = points.contains(.messageMenu) ? { context, message in
            existing(context)?.menu(.messageMenu(pluginMessage(message))) ?? []
        } : nil
        let chatMenu: ((any AccountContextProtocol, PeerId) -> [ContextMenuItem])? =
            points.isDisjoint(with: [.chatMenu, .sidePanel, .floatingPanel, .chatListBadge, .page, .modal]) ? nil : { context, peer in
                guard let service = existing(context) else { return [] }
                let peer = pluginPeer(peer)
                return service.menu(.chatMenu(peer)) + service.menu(.sidePanel(peer)) + service.menu(.floatingPanel(peer)) +
                    service.menu(.chatListBadge(peer)) + service.menu(.page(peer)) + service.menu(.modal(peer))
            }
        ChatPluginHooks.chatMenu = chatMenu
        ChatListPluginHooks.menu = chatMenu
        ChatPluginHooks.header = points.contains(.chatHeader) ? { context, peerId, peer in
            existing(context)?.interface.header(for: pluginPeer(peerId), kind: pluginChatKind(peer)).map { LoomViewSlot($0) }
        } : nil
        ChatPluginHooks.hasSidePanel = points.contains(.sidePanel) ? { context, peer in
            existing(context)?.runtime.contributions(.sidePanel(pluginPeer(peer))).isEmpty == false
        } : nil
        ChatPluginHooks.toggleSidePanel = { context, peer, view, id in
            existing(context)?.toggleSidePanel(pluginPeer(peer), anchor: view.interactionView(id: id, capturesSnapshot: false) ?? view)
        }
        ChatPluginHooks.inputAccessory = points.contains(.chatInputAccessory) ? { context, peer, prefix in
            existing(context)?.interface.inputAccessory(for: pluginPeer(peer), prefix: prefix).map { (LoomViewSlot($0.view), $0.updatePrefix, $0.isActive, $0.close) }
        } : nil
        ChatPluginHooks.command = points.contains(.command) ? { context, peer, text in
            guard let service = existing(context), let (item, input) = service.runtime.command(text, peer: pluginPeer(peer)) else { return false }
            service.interface.present(item, context: input)
            return true
        } : nil
        ChatListPluginHooks.headerMenu = { context in
            ChatListPluginHooks.headerMenuItems(existing(context)?.chatListMenuGroups() ?? [])
        }
        ChatListPluginHooks.hasBadges = points.contains(.chatListBadge) ? { existing($0) != nil } : nil
        ChatListPluginHooks.badge = points.contains(.chatListBadge) ? { context, peer in
            existing(context)?.interface.badge(for: pluginPeer(peer))
        } : nil
        let hasOverlays = points.contains(.overlay)
        LoomScreenOverlayHooks.didAppear = hasOverlays ? { controller in
            guard controller.isLoaded(), let id = overlayScreenId(controller), let overlays = service?.interface.overlays,
                  overlays.wants(.screen(id)) else { return }
            overlays.attach(.screen(id), payload: controller.overlayContext, to: controller.view)
            observeOverlayContext(controller)
        } : nil
        LoomScreenOverlayHooks.didDisappear = hasOverlays ? { controller in
            guard controller.isLoaded() else { return }
            service?.interface.overlays.detach(from: controller.view)
        } : nil
        WidgetPluginHooks.cards = points.contains(.widget) ? { context in
            guard let service = existing(context), let context = context as? any AppAccountContext else { return [] }
            return service.runtime.contributions(LoomPluginPoint.widget).prefix(4).compactMap {
                let mount = PluginMount(context, item: $0)
                mount.widgets = service
                return LoomScreens.controller("plugin.mount", context: context, native: ["mount": mount]) as? LoomScreenController
            }
        } : nil
    }

    static func setCurrentScreen(_ context: any AppAccountContext, peer: PeerId?, target: LoomPluginOverlayTarget?, view: PlatformHost?) {
        guard let service = existing(context) else { return }
        service.runtime.setCurrentScreen(peer.map(pluginPeer), screen: target == .chat ? "chat" : target == .profile ? "profile" : "")
        service.interface.overlays.showContext(target, peer: peer.map(pluginPeer), in: view)
    }

    private static func overlayScreenId(_ controller: LoomScreenController) -> String? {
        if controller.screenId == "audio.profileplayer", controller.loomView?.runtime.value(of: "chatQueue") == .bool(true) {
            return "audio.playerlist"
        }
        return controller.screenId
    }

    private static func observeOverlayContext(_ controller: LoomScreenController) {
        controller.observeOverlayContext { [weak controller] payload in
            guard let controller, controller.isLoaded() else { return }
            service?.interface.overlays.update(payload: payload, for: controller.view)
        }
    }

    static func visibleOverlayTargets() -> [LoomPluginOverlayPlacement] {
        var placements: [LoomPluginOverlayPlacement] = LoomScreenController.visible.compactMap { controller in
            guard controller.isLoaded(), let id = overlayScreenId(controller) else { return nil }
            observeOverlayContext(controller)
            return LoomPluginOverlayPlacement(target: .screen(id), container: controller.view, payload: controller.overlayContext)
        }
        if let columns = service?.panes?.pluginColumns {
            placements.append(LoomPluginOverlayPlacement(target: .leftColumn, container: columns.left))
            placements.append(LoomPluginOverlayPlacement(target: .rightColumn, container: columns.right))
        }
        return placements
    }

    static func setChatListOverlay(_ context: any AppAccountContext, view: PlatformHost) {
        guard let overlays = existing(context)?.interface.overlays else { return }
        if overlays.wants(.chatList) { overlays.attach(.chatList, to: view) } else { overlays.detach(from: view) }
    }

    public static func tabItems(_ context: any AppAccountContext) -> [LoomPluginContribution] {
        Array((existing(context)?.runtime.contributions(LoomPluginContext.tab) ?? []).prefix(2))
    }

    public static func emptyChatPane(_ context: any AppAccountContext) -> (item: LoomPluginContribution, key: String)? {
        guard let runtime = existing(context)?.runtime, let item = runtime.emptyChat,
              let digest = runtime.registry.record(item.pluginID)?.digest else { return nil }
        return (item, item.pluginID + ":" + item.entryID + ":" + digest + ":" + appCurrentLanguage.primaryLanguage.languageCode)
    }

    public static func closeDock(_ context: any AppAccountContext) {
        existing(context)?.interface.panels.closeDocked()
    }

    public static func retargetDock(_ context: any AppAccountContext, peer: PeerId) -> Bool {
        existing(context)?.interface.panels.retargetDocked(.sidePanel(pluginPeer(peer))) ?? false
    }

    static func pluginChatKind(_ peer: Peer?) -> LoomPluginChatKind? {
        switch peer {
        case let user as TelegramUser: return user.botInfo != nil ? .bots : .users
        case is TelegramGroup: return .groups
        case let channel as TelegramChannel: return channel.isSupergroup ? .groups : .channels
        default: return nil
        }
    }
}

extension TelegramLoomPluginAccount {
    var panes: LoomPluginPanes? { context?.bindings.panes as? LoomPluginPanes }

    func refreshSurfaces() {
        panes?.refreshPlugins()
        host.refreshSurfaces()
    }

    func toggleSidePanel(_ peer: LoomPluginPeer, anchor: PlatformHost) {
        let context = LoomPluginContext.sidePanel(peer)
        let contributions = runtime.contributions(context)
        let rows = menuRows(contributions)
        let items = (rows.asList ?? []).compactMap { row -> LoomPluginContribution? in
            guard case let .record(fields) = row, let index = fields["id"]?.asInt, contributions.indices.contains(index) else { return nil }
            return contributions[index]
        }
        if interface.closeDockedPanel(of: items) { return }
        if items.count == 1 { return interface.present(items[0], context: context) }
        guard let event = Platform.current.input.currentEvent, !items.isEmpty else { return }
        LoomMenuHost.show("plugin.contributions.menu", bundle: LoomPluginInterface.settingsBundle, data: .list(contributions.map { .string($0.title) }), event: event, for: anchor) { [weak self] _, args in
            guard let index = args.first?.asInt, contributions.indices.contains(index) else { return }
            self?.interface.present(contributions[index], context: context)
        }
    }

    func chatListMenuGroups() -> [ChatListPluginMenuGroup] {
        interface.chatListMenuGroups().map { group in
            let entry = { (item: LoomPluginContribution) in
                ChatListPluginMenuEntry(title: item.title, open: { [weak self] in self?.interface.openChatListMenu(item) })
            }
            return ChatListPluginMenuGroup(items: group.items.map(entry), more: group.more.map(entry), moreTitle: L.plugins.chatListMenuMore(group.pluginName))
        }
    }

    func menu(_ context: LoomPluginContext) -> [ContextMenuItem] {
        let items = runtime.contributions(context)
        return LoomMenuHost.items(menuRows(items)) { [weak self] id in
            guard let index = id.asInt, items.indices.contains(index) else { return }
            self?.interface.present(items[index], context: context)
        }
    }

    private func menuRows(_ items: [LoomPluginContribution]) -> Value {
        LoomMenuHost.rows("plugin.contributions.menu", bundle: LoomPluginInterface.settingsBundle, data: .list(items.map { .string($0.title) }), handler: "rows")
    }
}
