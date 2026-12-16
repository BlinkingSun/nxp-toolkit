import SwiftUI
import AppKit
import Foundation
import CryptoKit

// =============================================================================
// NXP Toolkit — a native macOS front-end for the open NXP/Freescale HCS08
// toolchain:
//   • Compiler tab — drives the `sdcc` command-line compiler.
//   • Flasher tab  — drives the flash engine (usbdm_flash.py) that programs HCS08
//                    parts (MC9S08AW16 validated) over a USBDM pod.
//   • Port tab     — writes a Claude porting brief for a CodeWarrior + PE project.
// SwiftUI app; build with ./build.sh (no Xcode project needed).
// =============================================================================

// MARK: - Shared constants & helpers

/// All SDCC ports reported by `sdcc --version` (4.5.0). The "processor" the user picks.
let SDCC_PORTS = [
    "mcs51", "z80", "z180", "r2k", "r2ka", "r3ka", "sm83", "tlcs90",
    "ez80_z80", "z80n", "r800", "ds390", "pic16", "pic14", "TININative",
    "ds400", "hc08", "s08", "stm8", "pdk13", "pdk14", "pdk15",
    "mos6502", "mos65c02", "f8",
]

/// Ports that accept the --model-{small,medium,large,huge} flag.
let MODEL_PORTS: Set<String> = ["mcs51", "ds390", "ds400"]

/// Microcontroller presets — one click sets the compiler defaults and memory map for a
/// known part. Add your own boards here (one entry each).
struct BoardPreset: Identifiable, Hashable {
    var id: String { board }
    let board: String        // preset key, e.g. "MC9S08AW16"
    let name: String         // shown in bold
    let productPN: String    // one-line summary (memory sizes)
    let mcu: String
    let port: String
    let outFmt: String
    let cStd: String         // a "C standard" picker value
    let optLevel: String     // "(default)" | "size" | "speed"
    let stackAuto: Bool
    let signedChar: Bool
    let extraFlags: String   // memory map and anything the pickers don't cover
    let note: String         // shown under the button
    var label: String { "\(name) · \(productPN) · \(mcu)" }
}
let BOARD_PRESETS: [BoardPreset] = [
    // Datasheet memory maps (MC9S08AW60 family). Code stops at 0xFFAF, below the
    // nonvolatile registers (0xFFB0-0xFFBF) and the vectors (0xFFCC-0xFFFF). The stack
    // sits at the top of RAM; the xram/stack split is a starting point, tune it per app.
    BoardPreset(board: "MC9S08AW16", name: "MC9S08AW16",
                productPN: "16 KB flash 0xC000-0xFFFF · 1 KB RAM 0x0070-0x046F", mcu: "MC9S08AW16",
                port: "s08", outFmt: "s19", cStd: "sdcc99", optLevel: "size",
                stackAuto: true, signedChar: false,
                extraFlags: "--max-allocs-per-node 25000 --code-loc 0xC000 --code-size 0x3FB0 "
                    + "--data-loc 0x0070 --xram-loc 0x0100 --xram-size 0x0280 --stack-loc 0x046F",
                note: "Datasheet map; 240 B of stack above xram. Reserve any flash your firmware "
                    + "keeps settings in by lowering --code-size."),
    BoardPreset(board: "MC9S08AW60", name: "MC9S08AW60",
                productPN: "60 KB flash (upper block 0x1860-0xFFFF) · 2 KB RAM 0x0070-0x086F", mcu: "MC9S08AW60",
                port: "s08", outFmt: "s19", cStd: "sdcc99", optLevel: "size",
                stackAuto: true, signedChar: false,
                extraFlags: "--max-allocs-per-node 25000 --code-loc 0x1860 --code-size 0xE750 "
                    + "--data-loc 0x0070 --xram-loc 0x0100 --xram-size 0x0600 --stack-loc 0x086F",
                note: "Datasheet map; uses the 59 KB upper flash block only (0x0870-0x17FF is left "
                    + "free). 368 B of stack above xram."),
]

/// Where Homebrew / system put the toolchain. Used as the child PATH too,
/// because a Finder-launched app does not inherit the shell PATH.
let TOOL_DIRS = ["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin"]

/// Library dirs added to DYLD_FALLBACK_LIBRARY_PATH so a Finder-launched python3
/// can find Homebrew's libusb (pyusb's backend) — /opt/homebrew/lib isn't searched
/// by default on Apple Silicon.
let LIB_DIRS = ["/opt/homebrew/lib", "/usr/local/lib"]

/// Extensions considered build artifacts for the Clean action.
let CLEAN_EXTS: Set<String> = [
    "asm", "rel", "lst", "map", "mem", "ihx", "hex", "bin",
    "lk", "rst", "sym", "cdb", "adb", "dump", "omf", "s19",
]

/// A helper-script folder: beside the .app (source tree / portable copy) first, then the
/// copy build.sh bundles into Contents/Resources (DMG install).
func bundledToolFolder(_ folder: String, script: String) -> URL? {
    var places = [Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent(folder)]
    if let res = Bundle.main.resourceURL { places.append(res.appendingPathComponent(folder)) }
    return places.first { FileManager.default.fileExists(atPath: $0.appendingPathComponent(script).path) }
}

func findTool(_ name: String) -> String? {
    for d in TOOL_DIRS {
        let p = d + "/" + name
        if FileManager.default.isExecutableFile(atPath: p) { return p }
    }
    return nil
}

/// Quote a shell argument only when needed, keeping the command preview readable.
func shQuote(_ s: String) -> String {
    if s.isEmpty { return "''" }
    if s.range(of: "[^A-Za-z0-9_./=:+-]", options: .regularExpression) == nil { return s }
    return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}

