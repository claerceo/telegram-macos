import AudioDecodeXPC
import Foundation
import ImageDecodeXPC
import InputDataUI
import LoomCore
import LoomPlugins
import LoomUI
import ModelPreviewCore
import PlatformServices
import Postbox
import SettingsUI
import SwiftSignalKit
import TelegramContext
import TelegramCore

public struct TelegramLoomPluginHost {
    let publisherKey, repositoryURL: String?
    let previousRunCrashed, loadsAtStart: Bool
    let dock: LoomPluginPanels.Dock
    let refreshSurfaces: () -> Void
    let prepare: (URL) throws -> (TelegramLoomPluginAccount) -> Void

    public init(publisherKey: String?, repositoryURL: String?, previousRunCrashed: Bool = true, loadsAtStart: Bool = false, dock: @escaping LoomPluginPanels.Dock = { _, _ in false },
                refreshSurfaces: @escaping () -> Void = {}, prepare: @escaping (URL) throws -> (TelegramLoomPluginAccount) -> Void = { _ in { _ in } }) {
        (self.publisherKey, self.repositoryURL, self.previousRunCrashed, self.loadsAtStart) = (publisherKey, repositoryURL, previousRunCrashed, loadsAtStart)
        (self.dock, self.refreshSurfaces, self.prepare) = (dock, refreshSurfaces, prepare)
    }
}

public enum TelegramLoomPlugins {
    private static weak var context: (any AppAccountContext)?
    private static var host: TelegramLoomPluginHost?
    public private(set) static var service: TelegramLoomPluginAccount?
    private static var installedHooks = false
    static let metadataQueue = DispatchQueue(label: "LoomPlugins.accountMetadata", qos: .userInitiated)
    private static var loadID: UUID?
    private static var loadCompletions: [(TelegramLoomPluginAccount?) -> Void] = []
    private static var surfacesPending = false
    private static var surfaceWaiters: [() -> Void] = []

    public static func activate(_ context: (any AppAccountContext)?, passcode: Signal<Bool, NoError>, host: TelegramLoomPluginHost) {
        self.context = nil
        passcodeSignal = nil
        resetService()
        self.context = context
        self.host = host
        guard let context else { refreshHooks(); return }
        installHooks()
        passcodeSignal = passcode
        refreshHooks()
        if host.loadsAtStart || LoomPluginRegistry.hasInstallations(at: storage(for: context)) {
            surfacesPending = LoomPlatform.supportsUntrustedContent
            load(for: context) { service in
                if service == nil { surfacesReady() }
            }
        }
    }

    public static func whenSurfacesReady(within limit: TimeInterval, _ completion: @escaping () -> Void) {
        guard surfacesPending else {
            DispatchQueue.main.async(execute: completion)
            return
        }
        surfaceWaiters.append(completion)
        DispatchQueue.main.asyncAfter(deadline: .now() + limit) { surfacesReady() }
    }

    static func serviceAvailable() {
        guard surfacesPending else { return }
        DispatchQueue.main.async {
            guard surfacesPending else { return }
            service?.refreshSurfaces()
            surfacesReady()
        }
    }

    private static func surfacesReady() {
        surfacesPending = false
        let waiters = surfaceWaiters
        surfaceWaiters.removeAll()
        for waiter in waiters { waiter() }
    }

    public static func shutdown() {
        context = nil
        passcodeSignal = nil
        resetService()
        refreshHooks()
    }

    private static func resetService() {
        surfacesReady()
        service?.shutdown()
        service = nil
        loadID = nil
        let completions = loadCompletions
        loadCompletions.removeAll()
        for completion in completions { completion(nil) }
    }

    private static var passcodeSignal: Signal<Bool, NoError>?

    private static func installHooks() {
        guard !installedHooks else { return }
        installedHooks = true
        SettingsPluginHooks.open = openSettings
        LoomPluginArchive.installAssetService()
        LoomPluginPackage.isolatedModelImporter = { data, ext, _ in
            try importModelViaXPC(data: data, fileExtension: ext)
        }
        LoomPluginPackage.isolatedAudioDecoder = { data, ext, _ in
            try decodeAudioViaXPC(data: data, fileExtension: ext)
        }
        LoomPluginImageDecoding.isolatedDecode = { data, format, completion in
            let options = ImageDecodeOptions(maxPixelSize: ImageDecodeLimits.maximumPluginImageSide, thumbnail: false,
                                             transform: false, format: format == .png ? .pluginPNG : .pluginJPEG)
            let active = Atomic(value: true)
            let task = ImageDecodeClient.shared.decodeWithRetry(data, options: options) { result in
                ImageDecodeMainDelivery.shared.deliver {
                    if active.swap(false) { completion(result?.image) }
                }
            }
            return LoomImageRequest {
                _ = active.swap(false)
                task.cancel()
            }
        }
    }

