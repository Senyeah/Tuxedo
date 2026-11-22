// SPDX-License-Identifier: GPL-2.0-or-later
import CryptoKit
import Foundation

/// One downloadable Linux machine image, as tools/linux/package-image.sh describes it in linux-images.json.
struct LinuxImage: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var version: String
    var kind: String
    var diskURL: URL
    var diskBytes: Int64
    var diskSHA256: String
    /// The disk's .hvsparse once decoded, before hv_sparse_unpack.
    var unpackedBytes: Int64
    var logicalBytes: Int64
    var firmwareURL: URL
    var firmwareBytes: Int64
    var firmwareSHA256: String
    var kernel: String?
    var minBuild: Int?
    /// A machine made from it starts in touch mode (LINUX-PLAN-12 decision 8: a Plasma image). Missing: the pointer.
    var touch: Bool?
    /// The image's login user (package-image.sh reads it from the build's manifest). Missing: a Henge image (checkGuest refuses it).
    var guestUser: String?
    /// Names the guest already uses, so an account name cannot clash (package-image.sh reads them from /etc/passwd). Missing: none known.
    var reservedUsers: [String]?

    var downloadBytes: Int64 { diskBytes + firmwareBytes }
    var key: String { "\(id)@\(version)" }

    /// Free space an install takes: what is left to download, the decoded file, and 1 GB of margin.
    func spaceNeeded(alreadyDownloaded: Int64 = 0) -> Int64 {
        max(downloadBytes - alreadyDownloaded, 0) + unpackedBytes + (1 << 30)
    }

    /// Free space for the unpack alone: the decoded file and the disk both exist for a while.
    var unpackSpaceNeeded: Int64 { 2 * unpackedBytes + (1 << 30) }
}

enum LinuxCatalogue {
    static let urlKey = "tux.linux.catalogueURL"

    /// The hidden override typed in Settings, or nil: empty, not http(s), or the built-in address itself.
    static var configuredURL: URL? { CatalogueSource.override(from: UserDefaults.standard.string(forKey: urlKey)) }

    /// The address the list is read from now.
    static var sourceURL: URL { configuredURL ?? CatalogueSource.builtIn }

    /// The newest catalogue layout this app reads (the optional top-level "format"; missing means 1).
    static let supportedFormat = 1
    /// A catalogue is a few KB; anything near this is not one.
    static let maxCatalogueBytes = 1 << 20

    /// A list and the entries left out of it, each with its reason.
    struct Parsed: Equatable {
        var images: [LinuxImage]
        var dropped: [String]
    }

    /// File names in the catalogue may be relative: the packages sit next to linux-images.json.
    /// Entries are read one by one: a bad entry is dropped with a reason, and a repeated id keeps the first.
    static func parseEntries(_ data: Data, base: URL) throws -> Parsed {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let list = root["images"] as? [[String: Any]] else {
            throw LinuxError.text("The catalogue has no list of images.")
        }
        if let format = root["format"] {
            guard let n = format as? Int, n >= 1 else { throw LinuxError.text("The catalogue has a format that is not a number.") }
            if n > supportedFormat { throw CatalogueFailure(.needsNewerApp, detail: "catalogue format \(n); this app reads \(supportedFormat)") }
        }
        var out = Parsed(images: [], dropped: [])
        var seen = Set<String>()
        for (index, raw) in list.enumerated() {
            var entry = raw
            for key in ["diskURL", "firmwareURL"] {
                if let s = entry[key] as? String, let u = URL(string: s, relativeTo: base)?.absoluteURL { entry[key] = u.absoluteString }
            }
            // hints for the screen: read when well formed, left out when not
            if !(entry["reservedUsers"] is [String]) { entry["reservedUsers"] = nil }
            if !(entry["touch"] is Bool) { entry["touch"] = nil }
            let label = "entry \(index + 1) (\(entry["id"] as? String ?? "no id"))"
            do {
                let json = try JSONSerialization.data(withJSONObject: entry)
                let image = try JSONDecoder().decode(LinuxImage.self, from: json)
                try validate(image)
                guard seen.insert(image.id).inserted else { out.dropped.append("\(label): the id is used by an earlier entry"); continue }
                out.images.append(image)
            } catch let error as LinuxError {
                out.dropped.append("\(label): \(error.message)")
            } catch {
                out.dropped.append("\(label): not in the format Tuxedo expects")
            }
        }
        return out
    }

