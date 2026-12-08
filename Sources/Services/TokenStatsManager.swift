import Foundation
import SQLite3

class TokenStatsManager {
    static let shared = TokenStatsManager()
    
    private let homeDir = FileManager.default.homeDirectoryForCurrentUser
    private var brainDir: URL {
        homeDir.appendingPathComponent(".gemini/antigravity-cli/brain")
    }
    private var convDir: URL {
        homeDir.appendingPathComponent(".gemini/antigravity-cli/conversations")
    }
    
    private let lock = NSLock()
    
    // Level 1: Global in-memory cache of all combined records
    private var memoryCacheRecords: [TokenRecord] = []
    private var lastScanTime: Date? = nil
    
    // Level 2: Per-session incremental cache (mtime + fileSize -> records)
    private var sessionCache: [String: CachedSessionRecords] = [:]
    
    private struct SessionMetadata {
        let modelMap: [Int: String]
        let stepDurations: [Int: Double]
    }
    
    private let isoDateFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()
    
    private let isoDateFractionFormatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    
    var currentRecords: [TokenRecord] {
        lock.lock()
        defer { lock.unlock() }
        return memoryCacheRecords
    }
    
    func parseDate(_ str: String?) -> Date? {
        guard let s = str, !s.isEmpty else { return nil }
        return isoDateFormatter.date(from: s) ?? isoDateFractionFormatter.date(from: s)
    }
    
