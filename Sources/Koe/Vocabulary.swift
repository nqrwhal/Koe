#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// Terms Koe should spell right, from two lists:
/// - **yours**, in ~/Library/Application Support/Koe/vocabulary.txt. Koe checks for these even when
///   both recognizers agree on something close ("whisper flow" → "Wispr Flow").
/// - **built-in** developer and AI tooling. Used for exact spellings (see ``Speller``) and to settle
///   words the recognizers disagree on, never to change words they both heard, so a plain sentence
///   about a "studio" can't turn into one about "LM Studio".
enum Vocabulary {
    static let url = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("Koe/vocabulary.txt")

    private static let personalTemplate = """
        # Your own words and names, one per line (or comma-separated).
        # Koe spells these your way even when both recognizers agree on something close,
        # e.g. "whisper flow" becomes "Wispr Flow". Developer and AI tooling is built in.
        Koe
        Wispr Flow
        Qwen
        """

    static let builtIn = parse("""
        Claude, Claude Code, Anthropic, OpenAI, ChatGPT, GPT, Codex, Gemini, Copilot, GitHub Copilot, Cursor, Windsurf
        Ollama, LM Studio, llama.cpp, MLX, Hugging Face, Transformers, LangChain, LlamaIndex, vLLM, PyTorch, TensorFlow, JAX
        CUDA, Core ML, Metal, Whisper, Parakeet, Qwen, Gemma, Llama, Mistral, DeepSeek, Grok, Perplexity, Midjourney, ComfyUI
        LLM, MCP, MCP server, RAG, embeddings, vector database, pgvector, Pinecone, LoRA, fine-tune, quantization, tokenizer
        subagent, prompt caching, Stable Diffusion
        Python, TypeScript, JavaScript, Rust, Go, Swift, SwiftUI, Kotlin, Node.js, Bun, Deno, React, React Native, Next.js, Vite
        Svelte, SvelteKit, Vue, Nuxt, Astro, Remix, Expo, Flutter, Tauri, Electron, Tailwind, shadcn, Radix, Zod, tRPC, Prisma
        Drizzle, webpack
        Homebrew, npm, pnpm, Yarn, uv, pip, Poetry, conda, Cargo, Xcode, Swift Package Manager, Jupyter, tmux, zsh, Neovim, Vim
        Ghostty, iTerm, Warp, Raycast, VS Code, Zed, Linear, Jira, Notion, Figma, Slack, Discord, Postman, curl, jq, ripgrep, fzf
        GitHub, GitHub Actions, GitLab, rebase, monorepo, repo, PR, CI/CD, CI, lint, ESLint, Prettier, pytest, Jest, Vitest
        Playwright
        Docker, Dockerfile, Docker Compose, Kubernetes, kubectl, k8s, Helm, Terraform, Pulumi, AWS, GCP, Azure, S3, EC2, ECR
        IAM, VPC, ALB, Lambda, Cloudflare, Cloudflare Workers, Wrangler, Vercel, Netlify, Fly.io, Railway, Render, Supabase
        Firebase, Neon, nginx, Postgres, PostgreSQL, MySQL, SQLite, DuckDB, ClickHouse, Redis, MongoDB, DynamoDB, Kafka
        RabbitMQ, Elasticsearch, Sentry, Datadog, Grafana, Prometheus, OpenTelemetry
        API, REST, GraphQL, gRPC, WebSocket, JSON, YAML, TOML, HTTP, HTTPS, CORS, OAuth, OIDC, JWT, SSO, SAML, SSH, TLS, DNS
        ASCII, Unicode, UTF-8
        CDN, SDK, CLI, env, stdin, stdout, stderr, localhost, regex, cron, async, await, webhook, useEffect, useState
        idempotency key, exponential backoff
        """)

    /// Your list, created with a few examples the first time.
    static func loadPersonal() -> [String] {
        if !FileManager.default.fileExists(atPath: url.path) {
            try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? personalTemplate.write(to: url, atomically: true, encoding: .utf8)
        }
        return parse((try? String(contentsOf: url, encoding: .utf8)) ?? personalTemplate)
    }

