import Foundation

protocol TokenUsageSource: Sendable {
    func usageReport() throws -> TokenUsageReport
}

protocol TokenUsageReportStoring: Sendable {
    func load() throws -> TokenUsageReport?
    func save(_ report: TokenUsageReport) throws
}

protocol TokenUsageSessionIndexStoring: Sendable {
    func load() throws -> TokenUsageSessionIndex?
    func save(_ index: TokenUsageSessionIndex) throws
}

final class CodexTokenUsageSource: TokenUsageSource, @unchecked Sendable {
    private static let relevantLogMarkers = [
        "\"session_meta\"",
        "\"turn_context\"",
        "\"token_count\"",
        "\"thread_settings_applied\"",
        "\"inter_agent_communication_metadata\""
    ].map { Data($0.utf8) }

    private let sessionsRootURL: URL
    private let fileManager: FileManager
    private let pinnedCatalog: TokenPricingCatalog?
    private var pricingCatalog: TokenPricingCatalog { pinnedCatalog ?? .standard }
    private let indexStore: TokenUsageSessionIndexStoring?
    private let memo = UnchangedScanMemo()

    init(
        sessionsRootURL: URL = URL(fileURLWithPath: NSString(string: "~/.codex/sessions").expandingTildeInPath),
        fileManager: FileManager = .default,
        pricingCatalog: TokenPricingCatalog? = nil,
        indexStore: TokenUsageSessionIndexStoring? = nil
    ) {
        self.sessionsRootURL = sessionsRootURL
        self.fileManager = fileManager
        pinnedCatalog = pricingCatalog
        self.indexStore = indexStore
    }

    func usageReport() throws -> TokenUsageReport {
        let catalog = pricingCatalog
        let now = Date()
        let weekCutoff = now.addingTimeInterval(-7 * 24 * 60 * 60)
        let last30DaysCutoff = now.addingTimeInterval(-30 * 24 * 60 * 60)
        let (files, skippedCompressed) = sessionLogFiles()
        if let reused = memo.report(for: files, catalog: catalog, now: now) { return reused }
        var index = (try? indexStore?.load()) ?? TokenUsageSessionIndex()
        let currentPaths = Set(files.map(\.path))
        var indexChanged = Set(index.sessions.keys) != currentPaths
        index.sessions = index.sessions.filter { currentPaths.contains($0.key) }
        var report = TokenUsageReport.empty
        var weeklyTotalsByModel: [String: Int] = [:]
        var last30DaysTotalsByModel: [String: Int] = [:]
        var allTimeTotalsByModel: [String: Int] = [:]
        var allBuckets: [TokenUsageBucket] = []

        for file in files {
            try Task.checkCancellation()
            let session: SessionUsage?
            if let cached = index.sessions[file.path], cached.matches(file) {
                session = cached.session
            } else {
                // A log deleted or compressed mid-scan must not sink the scan; skip it uncached and retry next time.
                do {
                    session = try autoreleasepool(invoking: {
                        try sessionUsage(from: file.url, fallbackTimestamp: file.modifiedAt)
                    })
                } catch { continue }
                index.sessions[file.path] = IndexedSessionUsage(file: file, session: session)
                indexChanged = true
            }

            guard let session else {
                continue
            }

            allBuckets.append(contentsOf: session.buckets)
            add(session.buckets, since: nil, to: &report.allTime, totalsByModel: &allTimeTotalsByModel, catalog: catalog)
            add(session.buckets, since: last30DaysCutoff, to: &report.month, totalsByModel: &last30DaysTotalsByModel, catalog: catalog)
            add(session.buckets, since: weekCutoff, to: &report.week, totalsByModel: &weeklyTotalsByModel, catalog: catalog)
        }

        report.week.topModel = weeklyTotalsByModel.max { lhs, rhs in lhs.value < rhs.value }?.key
        report.month.topModel = last30DaysTotalsByModel.max { lhs, rhs in lhs.value < rhs.value }?.key
        report.allTime.topModel = allTimeTotalsByModel.max { lhs, rhs in lhs.value < rhs.value }?.key
        report.generatedAt = now
        report.historyIncludesAllRetainedSessions = true
        report.history = TokenUsageHistory(
            buckets: allBuckets.sorted { $0.startedAt < $1.startedAt },
            skippedCompressedLogs: skippedCompressed > 0 ? skippedCompressed : nil
        )
        if indexChanged {
            try? indexStore?.save(index)
        }
        memo.remember(report, for: files, catalog: catalog)
        return report
    }

    /// Also counts `.zst` logs left out because no zstd is installed.
    private func sessionLogFiles() -> (files: [SessionLogFile], skippedCompressed: Int) {
        var files: [SessionLogFile] = []
        let archived = sessionsRootURL.deletingLastPathComponent().appendingPathComponent("archived_sessions", isDirectory: true)
        for root in [sessionsRootURL, archived] {
            guard let enumerator = fileManager.enumerator(
                at: root,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                options: [.skipsHiddenFiles]
            ) else { continue }
            for case let fileURL as URL in enumerator where fileURL.pathExtension == "jsonl" || fileURL.path.hasSuffix(".jsonl.zst") {
                // The file can vanish between listing and stat, e.g. when Codex compresses it.
                guard let values = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) else { continue }
                files.append(SessionLogFile(
                    url: fileURL,
                    path: fileURL.path,
                    size: values.fileSize ?? 0,
                    modifiedAt: values.contentModificationDate ?? Date.distantPast
                ))
            }
        }