    /// The entries that read, or an error when none do.
    static func decode(_ data: Data, base: URL) throws -> [LinuxImage] {
        let parsed = try parseEntries(data, base: base)
        if parsed.images.isEmpty, let first = parsed.dropped.first { throw LinuxError.text("The catalogue is not in the format Tuxedo expects (\(first)).") }
        return parsed.images
    }

    /// 1 TiB keeps every size sum and shift far from overflow.
    static let maxBytes: Int64 = 1 << 40
    /// The Disk size stepper stops here (GiB), so a bigger image has no valid setting.
    static let maxDiskGB = 512

    /// id and version go into file names: no path separators, no "..".
    static func safeName(_ s: String) -> Bool {
        !s.isEmpty && s.count <= 64 && !s.hasPrefix(".") && !s.contains("..")
            && s.unicodeScalars.allSatisfy { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || "._-+".unicodeScalars.contains($0)) }
    }

    private static func validate(_ image: LinuxImage) throws {
        guard safeName(image.id) else { throw LinuxError.text("The catalogue has an image id that is not a plain name.") }
        guard safeName(image.version) else { throw LinuxError.text("\(image.name) has a version that is not a plain name.") }
        let sizes = [image.diskBytes, image.unpackedBytes, image.logicalBytes, image.firmwareBytes]
        guard sizes.allSatisfy({ $0 >= 0 && $0 <= maxBytes }) else { throw LinuxError.text("\(image.name) has a size that is out of range.") }
        guard image.logicalBytes <= Int64(maxDiskGB) << 30 else { throw LinuxError.text("\(image.name) needs a bigger disk than Tuxedo can make.") }
    }

    /// One failure type, and only entries this app can install (see `offered`).
    /// Nothing left is `empty`; every entry bad is `badData`; every entry needing a newer build is `needsNewerApp`.
    static func parse(_ data: Data, base: URL, appBuild: Int) -> Result<Parsed, CatalogueFailure> {
        guard !exceedsCap(Int64(data.count)) else { return .failure(CatalogueFailure(.badData, detail: "\(data.count) bytes")) }
        do {
            var parsed = try parseEntries(data, base: base)
            if parsed.images.isEmpty {
                return .failure(parsed.dropped.isEmpty ? CatalogueFailure(.empty) : CatalogueFailure(.badData, detail: parsed.dropped.joined(separator: "; ")))
            }
            let usable = offered(parsed.images)
            parsed.dropped += parsed.images.filter { !usable.contains($0) }.map { "\($0.id): an image for Henge, not offered" }
            if usable.isEmpty { return .failure(CatalogueFailure(.empty, detail: parsed.dropped.joined(separator: "; "))) }
            if allNeedNewerApp(usable, appBuild: appBuild) { return .failure(CatalogueFailure(.needsNewerApp, detail: "every entry needs a build above \(appBuild)")) }
            parsed.images = usable
            return .success(parsed)
        } catch let failure as CatalogueFailure {
            return .failure(failure)
        } catch {
            return .failure(CatalogueFailure(.badData, detail: error.localizedDescription))
        }
    }

    /// What a person can install: an entry with no guestUser is a Henge image (checkGuest refuses it).
    static func offered(_ images: [LinuxImage]) -> [LinuxImage] { images.filter { !($0.guestUser ?? "").isEmpty } }

    /// Every entry needs a newer app.
    static func allNeedNewerApp(_ images: [LinuxImage], appBuild: Int) -> Bool {
        !images.isEmpty && images.allSatisfy { ($0.minBuild ?? 0) > appBuild }
    }

    /// Only a 200 answer has a list; any other status is a server error.
    static func answer(_ data: Data, status: Int) -> Result<Data, CatalogueFailure> {
        status == 200 ? .success(data) : .failure(CatalogueFailure.status(status))
    }

    static func exceedsCap(_ bytes: Int64) -> Bool { bytes > Int64(maxCatalogueBytes) }

    /// The whole fetch, body included, ends after this.
    static let fetchSeconds: TimeInterval = 30

    /// The cap and the time limit apply while the body arrives.
    static func fetchData(_ url: URL) async -> Result<Data, CatalogueFailure> {
        var request = URLRequest(url: url)
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 15
        config.timeoutIntervalForResource = fetchSeconds
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        do {
            let (bytes, response) = try await session.bytes(for: request)
            if case .failure(let f) = answer(Data(), status: (response as? HTTPURLResponse)?.statusCode ?? 0) { return .failure(f) }
            if exceedsCap(response.expectedContentLength) { return .failure(.transport(URLError(.dataLengthExceedsMaximum))) }
            let deadline = Date().addingTimeInterval(fetchSeconds)
            var data = Data()
            for try await byte in bytes {
                data.append(byte)
                if data.count % 4096 == 0 {
                    if exceedsCap(Int64(data.count)) { return .failure(.transport(URLError(.dataLengthExceedsMaximum))) }
                    if Date() > deadline { return .failure(.transport(URLError(.timedOut))) }
                }
            }
            if exceedsCap(Int64(data.count)) { return .failure(.transport(URLError(.dataLengthExceedsMaximum))) }
            return .success(data)
        } catch {
            return .failure(CatalogueFailure.transport(error))
        }
    }

    /// Fetches `source`, falls back to the saved list, saves a good one. Nil when cancelled or `source` is no longer the address in use.
    static func load(source: URL, now: Date = Date()) async -> Result<CatalogueOutcome, CatalogueFailure>? {
        let fetched = await fetchData(source)
        if Task.isCancelled || !CatalogueSource.same(source, sourceURL) { return nil }
        let resolved = CatalogueResolve.resolve(fetched, source: source, saved: CatalogueStore.read(), now: now, appBuild: appBuild)
        if let cache = resolved.newCache { CatalogueStore.write(cache) }
        return resolved.result
    }

    /// An entry that needs a newer Tuxedo is refused.
    static func checkBuild(_ image: LinuxImage, appBuild: Int) throws {
        if let min = image.minBuild, min > appBuild {
            throw LinuxError.text("\(image.name) needs a newer Tuxedo (build \(min); this is build \(appBuild)). Update Tuxedo to install it.")
        }
    }

    /// An entry with no guestUser is a Henge image: its guest tools use names this app does not serve.
    static func checkGuest(_ image: LinuxImage) throws {
        if (image.guestUser ?? "").isEmpty {
            throw LinuxError.text("\(image.name) is an image for Henge. Its Linux tools cannot talk to Tuxedo. Use a catalogue made for Tuxedo.")
        }
    }

    static var appBuild: Int { Int(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "") ?? 0 }

    static func checkSpace(_ image: LinuxImage, free: Int64, alreadyDownloaded: Int64 = 0) throws {
        let needed = image.spaceNeeded(alreadyDownloaded: alreadyDownloaded)
        if free > 0 && free < needed {
            throw LinuxError.text("This install needs about \(sizeText(needed)) free; this device has \(sizeText(free)).")
        }
    }

    static func checkUnpackSpace(_ image: LinuxImage, free: Int64) throws {
        let needed = image.unpackSpaceNeeded
        if free > 0 && free < needed {
            throw LinuxError.text("Unpacking needs about \(sizeText(needed)) free; this device has \(sizeText(free)).")
        }
    }

    static func sizeText(_ bytes: Int64) -> String {
        let f = ByteCountFormatter()
        f.countStyle = .file
        f.allowedUnits = [.useGB, .useMB]
        return f.string(fromByteCount: bytes)
    }
}