    static func savePersonal(_ terms: [String]) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let cleaned = terms.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let body = """
            # Your own words and names, one per line (or comma-separated).
            # Koe spells these your way even when both recognizers agree on something close,
            # e.g. "whisper flow" becomes "Wispr Flow". Developer and AI tooling is built in.
            """ + "\n" + cleaned.joined(separator: "\n") + "\n"
        try? body.write(to: url, atomically: true, encoding: .utf8)
    }

    static func parse(_ text: String) -> [String] {
        text.split(separator: "\n")
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
            .flatMap { $0.split(separator: ",") }
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// A fuzzy spelling may not absorb the next ordinary word. Prefer
    /// "Wispr Flow" over "Wispr Flow on" even when both pass the cutoff.
    static func hasCloserSubspan(_ words: ArraySlice<String>, target: String) -> Bool {
        guard words.count > 1 else { return false }
        let score = similarity(letters(words.joined()), target)
        return similarity(letters(words.dropFirst().joined()), target) >= score ||
               similarity(letters(words.dropLast().joined()), target) >= score
    }

    /// A span of words that almost spells a term but not exactly, e.g. "whisper flow" for "Wispr Flow",
    /// or matches a screen/cursor context term phonetically ("image" -> "Immich", "queue" -> "Kueue").
    /// Both recognizers can agree on such a mistake, so it still needs Fuser's judgment.
    static func nearMiss(
        in words: [String],
        terms: [String],
        contextTerms: [String] = [],
        allowSingleEnglishHomophones: Bool = true
    ) -> (Range<Int>, String)? {
        guard !words.isEmpty else { return nil }
        for term in terms {
            let target = letters(term)
            guard target.count >= 4 else { continue }
            // Casing alone only matters for terms like "GitHub" or "JSON", not "Swift" or "react".
            let distinctiveCase = term != term.lowercased() && term != term.capitalized
            let n = term.split(separator: " ").count
            for size in max(1, n - 1)...(n + 1) where size <= words.count {
                for start in 0...(words.count - size) {
                    let window = words[start..<start + size].joined(separator: " ")
                    let core = window.trimmingCharacters(in: .punctuationCharacters)
                    let candidate = letters(window)
                    // Fuzzy matches only for longer terms: one edit turns "just" into "Rust".
                    let fuzzy = target.count >= 6 && similarity(candidate, target) >= 0.75
                    if candidate == target ? distinctiveCase && core != term : fuzzy {
                        let slice = words[start..<start + size]
                        if slice.dropLast().contains(where: { $0.last.map { ".,?!;:".contains($0) } == true }) { continue }
                        if hasCloserSubspan(slice, target: target) { continue }
                        return (start..<start + size, term)
                    }
                }
            }
        }

        for term in contextTerms {
            let target = letters(term)
            let targetPhonetic = phoneticKey(term)
            guard target.count >= 4, targetPhonetic.count >= 2 else { continue }
            let n = max(1, term.split(whereSeparator: { $0.isWhitespace || $0 == "." || $0 == "_" || $0 == "-" || $0 == "/" }).count)
            let maxSize = min(words.count, max(3, n + 1))
            guard maxSize >= 1 else { continue }
            for size in 1...maxSize where size <= words.count {
                for start in 0...(words.count - size) {
                    let windowSlice = words[start..<start + size]
                    if windowSlice.dropLast().contains(where: { $0.last.map { ".,?!;:".contains($0) } ?? false }) { continue }
                    let window = windowSlice.joined(separator: " ")
                    let core = window.trimmingCharacters(in: .punctuationCharacters)
                    guard core != term else { continue }
                    let candidate = letters(window)
                    guard !candidate.isEmpty else { continue }
                    if !allowSingleEnglishHomophones && size == 1 && isDictionaryWord(candidate) && candidate != target {
                        continue
                    }

                    let candPhonetic = phoneticKey(window)
                    let phoneticExact = candPhonetic == targetPhonetic && abs(candidate.count - target.count) <= 3
                    let phoneticClose = targetPhonetic.count >= 4
                        && candPhonetic.count >= 4
                        && similarity(candPhonetic, targetPhonetic) >= 0.80
                        && abs(candidate.count - target.count) <= 3
                    let editClose = target.count >= 5 && similarity(candidate, target) >= 0.78
                    // A short prefix can disappear in noise ("pgvector"
                    // heard as "vector"). Only offer this as a semantic
                    // hint when a matching tool name is actually on screen.
                    let lostPrefix = allowSingleEnglishHomophones && size == 1 && n == 1
                        && candidate.count >= 6 && (1...2).contains(target.count - candidate.count)
                        && target.hasSuffix(candidate) && isDictionaryWord(candidate)
                    let exactCaseDiff = candidate == target && term != term.lowercased() && core != term
                    if exactCaseDiff || phoneticExact || phoneticClose || editClose || lostPrefix {
                        if hasCloserSubspan(windowSlice, target: target) { continue }
                        return (start..<start + size, term)
                    }
                }
            }
        }
        return nil
    }

    /// The few terms that could be what the speaker said, judged by spelling or phonetic skeleton against
    /// `texts`. Fuser only sees these, so a long vocabulary costs nothing and can't tempt it into
    /// swapping in an unrelated term.
    static func relevant(
        to texts: [String],
        personal: [String],
        context: [String] = [],
        builtIn: [String],
        limit: Int = 15,
        minimumSimilarity: Double = 0
    ) -> [String] {
        var windows: [(letters: String, phonetic: String)] = []
        var seenWindows = Set<String>()
        for text in texts {
            let words = text.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map { letters(String($0)) }.filter { !$0.isEmpty }
            for size in 1...3 where size <= words.count {
                for start in 0...(words.count - size) {
                    let joined = words[start..<start + size].joined()
                    if seenWindows.insert(joined).inserted {
                        windows.append((joined, phoneticKey(words[start..<start + size].joined(separator: " "))))
                    }
                }
            }
        }
        var scored: [(term: String, score: Double)] = []
        var seenTerms = Set<String>()
        for (terms, threshold, bonus) in [(context, 0.5, 0.05), (personal, 0.5, 0.03), (builtIn, 0.55, 0.0)] {
            for term in terms {
                guard seenTerms.insert(term.lowercased()).inserted else { continue }
                let target = letters(term)
                let targetPhonetic = phoneticKey(term)
                if windows.contains(where: { $0.letters == target }) {
                    scored.append((term, 1.0 + bonus))
                } else if target.count >= 4 {
                    var bestScore = 0.0
                    for w in windows {
                        if abs(w.letters.count - target.count) <= 3 {
                            let sim = similarity(w.letters, target)
                            if sim >= threshold { bestScore = max(bestScore, sim) }
                        }
                        if targetPhonetic.count >= 2 && w.phonetic == targetPhonetic && abs(w.letters.count - target.count) <= 3 {
                            bestScore = max(bestScore, 0.88)
                        } else if targetPhonetic.count >= 3 && abs(w.phonetic.count - targetPhonetic.count) <= 2 {
                            let pSim = similarity(w.phonetic, targetPhonetic)
                            if pSim >= 0.78 && abs(w.letters.count - target.count) <= 3 {
                                bestScore = max(bestScore, pSim * 0.92)
                            }
                        }
                    }
                    if bestScore >= max(threshold, minimumSimilarity) {
                        scored.append((term, bestScore + bonus))
                    }
                }
            }
        }
        return scored.sorted { $0.score > $1.score }.prefix(limit).map(\.term)
    }

    static func letters(_ s: String) -> String {
        String(s.lowercased().filter { $0.isLetter || $0.isNumber })
    }

    #if os(macOS)
    private static let dictionaryWords: Set<String> = {
        guard let raw = try? String(contentsOfFile: "/usr/share/dict/words", encoding: .utf8) else {
            return []
        }
        var set = Set<String>()
        set.reserveCapacity(240_000)
        for line in raw.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !trimmed.isEmpty { set.insert(trimmed) }
        }
        return set
    }()

    private static let modernEnglishWords: Set<String> = [
        "benchmark", "benchmarks", "benchmarking", "checklist", "workflow", "workflows",
        "backend", "frontend", "fullstack", "refactor", "onboarding", "roadmap",
        "timeline", "standup", "runbook", "codebase", "microservice", "microservices",
        "webhook", "webhooks", "metadata", "dropdown", "sidebar", "tooltip", "checkbox",
        "workspace", "workspaces", "screenshot", "screenshots", "upload", "download",
        "streaming", "latency", "throughput", "caching", "indexing", "timeout",
        "timeouts", "rollback",
    ]

    static func isDictionaryWord(_ word: String) -> Bool {
        let lower = word.lowercased().trimmingCharacters(in: .punctuationCharacters)
        guard !lower.isEmpty else { return false }
        if dictionaryWords.contains(lower) || modernEnglishWords.contains(lower) { return true }
        for suffix in ["s", "es", "ed", "ing", "er", "ers", "ly"] where lower.count > suffix.count + 2 {
            if lower.hasSuffix(suffix) {
                let stem = String(lower.dropLast(suffix.count))
                if dictionaryWords.contains(stem) || dictionaryWords.contains(stem + "e") {
                    return true
                }
            }
        }
        return false
    }
    #else
    static func isDictionaryWord(_ word: String) -> Bool { false }
    #endif

    /// Lightweight English phonetic skeleton for resolving ASR homophones ("image" <-> "Immich",
    /// "queue" <-> "Kueue", "pedantic" <-> "Pydantic", "open sense" <-> "OPNSense", "rock em" <-> "ROCm").
    static func phoneticKey(_ s: String) -> String {
        let lower = s.lowercased()
        let words = lower.split(whereSeparator: { !$0.isLetter && !$0.isNumber }).map(String.init)
        guard !words.isEmpty else { return "" }

        var out = ""
        for (wordIdx, word) in words.enumerated() {
            let chars = Array(word)
            var skel = ""
            var i = 0
            while i < chars.count {
                let c = chars[i]
                if c.isNumber {
                    skel.append(c)
                    i += 1
                    continue
                }
                let next: Character? = i + 1 < chars.count ? chars[i + 1] : nil
                let next2: Character? = i + 2 < chars.count ? chars[i + 2] : nil
                let isFirst = (wordIdx == 0 && i == 0)

                if i == 0 && ((c == "k" && next == "n") || (c == "w" && next == "r") || (c == "g" && next == "n") || (c == "p" && next == "n")) {
                    i += 1
                    continue
                }
                if c == "p" && next == "h" {
                    skel.append("f"); i += 2; continue
                }
                if c == "t" && next == "c" && next2 == "h" {
                    skel.append("J"); i += 3; continue
                }
                if (c == "c" && next == "h") || (c == "s" && next == "h") || (c == "d" && next == "g") {
                    skel.append("J"); i += 2; continue
                }
                if c == "g" && next == "h" {
                    i += 2; continue
                }
                if c == "q" && next == "u" {
                    skel.append("k")
                    if i + 2 < chars.count {
                        // Preserve trailing u class if word is essentially consonant-free after "qu" (e.g. "queue" -> "ku")
                        let rest = chars[(i + 2)...]
                        if rest.allSatisfy({ "aeiouy".contains($0) }) {
                            skel.append("u")
                            i = chars.count
                            continue
                        }
                    }
                    i += 2
                    continue
                }
                if c == "c" && next == "k" {
                    skel.append("k"); i += 2; continue
                }
                if c == "g", let next, "eiy".contains(next) {
                    skel.append("J"); i += 1; continue
                }
                if c == "c", let next, "eiy".contains(next) {
                    skel.append("s"); i += 1; continue
                }
                if c == "c" || c == "q" {
                    skel.append("k"); i += 1; continue
                }
                if c == "z" {
                    skel.append("s"); i += 1; continue
                }
                if c == "x" {
                    skel.append("ks"); i += 1; continue
                }
                if c == "j" {
                    skel.append("J"); i += 1; continue
                }
                if "aeiouy".contains(c) {
                    if isFirst {
                        let mapped: Character = "eiy".contains(c) ? "i" : c
                        skel.append(mapped)
                    } else if wordIdx == words.count - 1 && skel.count == 1 && i == chars.count - 1 {
                        let mapped: Character = "eiy".contains(c) ? "i" : c
                        skel.append(mapped)
                    } else if wordIdx == words.count - 1 && skel == "k" && c == "u" && chars[(i + 1)...].allSatisfy({ "aeiouy".contains($0) }) {
                        // Matches "Kueue" -> "ku"
                        skel.append("u")
                        i = chars.count
                        continue
                    }
                    i += 1
                    continue
                }
                skel.append(c)
                i += 1
            }
            out += skel
        }

        // Collapse consecutive duplicates ("mm" -> "m", "ss" -> "s")
        var collapsed = ""
        for ch in out where collapsed.last != ch {
            collapsed.append(ch)
        }
        return collapsed
    }

    /// 1 − normalized edit distance.
    static func similarity(_ a: String, _ b: String) -> Double {
        let a = Array(a), b = Array(b)
        var row = Array(0...b.count)
        for i in 1...max(a.count, 1) where !a.isEmpty {
            var prev = row[0]
            row[0] = i
            for j in 1...max(b.count, 1) where !b.isEmpty {
                let current = row[j]
                row[j] = min(row[j] + 1, row[j - 1] + 1, prev + (a[i - 1] == b[j - 1] ? 0 : 1))
                prev = current
            }
        }
        return 1 - Double(row[b.count]) / Double(max(a.count, b.count, 1))
    }
}