    func scanAllRecords(forceRefresh: Bool = false) -> [TokenRecord] {
        lock.lock()
        defer { lock.unlock() }
        
        // Level 1: Memory cache short-circuit for rapid UI queries
        if !forceRefresh, !memoryCacheRecords.isEmpty, let last = lastScanTime, Date().timeIntervalSince(last) < 15.0 {
            return memoryCacheRecords
        }
        
        var records: [TokenRecord] = []
        let fileManager = FileManager.default
        guard let dbFiles = try? fileManager.contentsOfDirectory(at: convDir, includingPropertiesForKeys: nil) else {
            return memoryCacheRecords
        }
        
        for dbURL in dbFiles where dbURL.pathExtension == "db" {
            let convId = dbURL.deletingPathExtension().lastPathComponent
            let transcriptURL = brainDir.appendingPathComponent(convId).appendingPathComponent(".system_generated/logs/transcript.jsonl")
            
            // Check file attributes for incremental cache
            guard let attrs = try? fileManager.attributesOfItem(atPath: transcriptURL.path),
                  let mtime = attrs[.modificationDate] as? Date,
                  let size = (attrs[.size] as? NSNumber)?.int64Value else {
                continue
            }
            
            // Level 2 cache hit: file has not been modified since last parse
            if let cached = sessionCache[convId], cached.modificationDate == mtime && cached.fileSize == size {
                records.append(contentsOf: cached.records)
                continue
            }
            
            // Level 2 cache miss: parse transcript.jsonl
            guard let fileHandle = try? FileHandle(forReadingFrom: transcriptURL) else { continue }
            defer { try? fileHandle.close() }
            
            let data = fileHandle.readDataToEndOfFile()
            guard let content = String(data: data, encoding: .utf8) else { continue }
            
            let meta = getSessionMetadata(for: convId, dbURL: dbURL)
            let modelMap = meta.modelMap
            let sortedModelEntries = modelMap.sorted { $0.key < $1.key }
            let stepDurations = meta.stepDurations
            var sessionRecords: [TokenRecord] = []
            var genIdx = 0
            
            content.enumerateLines { [weak self] line, _ in
                guard line.contains("\"PLANNER_RESPONSE\"") else { return }
                guard let lineData = line.data(using: .utf8),
                      let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
                      (json["type"] as? String) == "PLANNER_RESPONSE" else { return }
                
                let input = (json["input_tokens"] as? NSNumber)?.int64Value
                let cache = (json["cache_read_tokens"] as? NSNumber)?.int64Value ?? 0
                let output = (json["output_tokens"] as? NSNumber)?.int64Value ?? 0
                let createdAtStr = json["created_at"] as? String
                let date = self?.parseDate(createdAtStr)
                let stepIndex = (json["step_index"] as? NSNumber)?.intValue
                let duration = stepIndex.flatMap { stepDurations[$0] } ?? 0.0
                
                if let input = input {
                    let transcriptModel = (json["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let modelName: String
                    if let tm = transcriptModel, !tm.isEmpty {
                        modelName = TokenStatsManager.formatModelSlug(tm)
                    } else if let exact = modelMap[genIdx] {
                        modelName = exact
                    } else if let nearest = sortedModelEntries.last(where: { $0.key <= genIdx })?.value ?? sortedModelEntries.first?.value {
                        modelName = nearest
                    } else {
                        modelName = "Unknown Model"
                    }
                    sessionRecords.append(TokenRecord(
                        modelName: modelName,
                        inputTokens: input,
                        cacheReadTokens: cache,
                        outputTokens: output,
                        timestamp: date,
                        durationSeconds: duration
                    ))
                }
                genIdx += 1
            }
            
            // Store in per-session incremental cache
            sessionCache[convId] = CachedSessionRecords(modificationDate: mtime, fileSize: size, records: sessionRecords)
            records.append(contentsOf: sessionRecords)
        }
        
        self.memoryCacheRecords = records
        self.lastScanTime = Date()
        return records
    }
    
    private func getSessionMetadata(for convId: String, dbURL: URL) -> SessionMetadata {
        return loadSessionMetadata(from: dbURL)
    }
    
    private func loadSessionMetadata(from dbURL: URL) -> SessionMetadata {
        var modelMap: [Int: String] = [:]
        var stepDurations: [Int: Double] = [:]
        
        var db: OpaquePointer?
        let uri = "file:\(dbURL.path)?mode=ro&immutable=1"
        let openRes = sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil)
        let isOpened = (openRes == SQLITE_OK) || (sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK)
        
        if isOpened {
            // 1. Model Mapping
            var stmtModel: OpaquePointer?
            let queryModel = "SELECT idx, data FROM gen_metadata ORDER BY idx"
            if sqlite3_prepare_v2(db, queryModel, -1, &stmtModel, nil) == SQLITE_OK {
                while sqlite3_step(stmtModel) == SQLITE_ROW {
                    let idx = Int(sqlite3_column_int(stmtModel, 0))
                    if let blobPtr = sqlite3_column_blob(stmtModel, 1) {
                        let bytes = Int(sqlite3_column_bytes(stmtModel, 1))
                        let d = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: blobPtr), count: bytes, deallocator: .none)
                        if let name = TokenStatsManager.extractModelName(from: d) {
                            modelMap[idx] = name
                        }
                    }
                }
                sqlite3_finalize(stmtModel)
            }
            
            // 2. Step Durations
            var stmtSteps: OpaquePointer?
            let querySteps = "SELECT idx, metadata FROM steps WHERE step_type = 15 ORDER BY idx"
            if sqlite3_prepare_v2(db, querySteps, -1, &stmtSteps, nil) == SQLITE_OK {
                while sqlite3_step(stmtSteps) == SQLITE_ROW {
                    let idx = Int(sqlite3_column_int(stmtSteps, 0))
                    if let blobPtr = sqlite3_column_blob(stmtSteps, 1) {
                        let bytes = Int(sqlite3_column_bytes(stmtSteps, 1))
                        let d = Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: blobPtr), count: bytes, deallocator: .none)
                        let dur = TokenStatsManager.parseStepDuration(from: d)
                        if dur > 0 {
                            stepDurations[idx] = dur
                        }
                    }
                }
                sqlite3_finalize(stmtSteps)
            }
            
            sqlite3_close(db)
        }
        return SessionMetadata(modelMap: modelMap, stepDurations: stepDurations)
    }
    
    private static func decodeVarint(_ bytes: [UInt8], from index: inout Int) -> UInt64 {
        var val: UInt64 = 0
        var shift: UInt64 = 0
        while index < bytes.count {
            let b = bytes[index]
            index += 1
            if shift < 64 {
                val |= UInt64(b & 0x7F) << shift
            }
            shift += 7
            if (b & 0x80) == 0 { break }
        }
        return val
    }
    
    private static func decodeTimestamp(_ bytes: [UInt8]) -> Double? {
        var idx = 0
        var seconds: Double? = nil
        var nanos: Double = 0.0
        while idx < bytes.count {
            let tagByte = bytes[idx]
            idx += 1
            let fieldNum = tagByte >> 3
            let val = decodeVarint(bytes, from: &idx)
            if fieldNum == 1 {
                seconds = Double(val)
            } else if fieldNum == 2 {
                nanos = Double(val)
            }
        }
        if let s = seconds {
            return s + (nanos / 1_000_000_000.0)
        }
        return nil
    }
    
    private static func parseStepDuration(from data: Data) -> Double {
        let bytes = [UInt8](data)
        var idx = 0
        var tCreate: Double? = nil
        var tFinish: Double? = nil
        
        while idx < bytes.count {
            let key = decodeVarint(bytes, from: &idx)
            let fieldNum = key >> 3
            let wireType = key & 7
            if wireType == 0 {
                _ = decodeVarint(bytes, from: &idx)
            } else if wireType == 2 {
                let length = Int(decodeVarint(bytes, from: &idx))
                let end = min(idx + length, bytes.count)
                let sub = Array(bytes[idx..<end])
                idx = end
                if fieldNum == 1 {
                    tCreate = decodeTimestamp(sub)
                } else if fieldNum == 7 {
                    tFinish = decodeTimestamp(sub)
                }
            } else {
                break
            }
        }
        
        if let tc = tCreate, let tf = tFinish, tf >= tc {
            return tf - tc
        }
        return 0.0
    }
    
    /// Converts a raw model slug (e.g. "gemini-4-neon-high") into a human-readable display name.
    static func formatModelSlug(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "Unknown Model" }
        if trimmed.contains(" ") { return trimmed }

        var tokens = trimmed.split(separator: "-", omittingEmptySubsequences: true).map(String.init)
        guard !tokens.isEmpty else { return trimmed }

        let tierTokens: Set<String> = ["high", "medium", "low", "thinking", "minimal", "fast", "tiered", "preview"]
        var suffix: String? = nil
        if tokens.count > 1 {
            let lastLower = tokens[tokens.count - 1].lowercased()
            if tierTokens.contains(lastLower) {
                tokens.removeLast()
                suffix = lastLower.prefix(1).uppercased() + lastLower.dropFirst()
            }
        }

        // Merge adjacent pure-digit version segments (e.g. ["4", "6"] -> ["4.6"])
        var mergedTokens: [String] = []
        var prevWasDigits = false
        for tok in tokens {
            let isDigits = tok.allSatisfy { $0.isASCII && $0.isNumber }
            if isDigits && prevWasDigits && !mergedTokens.isEmpty {
                mergedTokens[mergedTokens.count - 1] += ".\(tok)"
            } else {
                mergedTokens.append(tok)
            }
            prevWasDigits = isDigits
        }

        var formattedTokens: [String] = []
        let acronyms: Set<String> = ["ai", "llm", "api"]
        for tok in mergedTokens {
            let lower = tok.lowercased()
            if lower == "gpt" {
                formattedTokens.append("GPT")
            } else if lower == "oss" {
                if formattedTokens.last == "GPT" {
                    formattedTokens[formattedTokens.count - 1] = "GPT-OSS"
                } else {
                    formattedTokens.append("OSS")
                }
            } else if acronyms.contains(lower) {
                formattedTokens.append(lower.uppercased())
            } else if tok.count >= 2,
                      tok.dropLast().allSatisfy({ $0.isASCII && $0.isNumber }),
                      let lastChar = lower.last,
                      lastChar == "b" || lastChar == "m" || lastChar == "k" {
                formattedTokens.append(String(tok.dropLast()) + String(lastChar).uppercased())
            } else {
                formattedTokens.append(tok.prefix(1).uppercased() + tok.dropFirst())
            }
        }

        let baseName = formattedTokens.joined(separator: " ")
        if let suffix = suffix {
            return "\(baseName) (\(suffix))"
        }
        return baseName
    }

    /// Extracts the display model name from a `gen_metadata` protobuf blob (field 1.21, falling back to formatted 1.19).
    static func extractModelName(from data: Data) -> String? {
        let bytes = [UInt8](data)
        var idx = 0
        var fallbackSlug: String? = nil

        while idx < bytes.count {
            let key = decodeVarint(bytes, from: &idx)
            let fieldNum = key >> 3
            let wireType = key & 7
            guard fieldNum > 0 else { break }

            switch wireType {
            case 0:
                _ = decodeVarint(bytes, from: &idx)
            case 1:
                guard idx + 8 <= bytes.count else { return fallbackSlug.map(formatModelSlug) }
                idx += 8
            case 2:
                let length64 = decodeVarint(bytes, from: &idx)
                guard length64 <= UInt64(bytes.count - idx) else { return fallbackSlug.map(formatModelSlug) }
                let length = Int(length64)
                let end = idx + length
                if fieldNum == 1 {
                    let inner = Array(bytes[idx..<end])
                    var innerIdx = 0
                    while innerIdx < inner.count {
                        let innerKey = decodeVarint(inner, from: &innerIdx)
                        let innerFieldNum = innerKey >> 3
                        let innerWireType = innerKey & 7
                        guard innerFieldNum > 0 else { break }

                        switch innerWireType {
                        case 0:
                            _ = decodeVarint(inner, from: &innerIdx)
                        case 1:
                            guard innerIdx + 8 <= inner.count else { innerIdx = inner.count; break }
                            innerIdx += 8
                        case 2:
                            let innerLen64 = decodeVarint(inner, from: &innerIdx)
                            guard innerLen64 <= UInt64(inner.count - innerIdx) else { innerIdx = inner.count; break }
                            let innerLen = Int(innerLen64)
                            let innerEnd = innerIdx + innerLen
                            if innerFieldNum == 21,
                               let str = String(bytes: inner[innerIdx..<innerEnd], encoding: .utf8)?
                                   .trimmingCharacters(in: .whitespacesAndNewlines),
                               !str.isEmpty {
                                return str
                            } else if innerFieldNum == 19,
                                      fallbackSlug == nil,
                                      let slug = String(bytes: inner[innerIdx..<innerEnd], encoding: .utf8)?
                                          .trimmingCharacters(in: .whitespacesAndNewlines),
                                      !slug.isEmpty {
                                fallbackSlug = slug
                            }
                            innerIdx = innerEnd
                        case 5:
                            guard innerIdx + 4 <= inner.count else { innerIdx = inner.count; break }
                            innerIdx += 4
                        default:
                            innerIdx = inner.count
                        }
                    }
                }
                idx = end
            case 5:
                guard idx + 4 <= bytes.count else { return fallbackSlug.map(formatModelSlug) }
                idx += 4
            default:
                return fallbackSlug.map(formatModelSlug)
            }
        }

        return fallbackSlug.map(formatModelSlug)
    }
}
