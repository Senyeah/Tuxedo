// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

/// SSH as one switch, the other ports below, and what Linux says about its network.
struct NetworkPage: View {
    let id: UUID
    @ObservedObject private var c = MachinesController.shared
    @ObservedObject private var machines = Machines.shared
    @ObservedObject private var owner = SessionOwner.shared
    @ObservedObject private var additions = SessionOwner.shared.additions
    @ObservedObject private var session = ForwardSession.shared
    @State private var ask: SSHRules.Offer?
    @State private var job: String?

    private var held: Bool { owner.core.machine == id && owner.phase != .off }
    private var running: Bool { held && owner.state == 1 && additions.running }
    private var liveCaps: AdditionsCaps? { held ? additions.state.caps : nil }

    var body: some View {
        if let m = c.machine(id) {
            let forwards = m.forwards ?? []
            List {
                sshSection(m, forwards)
                portsSection(m, forwards)
                linuxSection
            }
            .listStyle(.insetGrouped)
            .pageColumn()
            .pageTitle("Network")
            .alert(serverMissing ? "Install an SSH server in Linux?" : "Turn on SSH in Linux?", isPresented: Binding(get: { ask != nil }, set: { if !$0 { ask = nil } }), presenting: ask) { offer in
                switch offer {
                case .install: Button(serverMissing ? "Install" : "Turn On") { install() }
                case .wizard: Button("Set Up SSH") { openWizard(m) }
                default: EmptyView()
                }
                Button(offer == .install || offer == .wizard ? "Not Now" : "OK", role: .cancel) {}
            } message: { offer in
                Text(offerText(offer))
            }
        }
    }

    private var serverMissing: Bool { SSHRules.server(liveCaps ?? c.machine(id)?.additionsReport?.caps) != .disabled }

    private func offerText(_ offer: SSHRules.Offer) -> String {
        switch offer {
        case .startFirst: return "Needs a running machine."
        case .busy: return "Another Tuxedo Additions job is running."
        case .wizard: return "The SSH server needs a password or a key."
        case .install, .none: return ""
        }
    }

    private func offer(_ m: VirtualMachine) -> SSHRules.Offer {
        SSHRules.offer(caps: liveCaps ?? m.additionsReport?.caps, running: running, hasMedia: additions.hasMedia, jobRunning: additions.state.running)
    }

    private func toggle(_ on: Bool, _ m: VirtualMachine) {
        ForwardEdit.change(id) { SSHRules.turn(on, &$0) }
        guard on else { return }
        let offer = offer(m)
        if offer != .none { ask = offer }
    }

    private func install() {
        guard additions.insert() else { return }
        let new = SSHRules.job()
        if additions.start(job: new) { job = new.id }
    }

    private func openWizard(_ m: VirtualMachine) {
        guard additions.insert() else { return }
        AdditionsOpener.wizard(AdditionsWizardRequest(step: .ssh), for: m)
    }

    // MARK: SSH

    @ViewBuilder private func sshSection(_ m: VirtualMachine, _ forwards: [PortForward]) -> some View {
        let on = SSHRules.isOn(forwards)
        Section {
            SwitchRow(title: "SSH", subtitle: "Forwards a phone port to guest port 22",
                      on: Binding(get: { on }, set: { toggle($0, m) }))
                .disabled(!SSHRules.canTurnOn(forwards))
            if on, let rule = SSHRules.rule(forwards) {
                ForwardConnection(machine: id, rule: rule, user: m.user)
            }
            if let rule = SSHRules.rule(forwards) { // also while it is off: its port can be changed or removed
                NavigationLink { ForwardDetailView(machine: id, id: rule.id) } label: {
                    LabeledContent("Port") { portText(rule) }
                }
            }
            server(m, on: on)
        } footer: {
            Text(SSHRules.canTurnOn(forwards) ? "Reachable over Wi-Fi, Ethernet and VPN, never over cellular." : "All \(ForwardPolicy.maxRules) forwards are in use. Remove one for SSH.")
        }
    }

    @ViewBuilder private func server(_ m: VirtualMachine, on: Bool) -> some View {
        if let job, additions.state.job?.id == job {
            if let done = additions.state.job?.done {
                Text(done.ok ? "The SSH server is ready." : "The SSH server did not install.").foregroundStyle(done.ok ? Color.secondary : .red)
            } else if additions.state.job?.stopped != nil {
                Text(AdditionsText.noAnswer).foregroundStyle(.red)
            } else {
                HStack { ProgressView(); Text("Configuring the SSH server") }.accessibilityElement(children: .combine)
            }
        } else if on, offer(m) != .none {
            Button(serverMissing ? "Install the SSH Server" : "Turn On SSH in Linux") { ask = offer(m) }
        }
    }

