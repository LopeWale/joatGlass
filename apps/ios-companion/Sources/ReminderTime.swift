import Foundation

/// "call mom tomorrow at 3pm" → title "Call mom", due Fri 15:00.
///
/// Apple's NSDataDetector reads absolute and day phrases ("tomorrow at 3pm",
/// "Friday at 9", "October 30 at 2:30 pm", "next Monday morning", "tonight
/// at 8"). Measured on 2026-10-22 it misses relative times ("in 20
/// minutes", "in an hour", "in 3 days", "in a week"), named times of day
/// ("this afternoon", "end of day", "after lunch"), and a bare hour ("at 5"),
/// returns noon for a day with no time, and returns today for a time already
/// past. Those cases are handled explicitly here.
enum ReminderTime {
    struct Parsed {
        let title: String
        let due: Date
        /// The wearer said a time (false: the 09:00 default was used).
        let explicitTime: Bool
    }

    /// Default hour for a reminder with a day/date but no explicit clock time.
    static let defaultHour = 9

    static let relativeMinutesHours = Grammar.regex(
        #"\b(?:in|after) (?<amount>half an hour|(?:an|one) hour|(?:a|one) minute|"#
        + Grammar.number + #" (?:minutes?|mins?|hours?))\b"#)
    static let relativeDaysWeeks = Grammar.regex(
        #"\b(?:in|after) (?<count>a|an|one|"# + Grammar.number + #") (?<unit>days?|weeks?)\b"#)
    static let namedTimeOfDay = Grammar.regex(
        #"\b(?<phrase>tomorrow afternoon|this afternoon|tomorrow evening|tomorrow night|this evening|after lunch|(?:at (?:the )?)?end of (?:the )?day|by eod)\b"#)
    static let bareHour = Grammar.regex(
        #"\b(?:at|by|around|before|for) (?<h>\d{1,2})(?::(?<m>\d{2}))?\b(?!\s*(?:am|pm|a\.m\.|p\.m\.|o'clock|\s*(?:minutes?|mins?|hours?|days?|weeks?|months?|years?)\b))"#)
    static let spokenClock = Grammar.regex(
        #"\b(?:at|by|around|before) (?<h>one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)(?:\s+(?<m>fifteen|thirty|forty[-\s]?five|o'clock))?(?:\s*(?<ampm>am|pm|a\.m\.|p\.m\.|in the morning|in the afternoon|in the evening|at night))?\b"#)
    static let timeWords = Grammar.regex(
        #"\d{1,2}(?::\d{2})?\s*(?:am|pm|a\.m\.|p\.m\.)|\d{1,2}:\d{2}|\bnoon\b|\bmidnight\b|\bmorning\b|\bafternoon\b|\bevening\b|\btonight\b|\b(?:at|by|around|before|for) \d{1,2}\b(?!\s*(?:minutes?|mins?|hours?|days?|weeks?|months?|years?)\b)|\b(?:at|by|around|before) (?:one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve)\b|o'clock"#)
    static let dateWords = Grammar.regex(
        #"\b(?:today|tomorrow|tonight|next|this|mon(?:day)?|tue(?:s|sday)?|wed(?:nesday)?|thu(?:rs|rsday)?|fri(?:day)?|sat(?:urday)?|sun(?:day)?|jan(?:uary)?|feb(?:ruary)?|mar(?:ch)?|apr(?:il)?|may|june?|july?|aug(?:ust)?|sep(?:t|tember)?|oct(?:ober)?|nov(?:ember)?|dec(?:ember)?|\d{1,2}/\d{1,2})\b"#)

    private static let explicitNoDateSet: Set<String> = [
        "no date", "no due date", "no time", "without a date", "without a due date",
        "without a time", "none", "anytime", "any time", "someday", "undated", "whenever",
    ]
    private static let inlineNoDateSuffix = try! NSRegularExpression(
        pattern: #"\s+(?:with\s+no\s+(?:due\s+)?(?:date|time)|without\s+a\s+(?:due\s+)?(?:date|time)|no\s+due\s+date|no\s+date|undated|for\s+anytime)\s*$"#,
        options: [.caseInsensitive]
    )
    private static let listPhraseRe = try! NSRegularExpression(
        pattern: #"(?:^|\s)(?:in|to|on)\s+(?:my\s+|the\s+)?(?<list>[A-Za-z0-9 _'-]{1,40}?)\s+list(?=\s|$|[,.!?])"#,
        options: [.caseInsensitive]
    )

    static func isExplicitNoDate(_ raw: String) -> Bool {
        let norm = Grammar.normalize(raw)
        return explicitNoDateSet.contains(norm)
    }

    /// Extracts the clean reminder title when the utterance explicitly asks for an undated reminder
    /// (e.g. `"buy AA batteries with no due date"` -> `"Buy AA batteries"`).
    static func parseNoDateTitle(_ rest: String) -> String? {
        let trimmed = rest.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: ".,!?"))
        let range = NSRange(trimmed.startIndex..., in: trimmed)
        guard let m = inlineNoDateSuffix.firstMatch(in: trimmed, range: range),
              let swiftRange = Range(m.range, in: trimmed) else {
            return nil
        }
        var stripped = trimmed
        stripped.replaceSubrange(swiftRange, with: "")
        let cleaned = cleanTitle(stripped)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Extracts an explicit list phrase like `"in my Groceries list"` or `"in Groceries"`
    /// when it matches one of `availableLists`.
    static func extractListHint(_ text: String, availableLists: [String]) -> (cleaned: String, listName: String?) {
        guard !availableLists.isEmpty else { return (text, nil) }
        // Sort longest-first, preferring non-default specific lists before generic "Reminders".
        let ordered = availableLists.sorted { a, b in
            if (a.caseInsensitiveCompare("Reminders") == .orderedSame) != (b.caseInsensitiveCompare("Reminders") == .orderedSame) {
                return a.caseInsensitiveCompare("Reminders") != .orderedSame
            }
            return a.count > b.count
        }
        for listName in ordered {
            let escaped = NSRegularExpression.escapedPattern(for: listName)
            // Require trailing "list" when the list itself is named "Reminders" so "remind me..." never self-matches.
            let requireListWord = listName.caseInsensitiveCompare("Reminders") == .orderedSame
            let suffix = requireListWord ? #"\s+list"# : #"(?:\s+list)?"#
            let pat = #"(?:^|\s)(?:in|to|on)\s+(?:my\s+|the\s+)?"# + escaped + suffix + #"(?=\s|$|[,.!?])"#
            guard let re = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]) else { continue }
            let nsRange = NSRange(text.startIndex..., in: text)
            if let m = re.firstMatch(in: text, range: nsRange),
               let wholeRange = Range(m.range, in: text) {
                var copy = text
                copy.replaceSubrange(wholeRange, with: " ")
                let collapsed = copy.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
                return (collapsed, listName)
            }
        }
        return (text, nil)
    }

    /// `rest` is what followed "remind me (to)". nil when no time was said.
    static func parse(_ rest: String, now: Date = Date(), calendar: Calendar = .current) -> Parsed? {
        let lower = rest.lowercased()

        // 1a. Relative minutes / hours: "in 20 minutes", "in an hour".
        if let m = relativeMinutesHours.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
           let r = Range(m.range(withName: "amount"), in: lower) {
            let amount = String(lower[r])
            let minutes: Int?
            if amount == "a minute" || amount == "one minute" {
                minutes = 1
            } else {
                minutes = Grammar.durationMinutes(amount)
            }
            if let minutes, minutes > 0, let whole = Range(m.range, in: rest) {
                return Parsed(title: cleanTitle(rest.replacingCharacters(in: whole, with: " ")),
                              due: now.addingTimeInterval(Double(minutes) * 60), explicitTime: true)
            }
        }

        // 1b. Relative days / weeks: "in 3 days", "in a week", "in 2 weeks at 2pm".
        if let m = relativeDaysWeeks.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
           let countRange = Range(m.range(withName: "count"), in: lower),
           let unitRange = Range(m.range(withName: "unit"), in: lower),
           let whole = Range(m.range, in: rest) {
            let countToken = String(lower[countRange])
            let unitToken = String(lower[unitRange])
            let baseCount: Int? = (countToken == "a" || countToken == "an" || countToken == "one")
                ? 1
                : Grammar.spokenNumber(countToken)
            if let n = baseCount, n > 0 {
                let dayOffset = unitToken.hasPrefix("week") ? n * 7 : n
                let targetDay = calendar.date(byAdding: .day, value: dayOffset, to: calendar.startOfDay(for: now)) ?? now
                let remainder = rest.replacingCharacters(in: whole, with: " ")
                // Check if a clock time ("at 2pm") was also spoken alongside the relative day/week
                if let subTime = parse(remainder, now: now, calendar: calendar), subTime.explicitTime {
                    let hm = calendar.dateComponents([.hour, .minute], from: subTime.due)
                    if let combined = calendar.date(bySettingHour: hm.hour ?? defaultHour, minute: hm.minute ?? 0, second: 0, of: targetDay) {
                        return Parsed(title: subTime.title, due: combined, explicitTime: true)
                    }
                }
                if let nineAM = calendar.date(bySettingHour: defaultHour, minute: 0, second: 0, of: targetDay) {
                    return Parsed(title: cleanTitle(remainder), due: nineAM, explicitTime: false)
                }
            }
        }

        // 2. Named times of day ("this afternoon", "tomorrow evening", "after lunch", "end of day").
        if let m = namedTimeOfDay.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
           let pRange = Range(m.range(withName: "phrase"), in: lower),
           let whole = Range(m.range, in: rest) {
            let phrase = String(lower[pRange])
            let targetHour: Int
            let forceTomorrow: Bool
            let allowRollTomorrow: Bool
            switch phrase {
            case "tomorrow afternoon":
                targetHour = 15; forceTomorrow = true; allowRollTomorrow = false
            case "this afternoon":
                targetHour = 15; forceTomorrow = false; allowRollTomorrow = false
            case "tomorrow evening", "tomorrow night":
                targetHour = 19; forceTomorrow = true; allowRollTomorrow = false
            case "this evening":
                targetHour = 19; forceTomorrow = false; allowRollTomorrow = false
            case "after lunch":
                targetHour = 13; forceTomorrow = false; allowRollTomorrow = true
            default: // end of day / by eod
                targetHour = 17; forceTomorrow = false; allowRollTomorrow = true
            }
            let baseDay = forceTomorrow ? (calendar.date(byAdding: .day, value: 1, to: now) ?? now) : now
            if var candidate = calendar.date(bySettingHour: targetHour, minute: 0, second: 0, of: baseDay) {
                if candidate <= now && allowRollTomorrow {
                    candidate = calendar.date(byAdding: .day, value: 1, to: candidate) ?? candidate
                }
                if candidate > now {
                    return Parsed(title: cleanTitle(rest.replacingCharacters(in: whole, with: " ")),
                                  due: candidate, explicitTime: true)
                }
            }
        }

        // 3. Apple's detector: days, dates and clock times.
        if let det = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue),
           let m = det.firstMatch(in: rest, range: NSRange(rest.startIndex..., in: rest)),
           var due = m.date, let whole = Range(m.range, in: rest) {
            let said = rest[whole].lowercased()
            let hasTime = timeWords.firstMatch(in: said, range: NSRange(said.startIndex..., in: said)) != nil
            let hasDate = dateWords.firstMatch(in: said, range: NSRange(said.startIndex..., in: said)) != nil
            if !hasTime {
                due = calendar.date(bySettingHour: defaultHour, minute: 0, second: 0, of: due) ?? due
            }
            if due <= now && !hasDate {
                due = calendar.date(byAdding: .day, value: 1, to: due) ?? due
            }
            guard due > now else { return nil }   // "today" with 09:00 already gone: ask
            return Parsed(title: cleanTitle(rest.replacingCharacters(in: whole, with: " ")),
                          due: due, explicitTime: hasTime)
        }

        // 4. A bare hour, "at 5": 1-6 read as afternoon, 7-11 the next one
        //    coming, 12 as noon. The confirmation shows the time chosen.
        if let m = bareHour.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
           let hr = Range(m.range(withName: "h"), in: lower), var hour = Int(lower[hr]), (1...12).contains(hour) {
            let minute = Range(m.range(withName: "m"), in: lower).flatMap { Int(lower[$0]) } ?? 0
            guard minute < 60 else { return nil }
            if (1...6).contains(hour) { hour += 12 }
            func at(_ h: Int, dayOffset: Int) -> Date? {
                let day = calendar.date(byAdding: .day, value: dayOffset, to: now)!
                return calendar.date(bySettingHour: h, minute: minute, second: 0, of: day)
            }
            var due = at(hour, dayOffset: 0)!
            if due <= now, (7...11).contains(hour), let pm = at(hour + 12, dayOffset: 0), pm > now { due = pm }
            if due <= now { due = at(hour, dayOffset: 1)! }
            guard let whole = Range(m.range, in: rest) else { return nil }
            return Parsed(title: cleanTitle(rest.replacingCharacters(in: whole, with: " ")),
                          due: due, explicitTime: true)
        }

        // 5. Spoken clock words: "at ten", "at ten thirty", "by nine fifteen".
        if let m = spokenClock.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
           let hr = Range(m.range(withName: "h"), in: lower),
           var hour = Grammar.spokenNumber(String(lower[hr])),
           (1...12).contains(hour) {
            let minToken = Range(m.range(withName: "m"), in: lower).map { String(lower[$0]) } ?? ""
            let minute: Int
            switch minToken.replacingOccurrences(of: "-", with: " ") {
            case "fifteen": minute = 15
            case "thirty": minute = 30
            case "forty five": minute = 45
            default: minute = 0
            }
            let ampm = Range(m.range(withName: "ampm"), in: lower).map { String(lower[$0]) } ?? ""
            if ampm.contains("pm") || ampm.contains("p.m") || ampm.contains("afternoon") || ampm.contains("evening") || ampm.contains("night") {
                if hour < 12 { hour += 12 }
            } else if ampm.contains("am") || ampm.contains("a.m") || ampm.contains("morning") {
                if hour == 12 { hour = 0 }
            } else if (1...6).contains(hour) {
                hour += 12
            }
            func at(_ h: Int, dayOffset: Int) -> Date? {
                let day = calendar.date(byAdding: .day, value: dayOffset, to: now)!
                return calendar.date(bySettingHour: h, minute: minute, second: 0, of: day)
            }
            var due = at(hour, dayOffset: 0)!
            if due <= now, ampm.isEmpty, (7...11).contains(hour), let pm = at(hour + 12, dayOffset: 0), pm > now {
                due = pm
            }
            if due <= now { due = at(hour, dayOffset: 1)! }
            guard let whole = Range(m.range, in: rest) else { return nil }
            return Parsed(title: cleanTitle(rest.replacingCharacters(in: whole, with: " ")),
                          due: due, explicitTime: true)
        }
        return nil
    }

    /// What is left once the time is gone: "to call mom  " → "Call mom".
    static func cleanTitle(_ text: String) -> String {
        var t = text.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        // "at 5pm to call mom": the detector takes "5pm" and leaves "at".
        let leading = ["to ", "that ", "about ", "for ", "at ", "on ", "by "]
        let trailing = [" at", " on", " by", " in", " for", " to", " and", ","]
        var changed = true
        while changed {
            changed = false
            t = t.trimmingCharacters(in: CharacterSet(charactersIn: " ,.;:!?"))
            for l in leading where t.lowercased().hasPrefix(l) { t = String(t.dropFirst(l.count)); changed = true }
            for s in trailing where t.lowercased().hasSuffix(s) { t = String(t.dropLast(s.count)); changed = true }
        }
        guard let first = t.first else { return t }
        return first.uppercased() + t.dropFirst()
    }
}
