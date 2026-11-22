// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UniformTypeIdentifiers

/// Customize: the hardware and the options the person may change (design 3.4). Back keeps the values.
struct NewMachineCustomizePage: View {
    @ObservedObject var store: NewMachineStore
    @FocusState private var memoryFocus: Bool

    private var m: NewMachineModel { store.model }

    var body: some View {
        Form {
            if m.differsFromRecommended {
                Section {
                    Button { store.model.useRecommended() } label: { Text("Use Recommended Settings").lineLimit(2).minimumScaleFactor(0.5) }
                        .dynamicTypeSize(...DynamicTypeSize.accessibility2)
                }
            }

            Section {
                Picker("Processors", selection: $store.model.cpus) {
                    ForEach(Array(NewMachineModel.cpuRange), id: \.self) { Text("\($0)").tag($0) }
                }
                .adaptivePicker()
                LabeledContent {
                    HStack(spacing: 6) {
                        TextField("Memory", text: $store.model.memoryText)
                            .keyboardType(.decimalPad)
                            .multilineTextAlignment(.trailing)
                            .focused($memoryFocus)
                            .frame(maxWidth: 80)
                            .accessibilityLabel("Memory in gigabytes")
                        Text("GB").foregroundStyle(.secondary)
                    }
                } label: { Text("Memory") }
                if let text = m.memoryProblem { warning(text) }
                if let text = m.memoryNote { warning(text) }
                Picker("Disk Size", selection: Binding(get: { m.effectiveDiskGB }, set: { store.model.diskGB = $0 })) {
                    ForEach(m.diskOptions, id: \.self) { Text("\($0) GB").tag($0) }
                }
                .adaptivePicker()
            } header: {
                Text("Hardware").textCase(nil)
            } footer: {
                Text("The disk file grows as Linux uses it and can be enlarged later, never shrunk.")
            }

            Section {
                NavigationLink(value: NewMachinePage.folders) {
                    LabeledContent("Shared Folders", value: m.folders.isEmpty ? "None" : "\(m.folders.count)")
                }
                Picker("Control Linux With", selection: $store.model.touch) {
                    Text("Touch").tag(true)
                    Text("Pointer").tag(false)
                }
                .pickerStyle(.segmented)
                Picker("Screen Size", selection: $store.model.screen) {
                    ForEach(ScreenChoice.allCases) { Text($0.title(device: Device.name)).tag($0) }
                }
                .adaptivePicker()
            } header: {
                Text("Options").textCase(nil)
            } footer: {
                Text("Touch moves the pointer where you tap. Pointer works like a trackpad.")
            }
        }
        .navigationTitle("Customize")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { ToolbarItemGroup(placement: .keyboard) { Spacer(); Button("Done") { memoryFocus = false } } }
        .onChange(of: m.diskOptions) { _, options in if !options.contains(m.diskGB), let first = options.first(where: { $0 >= m.diskGB }) { store.model.diskGB = first } }
    }

    private func warning(_ text: String) -> some View {
        Label { Text(text).foregroundStyle(.primary) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
            .font(.footnote)
            .accessibilityLabel("Warning, \(text)")
    }
}

/// The folders the new machine shares: picked from Files, each with a mode.
struct NewMachineFoldersPage: View {
    @ObservedObject var store: NewMachineStore
    @State private var picking = false
    @State private var error: String?

    var body: some View {
        List {
            Section {
                ForEach($store.model.folders) { $folder in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(folder.name)
                        if let place = folder.displayPath { Text(place).font(.footnote).foregroundStyle(.secondary) }
                        Picker("Access", selection: $folder.mode) {
                            ForEach(SharedFolder.Mode.allCases, id: \.self) { Text(Self.title($0)).tag($0) }
                        }
                        .adaptivePicker()
                    }
                    .swipeActions { Button("Remove Folder", role: .destructive) { store.model.folders.removeAll { $0.id == folder.id } } }
                }
                Button { picking = true } label: { Label("Add Folder…", systemImage: "folder.badge.plus") }
                    .disabled(store.model.folders.count >= FolderPolicy.maxFolders)
            } footer: {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Folders appear in Linux under /media/tux.")
                    if let error { Label { Text(error).foregroundStyle(.primary) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) } }
                }
            }
        }
        .navigationTitle("Shared Folders")
        .navigationBarTitleDisplayMode(.inline)
        .fileImporter(isPresented: $picking, allowedContentTypes: [.folder]) { result in add(result) }
    }

    static func title(_ mode: SharedFolder.Mode) -> String {
        switch mode {
        case .readWrite: return "Read and Write"
        case .readOnly: return "Read Only"
        case .copyOnWrite: return "Keep Changes in the Machine"
        }
    }

    private func add(_ result: Result<URL, Error>) {
        error = nil
        switch result {
        case .failure(let e): error = e.localizedDescription
        case .success(let url):
            guard let bookmark = FolderPick.bookmark(url) else { error = "Tuxedo cannot keep access to that folder."; return }
            let name = FolderPolicy.safeName(url.lastPathComponent, taken: store.model.folders.map(\.name))
            store.model.folders.append(SharedFolder(name: name, bookmark: bookmark, displayPath: FolderPick.place(url)))
        }
    }
}
