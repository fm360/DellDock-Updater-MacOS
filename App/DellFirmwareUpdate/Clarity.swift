import AppKit
import SwiftUI

/// Colors of Dell's Clarity theme, which the Windows Firmware Update Utility uses. Dark-mode
/// values come from the same palette.
enum Clarity {
  static let blue = Color(hex: 0x007d_b8)
  static let pressedBlue = Color(hex: 0x0044_7c)
  static let header = Color(light: 0x007d_b8, dark: 0x005a_85)
  static let disabledBlue = Color(light: 0x80be_dc, dark: 0x1542_58)
  static let green = Color(light: 0x6ea2_04, dark: 0x79b8_00)
  static let yellow = Color(hex: 0xf2af_00)
  static let red = Color(hex: 0xce11_26)
  static let background = Color(light: 0xffff_ff, dark: 0x2022_24)
  static let sidebar = Color(light: 0xf4f4_f4, dark: 0x2c2c_2d)
  static let text = Color(light: 0x4444_44, dark: 0xdddd_dd)
}

extension Color {
  init(hex: UInt32) {
    self.init(
      red: Double(hex >> 16 & 0xff) / 255, green: Double(hex >> 8 & 0xff) / 255,
      blue: Double(hex & 0xff) / 255)
  }

  /// A color that follows the window's light or dark appearance.
  init(light: UInt32, dark: UInt32) {
    self.init(
      nsColor: NSColor(name: nil) { appearance in
        let hex = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light
        return NSColor(
          srgbRed: CGFloat(hex >> 16 & 0xff) / 255, green: CGFloat(hex >> 8 & 0xff) / 255,
          blue: CGFloat(hex & 0xff) / 255, alpha: 1)
      })
  }
}

/// Clarity's flat blue push button.
struct DellButtonStyle: ButtonStyle {
  @Environment(\.isEnabled) private var isEnabled

  func makeBody(configuration: Configuration) -> some View {
    configuration.label
      .font(.system(size: 12))
      .foregroundStyle(.white)
      .frame(width: 92, height: 30)
      .background(
        isEnabled
          ? (configuration.isPressed ? Clarity.pressedBlue : Clarity.blue) : Clarity.disabledBlue
      )
      .contentShape(Rectangle())
  }
}