/// Free spelling fixes applied to both transcripts before they're compared. Common jargon then
/// needs no LLM, and the recognizers agree more often, which keeps dictations on the fast path:
/// - spelled-out letters become an acronym: "J W T" → "JWT", "m. c. p." → "MCP";
/// - words whose letters exactly match a term with its own casing take that spelling:
///   "github" → "GitHub", "grpc" → "gRPC", "next js" → "Next.js";
/// - high-confidence matches against the user's personal vocabulary ("whisper flow" → "Wispr Flow")
///   are fixed deterministically even in ANE-only mode.
struct Speller {
    private var spellings: [String: (term: String, words: Set<Int>)] = [:]  // keyed by letters
    private let personalRules: [(term: String, letters: String, wordCount: Int, allowSingleEnglish: Bool, isContextOnly: Bool)]

    /// Call on the main thread (it consults the system spell checker).
    init(terms: [String], personal: [String] = []) {
        #if os(macOS)
        let checker = NSSpellChecker.shared
        #else
        let checker = UITextChecker()
        #endif
        func isEnglishWord(_ word: String) -> Bool {
            #if os(macOS)
            return checker.checkSpelling(of: word, startingAt: 0, language: "en", wrap: false,
                                         inSpellDocumentWithTag: 0, wordCount: nil).location == NSNotFound
            #else
            return checker.rangeOfMisspelledWord(
                in: word, range: NSRange(location: 0, length: word.utf16.count),
                startingAt: 0, wrap: false, language: "en").location == NSNotFound
            #endif
        }

        for term in terms {
            let letters = Vocabulary.letters(term)
            // A doubled consonant in a product name is inaudible. Accept
            // a single consonant only if that spelling isn't a real word.
            if letters.count >= 6, term.first?.isUppercase == true, term.allSatisfy(\.isLetter),
               !isEnglishWord(letters) {
                let chars = Array(letters)
                for i in 1..<chars.count where chars[i] == chars[i - 1] && !"aeiou".contains(chars[i]) {
                    let alternate = String(chars[..<i] + chars[(i + 1)...])
                    if spellings[alternate] == nil, !isEnglishWord(alternate) {
                        spellings[alternate] = (term, [1])
                    }
                }
            }
            guard letters.count >= 3, term != term.lowercased(), term != term.capitalized,
                  spellings[letters] == nil else { continue }
            guard !isEnglishWord(letters) else { continue }
            let count = term.split(separator: " ").count
            // "Next.js" and "CI/CD" are spoken as two words ("next js", "ci cd").
            spellings[letters] = (term, term.contains(where: { $0 == "." || $0 == "/" }) ? [count, count + 1] : [count])
        }

        var rules: [(term: String, letters: String, wordCount: Int, allowSingleEnglish: Bool, isContextOnly: Bool)] = []
        for term in personal {
            let letters = Vocabulary.letters(term)
            guard letters.count >= 2 else { continue }
            let wordCount = max(1, term.split(separator: " ").count)
            let allowSingleEnglish = !isEnglishWord(letters) || term != term.lowercased() && term != term.capitalized
            rules.append((term: term, letters: letters, wordCount: wordCount, allowSingleEnglish: allowSingleEnglish, isContextOnly: false))
        }
        self.personalRules = rules
    }

