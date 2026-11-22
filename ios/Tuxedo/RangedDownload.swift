// SPDX-License-Identifier: GPL-2.0-or-later
import Foundation

/// The rules for fetching a file in parts with HTTP range requests (#58): pure, so a Mac test can run them.
/// A download that stops for any reason (no network, Tuxedo closed or killed) goes on from where its part file ends.
/// LinuxTransfer asks for one part at a time (a background session cannot use data tasks, and a download task
/// hands over its bytes only when it ends) and appends each part after checking the answer.
enum RangedDownload {
    /// Bytes already in a part file, or 0.
    static func size(of part: URL) -> Int64 {
        ((try? FileManager.default.attributesOfItem(atPath: part.path)[.size]) as? NSNumber)?.int64Value ?? 0
    }

    /// The bytes from `start` to `end`, both included.
    struct Request: Equatable {
        var start: Int64
        var end: Int64

        var header: String { "bytes=\(start)-\(end)" }
        var length: Int64 { end - start + 1 }
    }

    /// nil when the file is whole.
    static func nextRequest(have: Int64, total: Int64, segment: Int64) -> Request? {
        guard total > 0, segment > 0, have >= 0, have < total else { return nil }
        return Request(start: have, end: min(have + segment, total) - 1)
    }

    enum Verdict: Equatable {
        /// The body is the part that was asked for (or a shorter one from its start): add it.
        case append
        /// The server ignored the range and sent the whole file: the part file starts again with it.
        case replace
        case refused(InstallFailure)
    }

    /// What to do with the answer to `request`. `total` is the size the catalogue lists.
    static func judge(status: Int, contentRange: String?, bodyBytes: Int64, request: Request, total: Int64) -> Verdict {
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
                return .refused(InstallFailure(.other, detail: "The file on the server is not the one the catalogue lists."))
            }
            guard bodyBytes == end - start + 1 else {
                return .refused(InstallFailure(.serverStopped, detail: "The download ended early (\(bodyBytes) of \(end - start + 1) bytes)."))
            }
            return .append
        case 200:
            guard bodyBytes == total else {
                return .refused(InstallFailure(.other, detail: "The file on the server is not the one the catalogue lists."))
            }
            return .replace
        case 404, 410:
            return .refused(InstallFailure(.notFound))
        default:
            return .refused(InstallFailure(.serverStopped, detail: "The server answered \(status)."))
        }
    }

    /// Puts the bytes of `body` into `part` from offset `at` (the part is cut to `at` first, so a part is never added twice).
    /// Returns the part's new size. A full disk is a lowStorage failure.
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
    var errorDescription: String? {
        switch kind {
        case .serverStopped: return detail ?? "The server stopped."
        case .notFound: return "The system file is not on the server now."
        case .damaged: return "The downloaded file is damaged."
        case .lowStorage: return "There is not enough space."
        case .needsNewerApp: return "This system needs a newer Tuxedo."
        case .prepareFailed: return "Tuxedo could not prepare the disk."
        case .wrongSize: return "The disk decoded to the wrong size."
        case .other: return detail ?? "The install stopped."
        }
    }
}
