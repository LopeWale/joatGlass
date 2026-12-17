import Foundation

/// "JOAT" / "Hey JOAT" — wake-word gate for JOAT Brain on the iPhone.
///
/// Matches exact "JOAT"/"Hey JOAT" phrases anywhere in an utterance, plus
/// sentence-opening phonetic transcriptions produced by Apple's on-device
/// `DictationTranscriber` ("Hey Joe", "Hey Jo", "Jot", "Jolt", and
/// request-headed "Joe, can you…" / "Joe, what's…") while ignoring casual
/// bystander speech such as "Joe said he'd be late" or "Joe, pass the salt".
enum WakeGate {
    /// Single source of truth for Apple on-device STT contextual vocabulary bias
    /// (`AnalysisContext.contextualStrings[.general]`) covering both "JOAT" and "Tolu".
    static let sttContextualWords: [String] = [
        "JOAT", "Hey JOAT", "Tolu", "Hey Tolu", "Jolt", "Joke",
    ]

    /// Longest first, so "hey joat" / "hey tolu" strips before single tokens match.
    static let words: [[String]] = [
        "hey joat", "hey jote", "hey joats", "hey jotes", "hey jode", "hey joad", "hey choat",
        "hey joke", "hey jokes", "hey choke", "hey jot", "hey jolt",
        "hey tolu", "hey tulu", "hey tolo",
        "yo joat", "yo jote", "yo joats", "yo jotes",
        "yo tolu", "yo tulu", "yo tolo",
        "joat", "jote", "joats", "jotes", "jode", "joad", "choat",
        "tolu", "tulu", "tolo",
    ].sorted { $0.count > $1.count }.map { $0.split(separator: " ").map(String.init) }

    /// Sentence-opening phonetic variants written by Apple's `DictationTranscriber`
    /// when the wearer says "Hey JOAT" or "JOAT, …".
    static let anchored: [[String]] = [
        "hey joe", "hey jo", "yo joe", "yo jo", "jot", "jolt", "joke", "jokes",
    ].sorted { $0.count > $1.count }.map { $0.split(separator: " ").map(String.init) }

    /// Standalone 1-word phonetic renderings when the wearer calls "JOAT" / "JOAT?"
    /// alone (or when `progressiveShortDictation` finalizes the name before a brief pause).
    private static let standaloneCallTokens: Set<String> = [
        "joat", "jote", "joats", "jotes", "jode", "joad", "choat", "joe", "jo", "jot", "jolt", "joke", "jokes",
        "tolu", "tulu", "tolo",
    ]

    /// Brief spoken hesitation or polite interjections that may precede a wake phrase.
    private static let hesitationTokens: Set<String> = [
        "um", "uh", "umm", "er", "ah", "oh", "okay", "ok", "yo", "hi", "hey", "so", "well",
    ]

    /// Assistant request/question lead tokens that distinguish Apple Dictation's
    /// `"Joe, can you tell me my location"` / `"Joe, what's on my calendar"` / `"Joe, is…"`
    /// from casual bystander speech like `"Joe said he'd be late"` or `"Joe, pass the salt"`.
    private static let joeRequestLeads: Set<String> = [
        "what", "whats", "where", "wheres", "when", "whens", "who", "whos", "how", "hows", "why", "which",
        "is", "are", "am", "can", "could", "would", "will", "should", "do", "does", "did", "please",
        "i", "im", "ive", "id", "let", "lets",
        "open", "show", "read", "check", "tell", "remind", "remember",
        "note", "take", "send", "text", "message", "email", "reply", "draft", "write", "call",
        "start", "stop", "pause", "resume", "set", "skip", "reset", "turn", "switch",
        "navigate", "drive", "walk", "bike", "cycle", "search", "find", "go", "head", "route", "directions",
        "look", "summarize", "clear", "give", "list", "get", "make", "create", "save", "delete", "remove",
        "add", "complete", "mark", "ask", "cancel", "close", "exit", "dismiss", "help", "run", "launch",
        "update", "change", "schedule", "weather", "time", "date",
    ]

    /// How deep into an utterance a leading wake phrase may start.
    static let plausibleLeadTokens = 2

