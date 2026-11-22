// SPDX-License-Identifier: GPL-2.0-or-later
import SwiftUI
import UIKit

// The phone app's Desk style (ios/Tuxedo/Theme.swift), copied so this app needs no engine code.

enum Desk {
    static let page = tone(light: (242, 243, 247), dark: (11, 12, 16))
    static let card = tone(light: (255, 255, 255), dark: (22, 24, 31))
    static let raised = tone(light: (228, 230, 236), dark: (35, 38, 47))
    static let text = tone(light: (17, 19, 24), dark: (242, 243, 247))
    static let dim = tone(light: (92, 97, 112), dark: (144, 149, 164))
    static let accent = Color(red: 46 / 255, green: 107 / 255, blue: 1)
    static let accentLight = tone(light: (31, 91, 235), dark: (91, 141, 255))
    static let bad = tone(light: (210, 56, 43), dark: (255, 122, 112))
    static let hairline = Color(UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.1) : UIColor(white: 0, alpha: 0.1) })

    private static func tone(light: (Int, Int, Int), dark: (Int, Int, Int)) -> Color {
        func ui(_ c: (Int, Int, Int)) -> UIColor {
            UIColor(red: CGFloat(c.0) / 255, green: CGFloat(c.1) / 255, blue: CGFloat(c.2) / 255, alpha: 1)
        }
        let l = ui(light), d = ui(dark)
        return Color(UIColor { $0.userInterfaceStyle == .dark ? d : l })
    }
}

extension View {
    /// Liquid Glass where iOS has it, for controls floating over the picture.
    @ViewBuilder func deskGlass<S: Shape>(in shape: S, interactive: Bool = false) -> some View {
        #if compiler(>=6.2)
        if #available(iOS 26.0, *) {
            glassEffect(interactive ? .regular.interactive() : .regular, in: shape)
        } else {
            background(.ultraThinMaterial, in: shape)
        }
        #else
        background(.ultraThinMaterial, in: shape)
        #endif
    }

    func deskColumn() -> some View {
        frame(maxWidth: 560).frame(maxWidth: .infinity)
    }

    func deskCard(radius: CGFloat = 22) -> some View {
        background(Desk.card, in: RoundedRectangle(cornerRadius: radius, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: radius, style: .continuous).stroke(Desk.hairline, lineWidth: 0.5))
    }
}

/// The one action a screen is for.
struct DeskButtonStyle: ButtonStyle {
    var enabled = true
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 19, weight: .bold))
            .foregroundStyle(enabled ? Color.white : Desk.dim)
            .frame(maxWidth: .infinity)
            .frame(height: 58)
            .background(enabled ? Desk.accent : Desk.raised, in: Capsule())
            .opacity(configuration.isPressed ? 0.85 : 1)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// A text button under the main action.
struct DeskLinkStyle: ButtonStyle {
    var tint: Color = Desk.accentLight
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.vertical, 6)
            .opacity(configuration.isPressed ? 0.6 : 1)
    }
}
