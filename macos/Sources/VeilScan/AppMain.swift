import AppKit
import SwiftUI

extension Notification.Name {
    static let veilscanOpenFile = Notification.Name("veilscanOpenFile")
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    static var pending: URL?
    var window: NSWindow?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenu()
        let host = NSHostingController(
            rootView: ContentView().tint(Color(red: 0.16, green: 0.48, blue: 0.50))
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 800),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "VeilScan"
        window.minSize = NSSize(width: 980, height: 680)
        window.contentViewController = host
        window.center()
        window.setFrameAutosaveName("VeilScanMain")
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        self.window = window
        NSApp.activate(ignoringOtherApps: true)
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard let url = urls.first else { return }
        Self.pending = url
        NotificationCenter.default.post(name: .veilscanOpenFile, object: url)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    private func installMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About VeilScan", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "Quit VeilScan", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        editMenu.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        editMenu.addItem(.separator())
        editMenu.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        editMenu.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        editItem.submenu = editMenu
        NSApp.mainMenu = main
    }
}

@main
enum VeilScanMain {
    static func main() {
        let args = CommandLine.arguments
        if args.contains("--help") || args.contains("-h") {
            Headless.writeOut(Headless.usage)
            Darwin.exit(0)
        }
        if args.contains("--headless") {
            Darwin.exit(Headless.run(args))
        }
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
    }
}

enum Headless {
    static let usage = """
    VeilScan.app runs a local watermark check, keyless decode, and forensic hunt.

    VeilScan --headless --mode scan|decode|hunt|case --input PATH --output report.json
        [--deep] [--budget-ms N] [--include-text] [--tier fast|frequency|all]
        [--python PATH]

    --python is used only when the bundled runtime is missing.
    Decode and hunt do not write a report folder.

    """

    static func run(_ args: [String]) -> Int32 {
        var mode: String?
        var input: String?
        var output: String?
        var deep = false
        var includeText = false
        var budget: Int?
        var tier = "all"
        var pythonFlag: String?
        var index = 1
        while index < args.count {
            let token = args[index]
            func take() -> String? {
                let next = index + 1
                guard next < args.count else { return nil }
                index = next
                return args[next]
            }
            switch token {
            case "--headless":
                break
            case "--mode":
                guard let value = take() else { return fail("Missing value for --mode") }
                mode = value
            case "--input":
                guard let value = take() else { return fail("Missing value for --input") }
                input = value
            case "--output":
                guard let value = take() else { return fail("Missing value for --output") }
                output = value
            case "--budget-ms":
                guard let value = take(), let number = Int(value), number > 0 else {
                    return fail("--budget-ms must be a positive integer")
                }
                budget = number
            case "--tier":
                guard let value = take(), ["fast", "frequency", "all"].contains(value) else {
                    return fail("--tier must be fast, frequency, or all")
                }
                tier = value
            case "--deep":
                deep = true
            case "--include-text":
                includeText = true
            case "--python":
                guard let value = take() else { return fail("Missing value for --python") }
                pythonFlag = value
            default:
                return fail("Unknown argument \(token)")
            }
            index += 1
        }

        guard let mode, let input, let output else {
            writeErr(usage)
            return 2
        }
        guard ["scan", "decode", "hunt", "case"].contains(mode) else {
            return fail("--mode must be scan, decode, hunt, or case")
        }
        let inputURL = URL(fileURLWithPath: input).standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: inputURL.path, isDirectory: &isDirectory) else {
            return fail("Input does not exist: \(inputURL.path)")
        }
        guard let python = VeilEngine.resolvePython(explicit: pythonFlag) else {
            return fail("The bundled Python runtime is missing, and no usable --python was given.")
        }
        let workMode: WorkMode
        switch mode {
        case "scan": workMode = .scan
        case "decode": workMode = .decode
        case "hunt": workMode = .hunt
        default: workMode = .casework
        }
        let request = VeilRequest(
            mode: workMode,
            input: inputURL,
            isDirectory: isDirectory.boolValue,
            deep: deep,
            budgetMs: budget,
            includeText: includeText,
            tier: tier
        )
        let command: VeilCommand
        do {
            command = try VeilCommand.make(request)
        } catch {
            return fail(error.localizedDescription)
        }

        let outputURL = URL(fileURLWithPath: output).standardizedFileURL
        let parent = outputURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        } catch {
            return fail("Could not create \(parent.path). \(error.localizedDescription)")
        }
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }

        if let notice = command.notice {
            writeErr(notice)
        }
        let result = VeilEngine.execute(
            python: python,
            arguments: command.arguments,
            cancel: RunControl(),
            onStderrLine: { line in
                writeErr(line)
            }
        )
        if result.cancelled {
            return fail("Cancelled.")
        }
        if result.exitCode != 0 {
            let detail = result.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            if detail.isEmpty {
                return fail("VeilScan exited with status \(result.exitCode).")
            }
            return result.exitCode
        }
        do {
            _ = try ReportDocument.parse(stdout: result.stdout, kind: command.kind, notice: command.notice)
        } catch {
            return fail(error.localizedDescription)
        }
        let trimmed = result.stdout.trimmingCharacters(in: .whitespacesAndNewlines) + "\n"
        do {
            try Data(trimmed.utf8).write(to: outputURL, options: .atomic)
        } catch {
            return fail("Could not write \(outputURL.path). \(error.localizedDescription)")
        }
        return 0
    }

    private static func fail(_ message: String) -> Int32 {
        writeErr(message)
        return 1
    }

    static func writeOut(_ message: String) {
        FileHandle.standardOutput.write(Data(message.utf8))
    }

    static func writeErr(_ message: String) {
        let line = message.hasSuffix("\n") ? message : message + "\n"
        FileHandle.standardError.write(Data(line.utf8))
    }
}