    func normalize(_ text: String, contextTerms: [String] = []) -> String {
        var words = Self.joiningSpelledLetters(text.split(whereSeparator: \.isWhitespace).map(String.init))
        var out: [String] = []
        var i = 0
        next: while i < words.count {
            for size in stride(from: 3, through: 1, by: -1) where i + size <= words.count {
                let window = words[i..<i + size]
                // Never join words across punctuation ("next. JS").
                if window.dropLast().contains(where: { $0.last.map(Self.isPunctuation) ?? false }) { continue }
                guard let entry = spellings[Vocabulary.letters(window.joined())], entry.words.contains(size) else { continue }
                out.append(Self.replacing(window, with: entry.term))
                i += size
                continue next
            }
            out.append(words[i])
            i += 1
        }
        words = out

        // Apply personal vocabulary + safe context-term fixes (exact distinctive-case matches or non-English close misspellings).
        let contextRules = Self.buildContextRules(from: contextTerms)
        let activeRules = personalRules + contextRules
        guard !activeRules.isEmpty else { return words.joined(separator: " ") }
        var pOut: [String] = []
        var j = 0
        nextRule: while j < words.count {
            for rule in activeRules {
                let sizes: [Int]
                if rule.isContextOnly {
                    let maxSize = min(5, max(rule.wordCount + (rule.term.contains(".") ? 1 : 0), 2))
                    sizes = Array(stride(from: maxSize, through: 1, by: -1))
                } else {
                    sizes = Array(Set([rule.wordCount, max(1, rule.wordCount - 1), rule.wordCount + 1])).sorted(by: >)
                }
                for size in sizes where j + size <= words.count {
                    let window = words[j..<j + size]
                    if window.dropLast().contains(where: { $0.last.map(Self.isPunctuation) ?? false }) { continue }
                    var candidate = Vocabulary.letters(window.joined())
                    guard !candidate.isEmpty else { continue }
                    // Common unit suffixes in identifiers spoken in full.
                    if rule.isContextOnly && size > 1 && rule.letters.hasSuffix("ms") &&
                        candidate.hasSuffix("milliseconds") {
                        candidate = String(candidate.dropLast("milliseconds".count)) + "ms"
                    }

                    let exactStandard = (candidate == rule.letters)
                        && (size > 1 || rule.allowSingleEnglish || window.joined().lowercased().filter(\.isLetter) == rule.letters)

                    // Handle spoken "dot" in filenames/modules ("Context Capture dot Swift" -> "ContextCapture.swift").
                    var exactDot = false
                    if !exactStandard && rule.isContextOnly && rule.term.contains(".") && size >= 3 {
                        let inner = window.enumerated().compactMap { idx, tok -> String? in
                            if idx > 0 && idx < size - 1 && tok.lowercased().trimmingCharacters(in: .punctuationCharacters) == "dot" {
                                return nil
                            }
                            return tok
                        }
                        if inner.count < size && Vocabulary.letters(inner.joined()) == rule.letters {
                            exactDot = true
                        }
                    }

                    let candidateIsEnglish = (size == 1 && Vocabulary.isDictionaryWord(candidate))
                    let fuzzyThreshold = rule.isContextOnly ? 0.82 : 0.80
                    let fuzzyAllowed = rule.isContextOnly
                        ? (size == 1 && rule.wordCount == 1 && !candidateIsEnglish)
                        : (size > 1 || rule.allowSingleEnglish)
                    let sim = Vocabulary.similarity(candidate, rule.letters)
                    let phoneticMatch = rule.isContextOnly && fuzzyAllowed
                        && Vocabulary.phoneticKey(candidate) == Vocabulary.phoneticKey(rule.term)
                        && sim >= 0.72
                    let fuzzy = rule.letters.count >= (rule.isContextOnly ? 5 : 6)
                        && abs(candidate.count - rule.letters.count) <= 3
                        && fuzzyAllowed
                        && (sim >= fuzzyThreshold || phoneticMatch)
                    if exactStandard || exactDot || fuzzy {
                        if !exactStandard && !exactDot && Vocabulary.hasCloserSubspan(window, target: rule.letters) { continue }
                        pOut.append(Self.replacing(window, with: rule.term))
                        j += size
                        continue nextRule
                    }
                }
            }
            pOut.append(words[j])
            j += 1
        }
        return pOut.joined(separator: " ")
    }