        // Skip an archive whose plain log still exists, e.g. while Codex is compressing it.
        let plain = Set(files.filter { $0.url.pathExtension == "jsonl" }.map(\.path))
        files = files.filter { $0.url.pathExtension != "zst" || !plain.contains(String($0.path.dropLast(4))) }
        guard LogLines.zstdURL == nil else { return (files, 0) }
        let readable = files.filter { $0.url.pathExtension != "zst" }
        return (readable, files.count - readable.count)
    }

    private func add(
        _ buckets: [TokenUsageBucket],
        since cutoff: Date?,
        to summary: inout TokenUsageSummary,
        totalsByModel: inout [String: Int],
        catalog: TokenPricingCatalog
    ) {
        var selectedAny = false
        var priced = false

        for bucket in buckets {
            if let cutoff, bucket.startedAt < cutoff { continue }
            selectedAny = true
            summary.inputTokens += bucket.usage.inputTokens
            summary.cachedInputTokens += bucket.usage.cachedInputTokens
            summary.outputTokens += bucket.usage.outputTokens
            summary.reasoningOutputTokens += bucket.usage.reasoningOutputTokens
            summary.totalTokens += bucket.usage.totalTokens
            totalsByModel[catalog.displayModelName(for: bucket.model), default: 0] += bucket.usage.totalTokens

            guard let cost = catalog.estimateCost(for: bucket) else { continue }
            summary.estimatedCostUSD += cost.total
            summary.uncachedInputCostUSD += cost.uncachedInput
            summary.cachedInputCostUSD += cost.cachedInput
            summary.outputCostUSD += cost.output
            priced = true
        }
        guard selectedAny else { return }
        summary.sessionCount += 1
        summary.pricedSessionCount += priced ? 1 : 0
    }

    private func sessionUsage(from fileURL: URL, fallbackTimestamp: Date) throws -> SessionUsage? {
        let decoder = JSONDecoder()
        var buckets: [TokenUsageBucket] = []
        var previousUsage = TokenUsagePayload.zero
        var model = "Unknown model"
        var serviceTier: String?
        var sawSessionMetadata = false
        var includeUsage = true
        var inheritedUsageCutoff: Date?

        let readable = try LogLines.forEach(in: fileURL, matching: Self.relevantLogMarkers) { line, _ in
            guard let entry = try? decoder.decode(TokenUsageLogEntry.self, from: line) else { return }

            if entry.type == "session_meta", !sawSessionMetadata {
                sawSessionMetadata = true
                includeUsage = entry.payload?.multiAgentVersion != "v2" || entry.payload?.threadSource != "subagent"
                if entry.payload?.forkedFromID != nil || entry.payload?.threadSource == "fork" {
                    inheritedUsageCutoff = entry.timestamp.flatMap(Formatters.parseISO8601)
                }
            } else if entry.type == "inter_agent_communication_metadata" {
                includeUsage = true
            } else if entry.type == "event_msg", entry.payload?.type == "thread_settings_applied" {
                serviceTier = entry.payload?.threadSettings?.serviceTier
            } else if entry.type == "turn_context", let nextModel = entry.payload?.model, !nextModel.isEmpty {
                model = nextModel
            } else if entry.type == "event_msg",
                      entry.payload?.type == "token_count",
                      let info = entry.payload?.info,
                      let usage = info.totalTokenUsage,
                      usage.isConsistent,
                      usage != previousUsage {
                let previous = previousUsage
                previousUsage = usage
                let timestamp = entry.timestamp.flatMap(Formatters.parseISO8601) ?? fallbackTimestamp
                // ponytail: copied fork rows retain timestamps; ordinal boundaries are needed if that format changes.
                if let inheritedUsageCutoff, timestamp <= inheritedUsageCutoff { return }
                // A fork's first total from a zero baseline is mostly inherited usage: record it, don't bill it as one request.
                let fallback = previous == .zero && inheritedUsageCutoff != nil ? nil : usage.delta(since: previous)
                guard includeUsage,
                      let incrementalUsage = info.lastTokenUsage?.isConsistent == true ? info.lastTokenUsage : fallback,
                      incrementalUsage.totalTokens > 0 else { return }

                let interval = Date(timeIntervalSince1970: floor(timestamp.timeIntervalSince1970 / 900) * 900)
                let usesChatGPTCredits = entry.payload?.rateLimits.map { $0.planType != nil }
                // ponytail: cumulative-only rows may span requests; exact long-context pricing needs per-request input counts.
                let isLongContext = incrementalUsage.inputTokens > 272_000
                if let last = buckets.indices.last,
                   buckets[last].startedAt == interval,
                   buckets[last].model == model,
                   buckets[last].serviceTier == serviceTier,
                   buckets[last].usesChatGPTCredits == usesChatGPTCredits,
                   buckets[last].isLongContext == isLongContext {
                    buckets[last].usage.add(incrementalUsage)
                } else {
                    buckets.append(TokenUsageBucket(
                        startedAt: interval,
                        model: model,
                        serviceTier: serviceTier,
                        usesChatGPTCredits: usesChatGPTCredits,
                        isLongContext: isLongContext,
                        usage: incrementalUsage
                    ))
                }
            }
        }

        guard readable else { return nil }
        return buckets.isEmpty ? nil : SessionUsage(buckets: buckets)
    }
}

final class TokenUsageSessionIndexStore: TokenUsageSessionIndexStoring, @unchecked Sendable {
    // A JSON index cost ~0.4s and ~220 MB of footprint per scan. It is now a binary plist (half the size,
    // a third of the decode memory) held in memory between scans; the disk copy only seeds the next launch,
    // and a stale one just reparses the files changed since. Older JSON indexes fail to decode and rebuild once.
    private static let writeInterval: TimeInterval = 30 * 60
    private let cacheURL: URL
    private let fileManager: FileManager
    private let lock = NSLock()
    private var memory: TokenUsageSessionIndex?
    private var lastWrite = Date.distantPast

    init(
        cacheURL: URL = TokenUsageSessionIndexStore.defaultCacheURL(),
        fileManager: FileManager = .default
    ) {
        self.cacheURL = cacheURL
        self.fileManager = fileManager
    }

