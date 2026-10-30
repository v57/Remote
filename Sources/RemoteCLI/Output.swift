#if os(macOS)
import Foundation

// MARK: - Output

/// `serve` keeps stdout for its messages; everything else it says goes to stderr.
nonisolated(unsafe) var sayToStandardError = false

func say(_ line: String) {
  (sayToStandardError ? FileHandle.standardError : FileHandle.standardOutput).write(Data((line + "\n").utf8))
}

func complain(_ line: String) {
  FileHandle.standardError.write(Data(("remote-cli: " + line + "\n").utf8))
}

func fmt(_ v: Double) -> String { String(format: "%.3f", v) }

/// A string in double quotes with `"`, `\` and control characters escaped, so names with spaces stay one field.
func quoted(_ s: String) -> String {
  var out = "\""
  for c in s.unicodeScalars {
    switch c {
    case "\"": out += "\\\""
    case "\\": out += "\\\\"
    case "\n": out += "\\n"
    case "\t": out += "\\t"
    case "\r": out += "\\r"
    default:
      if c.value < 0x20 { out += String(format: "\\u%04x", c.value) } else { out.unicodeScalars.append(c) }
    }
  }
  return out + "\""
}

struct Failure: Error {
  var message: String
  var code: Int32 = 1
  init(_ message: String, code: Int32 = 1) {
    self.message = message
    self.code = code
  }
}
#endif
