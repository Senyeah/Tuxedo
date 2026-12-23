// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

/// One display on the iPad's USB-C port. It has a window only while the picture is on it: with no window of ours, iPadOS mirrors the iPad.
/// iOS 27 connects it through the scene accessory of ScreenHostingController, earlier systems through Info.plist.
@MainActor
final class ExternalDisplaySceneDelegate: UIResponder, UIWindowSceneDelegate {
    private let id = UUID()
    var window: UIWindow?
    private var windowScene: UIWindowScene?
    private var observers: [NSObjectProtocol] = []

    func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
        guard let scene = scene as? UIWindowScene else { return }
        windowScene = scene
        let screen = scene.screen
        screen.overscanCompensation = .none // the display must not resample the guest again
        Self.chooseMode(screen)
        let model = AppDelegate.model
        model.displayDidConnect(id, Self.info(screen), modes: Self.modesText(screen), chosen: Self.modeText(screen.currentMode))
        observers = [
            NotificationCenter.default.addObserver(forName: UIScreen.modeDidChangeNotification, object: screen, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.modeChanged() }
            },
            NotificationCenter.default.addObserver(forName: .tuxScreenChanged, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.sync() }
            },
        ]
        sync()
    }

    func sceneDidDisconnect(_ scene: UIScene) {
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
        hide()
        windowScene = nil
        AppDelegate.model.displayDidDisconnect(id)
    }

    /// The display's own preferred mode: the one it reports as native. A display that lists none keeps what iPadOS chose.
    private static func chooseMode(_ screen: UIScreen) {
        guard let preferred = screen.preferredMode, screen.currentMode != preferred else { return }
        screen.currentMode = preferred
    }

    private func modeChanged() {
        guard let screen = windowScene?.screen else { return }
        AppDelegate.model.displayDidChange(id, Self.info(screen), modes: Self.modesText(screen), chosen: Self.modeText(screen.currentMode))
    }

    static func info(_ screen: UIScreen) -> ExternalDisplayInfo {
        let mode = screen.currentMode?.size ?? .zero
        let pixels = mode.width >= 2 && mode.height >= 2 ? mode : screen.nativeBounds.size
        return ExternalDisplayInfo(pixels: pixels, nativeScale: screen.nativeScale, modes: screen.availableModes.map(\.size),
                                   hz: screen.maximumFramesPerSecond)
    }

    private static func modeText(_ mode: UIScreenMode?) -> String { mode.map { "\(Int($0.size.width))x\(Int($0.size.height))" } ?? "none" }

    private static func modesText(_ screen: UIScreen) -> String {
        let preferred = modeText(screen.preferredMode)
        let all = screen.availableModes.map { modeText($0) }
        return "[\(all.joined(separator: ", "))] preferred=\(preferred) native=\(Int(screen.nativeBounds.width))x\(Int(screen.nativeBounds.height)) bounds=\(Int(screen.bounds.width))x\(Int(screen.bounds.height))pt scale=\(screen.scale) overscan=\(screen.overscanCompensation.rawValue)"
    }

    /// The window shows while the picture is on this display, and only on the display that holds the picture.
    private func sync() {
        let model = AppDelegate.model
        if model.relayActive, model.holdsPicture(id) { show() } else { hide() }
    }

    private func show() {
        guard window == nil, let windowScene else { return }
        let window = UIWindow(windowScene: windowScene)
        window.backgroundColor = .black
        window.rootViewController = UIHostingController(rootView: ExternalScreenView(model: AppDelegate.model))
        window.isHidden = false
        self.window = window
        ScreenLog.log("display", "window shown on the display: \(Int(window.bounds.width))x\(Int(window.bounds.height)) pt")
    }

    private func hide() {
        guard let window else { return }
        window.rootViewController = nil // the view goes, and with it the picture's place
        window.isHidden = true
        self.window = nil
        ScreenLog.log("display", "window removed from the display: iPadOS mirrors the iPad again")
    }
}

/// What the display shows: the picture, and a note when the phone's side cannot send it. No controls.
struct ExternalScreenView: View {
    @ObservedObject var model: ScreenModel

    var body: some View {
        ZStack {
            Color.black
            ExternalPictureRepresentable(model: model, videoSize: model.videoSize, phoneState: model.phoneState)
            switch model.phoneState {
            case .paused:
                Color.black.opacity(0.55)
                note("Open Tuxedo on the iPhone")
            case .hidden:
                Color.black
                note("Unlock Tuxedo on the iPhone")
            case .running, .stopped:
                EmptyView()
            }
        }
        .ignoresSafeArea()
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 28, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 34).padding(.vertical, 18)
            .deskGlass(in: Capsule())
    }
}

struct ExternalPictureRepresentable: UIViewRepresentable {
    let model: ScreenModel
    var videoSize: CGSize
    var phoneState: LinkState

    func makeUIView(context: Context) -> ExternalPictureView { ExternalPictureView(model: model) }

    func updateUIView(_ view: ExternalPictureView, context: Context) {
        view.videoSize = videoSize
        view.refreshCursor()
    }
}

/// The picture fills the display. A stream of another aspect is letterboxed by the layer.
final class ExternalPictureView: UIView {
    private let model: ScreenModel
    private var changes: NSObjectProtocol?

    var videoSize = CGSize.zero {
        didSet { if oldValue != videoSize { setNeedsLayout() } }
    }

    @MainActor
    init(model: ScreenModel) {
        self.model = model
        super.init(frame: .zero)
        backgroundColor = .black
        isUserInteractionEnabled = false
        claimPicture()
        changes = NotificationCenter.default.addObserver(forName: .tuxScreenChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.claimPicture() }
        }
    }

    required init?(coder: NSCoder) { fatalError("made in code") }

    deinit { if let changes { NotificationCenter.default.removeObserver(changes) } }

    @MainActor private func claimPicture() {
        guard model.target == .externalDisplay else { return }
        model.attachPicture(to: self, name: "the display")
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if model.video.layer.superlayer === layer {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            model.video.layer.frame = bounds
            CATransaction.commit()
        }
        refreshCursor()
    }

    /// The cursor layer follows the picture, and shows only while the picture runs.
    func refreshCursor() {
        guard model.video.layer.superlayer === layer else { return }
        let active = model.screen == .picture && model.phoneState == .running && videoSize.width > 0
        let picture = TouchMapping.pictureRect(guest: videoSize, in: bounds)
        model.cursor.setPicture(active: active, scanout: videoSize, picture: picture, screenScale: window?.screen.scale ?? traitCollection.displayScale)
    }
}
