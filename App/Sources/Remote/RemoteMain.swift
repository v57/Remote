import RemoteApp
import SwiftUI

/// The app's entry point, on the Mac and on Linux: the app itself is the RemoteApp library (App/Sources/RemoteApp).
@main enum RemoteMain {
  static func main() { RemoteApp.main() }
}