    func load() throws -> TokenUsageSessionIndex? {
        if let memory = lock.withLock({ memory }) { return memory }
        guard fileManager.fileExists(atPath: cacheURL.path) else {
            return nil
        }

        let data = try Data(contentsOf: cacheURL)
        let index = try PropertyListDecoder().decode(TokenUsageSessionIndex.self, from: data)
        guard index.schemaVersion == TokenUsageSessionIndex.schemaVersion else { return nil }
        lock.withLock { memory = index }
        return index
    }

    func save(_ index: TokenUsageSessionIndex) throws {
        let now = Date()
        let due = lock.withLock {
            memory = index
            return now.timeIntervalSince(lastWrite) >= Self.writeInterval
        }
        guard due else { return }
        try fileManager.createDirectory(
            at: cacheURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(index).write(to: cacheURL, options: .atomic)
        lock.withLock { lastWrite = now }
    }

    static func defaultCacheURL(profileID: String = "default") -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base
            .appendingPathComponent("CodexPeek", isDirectory: true)
            .appendingPathComponent("TokenSessionIndexes", isDirectory: true)
            .appendingPathComponent("\(profileID).json")
    }
}

final class TokenUsageReportCacheStore: TokenUsageReportStoring, @unchecked Sendable {
    private let cacheURL: URL
    private let fileManager: FileManager
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let lock = NSLock()
    private var lastSaved: TokenUsageReport?

    init(
        cacheURL: URL = TokenUsageReportCacheStore.defaultCacheURL(),
        fileManager: FileManager = .default
    ) {
        self.cacheURL = cacheURL
        self.fileManager = fileManager
    }

    func load() throws -> TokenUsageReport? {
        guard fileManager.fileExists(atPath: cacheURL.path) else {
            return nil
        }

        let data = try Data(contentsOf: cacheURL)
        return try decoder.decode(TokenUsageReport.self, from: data)
    }

    func save(_ report: TokenUsageReport) throws {
        guard lock.withLock({ lastSaved != report }) else { return } // a reused report is already on disk
        try fileManager.createDirectory(
            at: cacheURL.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )

        let data = try encoder.encode(report)
        try data.write(to: cacheURL, options: .atomic)
        lock.withLock { lastSaved = report }
    }

    static func defaultCacheURL(profileID: String = "default") -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base
            .appendingPathComponent("CodexPeek", isDirectory: true)
            .appendingPathComponent("TokenReports", isDirectory: true)
            .appendingPathComponent("\(profileID).json")
    }
}

struct TokenPricingCatalog: Sendable, Equatable {
    struct Price: Sendable, Equatable {
        var inputPerMillion: Decimal
        var cachedInputPerMillion: Decimal
        var outputPerMillion: Decimal
        /// Nil leaves Fast usage unpriced.
        var fastMultiplier: Decimal? = nil
        var ultrafastMultiplier: Decimal? = nil
        var halfPriceUltrafastUntil: Date? = nil
        var usDataResidency = false
        /// Prompts above this many input tokens pay the long rates; nil means one rate at any length.
        var longContextThreshold: Int? = nil
        var longInputScale: Decimal = 2
        var longOutputScale = Decimal(string: "1.5")!
    }

    struct Cost: Sendable {
        let uncachedInput: Decimal
        let cachedInput: Decimal
        let output: Decimal

        var total: Decimal {
            uncachedInput + cachedInput + output
        }
    }

    /// Built-in table overlaid with the latest price feed; see `PriceFeed`.
    static var standard: TokenPricingCatalog { PriceFeed.current }

    private static let ultrafastPromoEnd = Formatters.parseISO8601("2027-03-01T00:00:00-08:00")!

