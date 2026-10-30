import Foundation

/// The element channel of apps on v57's SwiftUI (its docs/BACKENDS.md, "The element channel"): started with
/// `SWIFTUI_INSPECT=1`, an app answers `elements` on a socket or pipe named after its process with its windows'
/// elements, which Linux and Windows hosts list for the agent tools where there is no accessibility tree to read.
public enum SwiftUIElements {
  /// What `launch` adds to an app's environment.
  public static let environment = ["SWIFTUI_INSPECT": "1"]

  struct Answer: Decodable {
    var windows: [Window]
  }

  struct Window: Decodable {
    var title: String
    var id: UInt64?
    var elements: [UIElement]
  }

  /// The elements of the shared window, by its native id (else its title, else the app's only window), in the
  /// source's points (`pixelScale` pixels each). Nil when the answer has no such window or isn't one.
  public static func elements(from data: Data, windowID: UInt64?, title: String?, pixelScale: Double = 1) -> [UIElement]? {
    guard let answer = try? JSONDecoder().decode(Answer.self, from: data) else { return nil }
    let window =
      answer.windows.first { windowID != nil && $0.id == windowID }
      ?? answer.windows.first { title != nil && $0.title == title }
      ?? (answer.windows.count == 1 ? answer.windows.first : nil)
    guard let window else { return nil }
    let scale = max(pixelScale, 0.01)
    return window.elements.map { element in
      var e = element
      e.x /= scale
      e.y /= scale
      e.width /= scale
      e.height /= scale
      return e
    }
  }
}