/// Run `command` through `/bin/sh -c` in `cwd`, with the toolchain PATH (and any
/// extra env) injected, then deliver combined stdout/stderr + exit code on main.
/// With `onOutput`, text is streamed to it on main as it arrives and `completion`
/// gets an empty string.
func launchShell(_ command: String, cwd: URL, extraEnv: [String: String] = [:],
                 onOutput: ((String) -> Void)? = nil,
                 completion: @escaping (_ output: String, _ exit: Int32) -> Void) {
    DispatchQueue.global(qos: .userInitiated).async {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        proc.arguments = ["-c", command]
        proc.currentDirectoryURL = cwd
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = TOOL_DIRS.joined(separator: ":")
        for (k, v) in extraEnv { env[k] = v }
        proc.environment = env
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = pipe
        do {
            try proc.run()
        } catch {
            DispatchQueue.main.async { completion("Error: \(error.localizedDescription)\n", -1) }
            return
        }
        if let onOutput {
            let h = pipe.fileHandleForReading
            while true {
                let d = h.availableData          // blocks until data or EOF
                if d.isEmpty { break }
                let s = String(decoding: d, as: UTF8.self)
                DispatchQueue.main.async { onOutput(s) }
            }
            proc.waitUntilExit()
            DispatchQueue.main.async { completion("", proc.terminationStatus) }
            return
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        let out = String(data: data, encoding: .utf8) ?? ""
        DispatchQueue.main.async { completion(out, proc.terminationStatus) }
    }
}

// MARK: - Compiler model

struct SourceFile: Identifiable, Hashable {
    var id: String { name }
    let name: String
    var selected: Bool
}

final class CompilerModel: ObservableObject {
    @Published var projectFolder: URL?
    @Published var sourceFiles: [SourceFile] = []
    @Published var port = "mcs51"
    @Published var subProcessor = ""
    @Published var memModel = "small"
    @Published var cStd = "(default)"
    @Published var optLevel = "(default)"
    @Published var outFmt = "ihx"
    @Published var debug = false
    @Published var stackAuto = false
    @Published var signedChar = false
    @Published var werror = false
    @Published var verbose = false
    @Published var extraFlags = ""

    @Published var output = ""
    @Published var running = false
    @Published var lastStatus = ""

    let sdccPresent = findTool("sdcc") != nil

    private let defaults = UserDefaults.standard

    init() {
        if let p = defaults.string(forKey: "lastFolder") {
            let url = URL(fileURLWithPath: p)
            if FileManager.default.fileExists(atPath: p) {
                projectFolder = url
                refreshSources()
            }
        }
        if let p = defaults.string(forKey: "port"), SDCC_PORTS.contains(p) { port = p }
    }

    // MARK: Derived

    var selectedSources: [String] { sourceFiles.filter { $0.selected }.map { $0.name } }

    var outputBase: String {
        if let f = selectedSources.first { return (f as NSString).deletingPathExtension }
        return "out"
    }

    var canBuild: Bool { projectFolder != nil && !selectedSources.isEmpty && !running }

    var previewCommand: String { compileLinkCommand() }

    /// Apply a microcontroller preset (port, output format, char signedness, memory map).
    func applyBoardPreset(_ p: BoardPreset) {
        port = p.port
        subProcessor = ""
        outFmt = p.outFmt
        cStd = p.cStd
        optLevel = p.optLevel
        stackAuto = p.stackAuto
        signedChar = p.signedChar
        extraFlags = p.extraFlags
        defaults.set(port, forKey: "port")
        lastStatus = "Applied \(p.name) defaults"
    }

    // MARK: Flag assembly

    private func flagString() -> String {
        var p = ["-m\(port)"]
        if !subProcessor.trimmingCharacters(in: .whitespaces).isEmpty {
            p.append("-p\(subProcessor.trimmingCharacters(in: .whitespaces))")
        }
        if MODEL_PORTS.contains(port) { p.append("--model-\(memModel)") }
        if cStd != "(default)" { p.append("--std=\(cStd)") }
        if optLevel == "size" { p.append("--opt-code-size") }
        if optLevel == "speed" { p.append("--opt-code-speed") }
        if outFmt == "s19" { p.append("--out-fmt-s19") }   // ihx is the default
        if debug { p.append("--debug") }
        if stackAuto { p.append("--stack-auto") }
        if signedChar { p.append("--fsigned-char") }
        if werror { p.append("--Werror") }
        if verbose { p.append("--verbose") }
        let extra = extraFlags.trimmingCharacters(in: .whitespaces)
        if !extra.isEmpty { p.append(extra) }
        return p.joined(separator: " ")
    }

    private func filesString() -> String {
        selectedSources.map { shQuote($0) }.joined(separator: " ")
    }

    private func compileLinkCommand() -> String { "sdcc \(flagString()) \(filesString())" }

    // MARK: Actions

    func compileLink() { run(compileLinkCommand(), title: "Compile & Link") }
    func compileOnly() { run("sdcc -c \(flagString()) \(filesString())", title: "Compile (-c)") }
    func assemble()    { run("sdcc -S \(flagString()) \(filesString())", title: "Assemble (-S)") }
    func preprocess()  { run("sdcc -E \(flagString()) \(filesString())", title: "Preprocess (-E)") }
    func syntaxOnly()  { run("sdcc --syntax-only \(flagString()) \(filesString())", title: "Syntax check") }

    func packihx() {
        let b = shQuote(outputBase)
        run("packihx \(b).ihx > \(b).hex", title: "packihx → .hex")
    }
    func makebin() {
        let b = shQuote(outputBase)
        run("makebin \(b).ihx \(b).bin", title: "makebin → .bin")
    }
    func printSearchDirs() { run("sdcc -m\(port) --print-search-dirs", title: "Search dirs") }
    func version()        { run("sdcc --version", title: "Version") }

    func cleanBuild() {
        guard let dir = projectFolder else { return }
        let fm = FileManager.default
        appendLine("\n$ clean build artifacts in \(dir.path)")
        var removed = 0
        if let items = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) {
            for url in items {
                let ext = url.pathExtension.lowercased()
                if CLEAN_EXTS.contains(ext) {
                    do {
                        try fm.removeItem(at: url)
                        append("removed \(url.lastPathComponent)\n")
                        removed += 1
                    } catch {
                        append("could not remove \(url.lastPathComponent): \(error.localizedDescription)\n")
                    }
                }
            }
        }
        lastStatus = "✓ Clean removed \(removed) file\(removed == 1 ? "" : "s")"
        appendLine(lastStatus)
    }

    func revealFolder() {
        guard let dir = projectFolder else { return }
        NSWorkspace.shared.activateFileViewerSelecting([dir])
    }

    // MARK: Folder / sources

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Select Project"
        if let cur = projectFolder { panel.directoryURL = cur }
        if panel.runModal() == .OK, let url = panel.url {
            projectFolder = url
            defaults.set(url.path, forKey: "lastFolder")
            refreshSources()
        }
    }

    func refreshSources() {
        guard let dir = projectFolder else { sourceFiles = []; return }
        let previouslySelected = Set(sourceFiles.filter { $0.selected }.map { $0.name })
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)) ?? []
        let cFiles = items
            .filter { $0.pathExtension.lowercased() == "c" }
            .map { $0.lastPathComponent }
            .sorted()
        sourceFiles = cFiles.map { name in
            // Preserve prior selection; otherwise auto-select main.c if it exists.
            let sel = previouslySelected.isEmpty
                ? (name.lowercased() == "main.c")
                : previouslySelected.contains(name)
            return SourceFile(name: name, selected: sel)
        }
    }

    // MARK: Process runner

    func run(_ command: String, title: String) {
        let cwd = projectFolder ?? FileManager.default.homeDirectoryForCurrentUser
        defaults.set(port, forKey: "port")
        running = true
        lastStatus = "Running \(title)…"
        appendLine("\n$ \(command)")
        launchShell(command, cwd: cwd) { [weak self] out, code in
            guard let self else { return }
            if !out.isEmpty { self.append(out) }
            self.running = false
            self.lastStatus = code == 0
                ? "✓ \(title) succeeded"
                : "✗ \(title) failed (exit \(code))"
            self.appendLine(self.lastStatus)
        }
    }

    // MARK: Output helpers

    func append(_ s: String) { output += s }
    func appendLine(_ s: String) { output += (output.isEmpty ? "" : "\n") + s }
    func clearOutput() { output = ""; lastStatus = "" }
}

// MARK: - Flasher model

/// BDM target families a JS16 USBDM pod can talk to (CMD_SET_TARGET types).
/// "hcs08" is the family whose flash the engine programs; "rs08"/"hcs12"/"cfv1"
/// "hcs12"/"cfv1" can connect/identify/dump but need their own flash algorithm.
let USBDM_TARGETS = ["hcs08", "rs08", "hcs12", "cfv1"]

/// Targets whose flash the engine can currently program (the engine refuses the rest).
let FLASH_PROGRAMMABLE_TARGETS: Set<String> = ["hcs08"]

/// Flash-controller register base + region for a device. Only the MC9S08AW16 is
/// hardware-validated; the other AW maps come from the datasheet, and any other chip
/// is supported via the "Custom…" overrides (enter the datasheet values).
struct FlashPreset: Identifiable, Hashable {
    var id: String { key }
    let key: String          // shown in the picker; "custom" means use the override fields
    let label: String
    let target: String       // BDM family
    let regBase: String      // FCDIV register address
    let start: String        // flash region start
    let end: String          // flash region end (inclusive)
    let bus: String          // default assumed bus clock (Hz)
}
let FLASH_PRESETS: [FlashPreset] = [
    FlashPreset(key: "mc9s08aw16", label: "MC9S08AW16 — hardware-validated",
                target: "hcs08", regBase: "0x1820", start: "0xC000", end: "0xFFFF", bus: ""),
    FlashPreset(key: "mc9s08aw32", label: "MC9S08AW32 — datasheet map, untested",
                target: "hcs08", regBase: "0x1820", start: "0x8000", end: "0xFFFF", bus: ""),
    FlashPreset(key: "mc9s08aw48", label: "MC9S08AW48 — datasheet map, untested",
                target: "hcs08", regBase: "0x1820", start: "0x4000", end: "0xFFFF", bus: ""),
    FlashPreset(key: "mc9s08aw60", label: "MC9S08AW60 (upper block) — datasheet map, untested",
                target: "hcs08", regBase: "0x1820", start: "0x1860", end: "0xFFFF", bus: ""),
    FlashPreset(key: "custom", label: "Custom… (enter datasheet values)",
                target: "hcs08", regBase: "0x1820", start: "0xC000", end: "0xFFFF", bus: ""),
]

