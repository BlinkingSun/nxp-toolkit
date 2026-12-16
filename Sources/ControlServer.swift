import Foundation
import Network
import AppKit

// ============================================================================
// HTTP API: loopback 127.0.0.1:17931 (NXP_PORT overrides). JSON in, JSON out.
// Errors: {"ok":false,"error","code","hint","field"}. The Flash Tool tab and this
// API share FlasherModel.shared, so everything done here shows in the window.
// The MCP server (mcp/nxptoolkit_mcp.py) is a thin relay over these routes.
//
// Backend sync rule: a feature an agent can drive goes into the UI, a route here
// (handler + `routes` entry) and a tool in mcp/nxptoolkit_mcp.py in the same change.
// ============================================================================

struct APIRoute { let method: String; let path: String; let summary: String; let body: String }

final class ControlServer: ObservableObject {
    static let shared = ControlServer()
    @Published var listening = false
    @Published var error = ""
    @Published var lastCall = ""
    let port: UInt16
    private var listener: NWListener?
    private let netQueue = DispatchQueue(label: "nxp-toolkit.api.net", qos: .userInitiated)
    private let workQueue = DispatchQueue(label: "nxp-toolkit.api.work", qos: .userInitiated, attributes: .concurrent)
    private var m: FlasherModel { FlasherModel.shared }

    static let destructiveActions: Set<String> = ["erase", "program", "program_norun"]
    static let actions = ["info", "version", "connect", "dump", "read", "erase", "program", "program_norun"]

    static let routes: [APIRoute] = [
        APIRoute(method: "GET", path: "/status", summary: "Selected board, settings, .s19 file + fingerprint check, engine, current/last run.", body: ""),
        APIRoute(method: "GET", path: "/openapi.json", summary: "This route list.", body: ""),
        APIRoute(method: "GET", path: "/boards", summary: "Saved boards (Flash Boards.json) and the presets/targets a board may use.", body: ""),
        APIRoute(method: "POST", path: "/boards/add", summary: "Add a board (product). Fields left out take the defaults (AW16-style HCS08 map, bus measured). sha256 is computed from the firmware file when omitted. fromCurrent starts from the tool's current settings.", body: "{name, productPN?, boardPN?, mcu?, firmware?, sha256?, device?, target?, flashBase?, flashStart?, flashEnd?, busHz?, notes?, replace?=false, select?=true, fromCurrent?=false}"),
        APIRoute(method: "POST", path: "/boards/update", summary: "Change fields of a board; send only the keys to change. A new firmware path re-records the fingerprint unless sha256 is given.", body: "{name, newName?, productPN?, boardPN?, mcu?, firmware?, sha256?, device?, target?, flashBase?, flashStart?, flashEnd?, busHz?, notes?, refreshFingerprint?}"),
        APIRoute(method: "POST", path: "/boards/delete", summary: "Remove a board from the list (the firmware file is not touched).", body: "{name}"),
        APIRoute(method: "POST", path: "/boards/select", summary: "Pick a board in the window (sets device, map, bus clock and .s19). \"\" = manual settings.", body: "{name}"),
        APIRoute(method: "POST", path: "/boards/reload", summary: "Re-read Flash Boards.json after a hand edit.", body: ""),
        APIRoute(method: "GET", path: "/settings", summary: "The Flash Tool's current settings.", body: ""),
        APIRoute(method: "POST", path: "/settings", summary: "Change settings; send only the keys to change. Giving a flash map switches the device to custom.", body: "{device?, target?, flashBase?, flashStart?, flashEnd?, busHz?, verbose?, s19Path?, dumpAddr?, dumpCount?}"),
        APIRoute(method: "POST", path: "/run", summary: "Run an engine action in the window. erase/program/program_norun overwrite the chip and need confirm:true. wait (default true) blocks until it ends (timeout s, default 300).", body: "{action: info|version|connect|dump|read|erase|program|program_norun, confirm?, addr?, count?, out?, overwrite?, wait?=true, timeout?=300}"),
        APIRoute(method: "GET", path: "/output", summary: "Output pane text from a character offset (default: the start of the current/last run), plus run state.", body: "?since=<offset>"),
        APIRoute(method: "POST", path: "/output/clear", summary: "Clear the output pane (not while running).", body: ""),
        APIRoute(method: "POST", path: "/show", summary: "Bring the window to the front and switch tab.", body: "{tab?: flash|compiler|port}"),
    ]

