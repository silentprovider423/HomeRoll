import UIKit
import Photos

extension Asset {
    /// Liegt (noch) nur auf diesem iPhone – Kennung „local:<PhotoKit-ID>“, wird nach dem Sichern durch das Server-Objekt ersetzt
    var isLocalOnly: Bool { id.hasPrefix(LocalPending.prefix) }
    var localIdentifier: String? { isLocalOnly ? String(id.dropFirst(LocalPending.prefix.count)) : nil }
}

/// Neue Fotos und Bildschirmfotos bemerken, solange die App offen ist (Fotos-Änderungsmeldung) – dann gleich sichern
/// und in der Mediathek zeigen. Die Immich-App macht das nur beim Öffnen; ein Beobachter weckt keine eingefrorene App.
final class LibraryWatcher: NSObject, PHPhotoLibraryChangeObserver, @unchecked Sendable {
    static let shared = LibraryWatcher()
    private var registered = false
    private var pending: Task<Void, Never>?

    /// Nur mit Fotozugriff anmelden – sonst würde iOS hier nach der Freigabe fragen
    @MainActor func start() {
        let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard !registered, s == .authorized || s == .limited else { return }
        registered = true
        PHPhotoLibrary.shared().register(self)
    }

    func photoLibraryDidChange(_ changeInstance: PHChange) {
        Task { @MainActor in
            // mehrere Meldungen kurz hintereinander (Serienbild, Live Photo) zusammenfassen
            pending?.cancel()
            pending = Task { @MainActor in
                try? await Task.sleep(for: .seconds(2))
                guard !Task.isCancelled, UIApplication.shared.applicationState == .active else { return }
                LocalPending.shared.refresh()
                BackupEngine.shared.libraryChanged()
            }
        }
    }
}

/// Fotos der letzten Wochen, die noch nicht auf dem Server sind – erscheinen wie in der Immich-App sofort in der
/// Mediathek (Bild direkt vom iPhone) mit durchgestrichener Wolke bzw. Fortschrittsring beim Hochladen.
@MainActor @Observable
final class LocalPending {
    static let shared = LocalPending()
    nonisolated static let prefix = "local:"
    enum Badge: Equatable { case waiting, uploading(Double), processing }

    @ObservationIgnored weak var timeline: TimelineStore?
    /// Zustand je Kachel-Kennung
    private(set) var badges: [String: Badge] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var reloadTask: Task<Void, Never>?
    /// Nur neuere Fotos zeigen: ältere liegen nach einem eigenen Import oft schon auf dem Server, ohne dass dieses
    /// iPhone sie kennt (keine Prüfsumme ohne Hochladen) – sonst stünden Tausende doppelt in der Mediathek.
    private let window: TimeInterval = 30 * 86400

    // Gesichert, aber nicht in der Zeitleiste heißt nicht immer „wird noch verarbeitet“: Ausgeblendetes, Gesperrtes und
    // Gelöschtes fehlt dort dauerhaft – es blieb sonst als iPhone-Kachel ungeschützt in der Mediathek stehen.
    /// Server-Objekte, die absichtlich nicht in der Zeitleiste stehen (je Konto gemerkt, damit sie beim Start nicht aufblitzen)
    @ObservationIgnored private var elsewhere: Set<String> = []
    @ObservationIgnored private var elsewhereAccount = ""
    /// Gesichert und nicht in der Zeitleiste – beim Server nachfragen, wo es liegt
    @ObservationIgnored private var unclear: Set<String> = []
    /// Laut Server wirklich in der Mediathek, nur unsere Zeitleiste kennt es noch nicht
    @ObservationIgnored private var confirmed: Set<String> = []
    @ObservationIgnored private var checking = false
    /// Vergebliches Nachladen hintereinander → Abstand wächst (sonst alle 6 s dieselben Monate)
    @ObservationIgnored private var reloads = 0