    // Preserve the surrounding punctuation without adding a second
    // copy of a term's own symbols (e.g. ".env", "--dry-run" or "C++").
    private static func replacing(_ window: ArraySlice<String>, with term: String) -> String {
        var leading = String(window.first!.prefix(while: isPunctuation))
        var trailing = String(window.last!.reversed().prefix(while: isPunctuation).reversed())
        let prefix = term.prefix(while: isPunctuation)
        let suffix = term.reversed().prefix(while: isPunctuation).reversed()
        if !prefix.isEmpty && leading.hasSuffix(prefix) { leading.removeLast(prefix.count) }
        if !suffix.isEmpty && trailing.hasPrefix(String(suffix)) { trailing.removeFirst(suffix.count) }
        return leading + term + trailing
    }

    private static func spokenWordCount(for term: String) -> Int {
        var count = 0
        for chunk in term.split(whereSeparator: { $0.isWhitespace || $0 == "." || $0 == "_" || $0 == "-" || $0 == "/" }) {
            let chars = Array(chunk)
            guard !chars.isEmpty else { continue }
            var parts = 1
            for k in 1..<chars.count {
                if chars[k].isUppercase && chars[k - 1].isLowercase {
                    parts += 1
                }
            }
            count += parts
        }
        return max(1, count)
    }

