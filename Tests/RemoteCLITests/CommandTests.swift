#if os(macOS)
import RemoteCore
import Testing
@testable import RemoteCLI

/// remote-cli's own commands, checked before it connects.
@Suite struct CommandTests {
  /// Pointer commands at stream coordinates end with the modifier keys they hold.
  @Test func pointerCommandsTakeModifiers() throws {
    guard case .click(.left, 1, .fraction(0.5), .pixels(20), let held) = try Command(parsing: "click 0.5 20px option")
    else {
      Issue.record("not a local click")
      return
    }
    #expect(held.map(\.flag) == [.option] && held.map(\.usage) == [0xE2])
    guard case .click(.right, 1, _, _, let right) = try Command(parsing: "rightclick 0.2 0.3 cmd shift") else {
      Issue.record("not a right click")
      return
    }
    #expect(right.map(\.flag) == [.command, .shift])
    guard case .click(.left, 2, _, _, let double) = try Command(parsing: "doubleclick 0.2 0.3 alt+ctrl") else {
      Issue.record("not a double click")
      return
    }
    #expect(double.map(\.flag) == [.option, .control])
    guard case .move(_, _, let moved) = try Command(parsing: "move 0.1 0.1 shift") else {
      Issue.record("not a move")
      return
    }
    #expect(moved.map(\.flag) == [.shift])
    guard case .drag(_, _, _, _, let dragged) = try Command(parsing: "drag 0.1 0.1 0.9 0.9 option") else {
      Issue.record("not a drag")
      return
    }
    #expect(dragged.map(\.flag) == [.option])
    guard case .click(_, _, _, _, let none) = try Command(parsing: "click 0.5 0.5") else {
      Issue.record("not a click")
      return
    }
    #expect(none.isEmpty)
  }

  /// Points only the host can work out go as jobs, with their modifiers; anything else after a point is an error.
  @Test func elementClicksWithModifiersAreJobs() throws {
    guard case .job(let text, .input(.click(.left, 1, .element("Sources", nil, nil), let held)), nil) =
      try Command(parsing: "click \"Sources\" option")
    else {
      Issue.record("not a click job")
      return
    }
    #expect(text == "click \"Sources\" option")
    #expect(held.map(\.flag) == [.option])
    guard case .job(_, .input(.click(_, _, _, let edge)), _) = try Command(parsing: "click right-20 bottom-20 cmd") else {
      Issue.record("not an anchored click job")
      return
    }
    #expect(edge.map(\.flag) == [.command])
    #expect(throws: Failure.self) { try Command(parsing: "click 0.5 0.5 return") }
  }
}
#endif
