import AppKit

// Turns Docs/Guide.html into the PDF that goes on the DMG.
//   swift Tools/make-guide.swift Docs/Guide.html "CableCheck Guide.pdf"

guard CommandLine.arguments.count == 3 else { fatalError("usage: make-guide.swift <in.html> <out.pdf>") }
let input = URL(fileURLWithPath: CommandLine.arguments[1])
let output = URL(fileURLWithPath: CommandLine.arguments[2])

_ = NSApplication.shared
NSApp.appearance = NSAppearance(named: .aqua)

let text = try NSAttributedString(url: input, options: [
    .documentType: NSAttributedString.DocumentType.html,
    .characterEncoding: String.Encoding.utf8.rawValue,
], documentAttributes: nil)

let info = NSPrintInfo()
info.paperSize = NSSize(width: 595, height: 842) // A4
info.topMargin = 56
info.bottomMargin = 56
info.leftMargin = 56
info.rightMargin = 56
info.horizontalPagination = .fit
info.verticalPagination = .automatic
info.isVerticallyCentered = false
info.jobDisposition = .save
info.dictionary()[NSPrintInfo.AttributeKey.jobSavingURL] = output

let view = NSTextView(frame: NSRect(x: 0, y: 0, width: 595 - 112, height: 10))
view.textStorage?.setAttributedString(text)
view.sizeToFit()

let operation = NSPrintOperation(view: view, printInfo: info)
operation.showsPrintPanel = false
operation.showsProgressPanel = false
guard operation.run() else { fatalError("could not write \(output.path)") }
