// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit
import Combine

/// The row above the keyboard, and the page of other keys that takes the keyboard's place.
/// One row serves the machine's keyboard and the serial console; the sink says where the keys go.
protocol KeySink: AnyObject {
    var isConsole: Bool { get }
    func key(_ code: UInt16, down: Bool)
    func text(_ c: Character)
    func control(_ c: Character)
    func paste(_ text: String)
}

extension KeySink {
    func tap(_ code: UInt16) {
        key(code, down: true)
        key(code, down: false)
    }
}

/// The machine's own keyboard device.
final class MachineKeys: KeySink {
    var isConsole: Bool { false }
    func key(_ code: UInt16, down: Bool) { tux_vm_key(code, down ? 1 : 0) }
    func text(_ c: Character) { Keys.type(c) }
    func control(_ c: Character) {
        StickyKeys.shared.releaseAll()
        Keys.chord(LinuxKey.ctrl, c)
    }
    func paste(_ text: String) {
        let saved = UserDefaults.standard.string(forKey: Sharing.PasteKeys.storageKey) ?? ""
        Sharing.paste(text, console: false, keys: Sharing.PasteKeys(rawValue: saved) ?? .control)
    }
}

/// Whether the page of other keys is up.
final class KeyRowState: ObservableObject {
    @Published var page = false
}

private enum KeyStyle {
    static let face = Color(red: 0.227, green: 0.227, blue: 0.239)
    static let board = Color(red: 0.11, green: 0.11, blue: 0.118)
    static func tap() { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
}

private struct KeyFace: ViewModifier {
    var on: Bool
    func body(content: Content) -> some View {
        content
            .font(.subheadline.weight(.semibold))
            .lineLimit(1).minimumScaleFactor(0.6)
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: FnPage.keyHeight, maxHeight: FnPage.keyHeight)
            .background(on ? Desk.accent : KeyStyle.face, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .contentShape(Rectangle())
    }
}

struct KeyRow: View {
    let sink: KeySink
    @ObservedObject var state: KeyRowState
    let hide: () -> Void
    @ObservedObject private var sticky = StickyKeys.shared

    var body: some View {
        GeometryReader { g in
            // Nine keys share the width; super is a little wider.
            let unit = max((g.size.width - 8 - 8 * 4) / 9.2, 1)
            HStack(spacing: 4) {
                HeldKey(label: "esc", name: "Escape", code: LinuxKey.esc, sink: sink).frame(width: unit)
                HeldKey(label: "tab", name: "Tab", code: LinuxKey.tab, sink: sink).frame(width: unit)
                modifier("ctrl", "Control", LinuxKey.ctrl).frame(width: unit)
                modifier("alt", "Alt", LinuxKey.alt).frame(width: unit)
                modifier("super", "Super", LinuxKey.superKey).frame(width: unit * 1.2)
                ArrowKey(sink: sink).frame(width: unit)
                paste.frame(width: unit)
                Button {
                    KeyStyle.tap()
                    state.page.toggle()
                } label: {
                    Text("fn").modifier(KeyFace(on: state.page))
                }
                .accessibilityLabel("Other keys")
                .accessibilityAddTraits(state.page ? .isSelected : [])
                .frame(width: unit)
                Button(action: hide) {
                    Image(systemName: "keyboard.chevron.compact.down").modifier(KeyFace(on: false))
                }
                .accessibilityLabel("Hide keyboard")
                .frame(width: unit)
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 4)
            .padding(.vertical, 5)
        }
        .frame(height: Self.height)
        .background(Color.black)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
    }

    static let height: CGFloat = 54