/// A saved board for the Flash Tool: picking it sets the device, flash map, bus clock and
/// firmware file in one go. Stored in "Flash Boards.json" beside the app (hand-editable;
/// every field except `name` may be left out). `sha256` is the firmware file's expected
/// fingerprint, recorded when the board is added or updated.
struct FlashBoard: Codable, Identifiable, Hashable {
    var id: String { name }
    var name: String
    var productPN = ""
    var boardPN = ""
    var mcu = ""
    var firmware = ""            // absolute path to the .s19 ("~" allowed)
    var sha256 = ""
    var device = "mc9s08aw16"    // a FLASH_PRESETS key ("custom" uses the flash map below)
    var target = "hcs08"
    var flashBase = "0x1820"
    var flashStart = "0xC000"
    var flashEnd = "0xFFFF"
    var busHz = ""               // blank → engine measures the bus clock
    var notes = ""

    enum CodingKeys: String, CodingKey {
        case name, productPN, boardPN, mcu, firmware, sha256, device, target,
             flashBase, flashStart, flashEnd, busHz, notes
    }

    init(name: String) { self.name = name }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        func s(_ k: CodingKeys, _ d: String) throws -> String { try c.decodeIfPresent(String.self, forKey: k) ?? d }
        name = try c.decode(String.self, forKey: .name)
        productPN = try s(.productPN, ""); boardPN = try s(.boardPN, ""); mcu = try s(.mcu, "")
        firmware = try s(.firmware, ""); sha256 = try s(.sha256, "")
        device = try s(.device, "mc9s08aw16"); target = try s(.target, "hcs08")
        flashBase = try s(.flashBase, "0x1820"); flashStart = try s(.flashStart, "0xC000")
        flashEnd = try s(.flashEnd, "0xFFFF"); busHz = try s(.busHz, ""); notes = try s(.notes, "")
    }

    var firmwarePath: String { (firmware as NSString).expandingTildeInPath }

    /// Menu text: "Oven controller — 1234-56 · board 789-01".
    var menuLabel: String {
        var parts: [String] = []
        if !productPN.isEmpty { parts.append(productPN) }
        if !boardPN.isEmpty { parts.append("board \(boardPN)") }
        return parts.isEmpty ? name : "\(name) — \(parts.joined(separator: " · "))"
    }
}

/// Seeded into "Flash Boards.json" the first time the file is missing (none: add your own).
let DEFAULT_FLASH_BOARDS: [FlashBoard] = []

/// SHA-256 of a file as lowercase hex, or nil if it can't be read.
func sha256Hex(ofFile path: String) -> String? {
    guard let d = FileManager.default.contents(atPath: path) else { return nil }
    return SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
}

/// Drives the universal USBDM flash engine (`usbdm_flash.py`) shipped alongside the
/// app. Hardware-gated — the USB/BDM/flash steps only do anything with a real JS16
/// USBDM pod + target board attached (bench steps F0→F6 in docs/FLASH-ENGINE.md).
final class FlasherModel: ObservableObject {
    static let shared = FlasherModel()       // one instance: the Flash Tool tab and the HTTP API share it
    @Published var flasherFolder: URL?
    @Published var s19Path = "" { didSet { if s19Path != oldValue { refreshS19Sha() } } }
    @Published var s19Sha: String? = nil      // SHA-256 of the file at s19Path (nil = unreadable)

    // Saved boards (Flash Boards.json; see boardsURL).
    @Published var boards: [FlashBoard] = []
    @Published var boardName = "" { didSet { if boardName != oldValue { boardPicked() } } }
    @Published var boardsError: String? = nil
    @Published var showAddBoard = false       // UI flags (see FlasherView)
    @Published var confirmUpdate = false
    @Published var confirmDelete = false
    @Published var dumpAddr = "0xFFFE"        // reset vector — F3 sanity read
    @Published var dumpCount = "2"
    @Published var verbose = false

    // Universal target selection.
    @Published var presetKey = "mc9s08aw16" { didSet { applyPreset() } }
    @Published var target = "hcs08"           // BDM family → --target
    @Published var regBase = "0x1820"         // flash reg base → --flash-base
    @Published var flashStart = "0xC000"      // → --flash-start
    @Published var flashEnd = "0xFFFF"        // → --flash-end
    @Published var busHz = ""                 // blank → engine measures the bus clock (recommended); a value → --bus

    @Published var output = ""
    @Published var running = false
    @Published var lastStatus = ""

    var isCustom: Bool { presetKey == "custom" }
    var flashSupported: Bool { FLASH_PROGRAMMABLE_TARGETS.contains(target) }

    /// Snap the editable fields to the chosen preset (custom leaves them editable).
    func applyPreset() {
        guard let p = FLASH_PRESETS.first(where: { $0.key == presetKey }) else { return }
        target = p.target
        if !isCustom {
            regBase = p.regBase; flashStart = p.start; flashEnd = p.end; busHz = p.bus
        }
    }

    let python3Present = findTool("python3") != nil

    private let defaults = UserDefaults.standard

    init() {
        if let p = defaults.string(forKey: "flasherFolder"),
           FileManager.default.fileExists(atPath: p) {
            flasherFolder = URL(fileURLWithPath: p)
        } else {
            flasherFolder = Self.defaultFlasherFolder()
        }
        if let s = defaults.string(forKey: "s19Path"),
           FileManager.default.fileExists(atPath: s) {
            s19Path = s
        }
        refreshS19Sha()                           // didSet doesn't fire inside init
        loadBoards()
        let saved = defaults.string(forKey: "flashBoard") ?? ""
        if let b = boards.first(where: { $0.name == saved }) {
            boardName = b.name                    // didSet doesn't fire inside init either
            applyBoard(b)
        }
    }

    // MARK: Boards

    /// "Flash Boards.json": next to the .app when one is there (a portable or source-tree
    /// install), otherwise ~/Library/Application Support/NXP Toolkit/.
    static var boardsURL: URL {
        let beside = Bundle.main.bundleURL.deletingLastPathComponent().appendingPathComponent("Flash Boards.json")
        if FileManager.default.fileExists(atPath: beside.path) { return beside }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return support.appendingPathComponent("NXP Toolkit/Flash Boards.json")
    }

    var selectedBoard: FlashBoard? { boards.first { $0.name == boardName } }

    func loadBoards() {
        let url = Self.boardsURL
        guard FileManager.default.fileExists(atPath: url.path) else {
            boards = DEFAULT_FLASH_BOARDS
            saveBoards()
            return
        }
        do {
            boards = try JSONDecoder().decode([FlashBoard].self, from: Data(contentsOf: url))
            boardsError = nil
        } catch {
            // Never overwrite a file the user may have hand-edited; just report it.
            boards = []
            boardsError = "Flash Boards.json could not be read (\(error.localizedDescription)). Fix or remove it, then press Reload."
        }
    }

