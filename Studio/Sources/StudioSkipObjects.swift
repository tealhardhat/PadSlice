import Combine
import CryptoKit
import Foundation

// Pinned upstream 47a13ee: DeviceManager::command_task_partskip; PartSkipDialog;
// PrinterFileSystem::GetPickImage/DownloadRamFile; SkipPartCanvas::ModelSettingHelper.
// The printer's current in-memory project supplies IDs. Neither the open model,
// a similarly named USB file, nor s_obj (already skipped IDs) is an object catalog.
enum StudioSkipObjectsError: Error, Equatable, LocalizedError {
    case currentJobUnavailable, jobChanged, unsupportedPrinter, unsupportedJob, metadataUnavailable
    case invalidMetadata, labelsDisabled, tooManyObjects, malformedTransfer, checksum, unavailableTransport
    case noSelection, unknownObject, alreadySkipped, wouldStopPrint, unresolved, historyUnavailable
    var errorDescription: String? {
        switch self {
        case .currentJobUnavailable: return "Wait for a fresh report identifying the current print and plate."
        case .jobChanged: return "The printer job or connection changed. Read the current objects again."
        case .unsupportedPrinter: return "This printer hasn't reported support for skipping objects. Update its firmware, or skip at the printer."
        case .unsupportedJob: return "Objects can only be skipped during an ordinary running or paused 3D print."
        case .metadataUnavailable: return "This print's object list isn't on this device yet. Read it from the printer's copy of the file."
        case .invalidMetadata: return "The current print's object information could not be verified."
        case .labelsDisabled: return "This print was sliced without object labels and cannot skip individual objects."
        case .tooManyObjects: return "Skipping is supported for at most 64 objects on one plate."
        case .malformedTransfer: return "The current-project transfer was incomplete or did not match the request."
        case .checksum: return "The current-project file failed its integrity check."
        case .unavailableTransport: return "Reading the printer's current object list is not available on this connection yet. Use the printer's supported controls."
        case .noSelection: return "Select an object to skip."
        case .unknownObject: return "A selected object does not belong to this print. Read the current objects again."
        case .alreadySkipped: return "A selected object is already skipped. Review the current selection."
        case .wouldStopPrint: return "Skipping every remaining object stops the job. Use Stop print instead."
        case .unresolved: return "The previous skip request is still unconfirmed. Refresh the printer status before making another request."
        case .historyUnavailable: return "Polyform Slicer couldn't read or save the previous skip requests. No new skip command will be sent."
        }
    }
}

/// Additional facts from the SAME authenticated report that identified a task.
/// No merged report fields or receipt from unrelated temperature traffic can renew it.
struct StudioSkipObjectsContext: Equatable, Sendable {
    let task: StudioPrinterTaskIdentity
    let plate: Int
    let skipped: Set<Int>
    let supportsSkip: Bool
    let supportsProjectFiles: Bool
    let ordinaryFDM: Bool
    /// LOCAL: the report's subtask_name (the task name the starting app chose).
    var subtaskName: String? = nil
    var binding: String { task.fingerprint + "|plate:" + String(plate) }
    /// Keeps uncertainty across a new MQTT session for the same physical job.
    var jobKey: String {
        let values = [task.printerSerialSHA256, task.jobID ?? "", task.taskID ?? "", task.filename, String(plate)]
        return SHA256.hash(data: Data(values.map { "\($0.utf8.count):\($0)" }.joined().utf8)).map { String(format: "%02x", $0) }.joined()
    }
    var issue: StudioSkipObjectsError? {
        guard supportsSkip else { return .unsupportedPrinter }
        guard ordinaryFDM && ["RUNNING", "PAUSE"].contains(task.state) else { return .unsupportedJob }
        return nil
    }

    static func updated(_ previous: Self?, data: Data, task: StudioPrinterTaskIdentity?,
                        receipt: StudioDeviceStore.TransportReceipt) -> Self? {
        guard task != nil else { return nil }
        let root = (try? JSONSerialization.jsonObject(with: data) as? [String: Any])?.mapValues(PrinterJSON.init) ?? [:]
        return updated(previous, root: root, task: task, receipt: receipt)
    }