    static let builtIn = TokenPricingCatalog(prices: [
        // Input, cached input, output: dollars per million tokens.
        "gpt-6.3-astra": gpt("8", "0.4", "40"),
        "gpt-6.2-astra": gpt("8", "0.4", "40", ultrafast: 6, halfPriceUntil: ultrafastPromoEnd),
        "gpt-6-astra": gpt("10", "1", "50", ultrafast: 6),
        "gpt-6.2-sol": gpt("2", "0.1", "10", ultrafast: 6, halfPriceUntil: ultrafastPromoEnd),
        "gpt-6.1-sol": gpt("2", "0.1", "10", ultrafast: 6),
        "gpt-6-sol": gpt("2", "0.2", "10"),
        "gpt-6.1-terra": gpt("1", "0.05", "5"),
        "gpt-6-luna": gpt("0.1", "0.01", "0.5"),
        "gpt-6.2-cyber": gpt("40", "2", "200", fast: nil),
        "gpt-6-cyber": gpt("20", "2", "100", fast: nil),
        "gpt-6-rosalind": gpt("10", "1", "50", fast: nil),
        "gpt-5.6": gpt("5", "0.5", "30"),
        "gpt-5.6-sol": gpt("5", "0.5", "30"),
        "gpt-5.6-terra": gpt("2", "0.2", "12"),
        "gpt-5.6-luna": gpt("0.2", "0.02", "1.2"),
        "gpt-5.6-cyber": gpt("12.5", "1.25", "75", fast: nil, long: false),
        "gpt-daybreak-blue-latest": gpt("5", "0.5", "30"),
        "gpt-daybreak-red-latest": gpt("12.5", "1.25", "75", fast: 1, long: false),
        "gpt-5.5": gpt("5", "0.5", "30", fast: Decimal(string: "2.5")),
        "gpt-5.5-pro": gpt("30", "30", "180", fast: 1),
        "gpt-5.5-cyber-preview": gpt("12.5", "1.25", "75", fast: nil, long: false),
        "gpt-5.4": gpt("2.5", "0.25", "15"),
        "gpt-5.4-pro": gpt("30", "30", "180", fast: 1),
        "gpt-5.4-mini": gpt("0.75", "0.075", "4.5", long: false),
        "gpt-5.4-nano": gpt("0.2", "0.02", "1.25", fast: nil, long: false),
        "gpt-5.3-codex": gpt("1.75", "0.175", "14", long: false),
        "gpt-5.2": gpt("1.75", "0.175", "14", long: false),
        "gpt-5.2-pro": gpt("21", "21", "168", fast: nil, long: false),
        "gpt-5.2-codex": gpt("1.75", "0.175", "14", fast: 1, long: false),
        "gpt-5.1": gpt("1.25", "0.125", "10", long: false),
        "gpt-5.1-codex": gpt("1.25", "0.125", "10", fast: nil, long: false),
        "gpt-5.1-codex-max": gpt("1.25", "0.125", "10", fast: nil, long: false),
        "gpt-5.1-codex-mini": gpt("0.25", "0.025", "2", fast: nil, long: false),

        "claude-fable-5-2": claude("8", "0.2", "40", fast: 2),
        "claude-fable-5-1": claude("10", "0.25", "50"),
        "claude-fable-5": claude("10", "1", "50"),
        "claude-mythos-5-2": claude("8", "0.2", "40", fast: 2),
        "claude-mythos-5-1": claude("10", "0.25", "50"),
        "claude-mythos-5": claude("10", "1", "50"),
        "claude-opus-5-6": claude("4", "0.2", "20", fast: 2),
        "claude-opus-5-5": claude("4", "0.2", "20", fast: 2),
        "claude-opus-5": claude("5", "0.5", "25", fast: 2),
        "claude-opus-4-8": claude("5", "0.5", "25", fast: 2),
        "claude-opus-4-7": claude("5", "0.5", "25"),
        "claude-opus-4-6": claude("5", "0.5", "25"),
        "claude-opus-4-5": claude("5", "0.5", "25", us: false),
        "claude-opus-4-1": claude("15", "1.5", "75", us: false),
        "claude-opus-4": claude("15", "1.5", "75", us: false),
        "claude-sonnet-5-6": claude("2", "0.1", "10"),
        "claude-sonnet-5-5": claude("2", "0.1", "10"),
        "claude-sonnet-5": claude("2", "0.2", "10"),
        "claude-sonnet-4-6": claude("3", "0.3", "15"),
        "claude-sonnet-4-5": claude("3", "0.3", "15", us: false, longAbove: 200_000),
        "claude-sonnet-4": claude("3", "0.3", "15", us: false, longAbove: 200_000),
        "claude-haiku-5-5": Price(inputPerMillion: Decimal(string: "0.1")!, cachedInputPerMillion: Decimal(string: "0.01")!, outputPerMillion: Decimal(string: "0.5")!,
                                  usDataResidency: true, longContextThreshold: 100_000, longInputScale: 5, longOutputScale: 5),
        "claude-haiku-4-5": claude("1", "0.1", "5", us: false),
        "claude-3-5-haiku": claude("0.8", "0.08", "4", us: false),

        "gemini-4-carbon": gemini("4", "0.2", "20"),
        "gemini-4-argon": gemini("4", "0.2", "20"),
        "gemini-4-neon": gemini("3", "0.15", "15"),
        "gemini-4-hydrogen": gemini("1.5", "0.075", "7.5"),
        "gemini-3.8-flash": gemini("0.75", "0.075", "3.75"),
        "gemini-3.7-flash": gemini("0.75", "0.075", "3.75"),
        "gemini-3.6-flash": gemini("0.75", "0.075", "3.75"),
        "gemini-3.5-flash": gemini("1.5", "0.15", "9"),
        "gemini-3.5-flash-lite": gemini("0.3", "0.03", "2.5"),
        "gemini-3.1-flash-lite": gemini("0.25", "0.025", "1.5"),
        "gemini-3.1-pro-preview": gemini("2", "0.2", "12", longAbove: 200_000),
        "gemini-3-pro-preview": gemini("2", "0.2", "12", longAbove: 200_000),
        "gemini-3-flash-preview": gemini("0.5", "0.05", "3"),
        "gemini-2.5-pro": gemini("1.25", "0.125", "10", longAbove: 200_000),
        "gemini-2.5-flash": gemini("0.3", "0.03", "2.5"),
        "gemini-2.5-flash-lite": gemini("0.1", "0.01", "0.4")
    ])

    /// The usual price for models the table and feed don't list: the first row whose words all appear in the model ID.
    /// Point each row at its family's current model when a new one ships.
    private static let familyDefaults: [(words: Set<Substring>, id: String)] = [
        (["opus"], "claude-opus-5-6"),
        (["sonnet"], "claude-sonnet-5-6"),
        (["haiku"], "claude-haiku-5-5"),
        (["fable"], "claude-fable-5-2"),
        (["mythos"], "claude-mythos-5-2"),
        (["gemini", "flash", "lite"], "gemini-3.5-flash-lite"),
        (["gemini", "flash"], "gemini-3.8-flash"),
        (["gemini", "pro"], "gemini-3.1-pro-preview"),
        (["gemini"], "gemini-4-neon"),
        (["gpt", "astra"], "gpt-6.3-astra"),
        (["gpt", "terra"], "gpt-6.1-terra"),
        (["gpt", "luna"], "gpt-6-luna"),
        (["gpt", "cyber"], "gpt-6.2-cyber"),
        (["gpt", "oss"], "gpt-6-luna"), // open weights have no list price; Luna is the closest in cost
        (["gpt", "pro"], "gpt-5.5-pro"),
        (["gpt", "mini"], "gpt-5.4-mini"),
        (["gpt", "nano"], "gpt-5.4-nano"),
        (["gpt"], "gpt-6.2-sol"),
        (["codex"], "gpt-6.2-sol")
    ]

