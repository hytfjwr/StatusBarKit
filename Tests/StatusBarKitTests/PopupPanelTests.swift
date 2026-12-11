import AppKit
@testable import StatusBarKit
import SwiftUI
import Testing

// MARK: - PopupPanelTests

struct PopupPanelTests {

    @Test
    @MainActor
    @available(macOS 26, *)
    func `glass layer is clipped to popup corner radius`() throws {
        _ = NSApplication.shared

        let provider = PopupPanelThemeProvider()
        Theme.configure(provider: provider)

        guard let screen = NSScreen.main ?? NSScreen.screens.first else {
            // Skip this UI test when no display is available.
            return
        }

        let panel = PopupPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 300))
        defer { panel.hidePopup() }

        let triggerFrame = NSRect(
            x: screen.frame.midX - 20,
            y: screen.frame.maxY - 45,
            width: 40,
            height: 40,
        )
        panel.showPopup(relativeTo: triggerFrame, on: screen, content: Text("Popup").padding())

        let glassView = try #require(panel.contentView as? NSGlassEffectView)
        let layer = try #require(glassView.layer)

        #expect(glassView.cornerRadius == 17)
        #expect(layer.cornerRadius == 17)
        #expect(layer.cornerCurve == .continuous)
        #expect(layer.masksToBounds)
    }
}

// MARK: - PopupPanelThemeProvider

@MainActor
private final class PopupPanelThemeProvider: ThemeProvider {
    let barHeight: CGFloat = 40
    let barMargin: CGFloat = 0
    let barYOffset: CGFloat = 5
    let barCornerRadius: CGFloat = 0
    let widgetSpacing: CGFloat = 0
    let widgetPaddingH: CGFloat = 0
    let memoryGraphColor = Color.blue
    let cpuGraphColor = Color.red
    let greenColor = Color.green
    let yellowColor = Color.yellow
    let redColor = Color.red
    let cyanColor = Color.cyan
    let purpleColor = Color.purple
    let accentColor = Color.accentColor
    let primaryColor = Color.primary
    let secondaryColor = Color.secondary
    let tertiaryColor = Color.gray
    let sfIconFont = Font.system(size: 12)
    let labelFont = Font.system(size: 12)
    let smallFont = Font.system(size: 10)
    let monoFont = Font.system(size: 12, design: .monospaced)
    let popupLabelFont = Font.system(size: 12)
    let graphWidth: CGFloat = 100
    let graphHeight: CGFloat = 20
    let graphDataPoints = 10
    let barTintHex: UInt32 = 0
    let barTintOpacity = 0.0
    let shadowEnabled = true
    let popupCornerRadius: CGFloat = 17
    let popupPadding: CGFloat = 12
}