    private static func elsewhereKey(_ account: String) -> String { "local.elsewhere.\(account)" }
    private func useElsewhere(_ account: String) {
        guard account != elsewhereAccount else { return }
        elsewhereAccount = account
        elsewhere = Set(UserDefaults.standard.stringArray(forKey: Self.elsewhereKey(account)) ?? [])
        confirmed = []; reloads = 0
    }
    private func saveElsewhere() { UserDefaults.standard.set(Array(elsewhere), forKey: Self.elsewhereKey(elsewhereAccount)) }

    /// In der App ausgeblendet, gesperrt oder gelöscht: die iPhone-Kachel sofort weglassen, nicht erst nach der Nachfrage
    func leftTimeline(_ id: String) {
        guard let account = timeline?.account, !account.isEmpty, !id.hasPrefix(Self.prefix) else { return }
        useElsewhere(account)
        confirmed.remove(id)
        if elsewhere.insert(id).inserted { saveElsewhere() }
    }

    /// Abmelden: nichts vom Konto behalten
    func reset() {
        UserDefaults.standard.removeObject(forKey: Self.elsewhereKey(elsewhereAccount))
        elsewhere = []; elsewhereAccount = ""; unclear = []; confirmed = []; reloads = 0
    }

    private enum Place { case library, elsewhere, unknown }
    private nonisolated static func place(_ id: String) async -> Place {
        do {
            let a = try await ImmichClient.shared.asset(id)
            if a.isTrashed == true || (a.visibility ?? "timeline") != "timeline" { return .elsewhere }
            // im Stapel zeigt die Zeitleiste nur das oberste Objekt
            if let top = a.stack?.primaryAssetId, top != id { return .elsewhere }
            return .library
        } catch APIError.http(let code, _) where [400, 403, 404].contains(code) {
            return .elsewhere   // endgültig gelöscht oder im gesperrten Ordner (ohne PIN kein Zugriff)
        } catch { return .unknown }   // offline o. ä. → später erneut
    }

    private func checkUnclear() {
        guard !checking, !unclear.isEmpty else { return }
        checking = true
        let ids = Array(unclear), account = elsewhereAccount
        Task { @MainActor in
            defer { checking = false }
            var changed = false
            for id in ids {
                let p = await Self.place(id)
                guard account == elsewhereAccount else { return }
                switch p {
                case .elsewhere: elsewhere.insert(id); confirmed.remove(id); changed = true
                case .library: if confirmed.insert(id).inserted { changed = true }
                case .unknown: break
                }
            }
            if changed { saveElsewhere(); refresh() }
        }
    }