    private static func gpt(_ input: String, _ cached: String, _ output: String, fast: Decimal? = 2, long: Bool = true,
                            ultrafast: Decimal? = nil, halfPriceUntil: Date? = nil) -> Price {
        Price(inputPerMillion: Decimal(string: input)!, cachedInputPerMillion: Decimal(string: cached)!, outputPerMillion: Decimal(string: output)!,
              fastMultiplier: fast, ultrafastMultiplier: ultrafast, halfPriceUltrafastUntil: halfPriceUntil, longContextThreshold: long ? 272_000 : nil)
    }

    private static func claude(_ input: String, _ cached: String, _ output: String, fast: Decimal? = nil, us: Bool = true, longAbove: Int? = nil) -> Price {
        Price(inputPerMillion: Decimal(string: input)!, cachedInputPerMillion: Decimal(string: cached)!, outputPerMillion: Decimal(string: output)!,
              fastMultiplier: fast, usDataResidency: us, longContextThreshold: longAbove)
    }

    private static func gemini(_ input: String, _ cached: String, _ output: String, longAbove: Int? = nil) -> Price {
        Price(inputPerMillion: Decimal(string: input)!, cachedInputPerMillion: Decimal(string: cached)!, outputPerMillion: Decimal(string: output)!,
              fastMultiplier: 1, longContextThreshold: longAbove)
    }

    private let prices: [String: Price]
    private let displayNames: [String: String]

    private init(prices: [String: Price]) {
        self.prices = prices
        displayNames = Dictionary(uniqueKeysWithValues: prices.keys.map { ($0, Self.humanDisplayName(for: $0)) })
    }

    /// Feed rates correct known models within 5x of the built-in price, guarding against a bad upstream edit.
    /// New models get base rates and their family's Fast multiplier; other premiums wait for the built-in table.
    func overlaid(_ feed: [String: PriceFeed.Rates]) -> TokenPricingCatalog {
        var merged = prices
        for (id, rates) in feed.sorted(by: { $0.key < $1.key }) { // a base id sorts before its dated snapshots
            if var known = prices[id] {
                let pairs = [(rates.input, known.inputPerMillion), (rates.cachedInput, known.cachedInputPerMillion), (rates.output, known.outputPerMillion)]
                guard pairs.allSatisfy({ $0.0 * 5 >= $0.1 && $0.0 <= $0.1 * 5 }) else { continue }
                known.inputPerMillion = rates.input
                known.cachedInputPerMillion = rates.cachedInput
                known.outputPerMillion = rates.output
                merged[id] = known
            } else if Self.baseID(of: id, in: merged) == id { // dated snapshots of known models keep the base rules
                merged[id] = Price(inputPerMillion: rates.input, cachedInputPerMillion: rates.cachedInput, outputPerMillion: rates.output,
                                   fastMultiplier: familyPrice(for: id)?.fastMultiplier)
            }
        }
        return TokenPricingCatalog(prices: merged)
    }