    /// The system's button: iOS asks no permission for it.
    private var paste: some View {
        PasteButton(payloadType: String.self) { texts in
            guard let text = texts.first else { return }
            StickyKeys.shared.releaseAll()
            sink.paste(text)
        }
        .labelStyle(.iconOnly)
        .buttonBorderShape(.roundedRectangle(radius: 10))
        .tint(KeyStyle.face)
        .controlSize(.large)
        .frame(maxWidth: .infinity, minHeight: FnPage.keyHeight, maxHeight: FnPage.keyHeight)
        .background(KeyStyle.face, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityHint("Types the copied text into the machine")
    }

    private func modifier(_ label: String, _ name: String, _ code: UInt16) -> some View {
        let hold = sticky.latch.held[code]
        return Button {
            KeyStyle.tap()
            sticky.tap(code, console: sink.isConsole)
        } label: {
            Text(label)
                .modifier(KeyFace(on: hold != nil))
                .overlay(alignment: .bottom) { // a locked key has a bar under its name
                    if hold == .locked { Capsule().fill(.white).frame(width: 18, height: 3).padding(.bottom, 5) }
                }
        }
        .accessibilityLabel(name)
        .accessibilityValue(hold == .locked ? "Locked" : (hold == .once ? "On for the next key" : "Off"))
        .accessibilityAddTraits(hold != nil ? .isSelected : [])
    }
}

/// A key that goes down when touched and up when let go, so holding it repeats as on a keyboard.
private struct HeldKey: View {
    let label: String
    let name: String
    let code: UInt16
    let sink: KeySink
    @GestureState private var touched = false
    @State private var down = false
    @State private var repeating: Task<Void, Never>?

    var body: some View {
        Text(label)
            .modifier(KeyFace(on: down))
            .gesture(DragGesture(minimumDistance: 0).updating($touched) { _, t, _ in t = true })
            .onChange(of: touched) { _, t in set(t) } // a cancelled touch ends here too
            .onDisappear { set(false) }
            .accessibilityElement()
            .accessibilityLabel(name)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction {
                sink.tap(code)
                StickyKeys.shared.used()
            }
    }

    private func set(_ t: Bool) {
        guard t != down else { return }
        down = t
        repeating?.cancel()
        if t {
            KeyStyle.tap()
            sink.key(code, down: true)
            guard sink.isConsole else { return } // the machine repeats a held key itself
            repeating = Task { @MainActor in
                try? await Task.sleep(nanoseconds: 400_000_000)
                while !Task.isCancelled {
                    sink.key(code, down: true)
                    try? await Task.sleep(nanoseconds: 80_000_000)
                }
            }
        } else {
            sink.key(code, down: false)
            StickyKeys.shared.used()
        }
    }
}

private struct ArrowKey: View {
    let sink: KeySink
    @GestureState private var touched = false
    @State private var drag = ArrowPad.Drag()
    @State private var moved = false
    @State private var last: DragGesture.Value?
    @State private var repeating: Task<Void, Never>?

    var body: some View {
        GeometryReader { g in
            Image(systemName: "arrow.up.and.down.and.arrow.left.and.right")
                .modifier(KeyFace(on: touched))
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .updating($touched) { _, t, _ in t = true }
                        .onChanged { move($0) }
                        .onEnded { end($0, size: g.size) })
        }
        .frame(height: FnPage.keyHeight)
        .onChange(of: touched) { _, t in if !t { stop() } }
        .onDisappear { stop() }
        .accessibilityElement()
        .accessibilityLabel("Arrow keys")
        .accessibilityActions {
            ForEach(ArrowPad.Direction.allCases, id: \.self) { d in
                Button(d.name) {
                    send(d)
                    StickyKeys.shared.used()
                }
            }
        }
    }

    private func send(_ d: ArrowPad.Direction) { sink.tap(d.code) }

    private func move(_ v: DragGesture.Value) {
        last = v
        let steps = drag.move(to: v.translation)
        if !steps.isEmpty {
            moved = true
            KeyStyle.tap()
            steps.forEach(send)
        }
        if repeating == nil {
            repeating = Task { @MainActor in
                var held = 0.0
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 80_000_000)
                    guard !Task.isCancelled, let t = last?.translation else { return }
                    held = max(abs(t.width), abs(t.height)) >= ArrowPad.repeatAt ? held + 0.08 : 0
                    if held >= 0.4 { send(ArrowPad.direction(dx: t.width, dy: t.height)) }
                }
            }
        }
    }

    private func end(_ v: DragGesture.Value, size: CGSize) {
        if !moved, let d = ArrowPad.tap(at: v.location, size: size) {
            KeyStyle.tap()
            send(d)
        }
    }

    private func stop() {
        guard repeating != nil || moved else { return }
        repeating?.cancel()
        repeating = nil
        drag = ArrowPad.Drag()
        (moved, last) = (false, nil)
        StickyKeys.shared.used()
    }
}

