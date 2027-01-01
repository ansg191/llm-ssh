import SwiftUI
import Testing

@testable import llm_ssh

@Suite("What models write")
struct ReplyTextTests {
  @Test("A table stands between the paragraphs around it")
  func table() {
    let text = """
      Two disks:
      | Disk | Use | State |
      |:-----|----:|:-----:|
      | `sda` | 93% | **full** |
      | sdb | 4% | ok |

      Clean up `sda`.
      """
    let table = MarkdownTable(
      alignments: [.leading, .trailing, .center],
      header: ["Disk", "Use", "State"],
      rows: [["`sda`", "93%", "**full**"], ["sdb", "4%", "ok"]]
    )
    #expect(
      ReplyText.blocks(text) == [.prose("Two disks:"), .table(table), .prose("Clean up `sda`.")]
    )
  }

  @Test("Rows may lack the outer pipes, have escaped ones, and be too short or too long")
  func unevenRows() {
    let text = #"""
      a | b
      - | -
      `x \| y` | 2
      z \| z
      | only |
      | 1 | 2 | 3 |
      || last |
      No row
      """#
    let table = MarkdownTable(
      alignments: [.leading, .leading],
      header: ["a", "b"],
      rows: [["`x | y`", "2"], ["z | z", ""], ["only", ""], ["1", "2"], ["", "last"]]
    )
    #expect(ReplyText.blocks(text) == [.table(table), .prose("No row")])
  }

  @Test(
    "Pipes alone don't make a table",
    arguments: ["ps | grep x", "a | b\n---", "| a | b |\n|--"]
  )
  func pipes(text: String) {
    #expect(ReplyText.blocks(text) == [.prose(text)])
  }

  @Test("A table grows while the model writes it")
  func partialTable() {
    let table = MarkdownTable(alignments: [.leading, .leading], header: ["a", "b"], rows: [])
    #expect(ReplyText.blocks("| a | b |\n|--|--|") == [.table(table)])
    var longer = table
    longer.rows = [["1", ""]]
    #expect(ReplyText.blocks("| a | b |\n|--|--|\n| 1") == [.table(longer)])
  }

  @Test("A table in a code block stays as it is", arguments: ["```", "~~~", "````", "~~~~~"])
  func tableInCode(fence: String) {
    #expect(ReplyText.blocks("\(fence)md\n| a |\n|---|\n\(fence)") == [.code("| a |\n|---|")])
  }

  @Test("Only as many of the same characters end a code block")
  func fences() {
    #expect(
      ReplyText.blocks("````\n```sh\nls\n```\n````\nb") == [
        .code("```sh\nls\n```"), .prose("b"),
      ]
    )
    #expect(ReplyText.blocks("~~~\n```\n~~~~\nb") == [.code("```"), .prose("b")])
    #expect(ReplyText.blocks("```\nls") == [.code("ls")], "the model still writes")
    #expect(ReplyText.blocks("```ls``` lists files") == [.prose("```ls``` lists files")])
  }

  @Test("Columns share what's left, and only long ones get narrower")
  func columnWidths() {
    #expect(TableLayout.widths(in: 300, ideals: [30, 60]) == [135, 165])
    #expect(TableLayout.widths(in: 300, ideals: [500, 60]) == [240, 60])
    #expect(TableLayout.widths(in: 300, ideals: [500, 60, 400]) == [120, 60, 120])
  }
}
