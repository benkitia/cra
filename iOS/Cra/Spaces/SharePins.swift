import CraCore
import Foundation

/// The app and the extension upload separate files so neither can overwrite the other's pins (#829).
struct SharePins: Codable, Equatable {
    struct Entry: Codable, Equatable {
        let account: String
        let pin: PhonePins.Request
        var again: PhonePins.Request?
        var handledAt: Date?
    }

    private let writer: UUID
    private(set) var entries: [Entry]
    var name: String { PhonePins.fileName(device: "share-" + writer.uuidString) }

    static func unlocked(in document: SidebarDocument) -> [UUID] {
        let items = Dictionary(document.items.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return document.spaces.compactMap { space in
            guard space.standaloneWindowID == nil, space.locked != true,
                  items[space.pinnedContainerID]?.container == .pinned(spaceID: space.id) else { return nil }
            return space.id
        }
    }

    static func file(in group: URL) -> URL { group.appendingPathComponent("share-pins.json") }

    static func bytes<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(value)
    }

    static func decode<T: Decodable>(_ type: T.Type, _ data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }

    static func read(in group: URL) throws -> Self {
        let data: Data
        do { data = try Data(contentsOf: file(in: group)) }
        catch CocoaError.fileReadNoSuchFile { return Self(writer: UUID(), entries: []) }
        guard data.count <= 4_194_304 else { throw CocoaError(.fileReadTooLarge) }
        let saved = try decode(Self.self, data)
        guard try bytes(saved) == data,
              Set(saved.entries.map(\.pin.id)).count == saved.entries.count else { throw CocoaError(.fileReadCorruptFile) }
        return saved
    }

    // Use the inbox lock so a reply for an earlier pin can't erase a new one.
    static func update(in group: URL, _ change: (inout Self, MobileShareInbox) -> Bool) -> Bool {
        MobileShareInbox.update(in: group, wait: 5) { inbox in
            do {
                var pins = try read(in: group)
                let before = pins
                guard change(&pins, inbox) else { return false }
                if pins != before {
                    let data = try bytes(pins)
                    guard data.count <= 4_194_304 else { return false }
                    try data.write(to: file(in: group), options: .atomic)
                }
                return true
            } catch { return false }
        } == true
    }

    mutating func add(_ request: PhonePins.Request, account: String, now: Date) -> Bool {
        guard let url = request.url, PhonePins.isPinnable(url), request.spaceID != nil else { return false }
        retire([:], account: account, now: now)
        let match = entries.firstIndex { $0.account == account && $0.pin.spaceID == request.spaceID && $0.pin.url == url }
        if let match, entries[match].handledAt == nil {
            entries[match].again = request
            return true
        }
        guard entries.lazy.filter({ $0.handledAt == nil }).count < MobileShareInbox.limit else { return false }
        if let match { entries.remove(at: match) }
        entries.append(Entry(account: account, pin: request))
        return true
    }

    mutating func retire(_ handled: [UUID: Date], account: String, now: Date) {
        entries = entries.compactMap { entry in
            let at = entry.account == account ? handled[entry.pin.id] : nil
            if at == nil, now.timeIntervalSince(entry.pin.createdAt) <= PhonePins.lifetime { return entry }
            guard let next = entry.again, now.timeIntervalSince(next.createdAt) <= PhonePins.lifetime else { return nil }
            if let at, at >= next.createdAt {
                // Another Mac may still report that it handled the pin before the second share.
                var held = entry
                held.handledAt = min(entry.handledAt ?? at, at)
                return held
            }
            if at == nil, entry.handledAt != nil { return entry }
            return Entry(account: entry.account, pin: next)
        }
    }

    static func appending(_ additions: [PhonePins.Request], to data: Data?, handled: Set<UUID>, now: Date) throws -> Data? {
        var requests: [PhonePins.Request] = []
        if let data {
            let old = try decode(PhonePins.self, data)
            // Leave the file alone if writing it back would drop fields we don't know.
            guard old.version == PhonePins.shareVersion, try bytes(old) == data,
                  Set(old.requests.map(\.id)).count == old.requests.count else { throw CocoaError(.fileReadCorruptFile) }
            requests = old.requests.filter { !handled.contains($0.id) && now.timeIntervalSince($0.createdAt) <= PhonePins.lifetime }
        }
        let count = requests.count
        for pin in additions {
            if let other = requests.first(where: { $0.id == pin.id }) {
                guard other == pin else { throw CocoaError(.fileReadCorruptFile) }
            } else if requests.count < MobileShareInbox.limit,
                      !requests.contains(where: { $0.spaceID == pin.spaceID && $0.url == pin.url }) {
                requests.append(pin)
            }
        }
        guard requests.count != count else { return nil }
        guard requests.count <= MobileShareInbox.limit else { throw CocoaError(.fileWriteOutOfSpace) }
        let bytes = try bytes(PhonePins(version: PhonePins.shareVersion, requests: requests))
        guard bytes.count <= 4_194_304 else { throw CocoaError(.fileWriteOutOfSpace) }
        return bytes
    }
}