    init() {
        if let s = ProcessInfo.processInfo.environment["NXP_PORT"], let p = UInt16(s), p > 0 { port = p } else { port = 17931 }
    }

    func start() {
        guard listener == nil else { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
            let l = try NWListener(using: params)
            l.stateUpdateHandler = { [weak self] st in
                DispatchQueue.main.async {
                    switch st {
                    case .ready: self?.listening = true; self?.error = ""
                    case .failed(let e): self?.listening = false; self?.error = "\(e)"
                    case .cancelled: self?.listening = false
                    default: break
                    }
                }
            }
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.start(queue: netQueue)
            listener = l
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: HTTP plumbing

    private func accept(_ c: NWConnection) {
        c.start(queue: netQueue)
        receive(c, buffer: Data())
    }

    private func receive(_ c: NWConnection, buffer: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = buffer
            if let d = data { buf.append(d) }
            if let range = buf.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: buf[..<range.lowerBound], as: UTF8.self)
                let len = head.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("content-length:") }
                    .flatMap { Int($0.split(separator: ":")[1].trimmingCharacters(in: .whitespaces)) } ?? 0
                let bodyStart = range.upperBound
                if buf.count - bodyStart >= len {
                    let body = Data(buf[bodyStart..<(bodyStart + len)])
                    // Route on the concurrent queue so a long `wait` doesn't block other calls.
                    self.workQueue.async { self.handle(c, head: head, body: body) }
                    return
                }
            }
            if done || err != nil || buf.count > 8 << 20 { c.cancel(); return }
            self.receive(c, buffer: buf)
        }
    }

    private func send(_ c: NWConnection, status: Int, json: Any) {
        let data = (try? JSONSerialization.data(withJSONObject: json, options: [.prettyPrinted, .sortedKeys, .fragmentsAllowed, .withoutEscapingSlashes])) ?? Data("{}".utf8)
        let reason = [200: "OK", 400: "Bad Request", 404: "Not Found", 409: "Conflict"][status] ?? "Error"
        let head = "HTTP/1.1 \(status) \(reason)\r\nContent-Type: application/json\r\nContent-Length: \(data.count)\r\nConnection: close\r\n\r\n"
        c.send(content: Data(head.utf8) + data, completion: .contentProcessed { _ in c.cancel() })
    }

    struct APIFail: Error { var status: Int; var error: String; var code: String; var hint: String = ""; var field: String = "" }

    private func handle(_ c: NWConnection, head: String, body: Data) {
        let first = head.components(separatedBy: "\r\n").first ?? ""
        let parts = first.split(separator: " ")
        guard parts.count >= 2 else { send(c, status: 400, json: ["ok": false, "error": "bad request line"]); return }
        let method = String(parts[0])
        let comps = URLComponents(string: String(parts[1]))
        let path = comps?.path ?? "/"
        var query: [String: String] = [:]
        for q in comps?.queryItems ?? [] { query[q.name] = q.value ?? "" }
        var json: [String: Any] = [:]
        if !body.isEmpty {
            guard let j = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
                send(c, status: 400, json: ["ok": false, "error": "body must be a JSON object", "code": "bad_json"]); return
            }
            json = j
        }
        do {
            let out = try route(method, path, query, json)
            if path != "/status" && path != "/output" {
                DispatchQueue.main.async { self.lastCall = "\(method) \(path)" }
            }
            send(c, status: 200, json: out)
        } catch let f as APIFail {
            send(c, status: f.status, json: ["ok": false, "error": f.error, "code": f.code, "hint": f.hint, "field": f.field])
        } catch {
            send(c, status: 500, json: ["ok": false, "error": error.localizedDescription, "code": "internal"])
        }
    }

    // MARK: helpers

    /// nil → JSON null (an Optional stored in [String: Any] would break JSONSerialization).
    private func jnull<T>(_ v: T?) -> Any { if let v { return v }; return NSNull() }

    private func onMain<T>(_ f: () throws -> T) rethrows -> T {
        Thread.isMainThread ? try f() : try DispatchQueue.main.sync(execute: f)
    }

    private func str(_ j: [String: Any], _ k: String) -> String? {
        if let s = j[k] as? String { return s }
        // JSON numbers arrive as NSNumber; skip true/false (CFBoolean), keep 1, 2, 300…
        if let n = j[k] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID() { return n.stringValue }
        return nil
    }

    private func bool(_ j: [String: Any], _ k: String, _ d: Bool) -> Bool {
        if let b = j[k] as? Bool { return b }
        if let s = j[k] as? String { return ["1", "true", "yes"].contains(s.lowercased()) }
        return d
    }

    /// Fingerprint the current .s19 here (off main) so the reply is current; the window's
    /// own refresh is asynchronous.
    private func freshSha() {
        let p = onMain { m.s19Path }
        let h = p.isEmpty ? nil : sha256Hex(ofFile: p)
        onMain { if m.s19Path == p { m.s19Sha = h } }
    }

    private func notRunning() throws {
        if onMain({ m.running }) {
            throw APIFail(status: 409, error: "busy: \(onMain { m.runTitle }) is still running", code: "busy",
                          hint: "Wait for it (GET /output) before changing settings or starting another action.")
        }
    }

    private func checkHex(_ v: String, _ field: String) throws {
        let t = v.lowercased().hasPrefix("0x") ? String(v.dropFirst(2)) : v
        guard !t.isEmpty, Int(t, radix: 16) != nil else {
            throw APIFail(status: 400, error: "\(field) must be a hex number like 0xC000", code: "bad_value", field: field)
        }
    }

    private func checkBus(_ v: String) throws {
        let t = v.trimmingCharacters(in: .whitespaces)
        guard t.isEmpty || Int(t) != nil else {
            throw APIFail(status: 400, error: "busHz must be blank (measure, recommended) or a whole number of Hz",
                          code: "bad_value", field: "busHz")
        }
    }

    private func checkDevice(_ v: String) throws {
        guard FLASH_PRESETS.contains(where: { $0.key == v }) else {
            throw APIFail(status: 400, error: "unknown device \"\(v)\"", code: "bad_value",
                          hint: "Use one of: \(FLASH_PRESETS.map(\.key).joined(separator: ", "))", field: "device")
        }
    }

    private func checkTarget(_ v: String) throws {
        guard USBDM_TARGETS.contains(v) else {
            throw APIFail(status: 400, error: "unknown target \"\(v)\"", code: "bad_value",
                          hint: "Use one of: \(USBDM_TARGETS.joined(separator: ", "))", field: "target")
        }
    }

    private func boardDict(_ b: FlashBoard) -> [String: Any] {
        ["name": b.name, "productPN": b.productPN, "boardPN": b.boardPN, "mcu": b.mcu,
         "firmware": b.firmware, "firmwarePath": b.firmwarePath,
         "firmwareExists": FileManager.default.fileExists(atPath: b.firmwarePath),
         "sha256": b.sha256, "device": b.device, "target": b.target,
         "flashBase": b.flashBase, "flashStart": b.flashStart, "flashEnd": b.flashEnd,
         "busHz": b.busHz, "notes": b.notes]
    }

    private func settingsDict() -> [String: Any] {
        ["device": m.presetKey, "target": m.target, "flashBase": m.regBase, "flashStart": m.flashStart,
         "flashEnd": m.flashEnd, "busHz": m.busHz, "verbose": m.verbose, "s19Path": m.s19Path,
         "dumpAddr": m.dumpAddr, "dumpCount": m.dumpCount, "commandPreview": m.previewCommand]
    }

    private func runDict() -> [String: Any] {
        ["seq": m.runSeq, "title": m.runTitle, "running": m.running,
         "exit": jnull(m.runExit.map { Int($0) }), "lastStatus": m.lastStatus]
    }

    private func statusDict() -> [String: Any] {
        let fwMatch: Any = jnull(m.firmwareMatchesBoard)
        return [
            "ok": true, "app": "NXP Toolkit", "api": "http://127.0.0.1:\(port)",
            "tab": UserDefaults.standard.string(forKey: "selectedTab") ?? "compiler",
            "boardName": m.boardName,
            "board": jnull(m.selectedBoard.map { boardDict($0) }),
            "settingsMatchBoard": m.settingsMatchBoard,
            "settings": settingsDict(),
            "s19": ["path": m.s19Path, "exists": FileManager.default.fileExists(atPath: m.s19Path),
                    "sha256": jnull(m.s19Sha), "matchesBoard": fwMatch],
            "engine": ["folder": jnull(m.flasherFolder?.path), "present": m.scriptPresent,
                       "python3": jnull(FlasherModel.pyusbPythonDir.map { $0 + "/python3" })],
            "run": runDict(),
            "boardsFile": FlasherModel.boardsURL.path,
            "boardsError": jnull(m.boardsError),
        ]
    }

    /// Overlay the JSON's board fields onto `b`. Returns whether the firmware path changed.
    private func overlay(_ j: [String: Any], onto b: inout FlashBoard) throws -> Bool {
        let fwBefore = b.firmware
        if let v = str(j, "productPN") { b.productPN = v }
        if let v = str(j, "boardPN") { b.boardPN = v }
        if let v = str(j, "mcu") { b.mcu = v }
        if let v = str(j, "notes") { b.notes = v }
        if let v = str(j, "firmware") { b.firmware = v }
        if let v = str(j, "target") { try checkTarget(v); b.target = v }
        var mapGiven = false
        for (k, path) in [("flashBase", \FlashBoard.flashBase), ("flashStart", \FlashBoard.flashStart), ("flashEnd", \FlashBoard.flashEnd)] {
            if let v = str(j, k) { try checkHex(v, k); b[keyPath: path] = v; mapGiven = true }
        }
        if let v = str(j, "device") { try checkDevice(v); b.device = v }
        else if mapGiven { b.device = "custom" }
        if let v = str(j, "busHz") { try checkBus(v); b.busHz = v.trimmingCharacters(in: .whitespaces) }
        if let v = str(j, "sha256") { b.sha256 = v.lowercased() }
        return b.firmware != fwBefore
    }

    private func applyTab(_ tab: String) {
        UserDefaults.standard.set(tab, forKey: "selectedTab")
    }

    // MARK: routes

    private func route(_ method: String, _ path: String, _ q: [String: String], _ j: [String: Any]) throws -> Any {
        switch (method, path) {
        case ("GET", "/status"):
            freshSha()
            return onMain { statusDict() }

        case ("GET", "/openapi.json"):
            return ["ok": true, "servers": [["url": "http://127.0.0.1:\(port)"]],
                    "routes": Self.routes.map { ["method": $0.method, "path": $0.path, "summary": $0.summary, "body": $0.body] }]

        case ("GET", "/boards"):
            return onMain { () -> [String: Any] in
                ["ok": true, "boards": m.boards.map { boardDict($0) }, "selected": m.boardName,
                 "file": FlasherModel.boardsURL.path,
                 "error": jnull(m.boardsError),
                 "devices": FLASH_PRESETS.map { ["key": $0.key, "label": $0.label, "target": $0.target,
                                                 "flashBase": $0.regBase, "flashStart": $0.start, "flashEnd": $0.end] },
                 "targets": USBDM_TARGETS, "programmableTargets": Array(FLASH_PROGRAMMABLE_TARGETS).sorted()]
            }

        case ("POST", "/boards/add"):
            guard let name = str(j, "name")?.trimmingCharacters(in: .whitespaces), !name.isEmpty else {
                throw APIFail(status: 400, error: "name is required", code: "missing", field: "name")
            }
            let replace = bool(j, "replace", false)
            let select = bool(j, "select", true)
            let fromCurrent = bool(j, "fromCurrent", false)
            if onMain({ m.boardsError != nil && m.boards.isEmpty }) {
                throw APIFail(status: 409, error: onMain { m.boardsError ?? "" }, code: "boards_file_unreadable",
                              hint: "Fix Flash Boards.json, then POST /boards/reload.")
            }
            if !replace && onMain({ m.boards.contains { $0.name == name } }) {
                throw APIFail(status: 409, error: "a board named \"\(name)\" already exists", code: "exists",
                              hint: "Use /boards/update to change it, or pass replace:true.", field: "name")
            }
            var b = FlashBoard(name: name)
            if fromCurrent { onMain { m.currentSettings(into: &b) } }
            _ = try overlay(j, onto: &b)
            var warnings: [String] = []
            if str(j, "sha256") == nil {
                if b.firmware.isEmpty { b.sha256 = "" }
                else if let s = sha256Hex(ofFile: b.firmwarePath) { b.sha256 = s }
                else { b.sha256 = ""; warnings.append("firmware file not found: \(b.firmwarePath)") }
            }
            if b.firmware.isEmpty { warnings.append("no firmware file set; add one with /boards/update before flashing") }
            if !FLASH_PROGRAMMABLE_TARGETS.contains(b.target) {
                warnings.append("\(b.target) boards can connect/dump only: flash programming is not implemented for this family")
            }
            if b.device == "custom" && b.mcu.isEmpty {
                warnings.append("custom flash map: check flashBase/flashStart/flashEnd against the chip's datasheet")
            }
            let board = b
            let selected: Bool = try onMain {
                m.boards.removeAll { $0.name == board.name }
                m.boards.append(board)
                m.saveBoards()
                if let e = m.boardsError { throw APIFail(status: 500, error: e, code: "save_failed") }
                guard select else { return false }
                if m.running { warnings.append("not selected: an action is running"); return false }
                if m.boardName == board.name { m.applyBoard(board) } else { m.boardName = board.name }
                applyTab("flash")
                return true
            }
            return ["ok": true, "board": boardDict(board), "selected": selected, "warnings": warnings]

        case ("POST", "/boards/update"):
            guard let name = str(j, "name"), !name.isEmpty else {
                throw APIFail(status: 400, error: "name is required", code: "missing", field: "name")
            }
            guard var b = onMain({ m.boards.first { $0.name == name } }) else {
                throw APIFail(status: 404, error: "no board named \"\(name)\"", code: "not_found",
                              hint: "GET /boards lists them.", field: "name")
            }
            let fwChanged = try overlay(j, onto: &b)
            if let nn = str(j, "newName")?.trimmingCharacters(in: .whitespaces), !nn.isEmpty, nn != name {
                if onMain({ m.boards.contains { $0.name == nn } }) {
                    throw APIFail(status: 409, error: "a board named \"\(nn)\" already exists", code: "exists", field: "newName")
                }
                b.name = nn
            }
            var warnings: [String] = []
            if str(j, "sha256") == nil && (fwChanged || bool(j, "refreshFingerprint", false)) {
                if let s = sha256Hex(ofFile: b.firmwarePath) { b.sha256 = s }
                else { b.sha256 = ""; warnings.append("firmware file not found: \(b.firmwarePath)") }
            }
            let board = b
            try onMain {
                guard let i = m.boards.firstIndex(where: { $0.name == name }) else { return }
                m.boards[i] = board
                m.saveBoards()
                if let e = m.boardsError { throw APIFail(status: 500, error: e, code: "save_failed") }
                if m.boardName == name {
                    if m.running { warnings.append("the window keeps the old settings until the running action ends and the board is picked again") }
                    else if board.name != name { m.boardName = board.name } else { m.applyBoard(board) }
                }
            }
            return ["ok": true, "board": boardDict(board), "warnings": warnings]

        case ("POST", "/boards/delete"):
            guard let name = str(j, "name"), !name.isEmpty else {
                throw APIFail(status: 400, error: "name is required", code: "missing", field: "name")
            }
            try onMain {
                guard m.boards.contains(where: { $0.name == name }) else {
                    throw APIFail(status: 404, error: "no board named \"\(name)\"", code: "not_found", field: "name")
                }
                if m.running && m.boardName == name {
                    throw APIFail(status: 409, error: "that board is in use by a running action", code: "busy")
                }
                m.boards.removeAll { $0.name == name }
                m.saveBoards()
                if m.boardName == name { m.boardName = "" }
            }
            return ["ok": true, "deleted": name]

        case ("POST", "/boards/select"):
            let name = str(j, "name") ?? ""
            try notRunning()
            let board: FlashBoard? = try onMain {
                if name.isEmpty { m.boardName = ""; applyTab("flash"); return nil }
                guard let b = m.boards.first(where: { $0.name == name }) else {
                    throw APIFail(status: 404, error: "no board named \"\(name)\"", code: "not_found",
                                  hint: "GET /boards lists them.", field: "name")
                }
                if m.boardName == name { m.applyBoard(b) } else { m.boardName = name }
                applyTab("flash")
                return b
            }
            freshSha()
            return onMain { () -> [String: Any] in
                var out = statusDict()
                out["selected"] = board?.name ?? ""
                return out
            }

        case ("POST", "/boards/reload"):
            return onMain { () -> [String: Any] in
                m.loadBoards()
                return ["ok": m.boardsError == nil, "boards": m.boards.map { boardDict($0) },
                        "error": jnull(m.boardsError)]
            }

        case ("GET", "/settings"):
            return onMain { () -> [String: Any] in ["ok": true, "settings": settingsDict()] }

        case ("POST", "/settings"):
            try notRunning()
            if let v = str(j, "device") { try checkDevice(v) }
            if let v = str(j, "target") { try checkTarget(v) }
            for k in ["flashBase", "flashStart", "flashEnd"] { if let v = str(j, k) { try checkHex(v, k) } }
            if let v = str(j, "busHz") { try checkBus(v) }
            var s19: String? = nil
            if let v = str(j, "s19Path") {
                let p = (v as NSString).expandingTildeInPath
                guard FileManager.default.fileExists(atPath: p) else {
                    throw APIFail(status: 400, error: "file not found: \(p)", code: "not_found", field: "s19Path")
                }
                s19 = p
            }
            let reply: [String: Any] = onMain { () -> [String: Any] in
                let mapGiven = ["flashBase", "flashStart", "flashEnd"].contains { j[$0] != nil }
                if let v = str(j, "device") { m.presetKey = v } else if mapGiven { m.presetKey = "custom" }
                if let v = str(j, "target") { m.target = v }
                if let v = str(j, "flashBase") { m.regBase = v }
                if let v = str(j, "flashStart") { m.flashStart = v }
                if let v = str(j, "flashEnd") { m.flashEnd = v }
                if let v = str(j, "busHz") { m.busHz = v.trimmingCharacters(in: .whitespaces) }
                if j["verbose"] != nil { m.verbose = bool(j, "verbose", false) }
                if let p = s19 { m.s19Path = p; UserDefaults.standard.set(p, forKey: "s19Path") }
                if let v = str(j, "dumpAddr") { m.dumpAddr = v }
                if let v = str(j, "dumpCount") { m.dumpCount = v }
                applyTab("flash")
                return ["ok": true, "settings": settingsDict(), "settingsMatchBoard": m.settingsMatchBoard]
            }
            if s19 != nil { freshSha() }
            return reply

        case ("POST", "/run"):
            guard let action = str(j, "action"), Self.actions.contains(action) else {
                throw APIFail(status: 400, error: "action is required", code: "missing",
                              hint: "One of: \(Self.actions.joined(separator: ", "))", field: "action")
            }
            if Self.destructiveActions.contains(action) && !bool(j, "confirm", false) {
                throw APIFail(status: 400, error: "\(action) overwrites the chip's flash", code: "confirm_required",
                              hint: "Ask the user first, then send confirm:true.", field: "confirm")
            }
            try notRunning()
            var readOut = ""
            if action == "read" {
                guard let o = str(j, "out"), !o.isEmpty else {
                    throw APIFail(status: 400, error: "out (the .s19 path to write) is required", code: "missing", field: "out")
                }
                readOut = (o as NSString).expandingTildeInPath
                let dir = (readOut as NSString).deletingLastPathComponent
                guard FileManager.default.fileExists(atPath: dir) else {
                    throw APIFail(status: 400, error: "folder not found: \(dir)", code: "not_found", field: "out")
                }
                if FileManager.default.fileExists(atPath: readOut) && !bool(j, "overwrite", false) {
                    throw APIFail(status: 409, error: "file exists: \(readOut)", code: "exists",
                                  hint: "Pick another name or pass overwrite:true.", field: "out")
                }
            }
            let (started, seq, title, status): (Bool, Int, String, String) = onMain {
                applyTab("flash")
                if let a = str(j, "addr") { m.dumpAddr = a }
                if let c = str(j, "count") { m.dumpCount = c }
                let ok: Bool
                switch action {
                case "info": ok = m.info()
                case "version": ok = m.version()
                case "connect": ok = m.connect()
                case "dump": ok = m.dump()
                case "read": ok = m.readChip(to: readOut)
                case "erase": ok = m.erase()
                case "program": ok = m.program(noRun: false)
                default: ok = m.program(noRun: true)
                }
                return (ok, m.runSeq, m.runTitle, m.lastStatus)
            }
            guard started else {
                throw APIFail(status: 400, error: status, code: "not_started")
            }
            var out: [String: Any] = ["ok": true, "started": true, "run": seq, "title": title]
            if bool(j, "wait", true) {
                let timeout = min(max(Double(str(j, "timeout") ?? "") ?? 300, 1), 900)
                let deadline = Date().addingTimeInterval(timeout)
                while Date() < deadline {
                    if !onMain({ m.running && m.runSeq == seq }) { break }
                    Thread.sleep(forTimeInterval: 0.25)
                }
                let finished = !onMain({ m.running && m.runSeq == seq })
                let (text, exit, last) = onMain { () -> (String, Int32?, String) in
                    (String(m.output.dropFirst(m.runOutputStart)), m.runExit, m.lastStatus)
                }
                out["finished"] = finished
                out["output"] = text
                out["lastStatus"] = last
                if finished {
                    out["exit"] = jnull(exit.map { Int($0) })
                    out["succeeded"] = exit == 0
                    if action == "read" && exit == 0 { out["file"] = readOut }
                } else {
                    out["hint"] = "Still running: poll GET /output."
                }
            }
            return out

        case ("GET", "/output"):
            return onMain { () -> [String: Any] in
                let total = m.output.count
                let since = q["since"].flatMap { Int($0) } ?? m.runOutputStart
                let from = min(max(since, 0), total)
                return ["ok": true, "text": String(m.output.dropFirst(from)), "since": from, "next": total,
                        "run": runDict()]
            }

        case ("POST", "/output/clear"):
            try notRunning()
            onMain { m.clearOutput(); m.runOutputStart = 0 }
            return ["ok": true]

        case ("POST", "/show"):
            let tab = str(j, "tab") ?? "flash"
            guard ["flash", "compiler", "port"].contains(tab) else {
                throw APIFail(status: 400, error: "tab must be flash, compiler or port", code: "bad_value", field: "tab")
            }
            onMain {
                applyTab(tab)
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first { $0.isVisible || $0.isMiniaturized }?.makeKeyAndOrderFront(nil)
            }
            return ["ok": true, "tab": tab]

        default:
            throw APIFail(status: 404, error: "no route \(method) \(path)", code: "no_route", hint: "GET /openapi.json lists the routes.")
        }
    }
}