/// Where the list comes from: the built-in address, or the hidden override in `tux.linux.catalogueURL`.
enum CatalogueSource {
    static let builtIn = URL(string: "https://walkies.site/tux-linux-catalogue/linux-images.json")!

    /// A typed value is an override only when it is an http(s) address other than the built-in one.
    /// Empty, junk and the built-in address itself all mean the built-in one.
    static func override(from text: String?) -> URL? {
        let t = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, let url = URL(string: t), let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let host = url.host, !host.isEmpty else { return nil }
        return same(url, builtIn) ? nil : url
    }

    /// The same address, ignoring case of scheme and host, a default port, a trailing slash, a fragment and a login.
    static func same(_ a: URL, _ b: URL) -> Bool { normal(a) == normal(b) }

    private static func normal(_ url: URL) -> String {
        guard var c = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url.absoluteString }
        c.scheme = c.scheme?.lowercased()
        c.host = c.host?.lowercased()
        if (c.scheme == "https" && c.port == 443) || (c.scheme == "http" && c.port == 80) { c.port = nil }
        c.fragment = nil
        c.user = nil
        c.password = nil
        while c.path.count > 1, c.path.hasSuffix("/") { c.path.removeLast() }
        return c.string ?? url.absoluteString
    }
}

/// Why a list could not be had. Each kind has one text.
struct CatalogueFailure: LocalizedError, Equatable {
    enum Kind: String, CaseIterable {
        case offline, empty, badData, needsNewerApp, serverError
        /// The override address could not be read, whatever the reason.
        case customAddress