    /// Explicit wake phrases safe to interrupt an actively recording QuickNote
    /// (excludes ambiguous dictation words like "jot", "jolt", "joke", and bare "joe <verb>").
    private static let explicitRecordingWords: [[String]] = [
        "hey joat", "hey jote", "hey joats", "hey jotes", "hey jode", "hey joad", "hey choat",
        "hey tolu", "hey tulu", "hey tolo",
        "yo joat", "yo jote", "yo joats", "yo jotes",
        "yo tolu", "yo tulu", "yo tolo",
        "joat", "jote", "joats", "jotes", "jode", "joad", "choat",
        "tolu", "tulu", "tolo",
    ].sorted { $0.count > $1.count }.map { $0.split(separator: " ").map(String.init) }

    private static let explicitRecordingAnchored: [[String]] = []

    private static let explicitRecordingStandalone: Set<String> = [
        "joat", "jote", "joats", "jotes", "jode", "joad", "choat",
        "tolu", "tulu", "tolo",
    ]

    /// Strict wake check used while a QuickNote recording/hold lane is open so normal
    /// note sentences ("Jot down…", "Joke aside…", "Joe said…") stay inside the note.
    static func stripExplicit(
        _ text: String,
        allowingControl: ((String) -> Bool)? = nil
    ) -> String? {
        let tokens = Self.tokens(text)
        guard !tokens.isEmpty else { return nil }
        var leadOffset = 0
        while leadOffset < min(plausibleLeadTokens, tokens.count - 1),
              hesitationTokens.contains(tokens[leadOffset]) {
            leadOffset += 1
        }
        let tailCount = tokens.count - leadOffset
        if tailCount == 1, explicitRecordingStandalone.contains(tokens[leadOffset]) {
            return ""
        }
        let candidates = explicitRecordingWords.map { ($0, false) } + explicitRecordingAnchored.map { ($0, true) }
        for (wake, atStart) in candidates {
            let n = wake.count
            guard tokens.count >= n else { continue }
            let last = atStart ? min(leadOffset, tokens.count - n) : tokens.count - n
            guard last >= 0 else { continue }
            for i in 0...last where Array(tokens[i..<(i + n)]) == wake {
                if i > 0, atStart {
                    return removeLeadingTokens(count: i + n, wake: wake, from: text)
                }
                return removeWakeTokens(wake, from: text)
            }
        }
        if let allow = allowingControl {
            if let soft = strip(text, maxStart: plausibleLeadTokens), allow(soft) {
                return soft
            }
            let direct = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalized = direct
                .split(whereSeparator: { $0.isWhitespace })
                .joined(separator: " ")
                .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?"))
                .trimmingCharacters(in: .whitespaces)
                .lowercased()
            if normalized != "pause",
               normalized != "resume",
               normalized != "continue",
               allow(direct) {
                return direct
            }
        }
        return nil
    }

    /// Strict leading wake check for Stage 1 `Prompts` (`Who should I text?` / `What should I say?`):
    /// matches ONLY explicit `"JOAT"` / `"Hey JOAT"` tokens at the start of the utterance and NEVER
    /// `"Joe"`, `"Jo"`, `"Hey Joe"`, `"Jot"`, `"Jolt"`, or `"Joke"` so recipients named Joe and normal
    /// message/terminal sentences are never cancelled or stripped.
    static func stripPromptControl(_ text: String) -> String? {
        let tokens = Self.tokens(text)
        guard !tokens.isEmpty else { return nil }
        var leadOffset = 0
        while leadOffset < min(plausibleLeadTokens, tokens.count - 1),
              hesitationTokens.contains(tokens[leadOffset]) {
            leadOffset += 1
        }
        let tailCount = tokens.count - leadOffset
        if tailCount == 1, explicitRecordingStandalone.contains(tokens[leadOffset]) {
            return ""
        }
        for wake in explicitRecordingWords {
            let n = wake.count
            guard tokens.count >= n else { continue }
            let last = min(leadOffset, tokens.count - n)
            guard last >= 0 else { continue }
            for i in 0...last where Array(tokens[i..<(i + n)]) == wake {
                if i > 0 {
                    return removeLeadingTokens(count: i + n, wake: wake, from: text)
                }
                return removeWakeTokens(wake, from: text)
            }
        }
        return nil
    }

    /// nil = not addressed to JOAT; "" = the name alone; else the request.
    static func strip(_ text: String) -> String? {
        strip(text, maxStart: nil)
    }

    /// `strip`, restricted to utterances where the wake word opens the sentence.
    static func stripLeading(_ text: String) -> String? {
        strip(text, maxStart: plausibleLeadTokens)
    }