    func saveBoards() {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        do {
            try FileManager.default.createDirectory(at: Self.boardsURL.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try enc.encode(boards).write(to: Self.boardsURL, options: .atomic)
            boardsError = nil
        } catch {
            boardsError = "Could not save Flash Boards.json: \(error.localizedDescription)"
        }
    }

    /// Picker changed: remember the choice and set the tool up for that board.
    private func boardPicked() {
        defaults.set(boardName, forKey: "flashBoard")
        if let b = selectedBoard { applyBoard(b) }
    }

    func applyBoard(_ b: FlashBoard) {
        // Observers don't fire when this runs from init, so apply the preset and refresh
        // the fingerprint explicitly (harmless repeats otherwise).
        presetKey = FLASH_PRESETS.contains { $0.key == b.device } ? b.device : "custom"
        applyPreset()
        target = b.target
        if isCustom { regBase = b.flashBase; flashStart = b.flashStart; flashEnd = b.flashEnd }
        busHz = b.busHz
        s19Path = b.firmwarePath
        refreshS19Sha()
        if FileManager.default.fileExists(atPath: s19Path) { defaults.set(s19Path, forKey: "s19Path") }
    }

    /// The tool's current settings captured as a board (identity fields left to the caller).
    func currentSettings(into b: inout FlashBoard) {
        b.device = presetKey; b.target = target
        b.flashBase = regBase; b.flashStart = flashStart; b.flashEnd = flashEnd
        b.busHz = busHz.trimmingCharacters(in: .whitespaces)
        b.firmware = s19Path
        b.sha256 = s19Sha ?? ""
    }

    /// True when the tool still matches the selected board (so a manual change is visible).
    var settingsMatchBoard: Bool {
        guard let b = selectedBoard else { return true }
        var cur = b
        currentSettings(into: &cur)
        return cur.device == b.device && cur.target == b.target && cur.busHz == b.busHz
            && cur.firmware == b.firmwarePath
            && (!isCustom || (cur.flashBase == b.flashBase && cur.flashStart == b.flashStart
                              && cur.flashEnd == b.flashEnd))
    }

    /// Board fingerprint check: nil when the board has none recorded.
    var firmwareMatchesBoard: Bool? {
        guard let b = selectedBoard, !b.sha256.isEmpty, let sha = s19Sha else { return nil }
        return sha.lowercased() == b.sha256.lowercased()
    }

    /// Add a board from the current settings (replaces one with the same name).
    func addBoard(name: String, productPN: String, boardPN: String, mcu: String, notes: String) {
        var b = FlashBoard(name: name.trimmingCharacters(in: .whitespaces))
        b.productPN = productPN; b.boardPN = boardPN; b.mcu = mcu; b.notes = notes
        currentSettings(into: &b)
        boards.removeAll { $0.name == b.name }
        boards.append(b)
        saveBoards()
        boardName = b.name
        lastStatus = "✓ board \"\(b.name)\" saved"
    }

    /// Store the current settings and file in the selected board.
    func updateSelectedBoard() {
        guard let i = boards.firstIndex(where: { $0.name == boardName }) else { return }
        currentSettings(into: &boards[i])
        saveBoards()
        lastStatus = "✓ board \"\(boardName)\" updated"
    }

    func deleteSelectedBoard() {
        let name = boardName
        boards.removeAll { $0.name == name }
        saveBoards()
        boardName = ""
        lastStatus = "Board \"\(name)\" removed"
    }

    func revealBoardsFile() {
        NSWorkspace.shared.activateFileViewerSelecting([Self.boardsURL])
    }

    /// Fingerprint the .s19 off the main thread: reading a file in a protected folder (Desktop,
    /// Documents) can block on a macOS privacy prompt, and on main that keeps the window from opening.
    private var shaGen = 0
    func refreshS19Sha() {
        let path = s19Path
        shaGen += 1
        let gen = shaGen
        guard !path.isEmpty else { s19Sha = nil; return }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let h = sha256Hex(ofFile: path)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.shaGen == gen else { return }
                self.s19Sha = h
            }
        }
    }

    /// The "Firmware Flash Tool" folder: next to the .app in the source tree, else the copy
    /// build.sh puts inside the app (Contents/Resources).
    static func defaultFlasherFolder() -> URL? { bundledToolFolder("Firmware Flash Tool", script: "usbdm_flash.py") }

    /// Folder of the first python3 that can import pyusb, which the flash engine needs.
    /// Homebrew's python3 (first on TOOL_DIRS) often lacks it while a python.org install has
    /// it. nil → leave PATH alone.
    static let pyusbPythonDir: String? = {
        let candidates = ["/Library/Frameworks/Python.framework/Versions/Current/bin",
                          "/usr/local/bin", "/opt/homebrew/bin", "/usr/bin"]
        for d in candidates {
            let py = d + "/python3"
            guard FileManager.default.isExecutableFile(atPath: py) else { continue }
            let p = Process()
            p.executableURL = URL(fileURLWithPath: py)
            p.arguments = ["-c", "import usb.core"]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            do { try p.run(); p.waitUntilExit() } catch { continue }
            if p.terminationStatus == 0 { return d }
        }
        return nil
    }()

    var scriptURL: URL? { flasherFolder?.appendingPathComponent("usbdm_flash.py") }
    var scriptPresent: Bool {
        guard let s = scriptURL else { return false }
        return FileManager.default.fileExists(atPath: s.path)
    }

    var canRun: Bool { python3Present && scriptPresent && !running }

    // MARK: Command assembly

    private func globalFlags() -> String {
        var f: [String] = []
        if verbose { f.append("-v") }
        f.append("--target \(target)")
        let bus = busHz.trimmingCharacters(in: .whitespaces)
        if !bus.isEmpty, Int(bus) != nil { f.append("--bus \(bus)") }
        // Send the flash map only when it differs from the engine's AW60 default,
        // i.e. whenever a custom device is described.
        if isCustom {
            let rb = regBase.trimmingCharacters(in: .whitespaces)
            let st = flashStart.trimmingCharacters(in: .whitespaces)
            let en = flashEnd.trimmingCharacters(in: .whitespaces)
            if !rb.isEmpty { f.append("--flash-base \(rb)") }
            if !st.isEmpty { f.append("--flash-start \(st)") }
            if !en.isEmpty { f.append("--flash-end \(en)") }
        }
        return f.joined(separator: " ")
    }

    private func base() -> String {
        let g = globalFlags()
        return "python3 usbdm_flash.py" + (g.isEmpty ? "" : " " + g)
    }

    var previewCommand: String {
        if !s19Path.isEmpty {
            let name = (s19Path as NSString).lastPathComponent
            return "\(base()) program \(shQuote(name))\(verboseProgramSuffix)"
        }
        return "\(base()) info"
    }
    private var verboseProgramSuffix: String { "" }   // placeholder; --no-run handled per-action

    // MARK: Actions

    // Each returns false when it could not start (the reason is in lastStatus).
    @discardableResult func info()    -> Bool { run("\(base()) info",    title: "Info (F0)") }
    @discardableResult func version() -> Bool { run("\(base()) version", title: "Version (F1)") }
    @discardableResult func connect() -> Bool { run("\(base()) connect", title: "Connect (F2)") }

    @discardableResult func dump() -> Bool {
        let a = dumpAddr.trimmingCharacters(in: .whitespaces)
        let c = dumpCount.trimmingCharacters(in: .whitespaces)
        guard !a.isEmpty, !c.isEmpty else { lastStatus = "✗ enter an address and count"; return false }
        return run("\(base()) dump \(shQuote(a)) \(shQuote(c))", title: "Dump (F3)")
    }

    @discardableResult func erase() -> Bool { run("\(base()) erase", title: "Mass erase (F5)") }

    @discardableResult func program(noRun: Bool) -> Bool {
        guard !s19Path.isEmpty else { lastStatus = "✗ choose an .s19 file first"; return false }
        guard FileManager.default.fileExists(atPath: s19Path) else {
            lastStatus = "✗ .s19 not found: \(s19Path)"; return false
        }
        let cmd = "\(base()) program \(shQuote(s19Path))\(noRun ? " --no-run" : "")"
        return run(cmd, title: noRun ? "Program (no run)" : "Program & run (F6)")
    }

    /// Read the whole flash to an .s19 (the engine reads twice and compares). Non-destructive.
    @discardableResult func readChip(to path: String) -> Bool {
        let p = (path as NSString).expandingTildeInPath
        guard !p.isEmpty else { lastStatus = "✗ choose where to save the read-back"; return false }
        return run("\(base()) read \(shQuote(p))", title: "Read chip")
    }

    /// "Read to file…": save panel, default name from the board and the time.
    func chooseReadTarget() {
        let panel = NSSavePanel()
        panel.prompt = "Read"
        panel.message = "Save the chip's current firmware as an .s19 (read twice and compared)"
        let stamp = { () -> String in
            let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd HHmm"; return f.string(from: Date())
        }()
        panel.nameFieldStringValue = "\(selectedBoard?.name ?? "Chip") read-back \(stamp).s19"
        panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop")
        if panel.runModal() == .OK, let url = panel.url { readChip(to: url.path) }
    }

    // MARK: Pickers

    func chooseFlasherFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Select Flasher Folder"
        panel.message = "Pick the folder containing usbdm_flash.py"
        if let cur = flasherFolder { panel.directoryURL = cur }
        if panel.runModal() == .OK, let url = panel.url {
            flasherFolder = url
            defaults.set(url.path, forKey: "flasherFolder")
        }
    }

    func chooseS19() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Select .s19"
        panel.message = "Pick the S-record image to flash"
        if !s19Path.isEmpty {
            panel.directoryURL = URL(fileURLWithPath: s19Path).deletingLastPathComponent()
        } else if let f = flasherFolder {
            panel.directoryURL = f
        }
        if panel.runModal() == .OK, let url = panel.url {
            s19Path = url.path
            defaults.set(url.path, forKey: "s19Path")
        }
    }

    func revealFolder() {
        guard let dir = flasherFolder else { return }
        NSWorkspace.shared.activateFileViewerSelecting([dir])
    }

    // MARK: Process runner

    // Run tracking (read by the HTTP API): each run gets a number, a title, and an exit code
    // once it ends; runOutputStart is where its text begins in `output`.
    @Published var runSeq = 0
    @Published var runTitle = ""
    @Published var runExit: Int32? = nil
    @Published var runOutputStart = 0

    @discardableResult func run(_ command: String, title: String) -> Bool {
        guard !running else { lastStatus = "✗ busy: \(runTitle) is still running"; return false }
        guard let cwd = flasherFolder else {
            lastStatus = "✗ flasher folder not set"
            appendLine("Set the flasher folder (the one containing usbdm_flash.py).")
            return false
        }
        running = true
        runSeq += 1
        runTitle = title
        runExit = nil
        runOutputStart = output.count
        lastStatus = "Running \(title)…"
        appendLine("\n$ \(command)")
        // PYTHONUNBUFFERED so the engine's progress lines arrive while it works.
        var env = ["DYLD_FALLBACK_LIBRARY_PATH": LIB_DIRS.joined(separator: ":"), "PYTHONUNBUFFERED": "1"]
        if let d = Self.pyusbPythonDir {
            env["PATH"] = ([d] + TOOL_DIRS).joined(separator: ":")
            appendLine("(python3 = \(d)/python3)")
        }
        appendLine("")
        launchShell(command, cwd: cwd, extraEnv: env, onOutput: { [weak self] chunk in
            self?.append(chunk)
        }) { [weak self] out, code in
            guard let self else { return }
            if !out.isEmpty { self.append(out) }
            self.running = false
            self.runExit = code
            self.lastStatus = code == 0
                ? "✓ \(title) succeeded"
                : "✗ \(title) failed (exit \(code))"
            self.appendLine(self.lastStatus)
        }
        return true
    }

    func append(_ s: String) { output += s }
    func appendLine(_ s: String) { output += (output.isEmpty ? "" : "\n") + s }
    func clearOutput() { output = ""; lastStatus = "" }
}