        /// What happened.
        var title: String {
            switch self {
            case .offline: return "Tuxedo cannot load the list of systems."
            case .empty: return "No system is available now."
            case .badData, .serverError: return "Tuxedo cannot read the list of systems."
            case .needsNewerApp: return "These systems need a newer Tuxedo."
            case .customAddress: return "Tuxedo cannot load the list from its custom address."
            }
        }

        /// What to do.
        var hint: String {
            switch self {
            case .offline: return "Check your internet connection."
            case .empty: return "Try again later."
            case .badData, .serverError: return "This is a problem on our side. Try again later."
            case .needsNewerApp: return "Update Tuxedo in the App Store."
            case .customAddress: return ""
            }
        }

        var message: String { hint.isEmpty ? title : "\(title) \(hint)" }

        /// The last good list stands in. An empty list and a newer format are answers to act on, not to hide.
        var usesSavedList: Bool { self == .offline || self == .serverError || self == .badData }
    }

    var kind: Kind
    /// For the log only.
    var detail: String
    /// The override address, for `customAddress`.
    var address: String?

    init(_ kind: Kind, detail: String = "", address: String? = nil) {
        self.kind = kind
        self.detail = detail
        self.address = address
    }

    /// The text: the kind's, or for `customAddress` one that names the address.
    var message: String { kind == .customAddress ? "Tuxedo cannot load the list from \(address ?? "its custom address")." : kind.message }

    var errorDescription: String? { message }

    static func status(_ code: Int) -> CatalogueFailure { CatalogueFailure(.serverError, detail: "HTTP \(code)") }

    static func transport(_ error: Error) -> CatalogueFailure {
        guard let e = error as? URLError else { return CatalogueFailure(.offline, detail: error.localizedDescription) }
        switch e.code {
        case .badServerResponse, .cannotParseResponse, .zeroByteResource, .cannotDecodeContentData, .cannotDecodeRawData, .dataLengthExceedsMaximum:
            return CatalogueFailure(.badData, detail: e.localizedDescription)
        case .secureConnectionFailed, .serverCertificateUntrusted, .serverCertificateHasBadDate, .serverCertificateHasUnknownRoot,
             .serverCertificateNotYetValid, .clientCertificateRejected, .appTransportSecurityRequiresSecureConnection, .httpTooManyRedirects,
             .redirectToNonExistentLocation:
            return CatalogueFailure(.serverError, detail: e.localizedDescription)
        default:
            return CatalogueFailure(.offline, detail: e.localizedDescription)
        }
    }
}

/// The last good list as the server sent it, with where and when it came from.
struct CatalogueCache: Codable, Equatable {
    var source: String
    var savedAt: Date
    var json: Data

    static let fileName = "Linux catalogue cache.json"

    func encoded() -> Data? {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return try? e.encode(self)
    }

    static func decoded(_ data: Data) -> CatalogueCache? {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return try? d.decode(CatalogueCache.self, from: data)
    }
}

/// A list for the screen, fresh or saved.
struct CatalogueOutcome: Equatable {
    struct Saved: Equatable {
        var at: Date
        /// The failure that made the saved list stand in.
        var because: CatalogueFailure.Kind
    }

    var images: [LinuxImage]
    var source: URL
    /// Nil: the list is fresh.
    var saved: Saved?
    /// Entries left out, each with its reason; for the log.
    var dropped: [String] = []