    /// updated(_:data:task:receipt:) for the envelope the reducer already parsed
    /// (StudioPrinterTelemetryReducer.parse), so the report is parsed once.
    /// LOCAL (PadSlice), printers on the local network (`localNetwork`): deltas omit
    /// unchanged fields, and some printers (P1P/P1S) never report plate_idx, fun or
    /// device.type at all. There `savedPlate` (the plate PadSlice sent or read from the
    /// printer's copy, StudioSkipObjectsSources.plate) stands in for plate_idx, and a
    /// reported s_obj list (the printer tracks skipped objects) for the missing fun
    /// flags. As OpenBu does for every printer.
    static func updated(_ previous: Self?, root: [String: PrinterJSON], task: StudioPrinterTaskIdentity?,
                        receipt: StudioDeviceStore.TransportReceipt, localNetwork: Bool = false, savedPlate: Int? = nil) -> Self? {
        guard let task else { return nil }
        let previous = previous?.task.fingerprint == task.fingerprint ? previous : nil
        guard let report = root["print"]?.object, report["command"]?.text == "push_status" else { return previous }
        let relevant = ["job_id", "task_id", "gcode_file", "gcode_state", "plate_idx", "s_obj", "fun", "print_type", "job_attr", "subtask_name"]
        guard relevant.contains(where: { report[$0] != nil }) || report["device"]?.object?["type"] != nil else {
            return previous
        }
        let fun = report["fun"]?.text
        let tracksSkips = localNetwork && report["s_obj"]?.array != nil
        let noFlags = tracksSkips && fun == nil
        lastNote = "plate=\(report["plate_idx"] != nil) s_obj=\(report["s_obj"]?.array?.count.description ?? "nil") " +
            "skipBit=\(fun.flatMap { StudioFlagBits.hex($0, bit: 49) }.map(String.init) ?? "nil") " +
            "type=\(report["device"]?.object?["type"] != nil) print_type=\(report["print_type"]?.text ?? "nil") same=\(task.receivedAt == receipt.receivedAt)" +
            (localNetwork ? " savedPlate=\(savedPlate.map(String.init) ?? "none") noFlags=\(noFlags)" : "")
        guard task.receivedAt == receipt.receivedAt, task.receivedUptime == receipt.receivedUptime,
              let plate = integer(report["plate_idx"]) ?? (tracksSkips ? savedPlate : nil), (1...36).contains(plate),
              let entries = report["s_obj"]?.array, entries.count <= 64,
              let supportsSkip = fun.flatMap({ StudioFlagBits.hex($0, bit: 49) }) ?? (noFlags ? true : nil),
              let supportsFiles = fun.flatMap({ StudioFlagBits.hex($0, bit: 31) }) ?? (noFlags ? true : nil),
              let deviceType = integer(report["device"]?.object?["type"]) ?? (tracksSkips ? 1 : nil),
              let printType = report["print_type"]?.nonemptyText else { return nil }
        var skipped = Set<Int>()
        for value in entries {
            guard let id = integer(value), (1...0x00ff_ffff).contains(id), skipped.insert(id).inserted else { return nil }
        }
        let jobKind = integer(report["job_attr"]).map { ($0 >> 4) & 0xf }
        let ordinary = deviceType & 1 == 1 && printType != "system" && (jobKind == nil || jobKind! <= 1)
            && !task.filename.contains("auto_cali_for_user") && !task.filename.contains("extrusion_cali")
            // Bambu turns skipping off for every calibration print (GCode.cpp:2584).
            && !StudioFlowDynamicsMode.isCalibrationJob(report["subtask_name"]?.text)
        var result = Self(task: task, plate: plate, skipped: skipped, supportsSkip: supportsSkip,
                          supportsProjectFiles: supportsFiles, ordinaryFDM: ordinary)
        result.subtaskName = report["subtask_name"]?.nonemptyText ?? previous?.subtaskName
        return result
    }

