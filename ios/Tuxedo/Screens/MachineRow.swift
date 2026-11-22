// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// The saved picture, only after Face ID has passed in this launch (2-control-centre 3.1); the Linux glyph before that.
struct MachinePicture: View {
    let machine: VirtualMachine
    var gated = true

    private var image: UIImage? {
        guard !gated || SessionGate.passedThisLaunch else { return nil }
        return UIImage(contentsOfFile: MachinePreview.file(for: machine).path)
    }

    var body: some View {
        let shown = image
        ZStack {
            Rectangle().fill(.quaternary)
            if let shown {
                Image(uiImage: shown).resizable().aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "terminal").font(.title3).foregroundStyle(.secondary)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .accessibilityHidden(true)
    }
}

struct MachineRow: View {
    let machine: VirtualMachine
    let display: RowDisplay
    var compactRow = false // iPad sidebar: no thumbnail
    var perform: (ListRowState.Control) -> Void = { _ in }
    @Environment(\.dynamicTypeSize) private var type

    private var stacked: Bool { type.isAccessibilitySize }
    private var longControl: Bool { !display.isCircleX && (display.controlLabel?.count ?? 0) > 8 }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if !compactRow, !stacked {
                MachinePicture(machine: machine).frame(width: 64, height: 40)
            }
            if stacked || longControl {
                VStack(alignment: .leading, spacing: 8) { text; control }
            } else {
                text
                Spacer(minLength: 8)
                control
            }
        }
        .frame(minHeight: compactRow ? 44 : 64)
        .accessibilityElement(children: .combine)
        .accessibilityValue(display.voice)
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(machine.name).font(.headline)
            Text(MachineText.summary(machine)).font(.subheadline).foregroundStyle(.secondary)
            HStack(spacing: 6) {
                if display.spinner { ProgressView().controlSize(.small) }
                else if let symbol = display.symbol { Image(systemName: symbol).font(.caption).foregroundStyle(display.color) }
                Text(display.text).font(.subheadline).foregroundStyle(display.tone == .plain ? Color.secondary : display.color)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let progress = display.progress { ProgressView(value: progress).padding(.top, 2) }
        }
    }

    @ViewBuilder private var control: some View {
        if display.isCircleX {
            Button { perform(.cancelInstallation) } label: { Image(systemName: "xmark.circle").font(.title3).frame(minWidth: 44, minHeight: 44) }
                .buttonStyle(.borderless)
                .accessibilityLabel("Cancel Installation")
        } else if let label = display.controlLabel {
            Button(label) { perform(display.control) }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(display.control == .forceStop ? .red : nil)
                .frame(minHeight: 44)
        }
    }
}
