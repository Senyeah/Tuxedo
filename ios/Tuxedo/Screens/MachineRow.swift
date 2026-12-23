// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI

/// The saved picture when this machine's gate rule allows it now; the Linux glyph before that.
struct MachinePicture: View {
    let machine: VirtualMachine
    var allowed = false
    var glyphSize: CGFloat = 20

    var body: some View {
        ZStack {
            Rectangle().fill(.quaternary)
            if allowed, let image = ThumbnailCache.shared.image(at: MachinePreview.file(for: machine)) {
                Color.clear.overlay(alignment: .top) { Image(uiImage: image).resizable().aspectRatio(contentMode: .fill) }.clipped()
            } else {
                Image(systemName: "terminal").font(.system(size: glyphSize)).foregroundStyle(.secondary)
            }
        }
        .accessibilityHidden(true)
    }
}

/// One machine: name, one status line, one control (2-control-centre 3.2).
struct MachineRow: View {
    let machine: VirtualMachine
    let display: RowDisplay
    var allowPicture = false
    /// The row is selected on the accent colour (iPad sidebar): symbol, text and control go white.
    var selected = false
    /// The narrow iPad sidebar: the status line may use two lines.
    var sidebar = false
    var perform: (ListRowState.Control) -> Void = { _ in }
    @Environment(\.dynamicTypeSize) private var type

    private var stacked: Bool { type.isAccessibilitySize }
    private var ownLine: Bool { stacked || display.longControl }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if !stacked {
                MachinePicture(machine: machine, allowed: allowPicture)
                    .frame(width: 44, height: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
            if ownLine {
                VStack(alignment: .leading, spacing: 8) { text; control }
            } else {
                text
                Spacer(minLength: 4)
                control
            }
        }
        .frame(minHeight: 56)
        .accessibilityElement(children: .combine)
        .accessibilityValue(display.voice)
    }

    private var text: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(machine.name).font(.headline).lineLimit(stacked ? nil : 1)
            HStack(spacing: 6) {
                if display.spinner { ProgressView().controlSize(.small) }
                else if let symbol = display.symbol {
                    Image(systemName: symbol).font(.caption)
                        .foregroundStyle(selected ? Color.white : display.color) // colour only on the symbol; white when selected
                }
                Text(display.text).font(.footnote)
                    .foregroundStyle(selected ? Color.white : (display.tone == .warn ? Color.primary : Color.secondary))
                    .lineLimit(stacked ? nil : (display.longControl || display.twoLines || sidebar ? 2 : 1))
                    .minimumScaleFactor(stacked ? 1 : 0.8)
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
                .buttonBorderShape(.capsule)
                .controlSize(.small)
                .tint(selected ? .white : (display.control == .forceStop ? .red : nil))
                .frame(minHeight: 44)
        }
    }
}