    private static func importModelViaXPC(data: Data, fileExtension: String) throws -> Data {
        guard ModelPreviewRemote.shared.isAvailable else {
            throw LoomPluginError.unavailable("3D model import service is unavailable")
        }
        let manager = FileManager.default
        let directory = manager.temporaryDirectory.appendingPathComponent("loom-model-" + UUID().uuidString, isDirectory: true)
        let tempURL = directory.appendingPathComponent("model").appendingPathExtension(fileExtension)
        do {
            try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        } catch {
            throw LoomPluginError.unavailable("Could not prepare the 3D model for import")
        }
        defer { try? manager.removeItem(at: directory) }
        do {
            try data.write(to: tempURL, options: .withoutOverwriting)
        } catch {
            throw LoomPluginError.unavailable("Could not prepare the 3D model for import")
        }
        let semaphore = DispatchSemaphore(value: 0)
        var outcome: Result<Data, ModelPreviewRemoteError> = .failure(.timeout)
        let deadline = DispatchTime.now() + ModelPreviewRemote.clientTimeout
        _ = ModelPreviewRemote.shared.importModel(path: tempURL.path, fileExtension: fileExtension, trust: .plugin, deadline: deadline) { result, finish in
            outcome = result
            finish()
            semaphore.signal()
        }
        if semaphore.wait(timeout: deadline + 1) == .timedOut {
            throw LoomPluginError.unavailable("3D model import timed out")
        }
        switch outcome {
        case let .success(payloadData):
            return payloadData
        case .failure(.unavailable), .failure(.busy), .failure(.timeout), .failure(.connection):
            throw LoomPluginError.unavailable("3D model import service failed")
        case .failure:
            throw LoomPluginError.invalid("3D model asset could not be imported")
        }
    }

    private static func decodeAudioViaXPC(data: Data, fileExtension: String) throws -> Data {
        do {
            return try AudioDecodeClient.shared.decodeSync(data, fileExtension: fileExtension)
        } catch IsolatedServiceError.rejected, IsolatedServiceError.invalidRequest {
            throw LoomPluginError.invalid("Sound could not be decoded")
        } catch {
            throw LoomPluginError.unavailable("Audio decode service failed")
        }
    }

    public static func link(_ url: String, context: any AppAccountContext) -> Bool {
        guard url.hasPrefix("tg://plugin"), let service = existing(context) else { return false }
        if url.hasPrefix("tg://plugins") { return service.interface.openCatalogLink(url) }
        guard url.hasPrefix("tg://plugin?"), let (item, input) = service.runtime.link(url) else { return false }
        service.interface.confirmLink(item, context: input)
        return true
    }

    public static func openSettings(_ context: any AccountContextProtocol) {
        guard LoomPlatform.supportsUntrustedContent else {
            showUnsupportedSettings(context)
            return
        }
        load(for: context) { $0?.showSettings() }
    }

    public static func existing(_ context: any AccountContextProtocol) -> TelegramLoomPluginAccount? {
        guard let service, service.context === context else { return nil }
        return service
    }

    public static func isActive(_ context: any AccountContextProtocol) -> Bool { self.context === context && passcodeSignal != nil }

    private static func storage(for context: any AppAccountContext) -> URL {
        URL(fileURLWithPath: context.account.basePath, isDirectory: true).appendingPathComponent("loom-plugins", isDirectory: true)
    }

    private static func showUnsupportedSettings(_ context: any AccountContextProtocol) {
        guard let screen = LoomScreens.controller("plugin.settings", context: context,
                  state: ["available": false, "requiresNewerOS": true]) as? LoomScreenController else { return }
        context.bindings.rootNavigation().push(screen)
    }

    public static func load(for account: any AccountContextProtocol, completion: @escaping (TelegramLoomPluginAccount?) -> Void) {
        guard LoomPlatform.supportsUntrustedContent, let context, context === account, let passcodeSignal, let host else { completion(nil); return }
        if let current = existing(context) { completion(current); return }
        guard loadCompletions.count < 32 else { completion(nil); return }
        loadCompletions.append(completion)
        guard loadID == nil else { return }
        let id = UUID()
        loadID = id
        let root = storage(for: context)
        metadataQueue.async { [weak context] in
            let prepared = Result {
                let registry = try LoomPluginRegistry.prepare(root: root)
                let placements = try LoomPluginPanels.preparePlacements(at: root.appendingPathComponent("panels.json"))
                return (registry, placements, try host.prepare(root))
            }
            DispatchQueue.main.async { [weak context] in
                guard loadID == id, let context, self.context === context else { return }
                loadID = nil
                do {
                    let (registry, placements, connect) = try prepared.get()
                    service = try TelegramLoomPluginAccount(context: context, root: root, passcode: passcodeSignal, host: host,
                                                            preparedRegistry: registry, placements: placements, connect: connect)
                } catch {
                    Logger.shared.log("LoomPlugins", "Loom plugins could not be loaded: \(error.localizedDescription)")
                }
                refreshHooks()
                let completions = loadCompletions
                loadCompletions.removeAll()
                for completion in completions { completion(existing(context)) }
            }
        }
    }

    public static func pluginPeer(_ id: PeerId) -> LoomPluginPeer {
        LoomPluginPeer(namespace: id.namespace._internalGetInt32Value(), id: id.id._internalGetInt64Value())
    }

    public static func pluginMessage(_ id: MessageId) -> LoomPluginMessage {
        LoomPluginMessage(peer: pluginPeer(id.peerId), namespace: id.namespace, id: id.id)
    }
}
