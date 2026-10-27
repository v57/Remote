import Foundation

/// Set `REMOTE_DEBUG=1` to log transport and session state to stdout (flushed, so it can go to a file).
public let remoteDebug = ProcessInfo.processInfo.environment["REMOTE_DEBUG"] == "1"

public func remoteLog(_ category: String, _ message: @autoclosure () -> String) {
  guard remoteDebug else { return }
  print("[remote.\(category)] \(message())")
  fflush(nil)  // every stream: glibc's stdout is a mutable global that strict concurrency rejects
}
