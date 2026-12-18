import Foundation
import Speech

/// Teaches Apple's dictation engine the assistant's name, the way the
/// wearer says it: a custom language model (iOS 17+) with a custom
/// pronunciation for "JOAT" and weighted phrases that use it.
///
/// Apple: SFCustomLanguageModelData (CustomPronunciation, PhraseCount,
/// export(to:)), SFSpeechLanguageModel.prepareCustomLanguageModel, and
/// DictationTranscriber.ContentHint.customizedLanguage(modelConfiguration:).
///
/// Every pronunciation ends in /t/. None ends in /k/, so "joke" stays
/// "joke" and "that's a joke" cannot wake JOAT.
enum NameModel {
    static let usesPersistentCache = true
    private static let cacheLock = NSLock()
    private static var cachedConfiguration: SFSpeechLanguageModel.Configuration?

    /// X-SAMPA spellings of "JOAT" in Apple's en-US inventory
    /// (`supportedPhonemes`, logged at startup): there "o" is the GOAT vowel,
    /// the "oh" glide as in "go", and "O" the open o; a leading `"` marks
    /// primary stress. Unstressed and stressed forms of both. Every one ends
    /// in /t/, so "Joe" and "joke" stay what they are.
    /// (Run 1 also tried the textbook spellings "oU", "@U", "o:", which are
    /// not in Apple's inventory and were dropped.)
    /// "A" (lot) and "U" (foot) cover accents that shorten or round the vowel.
    static let pronunciations = [#"dZ "o t"#, #"dZ "O t"#, "dZ o t", "dZ O t", #"dZ "A t"#, #"dZ "U t"#]

    /// Phrases the wearer actually says, weighted toward the name.
    static let phrases: [(String, Int)] = [
        ("Hey JOAT", 600), ("JOAT", 600),
        ("Hey JOAT what time is it", 60), ("JOAT what time is it", 60),
        ("Hey JOAT what is my location", 60), ("JOAT what is my current location", 60),
        ("Hey JOAT remind me to", 60), ("JOAT remind me to", 100), ("JOAT remind me to call", 60),
        ("Hey JOAT text", 80), ("JOAT text", 80),
        ("Hey JOAT send a message to", 60), ("JOAT send a message to", 60),
        ("Hey JOAT reply", 60), ("JOAT reply", 60),
        ("Hey JOAT open quick notes", 10), ("JOAT open agent terminal", 10),
        ("JOAT what's on my calendar today", 10), ("Hey JOAT read my messages", 10),
    ]

    static func prepare() async -> SFSpeechLanguageModel.Configuration? {
        cacheLock.lock()
        if let existing = cachedConfiguration {
            cacheLock.unlock()
            return existing
        }
        cacheLock.unlock()

        let locale = Locale(identifier: "en-US")
        let supported = Set(SFCustomLanguageModelData.supportedPhonemes(locale: locale))
        Log.add("name model: \(supported.count) supported X-SAMPA symbols: \(supported.sorted().joined(separator: " "))")
        let usable = pronunciations.filter {
            $0.split(separator: " ").allSatisfy { supported.contains(String($0)) }
        }
        Log.add("name model: JOAT pronunciations used \(usable), dropped \(pronunciations.filter { !usable.contains($0) })")

        let data = SFCustomLanguageModelData(locale: locale, identifier: "com.joat.brain.name", version: "5")
        if !usable.isEmpty {
            data.insert(term: SFCustomLanguageModelData.CustomPronunciation(grapheme: "JOAT", phonemes: usable))
        }
        for (phrase, count) in phrases {
            data.insert(phraseCount: SFCustomLanguageModelData.PhraseCount(phrase: phrase, count: count))
        }

        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("joat-name-model-v5", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dataURL = dir.appendingPathComponent("training.bin")
        let lmURL = dir.appendingPathComponent("model.lm")
        let vocabURL = dir.appendingPathComponent("model.vocab")
        let config = SFSpeechLanguageModel.Configuration(
            languageModel: lmURL,
            vocabulary: vocabURL)
        let started = Date()
        do {
            if !FileManager.default.fileExists(atPath: dataURL.path) {
                try await data.export(to: dataURL)
            }
            let prepared = await withTaskGroup(of: Result<Void, Error>?.self) { group -> Bool in
                group.addTask {
                    do {
                        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
                            SFSpeechLanguageModel.prepareCustomLanguageModel(
                                for: dataURL, clientIdentifier: "com.joat.brain",
                                configuration: config, ignoresCache: false
                            ) { error in
                                if let error { c.resume(throwing: error) } else { c.resume() }
                            }
                        }
                        return .success(())
                    } catch {
                        return .failure(error)
                    }
                }
                group.addTask {
                    try? await Task.sleep(nanoseconds: 3_500_000_000)
                    return nil
                }
                let first = await group.next() ?? nil
                group.cancelAll()
                switch first {
                case .some(.success):
                    return true
                case .some(.failure(let err)):
                    Log.add("name model failed: \(err)")
                    return false
                case .none:
                    Log.add("name model timed out after 3500 ms; continuing without custom pronunciation")
                    return false
                }
            }
            guard prepared else { return nil }
            cacheLock.lock()
            cachedConfiguration = config
            cacheLock.unlock()
            Log.add("name model ready in \(Int(Date().timeIntervalSince(started) * 1000)) ms")
            return config
        } catch {
            Log.add("name model failed: \(error)")
            return nil
        }
    }
}
