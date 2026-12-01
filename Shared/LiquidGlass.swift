import SwiftUI
import SwiftUICore

/// Liquid Glass for controls that float above content.
///
/// Bars, toolbars, sheets, menus, lists, and forms pick up the material on their
/// own. These helpers are for custom controls in that floating layer. They stay
/// off list rows and other content. iOS 17, and macOS before the material exists,
/// keep the button style passed as `fallback`. System styles still follow
/// Reduce Transparency, Increase Contrast, and Dynamic Type.
enum SaddleGlass {
    /// The control's appearance where Liquid Glass is unavailable.
    enum Fallback {
        case automatic
        case borderless
        case bordered
        case borderedProminent
    }
}

extension View {
    /// Glass for a floating control. `prominent` is reserved for the primary action.
    @ViewBuilder
    func saddleGlassButton(prominent: Bool, fallback: SaddleGlass.Fallback) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            if prominent {
                buttonStyle(.glassProminent)
            } else {
                buttonStyle(.glass)
            }
        } else {
            switch fallback {
            case .automatic:
                self
            case .borderless:
                buttonStyle(.borderless)
            case .bordered:
                buttonStyle(.bordered)
            case .borderedProminent:
                buttonStyle(.borderedProminent)
            }
        }
    }

    /// Tighter glass controls in a dense bar or popover. Older systems keep
    /// the control's existing size so the fallback layout does not change.
    @ViewBuilder
    func saddleGlassControlSize(_ size: ControlSize) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            controlSize(size)
        } else {
            self
        }
    }

    /// Regular glass behind a custom search field. Regular, not clear, because the
    /// field holds text and has to stay legible over whatever scrolls underneath.
    @ViewBuilder
    func saddleSearchGlass() -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            glassEffect(.regular, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        } else {
            self
        }
    }

    /// Drops a form or list row plate behind a floating glass control.
    /// Older systems keep the row's own background.
    @ViewBuilder
    func saddleClearListRowOnGlass() -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            listRowBackground(Color.clear)
        } else {
            self
        }
    }
}

/// One sampling region for neighboring glass controls, so they blend instead of
/// stacking separate materials. On older systems this is the controls unchanged.
struct SaddleGlassGroup<Content: View>: View {
    var spacing: CGFloat
    private let content: Content

    init(spacing: CGFloat, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    var body: some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
    }
}