    func refresh() {
        task?.cancel()
        task = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            apply(collect())
        }
    }

    private func collect() -> [(Asset, Badge)] {
        let engine = BackupEngine.shared
        let s = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        guard engine.enabled, !engine.needsConsent, s == .authorized || s == .limited, let timeline,
              !timeline.account.isEmpty else { return [] }
        engine.useAccount(timeline.account)
        useElsewhere(timeline.account)
        unclear = []
        // wieder eingeblendet/wiederhergestellt → nicht länger als „woanders“ merken
        let back = elsewhere.filter { timeline.asset($0) != nil }
        if !back.isEmpty { elsewhere.subtract(back); saveElsewhere() }
        var since = Date().addingTimeInterval(-window)
        if !engine.fullLibrary, let c = engine.importCutoff, c > since { since = c }
        let o = PHFetchOptions()
        o.predicate = NSPredicate(format: "creationDate >= %@ AND (mediaType == %d OR mediaType == %d)", since as NSDate,
                                  PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue)
        o.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: true)]
        var out: [(Asset, Badge)] = []
        PHAsset.fetchAssets(with: o).enumerateObjects { a, _, _ in
            let lid = a.localIdentifier
            let remote = engine.remoteID(forLocal: lid)
            // schon gesichert und in der Zeitleiste → das Server-Objekt zeigt es. Bei Bearbeiteten zeigt die Zeitleiste
            // nur die Fassung oben auf dem Stapel, das Original selbst nie → auch nach der bearbeiteten Fassung schauen.
            if let remote, timeline.asset(remote) != nil { return }
            if let edited = engine.editedID(forLocal: lid), timeline.asset(edited) != nil { return }
            if let remote, engine.uploading[lid] == nil {
                if self.elsewhere.contains(remote) { return }
                if !self.confirmed.contains(remote) {
                    self.unclear.insert(remote)
                    // eben hochgeladen (stand schon als Kachel da): weiter zeigen; sonst erst nach der Antwort des Servers
                    if self.badges[Self.prefix + lid] == nil { return }
                }
            }
            let badge: Badge = engine.uploading[lid].map { .uploading($0) } ?? (remote != nil ? .processing : .waiting)
            let created = a.creationDate ?? Date()
            let wall = created.addingTimeInterval(TimeInterval(TimeZone.current.secondsFromGMT(for: created)))
            let ratio = a.pixelHeight > 0 ? Double(a.pixelWidth) / Double(a.pixelHeight) : 1
            out.append((Asset(id: Self.prefix + lid, isImage: a.mediaType == .image, isFavorite: a.isFavorite, date: wall, ratio: ratio,
                              durationMs: a.mediaType == .video ? Int(a.duration * 1000) : nil, livePhotoVideoId: nil,
                              city: nil, country: nil), badge))
        }
        return out
    }

    private func apply(_ items: [(Asset, Badge)]) {
        let b = Dictionary(items.map { ($0.0.id, $0.1) }, uniquingKeysWith: { a, _ in a })
        // frisch hochgeladen → wieder schnell nachladen, auch wenn der Abstand schon gewachsen war
        if b.contains(where: { $0.value == .processing && badges[$0.key] != .processing }) {
            reloads = 0; reloadTask?.cancel(); reloadTask = nil
        }
        if b != badges { badges = b; NotificationCenter.default.post(name: .localBadgesChanged, object: nil) }
        timeline?.setLocal(items.map(\.0))
        // Hochgeladen, aber noch nicht in der Zeitleiste → kurz danach die neuesten Monate frisch holen
        if b.values.contains(.processing) { reloadSoon() } else { reloads = 0 }
        checkUnclear()
    }

    /// Nach einem Upload: der Server braucht ein paar Sekunden (Vorschau, Metadaten) → dann neueste Monate nachladen.
    func reloadSoon() {
        guard reloadTask == nil else { return }
        reloadTask = Task { @MainActor in
            // 6, 12, 24 … höchstens 300 s
            try? await Task.sleep(for: .seconds(min(300, 6 * pow(2, Double(min(reloads, 6))))))
            guard !Task.isCancelled else { return }
            reloads += 1
            reloadTask = nil
            await timeline?.reload()
            refresh()
        }
    }

    /// Fortschritt während des Hochladens nur am Ring ändern, ohne die Mediathek neu zu bündeln
    func progressChanged(_ lid: String) {
        guard let p = BackupEngine.shared.uploading[lid] else { return }
        let id = Self.prefix + lid
        if badges[id] != nil {
            badges[id] = .uploading(p)
            NotificationCenter.default.post(name: .localBadgesChanged, object: nil)
        }
    }

    /// Vorschau direkt aus der Fotos-Mediathek
    nonisolated static func image(_ lid: String, _ size: ImmichClient.Size) async -> UIImage? {
        guard let a = PHAsset.fetchAssets(withLocalIdentifiers: [lid], options: nil).firstObject else { return nil }
        let px: CGSize = switch size {
        case .thumbnail: CGSize(width: 360, height: 360)
        case .preview: CGSize(width: 1440, height: 1440)
        default: PHImageManagerMaximumSize
        }
        let o = PHImageRequestOptions()
        o.deliveryMode = .highQualityFormat
        o.isNetworkAccessAllowed = true
        o.resizeMode = .fast
        return await withCheckedContinuation { c in
            PHImageManager.default().requestImage(for: a, targetSize: px, contentMode: .aspectFill, options: o) { img, _ in
                c.resume(returning: img)
            }
        }
    }
}

extension Notification.Name { static let localBadgesChanged = Notification.Name("localBadgesChanged") }
