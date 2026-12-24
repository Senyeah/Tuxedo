// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

/// The licence files that `ios/Tuxedo/Resources/legal/` puts in the app, as they are. Nothing is written here but the titles.
enum LegalFiles {
    struct File: Identifiable, Hashable {
        var name: String
        var title: String
        var id: String { name }
        var url: URL { Bundle.main.bundleURL.appendingPathComponent(name) }
    }

    /// Titles after docs/licensing.md. A file not named here shows under its file name.
    static let titles: [String: String] = [
        "LICENSE-StikJIT-MPL-2.0.txt": "StikJIT (MPL-2.0)",
        "LICENSE-idevice-MIT.txt": "idevice (MIT)",
        "LICENSES-rppairing-crates.txt": "Pairing library crates",
        "LICENSES-ANGLE.txt": "ANGLE and its libraries",
        "LICENSE-libepoxy-MIT.txt": "libepoxy (MIT)",
        "LICENSE-virglrenderer-MIT.txt": "virglrenderer (MIT)",
        "LICENSE-SwiftTerm-MIT.txt": "SwiftTerm (MIT)",
        "LICENSES-TuxedoAdditions.txt": "Tuxedo Additions",
    ]

    static let additions = File(name: "LICENSES-TuxedoAdditions.txt", title: titles["LICENSES-TuxedoAdditions.txt"] ?? "")

    /// Every licence file in the bundle, by title. The bundle holds them flat at its root.
    static var all: [File] {
        titles.keys.sorted().compactMap { name in
            let f = File(name: name, title: titles[name] ?? name)
            return FileManager.default.fileExists(atPath: f.url.path) ? f : nil
        }
        .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
    }

    static func text(_ file: File) -> String? { try? String(contentsOf: file.url, encoding: .utf8) }
}

struct LicencesScreen: View {
    var body: some View {
        List {
            Section {
                ForEach(LegalFiles.all) { file in
                    NavigationLink(file.title, value: file)
                }
            } footer: {
                if LegalFiles.all.isEmpty { Text("This build has no licence files.") }
            }
        }
        .readableWidth()
        .navigationTitle("Open Source Licences")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: LegalFiles.File.self) { LicenceFileScreen(file: $0) }
    }
}

struct LicenceFileScreen: View {
    let file: LegalFiles.File

    var body: some View {
        Group {
            if let text = LegalFiles.text(file) {
                LegalTextView(text: text)
            } else {
                ContentUnavailableView("This file could not be read.", systemImage: "doc")
            }
        }
        .navigationTitle(file.title)
        .navigationBarTitleDisplayMode(.inline)
    }
}

/// A `UITextView`, because a licence file can be 300 KB and `Text` lays all of it out at once.
private struct LegalTextView: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let v = UITextView()
        v.isEditable = false
        v.alwaysBounceVertical = true
        v.adjustsFontForContentSizeCategory = true
        v.font = UIFontMetrics(forTextStyle: .footnote).scaledFont(for: .monospacedSystemFont(ofSize: 12, weight: .regular))
        v.textColor = .label
        v.backgroundColor = .systemBackground
        v.textContainerInset = UIEdgeInsets(top: 12, left: 16, bottom: 24, right: 16)
        v.text = text
        return v
    }

    func updateUIView(_ uiView: UITextView, context: Context) {}
}

/// Get the Source Code: where the source of the GPL and LGPL parts is. Addresses are the ones in docs/licensing.md.
struct SourceCodeScreen: View {
    private struct Offer: Identifiable {
        var title: String
        var detail: String
        var url: URL
        var id: String { title }
    }

    private let offers = [
        Offer(title: "Additions: FFmpeg", detail: "walkies.site", url: URL(string: "https://walkies.site/tux-linux-catalogue/source/ffmpeg-9.0.2-tux2/")!),
        Offer(title: "U-Boot", detail: "walkies.site", url: URL(string: "https://walkies.site/tux-linux-catalogue/source/u-boot-v2026.10/")!),
        Offer(title: "Debian packages", detail: "snapshot.debian.org", url: URL(string: "https://snapshot.debian.org")!),
    ]

    var body: some View {
        List {
            Section {
                ForEach(offers) { o in
                    Link(destination: o.url) {
                        LabeledContent(o.title, value: o.detail)
                    }
                }
            }
            Section {
                NavigationLink("Written Offer", value: LegalFiles.additions)
            } footer: {
                Text("The written offer covers the Tuxedo Additions media.")
            }
        }
        .readableWidth()
        .navigationTitle("Get the Source Code")
        .navigationBarTitleDisplayMode(.inline)
        .navigationDestination(for: LegalFiles.File.self) { LicenceFileScreen(file: $0) }
    }
}