    static func humanDisplayName(for rawID: String) -> String {
        let trimmed = rawID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return rawID }
        var parts = trimmed.replacing(Self.datedSuffix, with: "").split(separator: "-").map(String.init)
        if parts.last?.lowercased() == "preview" || parts.last?.lowercased() == "latest" {
            parts.removeLast()
        }
        guard !parts.isEmpty else { return trimmed }
        if parts[0].lowercased() == "gpt", parts.count >= 2 {
            let version = parts[1] == "daybreak" ? "Daybreak" : "GPT-\(parts[1])"
            let rest = parts.dropFirst(2).map { $0.capitalized }
            return ([version] + rest).joined(separator: " ")
        }
        if parts[0].lowercased() == "claude", parts.count >= 3 {
            // Merge adjacent numeric version parts: claude-opus-5-5 -> "Claude Opus 5.5", claude-3-5-sonnet -> "Claude 3.5 Sonnet"
            var out = ["Claude"]
            for part in parts.dropFirst() {
                if part.count <= 2, part.allSatisfy(\.isNumber), out.count > 1, out[out.count - 1].allSatisfy({ $0.isNumber || $0 == "." }) {
                    out[out.count - 1] += "." + part
                } else {
                    out.append(part.capitalized)
                }
            }
            return out.joined(separator: " ")
        }
        if parts[0].lowercased() == "gemini" {
            return parts.map { $0.allSatisfy({ $0.isNumber || $0 == "." }) ? $0 : $0.capitalized }.joined(separator: " ")
        }
        return trimmed
    }

    private static let write5Rate = Decimal(string: "1.25")!
    private static let write5Premium = Decimal(string: "0.25")!

    /// Exact tokens ÷ 1M by shifting the exponent; Decimal division is the scan's hottest path.
    private static func perMillion(_ value: Decimal) -> Decimal {
        Decimal(sign: .plus, exponent: -6, significand: value)
    }

    func estimateCost(for bucket: TokenUsageBucket) -> Cost? {
        estimateCost(for: bucket.model, usage: bucket.usage, serviceTier: bucket.serviceTier,
                     isLongContext: bucket.isLongContext == true, inferenceGeo: bucket.inferenceGeo, at: bucket.startedAt)
    }

    func estimateCost(
        for model: String,
        usage: TokenUsagePayload,
        serviceTier: String? = nil,
        isLongContext: Bool = false,
        inferenceGeo: String? = nil,
        at date: Date = Date()
    ) -> Cost? {
        guard usage.isConsistent, let price = price(for: model), let multiplier = speedMultiplier(for: price, serviceTier: serviceTier, at: date) else {
            return nil
        }

        let long = isLongContext && price.longContextThreshold != nil
        let geo = geoMultiplier(for: price, inferenceGeo: inferenceGeo)
        let cachedInput = max(0, usage.cachedInputTokens)
        let writes5 = max(0, usage.cacheCreationInputTokens ?? 0) + max(0, usage.cacheWriteInputTokens ?? 0)
        let writes1 = max(0, usage.cacheCreation1hInputTokens ?? 0)
        if writes5 == 0, writes1 == 0, geo == 1 {
            let uncachedInput = max(0, usage.inputTokens - cachedInput)
            return Cost(
                uncachedInput: Self.perMillion(Decimal(uncachedInput)) * price.inputPerMillion * multiplier * (long ? price.longInputScale : 1),
                cachedInput: Self.perMillion(Decimal(cachedInput)) * price.cachedInputPerMillion * multiplier * (long ? price.longInputScale : 1),
                output: Self.perMillion(Decimal(usage.outputTokens)) * price.outputPerMillion * multiplier * (long ? price.longOutputScale : 1)
            )
        }

        let fresh = max(0, usage.inputTokens - cachedInput - writes5 - writes1)
        let inputScale = multiplier * geo * (long ? price.longInputScale : 1)
        let outputScale = multiplier * geo * (long ? price.longOutputScale : 1)
        let uncached = Self.perMillion(
            Decimal(fresh) * price.inputPerMillion
                + Decimal(writes5) * price.inputPerMillion * Self.write5Rate
                + Decimal(writes1) * price.inputPerMillion * 2
        ) * inputScale
        return Cost(
            uncachedInput: uncached,
            cachedInput: Self.perMillion(Decimal(cachedInput)) * price.cachedInputPerMillion * inputScale,
            output: Self.perMillion(Decimal(max(0, usage.outputTokens))) * price.outputPerMillion * outputScale
        )
    }

    func estimateCacheSavings(
        for model: String,
        usage: TokenUsagePayload,
        serviceTier: String? = nil,
        isLongContext: Bool = false,
        inferenceGeo: String? = nil,
        at date: Date = Date()
    ) -> Decimal? {
        guard usage.isConsistent, let price = price(for: model), let multiplier = speedMultiplier(for: price, serviceTier: serviceTier, at: date) else {
            return nil
        }
        let geo = geoMultiplier(for: price, inferenceGeo: inferenceGeo)
        let writes5 = max(0, usage.cacheCreationInputTokens ?? 0) + max(0, usage.cacheWriteInputTokens ?? 0)
        let writes1 = max(0, usage.cacheCreation1hInputTokens ?? 0)
        let longScale = (isLongContext && price.longContextThreshold != nil) ? price.longInputScale : 1
        if writes5 == 0, writes1 == 0, geo == 1 {
            return Self.perMillion(Decimal(max(0, usage.cachedInputTokens)))
                * (price.inputPerMillion - price.cachedInputPerMillion) * multiplier * longScale
        }
        let scale = multiplier * geo * longScale
        let readSavings = Self.perMillion(Decimal(max(0, usage.cachedInputTokens)))
            * (price.inputPerMillion - price.cachedInputPerMillion) * scale
        let writePremium = Self.perMillion(Decimal(writes5)) * price.inputPerMillion * Self.write5Premium * scale
            + Self.perMillion(Decimal(writes1)) * price.inputPerMillion * scale
        return readSavings - writePremium
    }

    func chargesLongContextPremium(for model: String, inputTokens: Int) -> Bool {
        guard let threshold = price(for: model)?.longContextThreshold else { return false }
        return inputTokens > threshold
    }

    func displayModelName(for model: String) -> String {
        displayNames[modelID(for: model)] ?? Self.humanDisplayName(for: model)
    }

    static func isFastTier(_ serviceTier: String?) -> Bool {
        switch serviceTier?.lowercased() {
        case "priority", "fast", "ultrafast":
            return true
        default:
            return false
        }
    }

    private func speedMultiplier(for price: Price, serviceTier: String?, at date: Date) -> Decimal? {
        switch serviceTier?.lowercased() {
        case "ultrafast":
            guard let rate = price.ultrafastMultiplier else { return nil }
            if let end = price.halfPriceUltrafastUntil, date < end { return rate / 2 }
            return rate
        case "priority", "fast":
            return price.fastMultiplier
        case nil, "", "default", "standard", "auto":
            return 1
        default:
            return nil
        }
    }

    private func geoMultiplier(for price: Price, inferenceGeo: String?) -> Decimal {
        guard price.usDataResidency, inferenceGeo?.lowercased() == "us" else { return 1 }
        return Decimal(string: "1.1") ?? 1
    }

    static func canonicalAntigravityModelID(_ rawID: String) -> String {
        var lower = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("gemini/") {
            lower = String(lower.dropFirst("gemini/".count))
        }
        for suffix in ["-xhigh", "-medium", "-high", "-low", "-max"] where lower.hasSuffix(suffix) {
            lower = String(lower.dropLast(suffix.count))
            break
        }
        return lower
    }

    private static var datedSuffix: Regex<Substring> { /-20[0-9]{2}(?:[0-9]{4}|-[0-9]{2}-[0-9]{2})?$/ }

    /// Dated snapshots share one history row and the base model's tier rules.
    func modelID(for model: String) -> String {
        Self.baseID(of: model, in: prices)
    }

    private static func baseID(of model: String, in prices: [String: Price]) -> String {
        if prices[model] != nil { return model }
        let id = canonicalAntigravityModelID(model)
        if prices[id] != nil { return id }
        guard let date = id.firstMatch(of: datedSuffix) else { return model }
        let base = String(id[..<date.range.lowerBound])
        return prices[base] == nil ? model : base
    }

    private func price(for model: String) -> Price? {
        prices[model] ?? prices[modelID(for: model)] ?? familyPrice(for: model)
    }

    private func familyPrice(for model: String) -> Price? {
        let words = Set(model.lowercased().split { !$0.isLetter })
        return Self.familyDefaults.first { $0.words.isSubset(of: words) }.flatMap { prices[$0.id] }
    }
}

