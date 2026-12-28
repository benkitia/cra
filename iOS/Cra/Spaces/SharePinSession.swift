import CloudKit
import CraCore
import Foundation

final class SharePinSession {
    typealias Inbox = MobileShareInbox
    typealias Refresh = (outcome: SidebarBundle.Outcome, folder: URL)
    private let group: URL
    private let documents: (() -> URL?)?
    private let connect: () async throws -> SharePinZone
    private let lock = NSLock()
    private var valid = true
    private var observer: NSObjectProtocol?

    init(group: URL, documents: (() -> URL?)? = nil, connect: @escaping () async throws -> SharePinZone = SharePinZone.open) {
        self.group = group
        self.documents = documents
        self.connect = connect
        observer = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: nil) { [weak self] _ in
            self?.cancel()
        }
    }

    deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func cancel() { lock.withLock { valid = false } }
    var current: Bool { lock.withLock { valid } && !Task.isCancelled }

    struct Menu {
        let session: SharePinSession
        let account: String
        let spaces: [Inbox.MacSpace]

        func save(url: String, title: String, to id: UUID) -> Bool {
            guard spaces.contains(where: { $0.id == id }), session.current else { return false }
            let now = Date.now
            var link = Inbox()
            guard link.save(url: url, title: title, to: .space(id), at: now), let item = link.items.first else { return false }
            let request = PhonePins.Request.pin(url: url, title: item.title, spaceID: id, at: now)
            let saved = SharePins.update(in: session.group) { pins, inbox in
                guard session.current, inbox.cloud?.account == account, inbox.sidebar?.unlocked.contains(id) == true,
                      inbox.macSpaces.contains(where: { $0.id == id }) else { return false }
                return pins.add(request, account: account, now: now)
            }
            if saved {
                Inbox.update(in: session.group, wait: 0.1) { inbox in
                    if session.current, inbox.cloud?.account == account, inbox.sidebar?.unlocked.contains(id) == true {
                        inbox.lastSpaceID = id
                    }
                }
            }
            return saved
        }
    }

    func menu(_ inbox: Inbox) -> Menu? {
        guard current, let cloud = inbox.cloud, !cloud.account.isEmpty, let shown = inbox.sidebar,
              shown.hash == cloud.hash else { return nil }
        let spaces = inbox.macSpaces.filter { shown.unlocked.contains($0.id) }
        return Menu(session: self, account: cloud.account, spaces: spaces)
    }

    /// Remember the account that supplied the sidebar, so the picker also works offline.
    func remember(_ outcome: SidebarBundle.Outcome) async throws {
        if outcome == .failed { return }
        if outcome == .noAccount || outcome == .nothing {
            Inbox.update(in: group, wait: 3) { inbox in
                if self.current { inbox.cloud = nil }
            }
            return
        }
        let zone = try await connect()
        guard current else { return }
        if outcome == .same, let inbox = Inbox.read(in: group), let cloud = inbox.cloud,
           cloud.account == zone.account, cloud.hash == inbox.sidebar?.hash { return }
        let remote = try await zone.read(nil)
        guard let hash = remote.manifest.files[SettingsSync.sidebarName] else { return }
        Inbox.update(in: group, wait: 3) { inbox in
            if self.current { inbox.cloud = .init(hash: hash, account: zone.account) }
        }
    }

    func send(kept: URL? = nil) async throws {
        guard current, let pins = try? SharePins.read(in: group), !pins.entries.isEmpty else { return }
        let token = documents == nil ? nil : FileManager.default.ubiquityIdentityToken
        if let kept, token == nil, pins.entries.allSatisfy({ $0.handledAt != nil }),
           let data = try? Data(contentsOf: kept.appendingPathComponent(SettingsSync.manifestName)),
           let manifest = try? SharePins.decode(SyncManifest.self, data) {
            let handled = manifest.phonePinsHandled
            guard pins.entries.contains(where: { entry in
                guard let next = entry.again, let date = handled[entry.pin.id] else { return false }
                return date < next.createdAt
            }) else { return }
        }
        let zone = try await connect()
        guard let token else { return try await send(to: zone) }
        try? await send(to: zone)
        guard current, let waiting = try? SharePins.read(in: group),
              waiting.entries.contains(where: { $0.account == zone.account }), let folder = documents?() else { return }
        let drive = zone.documents(in: folder) { token.isEqual(FileManager.default.ubiquityIdentityToken) }
        try await send(to: drive)
    }

    private func send(to zone: SharePinZone) async throws {
        func sidebar() -> Inbox.Sidebar? {
            guard current, let inbox = Inbox.read(in: group) else { return nil }
            if let cloud = inbox.cloud { return cloud.account == zone.account ? inbox.sidebar : nil }
            return zone.isDrive ? inbox.sidebar : nil
        }
        for attempt in 0...1 {
            guard let local = sidebar() else { return }
            var pins = try SharePins.read(in: group)
            let waiting = pins.entries.filter { $0.account == zone.account }
            guard !waiting.isEmpty else { return }
            let remote = try await zone.read(pins.name)
            let handled = remote.manifest.phonePinsHandled
            let now = Date()
            if waiting.contains(where: { handled[$0.pin.id] != nil || now.timeIntervalSince($0.pin.createdAt) > PhonePins.lifetime }) {
                guard SharePins.update(in: group, { saved, _ in
                    guard saved.name == pins.name, self.current else { return false }
                    saved.retire(handled, account: zone.account, now: now)
                    pins = saved
                    return true
                }) else { return }
            }
            let outstanding = pins.entries.filter { $0.account == zone.account && $0.handledAt == nil }.map(\.pin)
            guard !outstanding.isEmpty else { return }
            let ids = try await remote.destinations(in: local)
            let batch = outstanding.filter {
                guard $0.action == .pin, let id = $0.spaceID, ids.contains(id), let url = $0.url, PhonePins.isPinnable(url),
                      $0.folderID == nil, $0.tabID == nil, $0.fromURL == nil else { return false }
                return handled[$0.id] == nil && (0...PhonePins.lifetime).contains(now.timeIntervalSince($0.createdAt))
            }
            guard current else { return }
            if let data = try SharePins.appending(batch, to: remote.prior, handled: Set(handled.keys), now: now) {
                func stillWaiting() -> Bool {
                    guard let allowed = sidebar()?.unlocked, let latest = try? SharePins.read(in: self.group),
                          latest.name == pins.name else { return false }
                    return batch.allSatisfy { pin in
                        guard let id = pin.spaceID, allowed.contains(id) else { return false }
                        return latest.entries.contains { $0.account == zone.account && $0.pin == pin && $0.handledAt == nil }
                    } && self.current
                }
                do { try await remote.save(data, stillWaiting) }
                catch SharePinZone.Failure.changed where attempt == 0 { continue }
                catch SharePinZone.Failure.unavailable where attempt == 0 && current && !stillWaiting() { continue }
            }
            return
        }
    }

    @MainActor func attempt(seconds: Double, refreshing: Refresh? = nil, done: @escaping () -> Void) {
        var completion: (() -> Void)? = done
        let worker = Task.detached { [self] in
            if let refreshing { try? await remember(refreshing.outcome) }
            try? await send(kept: refreshing?.outcome == .same ? refreshing?.folder : nil)
        }
        Task {
            await worker.value
            completion?()
            completion = nil
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak self] in
            guard let finish = completion else { return }
            completion = nil
            self?.cancel()
            worker.cancel()
            finish()
        }
    }

    @MainActor private static var retrying = false
    @MainActor private static var pending: Refresh?

    @MainActor static func retry(after look: Refresh? = nil, documents: @escaping () -> URL?) {
        guard SharePinZone.enabled else { return }
        if let look { pending = look }
        guard !retrying else { return }
        retrying = true
        Task {
            let group = await Task.detached(priority: .utility) {
                FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: Inbox.appGroup)
            }.value
            guard let group else { retrying = false; return }
            let refresh = pending
            pending = nil
            SharePinSession(group: group, documents: documents).attempt(seconds: 10, refreshing: refresh) {
                retrying = false
                if pending != nil { retry(documents: documents) }
            }
        }
    }
}