/// The page of other keys, where the keyboard was.
private struct FnKeys: View {
    let sink: KeySink

    var body: some View {
        GeometryReader { g in
            VStack(spacing: FnPage.gap) {
                ForEach(Array(FnPage.rows(width: g.size.width).enumerated()), id: \.offset) { _, row in
                    HStack(spacing: 6) {
                        ForEach(row, id: \.title) { key in button(key) }
                    }
                }
            }
            .padding(.vertical, FnPage.padding)
            .padding(.horizontal, 6)
        }
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
    }

    @ViewBuilder private func button(_ key: FnPage.Key) -> some View {
        if case .code(let code) = key.action {
            HeldKey(label: key.title, name: key.name, code: code, sink: sink)
        } else {
            Button {
                KeyStyle.tap()
                switch key.action {
                case .text(let c): sink.text(c)
                case .ctrl(let c): sink.control(c)
                case .code: break
                }
                StickyKeys.shared.used()
            } label: {
                Text(key.title).modifier(KeyFace(on: false))
            }
            .buttonStyle(.plain)
            .accessibilityLabel(key.name)
        }
    }
}

/// The row and the page as UIKit takes them: an input accessory view and an input view.
final class KeyboardParts {
    let state = KeyRowState()
    var hide: () -> Void = {}
    private let sink: KeySink
    private var host: UIHostingController<KeyRow>?
    private var changes: AnyCancellable?

    /// `changed`: the page came or went; the owner reloads its input views.
    init(sink: KeySink, changed: @escaping () -> Void) {
        self.sink = sink
        changes = state.$page.dropFirst().removeDuplicates().receive(on: DispatchQueue.main).sink { _ in changed() }
    }

    var row: UIView {
        if let host { return host.view }
        let host = UIHostingController(rootView: KeyRow(sink: sink, state: state, hide: { [weak self] in self?.hide() }))
        host.sizingOptions = []
        host.view.backgroundColor = .black
        host.view.frame = CGRect(x: 0, y: 0, width: UIScreen.main.bounds.width, height: KeyRow.height)
        host.view.autoresizingMask = .flexibleWidth
        self.host = host
        return host.view
    }

    private(set) lazy var page: UIView = FnInputView(sink: sink)
}

private final class FnInputView: UIInputView {
    private let host: UIHostingController<FnKeys>

    init(sink: KeySink) {
        host = UIHostingController(rootView: FnKeys(sink: sink))
        let width = UIScreen.main.bounds.width
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: FnPage.height(width: width)), inputViewStyle: .keyboard)
        allowsSelfSizing = true
        translatesAutoresizingMaskIntoConstraints = false
        host.sizingOptions = []
        host.safeAreaRegions = [] // the page's own height holds the home bar
        host.view.backgroundColor = UIColor(KeyStyle.board)
        backgroundColor = UIColor(KeyStyle.board)
        host.view.frame = bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        addSubview(host.view)
    }

    required init?(coder: NSCoder) { fatalError("made in code") }

    override var intrinsicContentSize: CGSize {
        let width = bounds.width > 0 ? bounds.width : UIScreen.main.bounds.width
        return CGSize(width: UIView.noIntrinsicMetric, height: FnPage.height(width: width) + (window?.safeAreaInsets.bottom ?? 0))
    }

    private var width: CGFloat = 0
    override func layoutSubviews() {
        super.layoutSubviews()
        if width != bounds.width {
            width = bounds.width
            invalidateIntrinsicContentSize()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        invalidateIntrinsicContentSize()
    }
}