    private static func buildContextRules(
        from contextTerms: [String]
    ) -> [(term: String, letters: String, wordCount: Int, allowSingleEnglish: Bool, isContextOnly: Bool)] {
        guard !contextTerms.isEmpty else { return [] }
        var out: [(term: String, letters: String, wordCount: Int, allowSingleEnglish: Bool, isContextOnly: Bool)] = []
        for term in contextTerms {
            let trimmed = term.trimmingCharacters(in: .whitespacesAndNewlines)
            let letters = Vocabulary.letters(trimmed)
            guard letters.count >= 4 else { continue }
            let isEnglish = Vocabulary.isDictionaryWord(letters)
            let isAllCapsEnglish = trimmed == trimmed.uppercased() && isEnglish
            guard !isAllCapsEnglish else { continue }
            let distinctive = trimmed != trimmed.lowercased() && trimmed != trimmed.capitalized
            let hasCodePunct = trimmed.contains("_") || trimmed.contains(".") || trimmed.contains("/") || trimmed.contains("-")
            let nonEnglish = !isEnglish
            guard distinctive || hasCodePunct || nonEnglish else { continue }
            let wordCount = spokenWordCount(for: trimmed)
            // Single-word English words (e.g. "image" -> "Immich") must go through Fuser, never blind Speller replacement.
            let allowExactSingle = !isEnglish || distinctive || hasCodePunct
            out.append((term: trimmed, letters: letters, wordCount: wordCount, allowSingleEnglish: allowExactSingle, isContextOnly: true))
        }
        return out
    }