    // MARK: Other ports

    private func portText(_ f: PortForward) -> some View {
        Text("\(String(f.phonePort)) → \(String(f.guestPort))").font(.system(.subheadline, design: .monospaced))
            .accessibilityLabel("Phone port \(String(f.phonePort)) to Linux port \(String(f.guestPort))")
    }

    private func portsSection(_ m: VirtualMachine, _ forwards: [PortForward]) -> some View {
        Section {
            ForEach(SSHRules.others(forwards)) { f in
                let problem = forwards.firstIndex(of: f).flatMap { ForwardPolicy.problem(forwards, at: $0) }
                NavigationLink { ForwardDetailView(machine: id, id: f.id) } label: {
                    HStack {
                        Text(ForwardPolicy.title(f))
                        Spacer()
                        ForwardStateLabel(enabled: f.enabled, problem: problem, shown: session.machine == id ? session.states[f.id] : nil)
                        portText(f).foregroundStyle(.secondary)
                    }
                }
            }
            Button("Add Port") {
                ForwardEdit.change(id) { list in
                    if list.count < ForwardPolicy.maxRules { list.append(ForwardPolicy.newRule(list)) }
                }
            }
            .disabled(forwards.count >= ForwardPolicy.maxRules)
        } header: {
            Text("Other Ports")
        }
    }

    // MARK: Linux

    @ViewBuilder private var linuxSection: some View {
        if let caps = liveCaps {
            Section("Linux") {
                LabeledContent("Internet") { Text(caps.network ? "Connected" : "Not connected").foregroundStyle(caps.network ? Color.green : .secondary) }
                if let address = caps.ips.first {
                    LabeledContent("Guest IP") { Text(address).font(.system(.subheadline, design: .monospaced)).textSelection(.enabled) }
                }
            }
        }
    }
}

/// Where another device connects to one port: the command or address with Copy, or why it cannot.
struct ForwardConnection: View {
    let machine: UUID
    let rule: PortForward
    let user: String
    @ObservedObject private var session = ForwardSession.shared
    @State private var copied: String?

    var body: some View {
        if session.machine != machine {
            Text("Needs a running machine.").foregroundStyle(.secondary)
        } else {
            switch session.states[rule.id] ?? .off {
            case .off:
                Text("Opening…").foregroundStyle(.secondary)
            case .listening(let local, _):
                ForEach(local, id: \.self) { commandBox(rule, $0, user: user, named: local.count > 1) }
            case .noLocalNetwork(let loopback):
                Text(ForwardPolicy.noLocalNetworkText).foregroundStyle(.orange)
                if loopback { commandBox(rule, ForwardPolicy.Address(ip: "127.0.0.1", interface: "lo0"), user: user, named: true) }
            case .failed(let why, let local):
                Text(why).foregroundStyle(.red)
                ForEach(local, id: \.self) { commandBox(rule, $0, user: user, named: true) }
            }
        }
    }

    private func commandBox(_ rule: PortForward, _ address: ForwardPolicy.Address, user: String, named: Bool) -> some View {
        let text = ForwardPolicy.connectText(rule, address: address.ip, user: user)
        return VStack(alignment: .leading, spacing: 8) {
            Text(text)
                .font(.system(.body, design: .monospaced))
                .textSelection(.enabled)
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color(.tertiarySystemFill), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            if named {
                Text(address.isLoopback ? "Loopback, for apps on this \(Device.name)" : ForwardPolicy.networkName(address.interface))
                    .font(.footnote).foregroundStyle(.secondary)
            }
            HStack(spacing: 10) {
                WideButton(copied == text ? "Copied" : "Copy", symbol: "doc.on.doc", kind: .plain) {
                    UIPasteboard.general.string = text
                    copied = text
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { if copied == text { copied = nil } }
                }
                ShareLink(item: text) { Text("Share").fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 28) }
                    .buttonStyle(.bordered).tint(.primary).buttonBorderShape(.capsule).controlSize(.large)
                    .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            }
        }
        .buttonStyle(.borderless)
        .padding(.vertical, 4)
    }
}