/// Streams session logs line by line, so multi-gigabyte histories never sit in memory whole.
enum LogLines {
    // ponytail: macOS ships no zstd decoder, so Codex's compressed `.jsonl.zst` logs need the zstd CLI
    // and are left out without it. Vendoring libzstd would drop that requirement.
    // Resolved on every call so installing zstd while the app runs takes effect at the next scan.
    static var zstdURL: URL? {
        let home = NSHomeDirectory()
        return ["/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/run/current-system/sw/bin", "\(home)/.local/bin", "\(home)/.nix-profile/bin"]
            .map { "\($0)/zstd" }
            .first(where: FileManager.default.isExecutableFile(atPath:))
            .map { URL(fileURLWithPath: $0) }
    }

    /// Calls `body` with each line containing any marker and its 1-based line number.
    /// Returns false when the log cannot be read, e.g. a `.zst` archive without zstd or a failed decompression.
    @discardableResult
    static func forEach(in url: URL, matching markers: [Data], _ body: (Data, Int) throws -> Void) throws -> Bool {
        var process: Process?
        // waitUntilExit polls the run loop; a termination signal wakes as soon as zstd exits.
        let exited = DispatchSemaphore(value: 0)
        let handle: FileHandle
        if url.pathExtension == "zst" {
            guard let zstdURL else { return false }
            let zstd = Process()
            let output = Pipe()
            zstd.executableURL = zstdURL
            zstd.arguments = ["-dcq", "--", url.path]
            zstd.standardOutput = output
            zstd.standardError = FileHandle.nullDevice
            zstd.terminationHandler = { _ in exited.signal() }
            guard (try? zstd.run()) != nil else { return false }
            process = zstd
            handle = output.fileHandleForReading
        } else {
            handle = try FileHandle(forReadingFrom: url)
        }
        defer {
            try? handle.close()
            if let process, process.isRunning { process.terminate() }
        }

        var buffer = Data()
        var lineNumber = 0
        var atEnd = false
        while !atEnd {
            // read(upToCount:) autoreleases each chunk; without a pool per chunk a 100 MB log stays resident.
            try autoreleasepool {
                let chunk = try handle.read(upToCount: 1 << 20) ?? Data()
                atEnd = chunk.isEmpty
                buffer.append(chunk)
                let consumed = try buffer.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> Int in
                    guard let base = raw.baseAddress else { return 0 }
                    var start = 0
                    while start < raw.count {
                        let newline = memchr(base + start, 10, raw.count - start)
                        guard newline != nil || atEnd else { break }
                        let end = newline.map { base.distance(to: UnsafeRawPointer($0)) } ?? raw.count
                        lineNumber += 1
                        let line = UnsafeRawBufferPointer(rebasing: raw[start..<end])
                        if markers.contains(where: { marker in
                            marker.withUnsafeBytes { memmem(line.baseAddress, line.count, $0.baseAddress, $0.count) != nil }
                        }) {
                            try body(Data(line), lineNumber)
                        }
                        start = end + 1
                    }
                    return min(start, raw.count)
                }
                buffer.removeSubrange(0..<consumed)
            }
        }
        guard let process else { return true }
        exited.wait()
        return process.terminationStatus == 0
    }
}

struct SessionLogFile: Equatable {
    let url: URL
    let path: String
    let size: Int
    let modifiedAt: Date
}

/// Reuse totals until logs or prices change. Sliding windows expire after 30 minutes.
final class UnchangedScanMemo: @unchecked Sendable {
    private let lock = NSLock()
    private var last: (files: [SessionLogFile], catalog: TokenPricingCatalog, report: TokenUsageReport)?

    func report(for files: [SessionLogFile], catalog: TokenPricingCatalog, now: Date) -> TokenUsageReport? {
        lock.withLock {
            guard let last, last.catalog == catalog, last.files == files,
                  now.timeIntervalSince(last.report.generatedAt ?? .distantPast) < 30 * 60 else { return nil }
            return last.report
        }
    }

    func remember(_ report: TokenUsageReport, for files: [SessionLogFile], catalog: TokenPricingCatalog) {
        lock.withLock { last = (files, catalog, report) }
    }
}

struct TokenUsageSessionIndex: Codable {
    static let schemaVersion = 10

    var schemaVersion = TokenUsageSessionIndex.schemaVersion
    var claudeParserVersion: Int? = nil
    var agyParserVersion: Int? = nil
    var sessions: [String: IndexedSessionUsage] = [:]
}

struct IndexedSessionUsage: Codable {
    let path: String
    let size: Int
    let modifiedAt: Date
    let session: SessionUsage?

    init(file: SessionLogFile, session: SessionUsage?) {
        self.path = file.path
        self.size = file.size
        self.modifiedAt = file.modifiedAt
        self.session = session
    }

    init(path: String, size: Int, modifiedAt: Date, session: SessionUsage?) {
        self.path = path
        self.size = size
        self.modifiedAt = modifiedAt
        self.session = session
    }

    func matches(_ file: SessionLogFile) -> Bool {
        path == file.path && size == file.size && modifiedAt == file.modifiedAt
    }
}

struct UsageRequestRecord: Codable, Equatable {
    var messageID: String
    var requestID: String
    var startedAt: Date
    var model: String
    var serviceTier: String?
    var inferenceGeo: String?
    var isLongContext: Bool?
    var usage: TokenUsagePayload
}

struct SessionUsage: Codable {
    var buckets: [TokenUsageBucket]
    var requests: [UsageRequestRecord]? = nil
}