    /// Runs of two or more single letters ("J W T", "o. a. u. t. h.") are spelled-out acronyms.
    private static func joiningSpelledLetters(_ words: [String]) -> [String] {
        var out: [String] = []
        var run: [String] = []
        func flush(keepFinalDot: Bool) {
            defer { run = [] }
            guard run.count >= 2 else { out += run; return }
            if run.count == 2, run.allSatisfy({ ["i", "a"].contains(Vocabulary.letters($0)) }) {
                out += run
                return
            }
            var trailing = String(run.last!.reversed().prefix(while: isPunctuation).reversed())
            // "t. d." mid-sentence: the dots belong to the letters, not to the sentence.
            if trailing == "." && !keepFinalDot { trailing = "" }
            out.append(run.compactMap { $0.first(where: \.isLetter) }.map(String.init).joined().uppercased() + trailing)
        }
        for word in words {
            let core = word.filter { $0.isLetter || $0.isNumber }
            let punctuation = word.filter(isPunctuation)
            guard core.count == 1, core.first!.isLetter, word.first!.isLetter, punctuation.count <= 1 else {
                flush(keepFinalDot: word.first?.isUppercase ?? true)
                out.append(word)
                continue
            }
            run.append(word)
            if let mark = punctuation.first, mark != "." { flush(keepFinalDot: true) }  // "T," ends the run
        }
        flush(keepFinalDot: true)
        return out
    }

    private static func isPunctuation(_ c: Character) -> Bool { !c.isLetter && !c.isNumber }
}