// MARK: - Port model

/// Generates a Claude porting brief for a legacy CodeWarrior / Processor Expert
/// firmware project by running the bundled `port_context.py` analyzer, then copies
/// the result to the clipboard to paste into Claude.
final class PortModel: ObservableObject {
    @Published var scriptFolder: URL?      // folder containing port_context.py
    @Published var projectFolder: URL?     // the firmware project to analyze
    @Published var context = ""            // generated markdown brief
    @Published var running = false
    @Published var lastStatus = ""

    let python3Present = findTool("python3") != nil
    private let defaults = UserDefaults.standard

    init() {
        if let p = defaults.string(forKey: "portScriptFolder"),
           FileManager.default.fileExists(atPath: p) {
            scriptFolder = URL(fileURLWithPath: p)
        } else {
            scriptFolder = Self.defaultScriptFolder()
        }
        if let p = defaults.string(forKey: "portProjectFolder"),
           FileManager.default.fileExists(atPath: p) {
            projectFolder = URL(fileURLWithPath: p)
        }
    }

    /// The "Port Context" folder: next to the .app in the source tree, else inside the app.
    static func defaultScriptFolder() -> URL? { bundledToolFolder("Port Context", script: "port_context.py") }

    var scriptURL: URL? { scriptFolder?.appendingPathComponent("port_context.py") }
    var scriptPresent: Bool {
        guard let s = scriptURL else { return false }
        return FileManager.default.fileExists(atPath: s.path)
    }
    var canGenerate: Bool { python3Present && scriptPresent && projectFolder != nil && !running }
    var hasContext: Bool { !context.isEmpty }

    func chooseProjectFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Select Firmware Project"
        panel.message = "Pick the CodeWarrior / Processor Expert project folder to port"
        if let cur = projectFolder { panel.directoryURL = cur }
        if panel.runModal() == .OK, let url = panel.url {
            projectFolder = url
            defaults.set(url.path, forKey: "portProjectFolder")
        }
    }

    func chooseScriptFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Select Analyzer Folder"
        panel.message = "Pick the folder containing port_context.py"
        if let cur = scriptFolder { panel.directoryURL = cur }
        if panel.runModal() == .OK, let url = panel.url {
            scriptFolder = url
            defaults.set(url.path, forKey: "portScriptFolder")
        }
    }

    func generate() {
        guard let cwd = scriptFolder, let proj = projectFolder else {
            lastStatus = "✗ pick a project folder first"; return
        }
        running = true
        lastStatus = "Analyzing \(proj.lastPathComponent)…"
        let cmd = "python3 port_context.py \(shQuote(proj.path))"
        launchShell(cmd, cwd: cwd) { [weak self] out, code in
            guard let self else { return }
            self.running = false
            self.context = out
            if code == 0 {
                let lines = out.split(separator: "\n", omittingEmptySubsequences: false).count
                self.lastStatus = "✓ Context ready (\(lines) lines) — Copy and paste into Claude"
            } else {
                self.lastStatus = "✗ Analyzer failed (exit \(code))"
            }
        }
    }

    func copyToClipboard() {
        guard !context.isEmpty else { return }
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(context, forType: .string)
        lastStatus = "✓ Copied \(context.count) characters — paste into Claude"
    }

    func saveMarkdown() {
        guard !context.isEmpty else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue =
            (projectFolder?.lastPathComponent ?? "firmware") + "_port_context.md"
        panel.canCreateDirectories = true
        if panel.runModal() == .OK, let url = panel.url {
            do {
                try context.write(to: url, atomically: true, encoding: .utf8)
                lastStatus = "✓ Saved \(url.lastPathComponent)"
            } catch {
                lastStatus = "✗ Save failed: \(error.localizedDescription)"
            }
        }
    }

    func revealProject() {
        guard let dir = projectFolder else { return }
        NSWorkspace.shared.activateFileViewerSelecting([dir])
    }

    func clearContext() { context = ""; lastStatus = "" }
}

// MARK: - Shared console pane

/// The streaming output console shared by both tabs.
struct ConsolePane: View {
    let output: String
    let status: String
    let onClear: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Output").font(.headline)
                Spacer()
                Text(status)
                    .font(.caption)
                    .foregroundStyle(statusColor)
                Button { onClear() } label: { Image(systemName: "xmark.circle") }
                    .buttonStyle(.borderless)
                    .help("Clear output")
            }
            .padding(.horizontal, 10).padding(.vertical, 6)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(output.isEmpty ? "Output will appear here." : output)
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                            .foregroundStyle(output.isEmpty ? .secondary : .primary)
                            .frame(maxWidth: .infinity, alignment: .leading)
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(10)
                }
                .onChange(of: output) { _ in
                    withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                }
            }
        }
        .background(Color(nsColor: .textBackgroundColor))
    }

    private var statusColor: Color {
        if status.hasPrefix("✓") { return .green }
        if status.hasPrefix("✗") { return .red }
        return .secondary
    }
}

