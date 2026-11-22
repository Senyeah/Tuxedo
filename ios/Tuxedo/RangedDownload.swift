// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// Rules for fetching a file in range parts: pure, so a Mac test runs them.
enum RangedDownload {
    static func size(of part: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: part.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }

    struct Request: Equatable {
        var start: Int64
        var end: Int64

        var header: String { "bytes=\(start)-\(end)" }
        var length: Int64 { end - start + 1 }
    }

    static func nextRequest(have: Int64, total: Int64, segment: Int64) -> Request? {
        guard total > 0, segment > 0, have >= 0, have < total else { return nil }
        return Request(start: have, end: min(have + segment, total) - 1)
    }

    enum Verdict: Equatable {
        case append
        case replace
        case retry(String)
        case refused(InstallFailure)
    }

    /// `hadValidator`: the request carried If-Range, so a whole file for a later part means the file changed.
    static func judge(status: Int, contentRange: String?, bodyBytes: Int64, request: Request, total: Int64, hadValidator: Bool = false) -> Verdict {
        switch status {
        case 206:
            // "bytes start-end/total"
            guard let range = contentRange,
                  let span = range.split(separator: " ").last?.split(separator: "/"), span.count == 2,
                  let ends = span.first?.split(separator: "-"), ends.count == 2,
                  let start = Int64(ends[0]), let end = Int64(ends[1]) else {
                return .refused(InstallFailure(.serverStopped, detail: "The server sent no usable range."))
            }
            guard start == request.start, end >= start, end <= request.end else {
                return .refused(InstallFailure(.serverStopped, detail: "The server sent the wrong part of the file."))
            }
            if span[1] != "*", Int64(span[1]) != total {
                return .refused(InstallFailure(.damaged, detail: "The file on the server is not the one the catalogue lists."))
            }
            guard bodyBytes == end - start + 1 else { return .retry("The download ended early (\(bodyBytes) of \(end - start + 1) bytes).") }
            return .append
        case 200:
            if hadValidator && request.start > 0 { return .refused(InstallFailure(.damaged, detail: "The file on the server changed.")) }
            guard bodyBytes == total else {
                return .refused(InstallFailure(.damaged, detail: "The file on the server is not the one the catalogue lists."))
            }
            return .replace
        case 404, 410:
            return .refused(InstallFailure(.notFound))
        case 408, 429, 500...599:
            return .retry("The server answered \(status).")
        default:
            return .refused(InstallFailure(.serverStopped, detail: "The server answered \(status)."))
        }
    }

    /// Cuts `part` to `at` first, so a part is never added twice; a full disk is lowStorage.
    static func append(_ body: URL, to part: URL, at: Int64) throws -> Int64 {
        let fm = FileManager.default
        if !fm.fileExists(atPath: part.path), !fm.createFile(atPath: part.path, contents: nil) {
            throw InstallFailure(.other, detail: "Tuxedo couldn't create the download file.")
        }
        do {
            let out = try FileHandle(forWritingTo: part)
            defer { try? out.close() }
            try out.truncate(atOffset: UInt64(at))
            try out.seek(toOffset: UInt64(at))
            let input = try FileHandle(forReadingFrom: body)
            defer { try? input.close() }
            while let chunk = try input.read(upToCount: 4 << 20), !chunk.isEmpty { try out.write(contentsOf: chunk) }
            try out.synchronize()
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileWriteOutOfSpaceError {
            throw InstallFailure(.lowStorage)
        } catch {
            throw InstallFailure(.other, detail: "The download file could not be written (\(error.localizedDescription)).")
        }
        return size(of: part)
    }
}

extension InstallFailure: LocalizedError {
    var errorDescription: String? { message(name: "This system", total: 0, device: "device") }

    func message(name: String, total: Int64, device: String) -> String {
        switch kind {
        case .serverStopped:
            guard let done = bytes, total > 0 else { return "The server stopped. Try again later." }
            return "The server stopped at \(done / 1_000_000) of \(total / 1_000_000) MB. Try again later."
        case .notFound: return "The system file is not on the server now. Try again later."
        case .damaged: return "The downloaded file is damaged. Download it again."
        case .lowStorage:
            guard let missing = bytes, missing > 0 else { return "There is not enough space. Free some in Settings, General, \(device) Storage, then tap Resume." }
            let gb = (Double(missing) / 1e8).rounded(.up) / 10
            return "Free \(String(format: "%.1f", gb)) GB in Settings, General, \(device) Storage, then tap Resume."
        case .needsNewerApp: return "“\(name)” needs a newer Tuxedo. Update Tuxedo in the App Store."
        case .prepareFailed, .wrongSize: return "Tuxedo could not prepare the disk. Download it again."
        case .other: return detail ?? "The install stopped. Try again."
        }
    }
}