    /// Text over a saved list, with its date.
    func note(locale: Locale = .current, timeZone: TimeZone = .current) -> String? {
        guard let saved else { return nil }
        let date = saved.at.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: locale, timeZone: timeZone))
        let lead = saved.because == .offline ? "You are offline." : "The list could not be refreshed."
        return "\(lead) Showing the list saved on \(date)."
    }
}

enum CatalogueResolve {
    /// The list to show and the cache to write, from one fetch.
    static func resolve(_ fetched: Result<Data, CatalogueFailure>, source: URL, saved: CatalogueCache?, now: Date, appBuild: Int)
        -> (result: Result<CatalogueOutcome, CatalogueFailure>, newCache: CatalogueCache?) {
        var failure: CatalogueFailure
        switch fetched {
        case .success(let data):
            switch LinuxCatalogue.parse(data, base: source, appBuild: appBuild) {
            case .success(let parsed):
                return (.success(CatalogueOutcome(images: parsed.images, source: source, saved: nil, dropped: parsed.dropped)),
                        CatalogueCache(source: source.absoluteString, savedAt: now, json: data))
            case .failure(let f): failure = f
            }
        case .failure(let f):
            failure = f
        }
        if failure.kind.usesSavedList, let list = savedList(saved, source: source, because: failure.kind, appBuild: appBuild) { return (.success(list), nil) }
        // an unreadable override gets its own text; an answer (empty, newer app) keeps its kind
        if failure.kind.usesSavedList, !CatalogueSource.same(source, CatalogueSource.builtIn) {
            failure = CatalogueFailure(.customAddress, detail: "\(failure.kind.rawValue) \(failure.detail)", address: source.absoluteString)
        }
        return (.failure(failure), nil)
    }

    /// The saved list, when it is for this address and still reads.
    static func savedList(_ saved: CatalogueCache?, source: URL, because: CatalogueFailure.Kind, appBuild: Int) -> CatalogueOutcome? {
        guard let saved, let origin = URL(string: saved.source), CatalogueSource.same(origin, source),
              case .success(let parsed) = LinuxCatalogue.parse(saved.json, base: source, appBuild: appBuild) else { return nil }
        return CatalogueOutcome(images: parsed.images, source: source, saved: .init(at: saved.savedAt, because: because), dropped: parsed.dropped)
    }
}

/// The cache file on disk, in Application Support next to the machines.
enum CatalogueStore {
    static var file: URL { MachinePaths.root.deletingLastPathComponent().appendingPathComponent(CatalogueCache.fileName) }

    static func read(_ url: URL = file) -> CatalogueCache? {
        (try? Data(contentsOf: url)).flatMap(CatalogueCache.decoded)
    }

    static func write(_ cache: CatalogueCache, to url: URL = file) {
        guard let data = cache.encoded() else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: url, options: .atomic)
    }
}

struct LinuxError: LocalizedError {
    let message: String
    static func text(_ s: String) -> LinuxError { LinuxError(message: s) }
    var errorDescription: String? { message }
}

final class CancelFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var set = false

    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return set }
    func cancel() { lock.lock(); set = true; lock.unlock() }
}

enum FileHash {
    /// SHA-256 of a file as lowercase hex, read in 4 MB pieces so a 300 MB image never sits in memory.
    /// `cancelled` is asked before each piece; a yes throws CancellationError.
    static func sha256(of url: URL, progress: ((Int64) -> Void)? = nil, cancelled: (() -> Bool)? = nil) throws -> String {
        let h = try FileHandle(forReadingFrom: url)
        defer { try? h.close() }
        var hasher = SHA256()
        var done: Int64 = 0
        while true {
            if cancelled?() == true || Task.isCancelled { throw CancellationError() }
            let chunk = try h.read(upToCount: 4 << 20) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
            done += Int64(chunk.count)
            progress?(done)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Deletes the file and throws when its hash is not the catalogue's.
    /// A cancel keeps the file: it is not known to be bad.
    static func verify(_ url: URL, expected: String, what: String, progress: ((Int64) -> Void)? = nil, cancelled: (() -> Bool)? = nil) throws {
        let actual = try sha256(of: url, progress: progress, cancelled: cancelled)
        if actual != expected.lowercased() {
            try? FileManager.default.removeItem(at: url)
            throw LinuxError.text("The \(what) download was damaged (its checksum does not match). Tuxedo deleted it: try again.")
        }
    }
}