struct TokenUsagePayload: Codable, Hashable {
    let inputTokens: Int
    let cachedInputTokens: Int
    let outputTokens: Int
    let reasoningOutputTokens: Int
    let totalTokens: Int
    var cacheCreationInputTokens: Int? = nil
    var cacheCreation1hInputTokens: Int? = nil
    var cacheWriteInputTokens: Int? = nil

    static let zero = TokenUsagePayload(
        inputTokens: 0,
        cachedInputTokens: 0,
        outputTokens: 0,
        reasoningOutputTokens: 0,
        totalTokens: 0
    )

    mutating func add(_ other: TokenUsagePayload) {
        self = TokenUsagePayload(
            inputTokens: inputTokens + other.inputTokens,
            cachedInputTokens: cachedInputTokens + other.cachedInputTokens,
            outputTokens: outputTokens + other.outputTokens,
            reasoningOutputTokens: reasoningOutputTokens + other.reasoningOutputTokens,
            totalTokens: totalTokens + other.totalTokens,
            cacheCreationInputTokens: Self.combined(cacheCreationInputTokens, other.cacheCreationInputTokens, +),
            cacheCreation1hInputTokens: Self.combined(cacheCreation1hInputTokens, other.cacheCreation1hInputTokens, +),
            cacheWriteInputTokens: Self.combined(cacheWriteInputTokens, other.cacheWriteInputTokens, +)
        )
    }

    private static let maxCounter = 1_000_000_000_000

    var isConsistent: Bool {
        let writes5 = cacheCreationInputTokens ?? 0
        let writes1 = cacheCreation1hInputTokens ?? 0
        let writes = cacheWriteInputTokens ?? 0
        return totalTokens <= Self.maxCounter // keeps every sum downstream far from Int.max
            && inputTokens >= 0 && cachedInputTokens >= 0 && outputTokens >= 0 && reasoningOutputTokens >= 0
            && writes5 >= 0 && writes1 >= 0 && writes >= 0
            && cachedInputTokens <= inputTokens && reasoningOutputTokens <= outputTokens
            && totalTokens >= inputTokens && totalTokens - inputTokens == outputTokens
            && cachePartsFit(cachedInputTokens, writes5, writes1, writes, within: inputTokens)
    }

    func delta(since previous: TokenUsagePayload) -> TokenUsagePayload? {
        let writes5 = Self.combined(cacheCreationInputTokens, previous.cacheCreationInputTokens, -)
        let writes1 = Self.combined(cacheCreation1hInputTokens, previous.cacheCreation1hInputTokens, -)
        let delta = TokenUsagePayload(
            inputTokens: inputTokens - previous.inputTokens,
            cachedInputTokens: cachedInputTokens - previous.cachedInputTokens,
            outputTokens: outputTokens - previous.outputTokens,
            reasoningOutputTokens: reasoningOutputTokens - previous.reasoningOutputTokens,
            totalTokens: totalTokens - previous.totalTokens,
            cacheCreationInputTokens: writes5,
            cacheCreation1hInputTokens: writes1,
            cacheWriteInputTokens: Self.combined(cacheWriteInputTokens, previous.cacheWriteInputTokens, -)
        )
        if [delta.inputTokens, delta.cachedInputTokens, delta.outputTokens, delta.reasoningOutputTokens, delta.totalTokens].contains(where: { $0 < 0 }) {
            return nil
        }
        if (writes5 ?? 0) < 0 || (writes1 ?? 0) < 0 || (delta.cacheWriteInputTokens ?? 0) < 0 {
            return nil
        }
        return delta
    }

    private func cachePartsFit(_ parts: Int..., within limit: Int) -> Bool {
        var sum = 0
        for part in parts where part > 0 {
            if sum > limit - part { return false }
            sum += part
        }
        return sum <= limit
    }

    private static func combined(_ current: Int?, _ previous: Int?, _ operation: (Int, Int) -> Int) -> Int? {
        if current == nil, previous == nil { return nil }
        return operation(current ?? 0, previous ?? 0)
    }

    private enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case cachedInputTokens = "cached_input_tokens"
        case outputTokens = "output_tokens"
        case reasoningOutputTokens = "reasoning_output_tokens"
        case totalTokens = "total_tokens"
        case cacheCreationInputTokens = "cache_creation_input_tokens"
        case cacheCreation1hInputTokens = "cache_creation_1h_input_tokens"
        case cacheWriteInputTokens = "cache_write_input_tokens"
    }
}

private struct TokenUsageLogEntry: Decodable {
    let timestamp: String?
    let type: String
    let payload: TokenUsageLogPayload?
}

private struct TokenUsageLogPayload: Decodable {
    let type: String?
    let model: String?
    let info: TokenUsageInfoPayload?
    let threadSettings: TokenUsageThreadSettings?
    let rateLimits: TokenUsageRateLimits?

    let multiAgentVersion: String?
    let threadSource: String?
    let forkedFromID: String?

    private enum CodingKeys: String, CodingKey {
        case type, model, info
        case threadSettings = "thread_settings"
        case rateLimits = "rate_limits"
        case multiAgentVersion = "multi_agent_version"
        case threadSource = "thread_source"
        case forkedFromID = "forked_from_id"
    }
}

private struct TokenUsageRateLimits: Decodable {
    let planType: String?

    private enum CodingKeys: String, CodingKey {
        case planType = "plan_type"
    }
}

private struct TokenUsageThreadSettings: Decodable {
    let serviceTier: String?

    private enum CodingKeys: String, CodingKey {
        case serviceTier = "service_tier"
    }
}

private struct TokenUsageInfoPayload: Decodable {
    let totalTokenUsage: TokenUsagePayload?
    let lastTokenUsage: TokenUsagePayload?

    private enum CodingKeys: String, CodingKey {
        case totalTokenUsage = "total_token_usage"
        case lastTokenUsage = "last_token_usage"
    }
}