// MARK: - Compiler tab

struct CompilerView: View {
    @StateObject private var m = CompilerModel()

    var body: some View {
        VSplitView {
            ScrollView { config.padding(16) }
                .frame(minHeight: 550)
            ConsolePane(output: m.output, status: m.lastStatus, onClear: m.clearOutput)
                .frame(minHeight: 140)
        }
    }

    private var config: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !m.sdccPresent {
                Label("sdcc not found — run: brew install sdcc", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.caption)
            }
            projectBox
            HStack(alignment: .top, spacing: 14) { targetBox; optionsBox; projectDefaultsBox }
            extraBox
            commandPreview
            actionButtons
        }
    }

    private var projectBox: some View {
        GroupBox(label: Label("Project", systemImage: "folder")) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(m.projectFolder?.path ?? "No folder selected")
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(m.projectFolder == nil ? .secondary : .primary)
                    Spacer()
                    Button { m.refreshSources() } label: { Image(systemName: "arrow.clockwise") }
                        .help("Rescan for .c files")
                        .disabled(m.projectFolder == nil)
                    Button("Choose…") { m.chooseFolder() }
                }
                Divider()
                if m.projectFolder == nil {
                    Text("Pick a folder containing your C sources.")
                        .font(.caption).foregroundStyle(.secondary)
                } else if m.sourceFiles.isEmpty {
                    Text("No .c files found in this folder.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    Text("Source files to compile:").font(.caption).foregroundStyle(.secondary)
                    ForEach($m.sourceFiles) { $f in
                        Toggle(f.name, isOn: $f.selected)
                    }
                    .toggleStyle(.checkbox)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var targetBox: some View {
        GroupBox(label: Label("Target", systemImage: "cpu")) {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Port (processor)", selection: $m.port) {
                    ForEach(SDCC_PORTS, id: \.self) { Text($0).tag($0) }
                }
                TextField("Sub-processor  -p  (e.g. 16f877)", text: $m.subProcessor)
                    .textFieldStyle(.roundedBorder)
                if MODEL_PORTS.contains(m.port) {
                    Picker("Memory model", selection: $m.memModel) {
                        ForEach(["small", "medium", "large", "huge"], id: \.self) { Text($0).tag($0) }
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var optionsBox: some View {
        GroupBox(label: Label("Build Options", systemImage: "slider.horizontal.3")) {
            VStack(alignment: .leading, spacing: 8) {
                Picker("C standard", selection: $m.cStd) {
                    ForEach(["(default)", "c89", "c90", "c95", "c99", "c11", "c17",
                             "c23", "sdcc99", "sdcc11", "sdcc23"], id: \.self) { Text($0).tag($0) }
                }
                Picker("Optimize", selection: $m.optLevel) {
                    Text("default").tag("(default)")
                    Text("code size").tag("size")
                    Text("code speed").tag("speed")
                }
                Picker("Output format", selection: $m.outFmt) {
                    Text("Intel HEX (.ihx)").tag("ihx")
                    Text("Motorola S19 (.s19)").tag("s19")
                }
                Toggle("Debug symbols  --debug", isOn: $m.debug)
                Toggle("Stack auto  --stack-auto", isOn: $m.stackAuto)
                Toggle("signed char  --fsigned-char", isOn: $m.signedChar)
                Toggle("Warnings as errors  --Werror", isOn: $m.werror)
                Toggle("Verbose  --verbose", isOn: $m.verbose)
            }
            .toggleStyle(.checkbox)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var projectDefaultsBox: some View {
        GroupBox(label: Label("Project Defaults", systemImage: "square.grid.2x2")) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Set defaults for a known microcontroller:")
                    .font(.caption).foregroundStyle(.secondary)
                ForEach(BOARD_PRESETS) { p in
                    Button { m.applyBoardPreset(p) } label: {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(p.name).bold()
                            Text(p.productPN)
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .help("Sets port, C standard, optimisation, --stack-auto, signed char and the "
                          + "memory map for \(p.label)")
                    Text(p.note).font(.caption2).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var extraBox: some View {
        GroupBox(label: Label("Extra flags", systemImage: "text.append")) {
            TextField("e.g. --xram-size 256 --code-loc 0x0000 -I./inc",
                      text: $m.extraFlags)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: .infinity)
        }
    }

    private var commandPreview: some View {
        GroupBox(label: Label("Command preview", systemImage: "terminal")) {
            Text(m.previewCommand)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var actionButtons: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button { m.compileLink() } label: { Label("Compile & Link", systemImage: "hammer.fill") }
                    .keyboardShortcut("b", modifiers: .command)
                Button { m.compileOnly() } label: { Label("Compile (-c)", systemImage: "hammer") }
                Button { m.assemble() } label: { Label("Assembly (-S)", systemImage: "doc.plaintext") }
                Button { m.preprocess() } label: { Label("Preprocess (-E)", systemImage: "text.alignleft") }
                Button { m.syntaxOnly() } label: { Label("Syntax", systemImage: "checkmark.seal") }
            }
            .disabled(!m.canBuild)

            HStack {
                Button { m.packihx() } label: { Label("packihx → .hex", systemImage: "shippingbox") }
                Button { m.makebin() } label: { Label("makebin → .bin", systemImage: "doc.zipper") }
                    .disabled(m.projectFolder == nil || m.running)
                Button { m.printSearchDirs() } label: { Label("Search dirs", systemImage: "magnifyingglass") }
                Button { m.version() } label: { Label("Version", systemImage: "info.circle") }
                Button { m.cleanBuild() } label: { Label("Clean", systemImage: "trash") }
                    .disabled(m.projectFolder == nil || m.running)
                Button { m.revealFolder() } label: { Label("Finder", systemImage: "folder") }
                    .disabled(m.projectFolder == nil)
            }
            .disabled(m.running)

            if m.running {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Working…").font(.caption).foregroundStyle(.secondary)
                }
            }
        }
    }
}

// MARK: - Flasher tab

struct FlasherView: View {
    @ObservedObject private var m = FlasherModel.shared
    @ObservedObject private var api = ControlServer.shared
    // Sheet/alert flags live in the model: this swiftc (Command Line Tools) lacks the
    // SwiftUIMacros plugin that @State needs on the current SDK.
    private var showAddBoard: Binding<Bool> { $m.showAddBoard }
    private var confirmUpdate: Binding<Bool> { $m.confirmUpdate }
    private var confirmDelete: Binding<Bool> { $m.confirmDelete }

    var body: some View {
        VSplitView {
            ScrollView { config.padding(16) }
                .frame(minHeight: 550)
            ConsolePane(output: m.output, status: m.lastStatus, onClear: m.clearOutput)
                .frame(minHeight: 140)
        }
        .sheet(isPresented: showAddBoard) {
            AddBoardSheet(existingNames: m.boards.map(\.name), s19Path: m.s19Path) { n, p, b, mcu, notes in
                m.addBoard(name: n, productPN: p, boardPN: b, mcu: mcu, notes: notes)
            }
        }
        .alert("Update \"\(m.boardName)\"?", isPresented: confirmUpdate) {
            Button("Update") { m.updateSelectedBoard() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Saves the current device, bus clock and .s19 file (with its fingerprint) into this board.")
        }
        .alert("Delete \"\(m.boardName)\"?", isPresented: confirmDelete) {
            Button("Delete", role: .destructive) { m.deleteSelectedBoard() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes it from Flash Boards.json. The firmware file is not touched.")
        }
    }

    private var config: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !m.python3Present {
                Label("python3 not found", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.caption)
            }
            benchBanner
            boardBox
            engineBox
            HStack(alignment: .top, spacing: 14) { targetBox; dumpBox }
            programBox
            commandPreview
            actionButtons
        }
    }

    private var benchBanner: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "wrench.and.screwdriver.fill")
            VStack(alignment: .leading, spacing: 2) {
                Text("To flash a board").font(.caption).bold()
                Text("Pick the board below, then press Program & run (F6): it erases, programs, "
                     + "verifies and restarts the board (about 2 min). The other buttons are for "
                     + "troubleshooting. New board? Set the device, bus clock and .s19 below, then "
                     + "Add board….")
                    .font(.caption2).foregroundStyle(.secondary)
            }
            Spacer()
            apiBadge
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.12)))
    }

    /// HTTP API state (Claude drives the tool through it; see ControlServer.swift).
    private var apiBadge: some View {
        let ok = api.listening
        return VStack(alignment: .trailing, spacing: 2) {
            Label(ok ? "API 127.0.0.1:\(String(api.port))" : "API off",
                  systemImage: ok ? "antenna.radiowaves.left.and.right" : "antenna.radiowaves.left.and.right.slash")
                .font(.caption2).foregroundStyle(ok ? .green : .red)
                .help(ok ? "Claude can control this tool (nxp-toolkit MCP server)" : api.error)
            if !api.lastCall.isEmpty {
                Text("last: \(api.lastCall)").font(.caption2).foregroundStyle(.secondary)
            }
        }
    }

    private var boardBox: some View {
        GroupBox(label: Label("Board", systemImage: "square.stack.3d.up")) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Picker("Board", selection: $m.boardName) {
                        Text("None — manual settings").tag("")
                        ForEach(m.boards) { b in Text(b.menuLabel).tag(b.name) }
                    }
                    .frame(maxWidth: 560)
                    .disabled(m.running)
                    Spacer()
                    Button { m.program(noRun: false) } label: { Label("Program & run (F6)", systemImage: "bolt.fill") }
                        .buttonStyle(.borderedProminent)
                        .disabled(m.running || m.s19Path.isEmpty || !m.flashSupported || !m.canRun)
                        .help("Erase, program, verify and restart the board (same as the button at the bottom)")
                }

                HStack(alignment: .firstTextBaseline) {
                    if let b = m.selectedBoard {
                        let ids = [b.productPN.isEmpty ? nil : "Product \(b.productPN)",
                                   b.boardPN.isEmpty ? nil : "Board \(b.boardPN)",
                                   b.mcu.isEmpty ? nil : b.mcu].compactMap { $0 }
                        Text(ids.joined(separator: "   ·   ")).font(.caption)
                    } else {
                        Text("Manual settings: everything below is set by hand.").font(.caption).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Group {
                        Button("Add board…") { m.showAddBoard = true }
                            .help("Save the current device, bus clock and .s19 as a new board")
                        Button("Update") { m.confirmUpdate = true }
                            .help("Save the current settings and .s19 into the selected board")
                            .disabled(m.selectedBoard == nil || (m.settingsMatchBoard && m.firmwareMatchesBoard == true))
                        Button("Delete") { m.confirmDelete = true }
                            .disabled(m.selectedBoard == nil)
                        Button { m.loadBoards() } label: { Image(systemName: "arrow.clockwise") }
                            .help("Reload Flash Boards.json (after editing it by hand)")
                        Button { m.revealBoardsFile() } label: { Image(systemName: "doc.text") }
                            .help("Show Flash Boards.json in Finder")
                    }
                    .controlSize(.small)
                    .disabled(m.running)
                }

                if let b = m.selectedBoard {
                    firmwareStatus(for: b)
                    if !m.settingsMatchBoard {
                        Label("Settings changed from the saved board. Update to keep them, or pick the board again to restore.",
                              systemImage: "pencil.circle").font(.caption).foregroundStyle(.orange)
                    }
                    if !b.notes.isEmpty {
                        Text(b.notes).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                if let e = m.boardsError {
                    Label(e, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(.red)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// File present? Fingerprint matches what was saved for this board?
    @ViewBuilder private func firmwareStatus(for b: FlashBoard) -> some View {
        let short = m.s19Sha.map { String($0.prefix(8)) } ?? ""
        if !FileManager.default.fileExists(atPath: b.firmwarePath) {
            Label("Firmware file not found: \(b.firmwarePath). It may have moved: Choose .s19… then Update.",
                  systemImage: "xmark.octagon.fill").font(.caption).foregroundStyle(.red)
        } else if m.firmwareMatchesBoard == false {
            Label("The .s19 is not the file saved for this board (SHA-256 \(short)…, expected \(String(b.sha256.prefix(8)))…). Check it before flashing.",
                  systemImage: "exclamationmark.triangle.fill").font(.caption).foregroundStyle(.orange)
        } else if m.firmwareMatchesBoard == true {
            Label("Firmware matches the saved fingerprint (SHA-256 \(short)…)",
                  systemImage: "checkmark.seal.fill").font(.caption).foregroundStyle(.green)
        } else {
            Label("No fingerprint saved for this board (SHA-256 \(short)…). Update to record it.",
                  systemImage: "questionmark.circle").font(.caption).foregroundStyle(.secondary)
        }
    }

    private var engineBox: some View {
        GroupBox(label: Label("Flash engine", systemImage: "bolt.horizontal.circle")) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(m.flasherFolder?.path ?? "Folder not set")
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(m.flasherFolder == nil ? .secondary : .primary)
                    Spacer()
                    Button { m.revealFolder() } label: { Image(systemName: "folder") }
                        .help("Reveal in Finder")
                        .disabled(m.flasherFolder == nil)
                    Button("Choose…") { m.chooseFlasherFolder() }
                }
                Divider()
                HStack(spacing: 6) {
                    Image(systemName: m.scriptPresent ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(m.scriptPresent ? .green : .red)
                    Text(m.scriptPresent ? "usbdm_flash.py found" : "usbdm_flash.py not found in this folder")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var targetBox: some View {
        GroupBox(label: Label("Target", systemImage: "cpu")) {
            VStack(alignment: .leading, spacing: 8) {
                Picker("Device", selection: $m.presetKey) {
                    ForEach(FLASH_PRESETS) { Text($0.label).tag($0.key) }
                }
                Picker("BDM target", selection: $m.target) {
                    ForEach(USBDM_TARGETS, id: \.self) { Text($0.uppercased()).tag($0) }
                }
                .disabled(!m.isCustom)
                if m.isCustom {
                    HStack {
                        Text("Flash reg base")
                        Spacer()
                        TextField("0x1820", text: $m.regBase)
                            .textFieldStyle(.roundedBorder).frame(width: 110)
                    }
                    HStack {
                        Text("Flash start … end")
                        Spacer()
                        TextField("0xC000", text: $m.flashStart)
                            .textFieldStyle(.roundedBorder).frame(width: 80)
                        TextField("0xFFFF", text: $m.flashEnd)
                            .textFieldStyle(.roundedBorder).frame(width: 80)
                    }
                }
                HStack {
                    Text("Bus clock (Hz)")
                    Spacer()
                    TextField("auto (measured)", text: $m.busHz)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 110)
                }
                if !m.flashSupported {
                    Text("\(m.target.uppercased()): connect/dump only — flash programming not yet implemented for this family.")
                        .font(.caption2).foregroundStyle(.orange)
                } else {
                    Text("Leave blank: the tool measures the bus clock (recommended).")
                        .font(.caption2).foregroundStyle(.secondary)
                }
                Toggle("Verbose  -v  (log USB packets)", isOn: $m.verbose)
                    .toggleStyle(.checkbox)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var dumpBox: some View {
        GroupBox(label: Label("Memory dump (F3)", systemImage: "memorychip")) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Address")
                    Spacer()
                    TextField("0xFFFE", text: $m.dumpAddr)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 130)
                }
                HStack {
                    Text("Count")
                    Spacer()
                    TextField("2", text: $m.dumpCount)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 130)
                }
                Text("Default reads the reset vector @0xFFFE — expect C0 00.")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var programBox: some View {
        GroupBox(label: Label("S-record image", systemImage: "doc.badge.gearshape")) {
            HStack {
                Text(m.s19Path.isEmpty ? "No .s19 selected" : m.s19Path)
                    .lineLimit(1).truncationMode(.middle)
                    .foregroundStyle(m.s19Path.isEmpty ? .secondary : .primary)
                Spacer()
                Button("Choose .s19…") { m.chooseS19() }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var commandPreview: some View {
        GroupBox(label: Label("Command preview", systemImage: "terminal")) {
            Text(m.previewCommand)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var actionButtons: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button { m.info() } label: { Label("Info (F0)", systemImage: "magnifyingglass") }
                Button { m.version() } label: { Label("Version (F1)", systemImage: "info.circle") }
                Button { m.connect() } label: { Label("Connect (F2)", systemImage: "cable.connector") }
                Button { m.dump() } label: { Label("Dump (F3)", systemImage: "memorychip") }
            }
            .disabled(!m.canRun)

            HStack {
                Button { m.erase() } label: { Label("Mass erase (F5)", systemImage: "eraser") }
                    .disabled(!m.flashSupported)
                Button { m.program(noRun: false) } label: { Label("Program & run (F6)", systemImage: "bolt.fill") }
                    .keyboardShortcut("r", modifiers: .command)
                    .disabled(m.s19Path.isEmpty || !m.flashSupported)
                Button { m.program(noRun: true) } label: { Label("Program (no run)", systemImage: "bolt") }
                    .disabled(m.s19Path.isEmpty || !m.flashSupported)
                Button { m.chooseReadTarget() } label: { Label("Read to file…", systemImage: "square.and.arrow.down") }
                    .help("Save the chip's current firmware as an .s19 (non-destructive; reads twice and compares)")
            }
            .disabled(!m.canRun)

            if m.running {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Working…").font(.caption).foregroundStyle(.secondary)
                }
            } else if !m.scriptPresent {
                Text("Set the flash-engine folder (the one containing usbdm_flash.py) to enable these actions.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Port tab

/// Text fields of the "Add board…" form (an ObservableObject rather than @State; see FlasherView).
final class AddBoardForm: ObservableObject {
    @Published var name = ""
    @Published var productPN = ""
    @Published var boardPN = ""
    @Published var mcu = ""
    @Published var notes = ""
}

/// "Add board…" form. The board takes the Flash Tool's current device, bus clock and .s19.
struct AddBoardSheet: View {
    let existingNames: [String]
    let s19Path: String
    let onSave: (_ name: String, _ productPN: String, _ boardPN: String, _ mcu: String, _ notes: String) -> Void
    @Environment(\.dismiss) private var dismiss
    @StateObject private var f = AddBoardForm()

    private var trimmedName: String { f.name.trimmingCharacters(in: .whitespaces) }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add board").font(.headline)
            Form {
                TextField("Name", text: $f.name, prompt: Text("e.g. Oven controller"))
                TextField("Product part number", text: $f.productPN, prompt: Text("e.g. 1234-56"))
                TextField("Board part number", text: $f.boardPN, prompt: Text("e.g. 789-01"))
                TextField("Microcontroller", text: $f.mcu, prompt: Text("e.g. MC9S08AW16"))
                TextField("Notes", text: $f.notes, prompt: Text("optional"))
            }
            Text("Uses the Flash Tool's current device, bus clock and firmware file:")
                .font(.caption).foregroundStyle(.secondary)
            Text(s19Path.isEmpty ? "No .s19 selected" : s19Path)
                .font(.caption.monospaced()).lineLimit(2).truncationMode(.middle)
            if existingNames.contains(trimmedName) {
                Label("A board named \"\(trimmedName)\" exists and will be replaced.",
                      systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("Save board") {
                    onSave(trimmedName, f.productPN.trimmingCharacters(in: .whitespaces),
                           f.boardPN.trimmingCharacters(in: .whitespaces),
                           f.mcu.trimmingCharacters(in: .whitespaces),
                           f.notes.trimmingCharacters(in: .whitespaces))
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(trimmedName.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 520)
    }
}

struct PortView: View {
    @StateObject private var m = PortModel()

    var body: some View {
        VSplitView {
            ScrollView { config.padding(16) }
                .frame(minHeight: 300)
            ConsolePane(output: m.context, status: m.lastStatus, onClear: m.clearContext)
                .frame(minHeight: 240)
        }
    }

    private var config: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !m.python3Present {
                Label("python3 not found", systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange).font(.caption)
            }
            Text("Generate a Claude porting brief for a legacy CodeWarrior + Processor Expert "
                 + "firmware project, then Copy it and paste into Claude to drive the port.")
                .font(.caption).foregroundStyle(.secondary)
            projectBox
            howToBox
            actionButtons
        }
    }

    private var projectBox: some View {
        GroupBox(label: Label("Firmware project", systemImage: "shippingbox")) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text(m.projectFolder?.path ?? "No project folder selected")
                        .lineLimit(1).truncationMode(.middle)
                        .foregroundStyle(m.projectFolder == nil ? .secondary : .primary)
                    Spacer()
                    Button { m.revealProject() } label: { Image(systemName: "folder") }
                        .help("Reveal in Finder").disabled(m.projectFolder == nil)
                    Button("Choose…") { m.chooseProjectFolder() }
                }
                Divider()
                HStack(spacing: 6) {
                    Image(systemName: m.scriptPresent ? "checkmark.circle.fill" : "xmark.circle.fill")
                        .foregroundStyle(m.scriptPresent ? .green : .red)
                    Text(m.scriptPresent ? "port_context.py found"
                                         : "port_context.py not found — set the analyzer folder")
                        .font(.caption).foregroundStyle(.secondary)
                    Spacer()
                    if !m.scriptPresent {
                        Button("Analyzer folder…") { m.chooseScriptFolder() }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var howToBox: some View {
        GroupBox(label: Label("How to use", systemImage: "info.circle")) {
            VStack(alignment: .leading, spacing: 4) {
                Text("1.  Choose the firmware project folder (the CodeWarrior / PE project).")
                Text("2.  Generate context — scans the project and builds the brief below.")
                Text("3.  Copy context — paste it into Claude (Claude Code, pointed at the folder).")
                Text("4.  Ask Claude to port the project; it reads the files and follows the plan.")
            }
            .font(.caption).foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var actionButtons: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Button { m.generate() } label: { Label("Generate context", systemImage: "doc.text.magnifyingglass") }
                    .keyboardShortcut("g", modifiers: .command)
                    .disabled(!m.canGenerate)
                Button { m.copyToClipboard() } label: { Label("Copy context", systemImage: "doc.on.clipboard") }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .disabled(!m.hasContext)
                Button { m.saveMarkdown() } label: { Label("Save .md…", systemImage: "square.and.arrow.down") }
                    .disabled(!m.hasContext)
            }
            if m.running {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Analyzing…").font(.caption).foregroundStyle(.secondary)
                }
            } else if !m.scriptPresent {
                Text("Set the analyzer folder (the one containing port_context.py) to enable Generate.")
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
    }
}

// MARK: - Root tabbed view

struct ContentView: View {
    @AppStorage("selectedTab") private var selectedTab = "compiler"   // reopen on the last tab
    var body: some View {
        TabView(selection: $selectedTab) {
            CompilerView()
                .tabItem { Label("Compiler", systemImage: "hammer.fill") }
                .tag("compiler")
            FlasherView()
                .tabItem { Label("Flash Tool", systemImage: "bolt.fill") }
                .tag("flash")
            PortView()
                .tabItem { Label("Port", systemImage: "arrow.triangle.2.circlepath") }
                .tag("port")
        }
        .padding(.top, 2)
        .frame(minWidth: 980, minHeight: 710)
    }
}

// MARK: - App

@main
struct NXPToolkitApp: App {
    init() { ControlServer.shared.start() }   // HTTP API for Claude (ControlServer.swift)

    var body: some Scene {
        WindowGroup("NXP Toolkit") {
            ContentView()
        }
        .windowStyle(.titleBar)
        .commands { CommandGroup(replacing: .newItem) {} }
    }
}