    /// LOCAL: the last report check, shown on the skip screen while it can't load.
    nonisolated(unsafe) static var lastNote = "no report checked"

    fileprivate static func integer(_ value: PrinterJSON?) -> Int? {
        guard case .number(let text, true)? = value else { return nil }
        return Int(text)
    }
}

struct StudioSkipObject: Codable, Equatable, Identifiable, Sendable {
    let id: Int // loaded instance identify_id, not the model/object index
    let name: String
}

struct StudioSkipObjectsCatalog: Equatable, Sendable {
    let plate: Int
    let objects: [StudioSkipObject]
    let sha256: String

    static func read(_ data: Data, plate: Int) throws -> Self {
        guard data.count <= 4 << 20, (1...36).contains(plate), let text = String(data: data, encoding: .utf8),
              !text.localizedCaseInsensitiveContains("<!DOCTYPE"), !text.localizedCaseInsensitiveContains("<!ENTITY") else {
            throw StudioSkipObjectsError.invalidMetadata
        }
        let reader = SliceInfoReader(target: plate), parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false; parser.externalEntityResolvingPolicy = .never; parser.delegate = reader
        guard parser.parse(), !reader.invalid, let result = reader.result else { throw StudioSkipObjectsError.invalidMetadata }
        guard result.enabled else { throw StudioSkipObjectsError.labelsDisabled }
        guard !result.objects.isEmpty else { throw StudioSkipObjectsError.invalidMetadata }
        guard result.objects.count <= 64 else { throw StudioSkipObjectsError.tooManyObjects }
        return Self(plate: plate, objects: result.objects,
                    sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    private final class SliceInfoReader: NSObject, XMLParserDelegate {
        struct Plate { var index: Int?; var enabled = false; var objects: [StudioSkipObject] = []; var keys = Set<String>() }
        let target: Int
        var stack: [String] = [], current: Plate?, result: Plate?, invalid = false
        var plateIndexes = Set<Int>()
        init(target: Int) { self.target = target }
        func parser(_ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?, attributes a: [String: String]) {
            stack.append(elementName)
            guard stack.count <= 32 else { invalid = true; parser.abortParsing(); return }
            if elementName == "plate" {
                guard current == nil else { invalid = true; parser.abortParsing(); return }
                current = Plate()
            } else if elementName == "metadata", stack.dropLast().last == "plate", current != nil,
                      let key = a["key"], ["index", "label_object_enabled"].contains(key) {
                guard current!.keys.insert(key).inserted, let value = a["value"] else { invalid = true; return }
                if key == "index" {
                    guard let index = Int(value), String(index) == value, (1...36).contains(index) else { invalid = true; return }
                    current!.index = index
                } else {
                    guard ["true", "false"].contains(value) else { invalid = true; return }
                    current!.enabled = value == "true"
                }
            } else if elementName == "object", stack.dropLast().last == "plate", current != nil {
                guard current!.objects.count < 512, let raw = a["identify_id"], let id = Int(raw), String(id) == raw,
                      (1...0x00ff_ffff).contains(id), let name = a["name"], !name.isEmpty, name.utf8.count <= 512,
                      !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                      !current!.objects.contains(where: { $0.id == id }) else { invalid = true; return }
                current!.objects.append(StudioSkipObject(id: id, name: name))
            }
        }
        func parser(_ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?) {
            if elementName == "plate" {
                if let current, let index = current.index, plateIndexes.insert(index).inserted {
                    if index == target { result = current }
                } else { invalid = true }
                current = nil
            }
            if stack.last == elementName { stack.removeLast() } else { invalid = true }
        }
    }
}

/// Read-only messages delivered INSIDE an already authenticated Bambu file tunnel.
/// This is not a TCP/FTPS codec: Bambu's private tunnel owns authentication/framing.
/// There is deliberately no guessed live socket implementation.
enum StudioCurrentProjectCodec {
    static let controlType = 0x3001
    static let maximumSampleBytes = (4 << 20) + (64 << 10)
    static func request(sequence: Int) throws -> Data {
        guard (1...Int(UInt32.max)).contains(sequence) else { throw StudioSkipObjectsError.malformedTransfer }
        let param = try JSONSerialization.data(withJSONObject: ["sequence_id": sequence, "version": 1,
            "peer_host": "studio", "command": "get_project_file", "file_rel_path": "Metadata/slice_info.config"], options: [.sortedKeys])
        var request = try JSONSerialization.data(withJSONObject: ["cmdtype": 4, "sequence": sequence,
            "req": ["path": "mem:/16", "offset": 0, "mem_dl_param_size": param.count]], options: [.sortedKeys])
        request.append(Data("\n\n".utf8)); request.append(param); return request
    }
    final class Download {
        let sequence: Int
        private var bytes = Data(), declaredSize: Int?, total: Int?, samples = 0
        private(set) var complete = false
        init(sequence: Int) { self.sequence = sequence }
        func consume(_ sample: Data) throws {
            guard !complete, sample.count <= maximumSampleBytes, samples < 4096,
                  let separator = sample.range(of: Data("\n\n".utf8)), separator.lowerBound <= 64 << 10,
                  let raw = try? JSONSerialization.jsonObject(with: sample[..<separator.lowerBound]) as? [String: Any] else {
                throw StudioSkipObjectsError.malformedTransfer
            }
            samples += 1
            let root = raw.mapValues(PrinterJSON.init), payload = Data(sample[separator.upperBound...])
            guard StudioSkipObjectsContext.integer(root["sequence"]) == sequence,
                  let result = StudioSkipObjectsContext.integer(root["result"]), [0, 1].contains(result),
                  let reply = root["reply"]?.object else { throw StudioSkipObjectsError.malformedTransfer }
            if let size = StudioSkipObjectsContext.integer(reply["mem_dl_param_size"]) {
                guard declaredSize == nil, bytes.isEmpty, size > 0, size == payload.count,
                      let info = try? JSONSerialization.jsonObject(with: payload) as? [String: Any] else { throw StudioSkipObjectsError.malformedTransfer }
                let value = info.mapValues(PrinterJSON.init)
                guard StudioSkipObjectsContext.integer(value["result"]) == 0,
                      let declared = StudioSkipObjectsContext.integer(value["size"]), (1...(4 << 20)).contains(declared) else {
                    throw StudioSkipObjectsError.malformedTransfer
                }
                declaredSize = declared; return
            }
            guard let declaredSize, let offset = StudioSkipObjectsContext.integer(reply["offset"]), offset == bytes.count,
                  let size = StudioSkipObjectsContext.integer(reply["size"]), size > 0, size == payload.count,
                  let reportedTotal = StudioSkipObjectsContext.integer(reply["total"]), reportedTotal == declaredSize,
                  total == nil || total == reportedTotal, size <= declaredSize - bytes.count else { throw StudioSkipObjectsError.malformedTransfer }
            total = reportedTotal; bytes.append(payload)
            if bytes.count == declaredSize {
                guard result == 0, let expected = reply["file_md5"]?.text, expected.count == 32,
                      expected.lowercased() == Insecure.MD5.hash(data: bytes).map({ String(format: "%02x", $0) }).joined() else {
                    throw StudioSkipObjectsError.checksum
                }
                complete = true
            } else if result != 1 { throw StudioSkipObjectsError.malformedTransfer }
        }
        func finish() throws -> Data {
            guard complete else { throw StudioSkipObjectsError.malformedTransfer }; return bytes
        }
    }
}

/// Production adapters must bind the authenticated file channel to this exact
/// task/session, honor timeout/cancellation and never reconnect/replay a request.
@MainActor protocol StudioCurrentProjectTransport: AnyObject {
    var taskBinding: String { get }
    func read(_ request: Data, controlType: Int, timeout: TimeInterval, maximumSampleBytes: Int,
              sample: @escaping @MainActor (Data) throws -> Void) async throws
    func cancel()
}

struct StudioSkipObjectsReview: Codable, Equatable, Sendable {
    let binding: String
    let jobKey: String
    let catalogSHA256: String
    let objects: [StudioSkipObject]
    var ids: [Int] { objects.map(\.id) }
    var confirmation: String { "Skip " + objects.map { "\($0.name) (\($0.id))" }.joined(separator: ", ") + "? This cannot be undone." }
}

enum StudioSkipObjectsCommand {
    static func fields(_ ids: [Int]) throws -> [String: Any] {
        guard !ids.isEmpty, ids.count < 64, Set(ids).count == ids.count, ids.allSatisfy({ (1...0x00ff_ffff).contains($0) }) else {
            throw StudioSkipObjectsError.unknownObject
        }
        return ["command": "skip_objects", "obj_list": ids.sorted()]
    }
}

@MainActor final class StudioSkipObjectsStore: ObservableObject {
    typealias Factory = @MainActor (StudioSkipObjectsContext) throws -> any StudioCurrentProjectTransport
    @Published private(set) var catalog: StudioSkipObjectsCatalog?
    @Published private(set) var context: StudioSkipObjectsContext?
    @Published var selection: Set<Int> = []
    @Published private(set) var loading = false
    @Published private(set) var sending = false
    @Published private(set) var message: String?
    private var generation = UUID()
    private var requestSequence = 0
    private var transport: (any StudioCurrentProjectTransport)?
    private var unresolved: [String: StudioSkipObjectsReview] = [:]
    private var consumed = Set<String>()
    private let historyURL: URL?
    private var historyFailed = false
    private struct History: Codable {
        let schema: Int
        let unresolved: [String: StudioSkipObjectsReview]
        let consumed: Set<String>
    }

    /// nil is an explicit in-memory test store. The normal app supplies an
    /// Application Support path; no fixture loads the production ledger.
    init(historyURL: URL? = nil) {
        self.historyURL = historyURL
        guard let historyURL else { return }
        do {
            let history = try JSONDecoder().decode(History.self, from: Data(contentsOf: historyURL))
            guard history.schema == 1, history.unresolved.allSatisfy({ key, review in
                key == review.jobKey && StudioControllerReviewValidation.digest(key) &&
                StudioControllerReviewValidation.digest(review.catalogSHA256) &&
                !review.ids.isEmpty && review.ids.count < 64 && Set(review.ids).count == review.ids.count &&
                review.ids.allSatisfy({ (1...0x00ff_ffff).contains($0) })
            }) else { throw StudioSkipObjectsError.historyUnavailable }
            unresolved = history.unresolved; consumed = history.consumed
        } catch let error as NSError where error.domain == NSCocoaErrorDomain && error.code == NSFileReadNoSuchFileError {
        } catch { historyFailed = true; message = StudioSkipObjectsError.historyUnavailable.localizedDescription }
    }

    private func persist() throws {
        guard !historyFailed else { throw StudioSkipObjectsError.historyUnavailable }
        guard let historyURL else { return }
        do {
            try FileManager.default.createDirectory(at: historyURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(History(schema: 1, unresolved: unresolved, consumed: consumed))
                .write(to: historyURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch {
            historyFailed = true; throw StudioSkipObjectsError.historyUnavailable
        }
    }

    func close() {
        generation = UUID(); transport?.cancel(); transport = nil
        // Every printer reconnect closes this store: write only real changes,
        // since an equal write still re-renders every observer.
        if loading { loading = false }
        if catalog != nil { catalog = nil }
        if context != nil { context = nil }
        if !selection.isEmpty { selection = [] }
    }
    func load(current: @escaping @MainActor () -> StudioSkipObjectsContext?, factory: Factory?) async {
        guard !loading && !sending else { return }
        close(); message = nil
        guard !historyFailed else { message = StudioSkipObjectsError.historyUnavailable.localizedDescription; return }
        guard let before = current() else { message = StudioSkipObjectsError.currentJobUnavailable.localizedDescription; return }
        guard before.issue == nil else { message = before.issue?.localizedDescription; return }
        guard before.supportsProjectFiles else { message = StudioSkipObjectsError.unsupportedPrinter.localizedDescription; return }
        guard let factory else { message = StudioSkipObjectsError.unavailableTransport.localizedDescription; return }
        loading = true; let ticket = generation
        defer { if ticket == generation { loading = false; transport?.cancel(); transport = nil } }
        do {
            let reader = try factory(before)
            guard reader.taskBinding == before.binding else { reader.cancel(); throw StudioSkipObjectsError.jobChanged }
            transport = reader
            guard requestSequence < Int(UInt32.max) else { throw StudioSkipObjectsError.malformedTransfer }
            requestSequence += 1
            let download = StudioCurrentProjectCodec.Download(sequence: requestSequence)
            try await reader.read(StudioCurrentProjectCodec.request(sequence: requestSequence), controlType: StudioCurrentProjectCodec.controlType,
                                  timeout: 12, maximumSampleBytes: StudioCurrentProjectCodec.maximumSampleBytes) { sample in
                try Task.checkCancellation()
                guard ticket == self.generation else { throw StudioSkipObjectsError.jobChanged }
                try download.consume(sample)
            }
            try Task.checkCancellation()
            guard ticket == generation, let after = current(), after.binding == before.binding, after.issue == nil else {
                throw StudioSkipObjectsError.jobChanged
            }
            let parsed = try StudioSkipObjectsCatalog.read(download.finish(), plate: after.plate)
            guard after.skipped.isSubset(of: Set(parsed.objects.map(\.id))) else { throw StudioSkipObjectsError.invalidMetadata }
            context = after; catalog = parsed; reconcile(after)
        } catch { if ticket == generation { message = error.localizedDescription } }
    }
    /// LOCAL (PadSlice): the object list from the slice_info.config of the
    /// file this app sent for the current job (StudioSkipObjectsSources).
    /// The printer's own report still has to name the job, plate and skip
    /// support, and its already-skipped IDs must all belong to this list.
    func loadLocal(current: StudioSkipObjectsContext?, sliceInfo: (StudioSkipObjectsContext) -> Data?) {
        guard !loading && !sending else { return }
        close(); message = nil
        guard !historyFailed else { message = StudioSkipObjectsError.historyUnavailable.localizedDescription; return }
        guard let current else { message = StudioSkipObjectsError.currentJobUnavailable.localizedDescription; return }
        if let issue = current.issue { message = issue.localizedDescription; return }
        guard let data = sliceInfo(current) else { message = StudioSkipObjectsError.metadataUnavailable.localizedDescription; return }
        do {
            let parsed = try StudioSkipObjectsCatalog.read(data, plate: current.plate)
            guard current.skipped.isSubset(of: Set(parsed.objects.map(\.id))) else { throw StudioSkipObjectsError.invalidMetadata }
            context = current; catalog = parsed; reconcile(current)
        } catch { message = error.localizedDescription }
    }
    func reconcile(_ current: StudioSkipObjectsContext) {
        if let pending = unresolved[current.jobKey], Set(pending.ids).isSubset(of: current.skipped) {
            unresolved.removeValue(forKey: current.jobKey); message = "The printer reports the selected objects skipped."
            do { try persist() } catch { message = error.localizedDescription }
        }
    }
    func review(current: StudioSkipObjectsContext?) throws -> StudioSkipObjectsReview {
        guard !historyFailed else { throw StudioSkipObjectsError.historyUnavailable }
        guard !loading && !sending, let current, let context, current.binding == context.binding,
              let catalog, catalog.plate == current.plate else { throw StudioSkipObjectsError.jobChanged }
        if let issue = current.issue { throw issue }
        if let pending = unresolved[current.jobKey], !Set(pending.ids).isSubset(of: current.skipped) {
            throw StudioSkipObjectsError.unresolved
        }
        guard !selection.isEmpty else { throw StudioSkipObjectsError.noSelection }
        let ids = Set(catalog.objects.map(\.id))
        guard current.skipped.isSubset(of: ids), selection.isSubset(of: ids) else { throw StudioSkipObjectsError.unknownObject }
        guard selection.isDisjoint(with: current.skipped) else { throw StudioSkipObjectsError.alreadySkipped }
        guard selection.union(current.skipped) != ids else { throw StudioSkipObjectsError.wouldStopPrint }
        return StudioSkipObjectsReview(binding: current.binding, jobKey: current.jobKey, catalogSHA256: catalog.sha256,
                                       objects: catalog.objects.filter { selection.contains($0.id) }.sorted { $0.id < $1.id })
    }
    /// LOCAL (PadSlice): lets a pre-chosen skip that the printer hasn't confirmed be sent
    /// one more time (StudioDeviceStore.firePreSkipIfReady, at layer 2). Only that caller.
    func releaseForRetry(jobKey: String) {
        unresolved.removeValue(forKey: jobKey)
        consumed = consumed.filter { !$0.hasPrefix(jobKey + "|") }
        try? persist()
    }

    func send(_ reviewed: StudioSkipObjectsReview, current: @escaping @MainActor () -> StudioSkipObjectsContext?,
              publish: @escaping @MainActor ([String: Any]) async throws -> Void) async {
        do {
            let fresh = try review(current: current())
            guard fresh == reviewed else { throw StudioSkipObjectsError.jobChanged }
            let key = reviewed.jobKey + "|" + reviewed.ids.map(String.init).joined(separator: ",")
            guard !consumed.contains(key) else { throw StudioSkipObjectsError.unresolved }
            let fields = try StudioSkipObjectsCommand.fields(reviewed.ids)
            consumed.insert(key); unresolved[reviewed.jobKey] = reviewed
            try persist() // Durable fence before the single command can leave.
            sending = true
            defer { sending = false }
            // No suspension occurs between fresh validation and handing off this single command.
            do {
                try await publish(fields)
                if context?.binding == reviewed.binding {
                    message = "Skip request sent. Waiting for the printer to report the objects skipped."
                }
            } catch {
                if context?.binding == reviewed.binding {
                    message = "Skip request is unconfirmed. Refresh status; it will not be sent again automatically."
                }
            }
            selection = []
            if let now = current(), now.jobKey == reviewed.jobKey { reconcile(now) }
        } catch { message = error.localizedDescription }
    }
}

/// LOCAL (PadSlice): the object lists (Metadata/slice_info.config) of prints
/// this app started, keyed by printer and the file name the printer reports
/// in gcode_file. Bambu's own app reads them from the printer through a
/// private file tunnel this app doesn't have. Only the newest few are kept.
enum StudioSkipObjectsSources {
    static let keep = 40
    nonisolated(unsafe) static var directoryOverride: URL?
    static var directory: URL {
        directoryOverride ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StudioSkipObjects/sources", isDirectory: true)
    }

    /// The bare file name: gcode_file can carry a folder or a URL prefix.
    static func fileName(_ reported: String) -> String {
        let trimmed = reported.trimmingCharacters(in: .whitespacesAndNewlines)
        return String(trimmed.split(separator: "/", omittingEmptySubsequences: true).last ?? Substring(trimmed))
    }
    private static func key(serialSHA256: String, fileName name: String) -> String {
        let value = serialSHA256.lowercased() + "|" + fileName(name)
        return SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }
    static func serialSHA256(_ serial: String) -> String {
        SHA256.hash(data: Data(serial.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// Saves the object list of a sliced 3MF about to print on this printer
    /// under the name it has on the printer. A file without one is ignored.
    @discardableResult
    static func record(archive: URL, printerSerial: String, printerFileName: String, taskName: String? = nil,
                       plate: Int? = nil) -> Bool {
        guard !printerSerial.isEmpty, !fileName(printerFileName).isEmpty,
              let zip = try? StudioStorageZip(url: archive),
              let xml = try? zip.data("Metadata/slice_info.config", limit: 4 << 20), !xml.isEmpty else { return false }
        return record(sliceInfo: xml, serialSHA256: serialSHA256(printerSerial), printerFileName: printerFileName, taskName: taskName,
                      plate: plate, image: plate.flatMap { plateImage(zip, plate: $0) })
    }

    /// The plate's top-down picture (Bambu writes top_N.png; plate_N.png is the angled render).
    static func plateImage(_ zip: StudioStorageZip, plate: Int) -> Data? {
        for name in ["Metadata/top_\(plate).png", "Metadata/plate_\(plate).png"] {
            if let data = try? zip.data(name, limit: 8 << 20), !data.isEmpty { return data }
        }
        return nil
    }

    /// The saved plate picture for the current print, if any.
    static func image(serialSHA256: String, reportedFile: String, taskName: String? = nil) -> Data? {
        func read(_ name: String) -> Data? {
            try? Data(contentsOf: directory.appendingPathComponent(key(serialSHA256: serialSHA256, fileName: name) + ".png"))
        }
        if let value = read(reportedFile) { return value }
        guard let taskName, !taskName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return read(taskKey(taskName))
    }

    /// The plate PadSlice sent, saved beside the object list. P1-series printers
    /// on the local network don't report plate_idx; this stands in for it.
    static func plate(serialSHA256: String, reportedFile: String, taskName: String? = nil) -> Int? {
        func read(_ name: String) -> Int? {
            (try? String(contentsOf: directory.appendingPathComponent(key(serialSHA256: serialSHA256, fileName: name) + ".plate"), encoding: .utf8))
                .flatMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }.flatMap { (1...36).contains($0) ? $0 : nil }
        }
        if let value = read(reportedFile) { return value }
        guard let taskName, !taskName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return read(taskKey(taskName))
    }

    /// Printers running a 3MF report gcode_file as the plate inside it
    /// ("plate_1.gcode"), so the task name (subtask_name) is the second key.
    private static func taskKey(_ name: String) -> String { "task:" + name.trimmingCharacters(in: .whitespacesAndNewlines) }

    @discardableResult
    static func record(sliceInfo: Data, serialSHA256: String, printerFileName: String, taskName: String? = nil,
                       plate: Int? = nil, image: Data? = nil) -> Bool {
        var files = [directory.appendingPathComponent(key(serialSHA256: serialSHA256, fileName: printerFileName) + ".xml")]
        if let taskName, !taskName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            files.append(directory.appendingPathComponent(key(serialSHA256: serialSHA256, fileName: taskKey(taskName)) + ".xml"))
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            for file in files { try sliceInfo.write(to: file, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
            for file in files {
                let plateFile = file.deletingPathExtension().appendingPathExtension("plate")
                if let plate, (1...36).contains(plate) {
                    try Data(String(plate).utf8).write(to: plateFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
                } else { try? FileManager.default.removeItem(at: plateFile) }
                let imageFile = file.deletingPathExtension().appendingPathExtension("png")
                if let image { try image.write(to: imageFile, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication]) }
                else { try? FileManager.default.removeItem(at: imageFile) }
            }
            prune()
            StudioDiag.log("skipObjects.record", "saved list for \(fileName(printerFileName)) bytes=\(sliceInfo.count) plate=\(plate.map(String.init) ?? "nil")")
            return true
        } catch {
            StudioDiag.log("skipObjects.record", "FAILED for \(fileName(printerFileName)): \(error.localizedDescription)")
            return false
        }
    }

    static func sliceInfo(serialSHA256: String, reportedFile: String, taskName: String? = nil) -> Data? {
        func read(_ name: String) -> Data? {
            try? Data(contentsOf: directory.appendingPathComponent(key(serialSHA256: serialSHA256, fileName: name) + ".xml"))
        }
        var data = read(reportedFile)
        if data == nil, let taskName, !taskName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { data = read(taskKey(taskName)) }
        StudioDiag.log("skipObjects.lookup", "\(fileName(reportedFile)) task=\(taskName ?? "nil") found=\(data != nil)")
        return data
    }

    private static func prune() {
        let manager = FileManager.default
        guard let files = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.contentModificationDateKey]),
              files.count > keep * 3 else { return }
        let dated = files.map { ($0, (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast) }
        for (url, _) in dated.sorted(by: { $0.1 > $1.1 }).dropFirst(keep * 3) { try? manager.removeItem(at: url) }
    }
}