    private static func strip(_ text: String, maxStart: Int?) -> String? {
        let tokens = Self.tokens(text)
        guard !tokens.isEmpty else { return nil }

        // Count leading hesitation words ("Um, Hey Joe…", "Okay, Joe, …") up to plausibleLeadTokens.
        var leadOffset = 0
        while leadOffset < min(plausibleLeadTokens, tokens.count - 1),
              hesitationTokens.contains(tokens[leadOffset]) {
            leadOffset += 1
        }

        // 1. Standalone call ("JOAT", "Joe.", "Jo?", "Joke?", "Okay, Joe.") -> "" ("Yes?"):
        let tailCount = tokens.count - leadOffset
        if tailCount == 1, standaloneCallTokens.contains(tokens[leadOffset]) {
            return ""
        }

        // 2. Exact & anchored multi-token / unambiguous wake words:
        let candidates = words.map { ($0, false) } + anchored.map { ($0, true) }
        for (wake, atStart) in candidates {
            let n = wake.count
            guard tokens.count >= n else { continue }
            var last = atStart ? min(leadOffset, tokens.count - n) : tokens.count - n
            if let maxStart { last = min(last, maxStart) }
            guard last >= 0 else { continue }
            for i in 0...last where Array(tokens[i..<(i + n)]) == wake {
                if i > 0, atStart {
                    return removeLeadingTokens(count: i + n, wake: wake, from: text)
                }
                return removeWakeTokens(wake, from: text)
            }
        }

        // 3. Sentence-opening "Joe/Jo <request-lead> …" (with optional hesitation lead-in):
        for idx in 0...leadOffset where idx + 1 < tokens.count {
            let head = tokens[idx]
            if (head == "joe" || head == "jo"),
               joeRequestLeads.contains(tokens[idx + 1]) {
                return removeLeadingTokens(count: idx + 1, wake: [head], from: text)
            }
        }
        return nil
    }

    private static func removeLeadingTokens(count: Int, wake: [String], from text: String) -> String {
        // Strip leading hesitation + wake tokens from the front of `text`, preserving casing/punctuation of the query.
        let nsText = text as NSString
        let wordRe = try! NSRegularExpression(pattern: "[A-Za-z0-9'’]+")
        let matches = wordRe.matches(in: text, range: NSRange(location: 0, length: nsText.length))
        // Note: contractions like "what's" are 1 match in wordRe vs 2 in `[a-z0-9]+`, whereas hesitation
        // and wake words ("um", "okay", "hey", "joe") have no apostrophes (1-to-1 match).
        if count <= matches.count {
            let cutEnd = matches[count - 1].range.location + matches[count - 1].range.length
            var query = nsText.substring(from: cutEnd)
            query = query.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
            query = query.replacingOccurrences(of: "^[\\s,.:;!?'’\\-—]+", with: "", options: .regularExpression)
            while let last = query.last, " ,-—".contains(last) { query.removeLast() }
            return query
        }
        return removeWakeTokens(wake, from: text)
    }

    private static func removeWakeTokens(_ wake: [String], from text: String) -> String {
        let pattern = "\\b" + wake.map { NSRegularExpression.escapedPattern(for: $0) }
            .joined(separator: "[^A-Za-z0-9]+") + "\\b"
        var query = text.replacingOccurrences(
            of: pattern,
            with: " ",
            options: [.regularExpression, .caseInsensitive],
            range: text.range(of: pattern, options: [.regularExpression, .caseInsensitive])
        )
        query = query.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        query = query.replacingOccurrences(of: "\\s+([,.!?])", with: "$1", options: .regularExpression)
        query = query.replacingOccurrences(of: ",+([.!?])", with: "$1", options: .regularExpression)
        query = query.replacingOccurrences(of: "^[\\s,.\\-—]+", with: "", options: .regularExpression)
        while let last = query.last, " ,-—".contains(last) { query.removeLast() }
        return query
    }

    private static func tokens(_ text: String) -> [String] {
        let lower = text.lowercased()
        let regex = try! NSRegularExpression(pattern: "[a-z0-9]+")
        return regex.matches(in: lower, range: NSRange(lower.startIndex..., in: lower)).compactMap {
            Range($0.range, in: lower).map { String(lower[$0]) }
        }
    }
}
