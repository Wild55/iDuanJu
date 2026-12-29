import Foundation

struct LegadoSearchItem: Hashable, Identifiable, Codable {
    var name: String
    var author: String
    var kind: String
    var intro: String
    var cover: String
    var latest: String
    var bookURL: String
    var sourceURL: String
    var sourceName: String
    var id: String { sourceURL + "|" + bookURL }
}

struct LegadoBookInfo: Hashable, Sendable {
    var name: String
    var author: String
    var intro: String
    var cover: String
    var kind: String
    var latest: String
    var tocURL: String
    var wordCount: String = ""
    var updateTime: String = ""
    var downloadUrls: [String] = []
}

struct LegadoChapter: Codable, Hashable {
    var title: String
    var url: String
    var index: Int? = nil
    var isVolume: Bool = false
    var isVip: Bool = false
    var isPay: Bool = false
    var updateTime: String = ""
}

/// Chapter text cleanup: HTML → paragraphs (optionally preserving `<img src="resolved"/>`).
enum LegadoContent {
    static func text(fromHTML h0: String) -> String {
        let h = h0.contains("&lt;") && !h0.contains("<") ? HTMLText.decodeEntities(h0) : h0
        guard h.contains("<") else { return HTMLText.decodeEntities(h) }
        var s = h.replacingOccurrences(of: "<(script|style)[\\s\\S]*?</\\1>", with: "", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: #"<br\s*/?>|</p>|</div>|<p[^>]*>|</h\d>"#, with: "\n", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        return HTMLText.decodeEntities(s)
    }

    static func clean(_ raw: String) -> String {
        NovelImport.normalize(text(fromHTML: raw))
    }

    /// Preserves inline `<img src="resolvedURL"/>` lines for illustrated novels and manga (`bookSourceType == 2`).
    static func cleanPreservingImages(_ raw: String, baseURL: String) -> String {
        guard !raw.isEmpty else { return "" }
        guard raw.range(of: "<img\\b", options: [.regularExpression, .caseInsensitive]) != nil else { return clean(raw) }
        let re = try? NSRegularExpression(pattern: #"<img\b[^>]*>"#, options: [.caseInsensitive])
        guard let re else { return clean(raw) }
        var work = raw
        var tags: [String] = []
        let matches = re.matches(in: work, range: NSRange(work.startIndex..., in: work))
        for m in matches.reversed() {
            guard let r = Range(m.range, in: work) else { continue }
            let tag = String(work[r])
            let src = extractAttr("data-src", from: tag) ?? extractAttr("data-original", from: tag) ?? extractAttr("src", from: tag) ?? ""
            if !src.isEmpty {
                let resolved = LegadoURL.absolute(src, base: baseURL)
                let idx = tags.count
                tags.append("<img src=\"\(resolved)\"/>")
                work.replaceSubrange(r, with: "\n__IDJ_IMG_\(idx)__\n")
            } else {
                work.replaceSubrange(r, with: "")
            }
        }
        var out = clean(work)
        for (idx, tag) in tags.enumerated() {
            out = out.replacingOccurrences(of: "__IDJ_IMG_\(idx)__", with: tag)
        }
        return out
    }

    private static func extractAttr(_ name: String, from tag: String) -> String? {
        let pat = #"\b"# + name + #"\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s>]+))"#
        guard let re = try? NSRegularExpression(pattern: pat, options: [.caseInsensitive]),
              let m = re.firstMatch(in: tag, range: NSRange(tag.startIndex..., in: tag)) else { return nil }
        for i in 1...3 {
            if m.range(at: i).location != NSNotFound, let r = Range(m.range(at: i), in: tag) {
                let v = String(tag[r]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty && !v.hasPrefix("data:image/gif;base64,R0lGOD") { return v }
            }
        }
        return nil
    }
}

/// Book-source operations (synchronous; call from a worker via the async wrappers).
enum LegadoClient {
    struct ExploreCategory: Hashable, Identifiable {
        var title: String
        var url: String
        var group: String = "推荐"
        var action: String? = nil
        var type: String = "url"
        var chars: [String] = []
        var defaultValue: String = ""
        var viewName: String = ""
        var value: String = ""
        var displayTitle: String = ""
        var flexBasis: Double = -1
        var flexGrow: Double = 0
        var wrapBefore: Bool = false
        var isControl: Bool { type != "url" }
        var selectionKey: String { group + "|" + title + "|" + type }
        var id: String { selectionKey + "|" + url + "|" + (action ?? "") }
    }

    static func exploreCategories(_ s: LegadoSource) throws -> [ExploreCategory] {
        if s.isRSS { return try LegadoRSS.categories(s) }
        return try exploreCategories(s, repairPass: 0)
    }
    private static func exploreCategories(_ s: LegadoSource, repairPass: Int) throws -> [ExploreCategory] {
        guard var raw = s.exploreUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else { return [] }
        if raw.hasPrefix("@js:") || raw.hasPrefix("<js>") {
            let code = raw.hasPrefix("@js:") ? String(raw.dropFirst(4)) : raw.replacingOccurrences(of: "<js>", with: "").replacingOccurrences(of: "</js>", with: "")
            let value = try LegadoContext(source: s).evalJS(code, result: nil, baseURL: s.bookSourceUrl)
            if let array = value as? [[String: Any]] {
                raw = String(decoding: try JSONSerialization.data(withJSONObject: array), as: UTF8.self)
            } else if let array = value as? [Any], JSONSerialization.isValidJSONObject(array) {
                raw = String(decoding: try JSONSerialization.data(withJSONObject: array), as: UTF8.self)
            } else { raw = LegadoAnalyzer.textOf(value) }
        }
        let parsed = try parseExploreCategories(raw)
        let initial = exploreInfo(s)
        var info = initial
        var repairedDependentValue = false
        for c in parsed where c.isControl {
            let invalid = ["select", "toggle"].contains(c.type) && !c.chars.isEmpty && info[c.title].map { !c.chars.contains($0) } == true
            if info[c.title] == nil || invalid {
                let fallback = c.defaultValue.isEmpty ? (c.chars.first ?? "") : c.defaultValue
                info[c.title] = !c.chars.isEmpty && ["select", "toggle"].contains(c.type) && !c.chars.contains(fallback) ? c.chars.first : fallback
                repairedDependentValue = repairedDependentValue || invalid
            }
        }
        mergeExploreInfo(s, initial: initial, changed: info)
        // Dependent options may have changed. Re-evaluate source-generated URLs with the repaired
        // source-defined default instead of displaying a new chip beside an old request URL.
        if repairedDependentValue && repairPass < 3 { return try exploreCategories(s, repairPass: repairPass + 1) }
        return parsed.map { c in
            var c = c; c.value = info[c.title] ?? ""; c.displayTitle = c.title
            if !c.viewName.isEmpty { c.displayTitle = (try? LegadoContext(source: s).evalJS(c.viewName, result: nil, baseURL: s.bookSourceUrl)).map { LegadoAnalyzer.textOf($0) } ?? c.title }
            return c
        }
    }

    static func exploreInfo(_ source: LegadoSource) -> [String: String] {
        let raw = LegadoVars.get("s|" + source.bookSourceUrl, "__exploreInfoMap") ?? "{}"
        let values = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] ?? [:]
        return values.mapValues { LegadoAnalyzer.textOf($0) }
    }
    static func mergeExploreInfo(_ source: LegadoSource, initial: [String: String], changed: [String: String]) {
        let keys = Set(initial.keys).union(changed.keys).filter { initial[$0] != changed[$0] }
        guard !keys.isEmpty else { return }
        LegadoVars.update("s|" + source.bookSourceUrl, "__exploreInfoMap") { raw in
            let decoded = (try? JSONSerialization.jsonObject(with: Data((raw ?? "{}").utf8))) as? [String: Any] ?? [:]
            var current = decoded.mapValues { LegadoAnalyzer.textOf($0) }
            for key in keys { current[key] = changed[key] }
            guard let data = try? JSONSerialization.data(withJSONObject: current, options: [.sortedKeys]) else { return raw ?? "{}" }
            return String(decoding: data, as: UTF8.self)
        }
    }
    static func refreshedCategory(_ previous: ExploreCategory?, in categories: [ExploreCategory], group: String) -> ExploreCategory? {
        categories.first { !$0.isControl && $0.selectionKey == previous?.selectionKey }
            ?? categories.first { !$0.isControl && $0.url == previous?.url }
            ?? categories.first { !$0.isControl && $0.group == group }
            ?? categories.first { !$0.isControl }
    }

    static func parseExploreCategories(_ raw: String) throws -> [ExploreCategory] {
        var entries: [ExploreCategory] = []
        var group = "推荐"
        func add(_ title: String, _ url: String, _ action: String? = nil) {
            let title = stripInvisible(title).trimmingCharacters(in: .whitespacesAndNewlines)
            let url = url.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { return }
            if let action, !action.isEmpty { entries.append(ExploreCategory(title: title, url: "", group: group, action: action)) }
            else if url.isEmpty { group = title }
            else { entries.append(ExploreCategory(title: title, url: url, group: group)) }
        }
        if let array = lenientJSONArray(raw) {
            for item in array {
                let type = item["type"] as? String
                if let type, ["button", "text", "toggle", "select"].contains(type) {
                    let title = stripInvisible(item["title"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !title.isEmpty else { continue }
                    let style = item["style"] as? [String: Any] ?? [:]
                    entries.append(ExploreCategory(title: title, url: "", group: group, action: item["action"] as? String, type: type, chars: item["chars"] as? [String] ?? [], defaultValue: item["default"] as? String ?? "", viewName: item["viewName"] as? String ?? "", flexBasis: (style["layout_flexBasisPercent"] as? Double) ?? -1, flexGrow: (style["layout_flexGrow"] as? Double) ?? 0, wrapBefore: (style["layout_wrapBefore"] as? Bool) ?? false))
                } else { add((item["title"] as? String) ?? "", (item["url"] as? String) ?? "") }
            }
        } else {
            if raw.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[") { throw LegadoError.rule("发现栏目 JSON 格式错误") }
            for item in raw.components(separatedBy: "&&").flatMap({ $0.components(separatedBy: "\n") }) {
                let text = item.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { continue }
                if let range = text.range(of: "::") {
                    add(String(text[..<range.lowerBound]), String(text[range.upperBound...]))
                } else if text.hasPrefix("http://") || text.hasPrefix("https://") || text.hasPrefix("/") {
                    add("推荐", text)
                } else {
                    group = text
                }
            }
        }
        var seen = Set<String>()
        return entries.filter { seen.insert($0.id).inserted }
    }

    /// Legado reads discovery JSON with Gson, which accepts raw line breaks / tabs inside strings (multi-line `@js:` urls).
    static func lenientJSONArray(_ raw: String) -> [[String: Any]]? {
        if let d = raw.data(using: .utf8), let a = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] { return a }
        guard raw.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("[") else { return nil }
        var out = "", inString = false, escaped = false
        for c in raw {
            if inString {
                if escaped { escaped = false; out.append(c); continue }
                switch c {
                case "\\": escaped = true; out.append(c)
                case "\"": inString = false; out.append(c)
                case "\n": out += "\\n"
                case "\r": out += "\\r"
                case "\t": out += "\\t"
                default: out.append(c)
                }
            } else { if c == "\"" { inString = true }; out.append(c) }
        }
        guard let d = out.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: d) as? [[String: Any]]
    }

    static func exploreAction(_ source: LegadoSource, category: ExploreCategory, value: String? = nil) throws {
        let initial = exploreInfo(source)
        var info = initial
        var next = value
        if next == nil, category.type == "toggle", !category.chars.isEmpty {
            next = category.chars[((category.chars.firstIndex(of: info[category.title] ?? "") ?? -1) + 1) % category.chars.count]
        }
        if let next { info[category.title] = next; mergeExploreInfo(source, initial: initial, changed: info) }
        guard let action = category.action, !action.isEmpty else { return }
        let code = action.hasPrefix("@js:") ? String(action.dropFirst(4)) : action.replacingOccurrences(of: "<js>", with: "").replacingOccurrences(of: "</js>", with: "")
        _ = try LegadoContext(source: source).evalJS(code, result: nil, baseURL: source.bookSourceUrl)
    }

    static func explore(_ s: LegadoSource, category: ExploreCategory, page: Int = 1) throws -> [LegadoSearchItem] {
        if s.isRSS { return try LegadoRSS.list(s, url: category.url, key: "", page: page) }
        if s.isJsSource { return try LegadoJsSource.search(s, key: "", page: page, category: category) }
        var source = s
        source.searchUrl = category.url
        source.ruleSearch = (s.ruleSearch ?? [:]).merging((s.ruleExplore ?? [:]).filter { !$0.value.isEmpty }) { _, new in new }
        return try search(source, key: "", page: page, allowDetailFallback: false)
    }

    /// Zero-width / soft-hyphen characters some sources sprinkle into titles to dodge keyword filters.
    static func stripInvisible(_ s: String) -> String {
        s.replacingOccurrences(of: "[\\u00AD\\u200B-\\u200F\\u2060\\uFEFF]", with: "", options: .regularExpression)
    }

    /// Legado runs the source's `loginCheckJs` on every search / explore / detail / toc / content response; it may
    /// rewrite the body (decrypting APIs return `new StrResponse(url, decrypt(result.body()))`).
    static func loginChecked(_ s: LegadoSource, _ resp: LegadoResponse, ctx: LegadoContext) throws -> LegadoResponse {
        ctx.src = resp.text
        guard let js = s.loginCheckJs?.trimmingCharacters(in: .whitespacesAndNewlines), !js.isEmpty else { return resp }
        let code = "result = __strResponse(result);\n" + (js.hasPrefix("@js:") ? String(js.dropFirst(4)) : js.replacingOccurrences(of: "<js>", with: "").replacingOccurrences(of: "</js>", with: ""))
        let value = try ctx.evalJS(code, result: ["url": resp.url.absoluteString, "body": resp.text, "code": resp.status], baseURL: resp.url.absoluteString)
        var out = resp
        if let d = value as? [String: Any], let body = d["__body"] as? String { out.text = body }
        else if let body = value as? String, !body.isEmpty { out.text = body }
        ctx.src = out.text
        return out
    }

    // A URL rule can be a complete multiline POST request, not a newline-joined link list.
    // Truncating it at the first newline drops its body and merges all books into one identity.
    static func firstRequestURL(_ raw: String) -> String {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let range = text.range(of: ",\\s*\\{", options: .regularExpression),
           !text[..<range.lowerBound].contains(where: { $0.isNewline }) { return text }
        return firstLine(text)
    }

    static func firstLine(_ s: String) -> String {
        s.split(whereSeparator: \.isNewline).lazy.map { $0.trimmingCharacters(in: .whitespaces) }.first { !$0.isEmpty } ?? ""
    }

    static func search(_ s: LegadoSource, key: String, page: Int = 1, allowDetailFallback: Bool = true) throws -> [LegadoSearchItem] {
        if s.isRSS { return try LegadoRSS.list(s, url: s.searchUrl, key: key, page: page) }
        if s.isJsSource { return try LegadoJsSource.search(s, key: key, page: page) }
        let ctx = LegadoContext(source: s)
        ctx.key = key
        ctx.page = page
        guard let url = s.searchUrl, !url.isEmpty else { return [] }
        let r = try LegadoURL.request(url, ctx: ctx, base: s.bookSourceUrl)
        let resp = try loginChecked(s, try r.fetch(source: s), ctx: ctx)
        let base = resp.url.absoluteString
        if allowDetailFallback, let pat = s.bookUrlPattern, !pat.isEmpty,
           base.range(of: pat, options: .regularExpression) != nil,
           let detailInfo = try? info(s, html: resp.text, url: base, ctx: ctx), !detailInfo.name.isEmpty {
            return [LegadoSearchItem(name: detailInfo.name, author: detailInfo.author, kind: detailInfo.kind, intro: detailInfo.intro, cover: detailInfo.cover, latest: detailInfo.latest, bookURL: base, sourceURL: s.bookSourceUrl, sourceName: s.bookSourceName)]
        }
        let rules = s.ruleSearch ?? [:]
        guard !(rules["bookList"] ?? "").isEmpty, !(rules["name"] ?? "").isEmpty, !(rules["bookUrl"] ?? "").isEmpty else {
            throw LegadoError.rule("\(s.bookSourceName)：缺少书籍列表、书名或详情地址规则")
        }
        let page = LegadoAnalyzer(resp.text, baseURL: base, ctx: ctx)
        let list = try page.elements(rules["bookList"] ?? "")
        var out: [LegadoSearchItem] = []
        for el in list {
            let a = LegadoAnalyzer(el, baseURL: base, ctx: ctx)
            func f(_ k: String) -> String { (try? a.string(rules[k] ?? "")) ?? "" }
            let name = clean(stripInvisible(try a.string(rules["name"] ?? "")))
            guard !name.isEmpty else { continue }
            let rawBookURL = Self.firstRequestURL(try a.string(rules["bookUrl"] ?? ""))
            guard !rawBookURL.isEmpty else { continue }
            let bookURL = LegadoURL.absolute(rawBookURL, base: base)
            out.append(LegadoSearchItem(name: name, author: cleanAuthor(f("author")), kind: f("kind").replacingOccurrences(of: "\n", with: " · "),
                    intro: f("intro"), cover: LegadoURL.absolute(Self.firstLine(f("coverUrl")), base: base), latest: f("lastChapter"),
                    bookURL: bookURL, sourceURL: s.bookSourceUrl, sourceName: s.bookSourceName))
        }
        if allowDetailFallback, out.isEmpty, let info = try? info(s, html: resp.text, url: base, ctx: ctx), !info.name.isEmpty {
            out.append(LegadoSearchItem(name: info.name, author: info.author, kind: info.kind, intro: info.intro, cover: info.cover,
                    latest: info.latest, bookURL: base, sourceURL: s.bookSourceUrl, sourceName: s.bookSourceName))
        }
        return out
    }

    static func info(_ s: LegadoSource, bookURL: String) throws -> LegadoBookInfo {
        try infoWithResponse(s, bookURL: bookURL).info
    }

    static func infoWithResponse(_ s: LegadoSource, bookURL: String) throws -> (info: LegadoBookInfo, response: LegadoResponse?) {
        if s.isRSS { return (try LegadoRSS.info(s, url: bookURL), nil) }
        if s.isJsSource { return (try LegadoJsSource.info(s, bookURL: bookURL), nil) }
        let ctx = LegadoContext(source: s)
        ctx.book = ["bookUrl": bookURL, "origin": s.bookSourceUrl, "originName": s.bookSourceName]
        let r = try LegadoURL.request(bookURL, ctx: ctx, base: s.bookSourceUrl)
        let resp = try loginChecked(s, try r.fetch(source: s), ctx: ctx)
        let parsed = try info(s, html: resp.text, url: resp.url.absoluteString, ctx: ctx, original: bookURL)
        return (parsed, resp)
    }

    private static func info(_ s: LegadoSource, html: String, url: String, ctx: LegadoContext, original: String? = nil) throws -> LegadoBookInfo {
        let rules = s.ruleBookInfo ?? [:]
        var a = LegadoAnalyzer(html, baseURL: url, ctx: ctx)
        if let initRule = rules["init"], !initRule.isEmpty, let first = try a.elements(initRule).first {
            a = LegadoAnalyzer(first, baseURL: url, ctx: ctx)
        }
        func f(_ k: String) -> String { (try? a.string(rules[k] ?? "")) ?? "" }
        let name = clean(f("name"))
        let toc = f("tocUrl")
        let dl = f("downloadUrls").components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.map { LegadoURL.absolute($0, base: url) }
        return LegadoBookInfo(name: name, author: cleanAuthor(f("author")), intro: f("intro"),
            cover: LegadoURL.absolute(f("coverUrl"), base: url), kind: f("kind").replacingOccurrences(of: "\n", with: " · "),
            latest: f("lastChapter"), tocURL: toc.isEmpty ? (original ?? url) : LegadoURL.absolute(toc, base: url),
            wordCount: f("wordCount"), updateTime: f("updateTime"), downloadUrls: dl)
    }

    /// Chapter list, following `nextTocUrl` (up to 100 pages). Supports `preUpdateJs`, `formatJs`, `isVip`, `isPay`, `updateTime`.
    static func toc(_ s: LegadoSource, tocURL: String, book: [String: Any] = [:], prefetched: LegadoResponse? = nil) throws -> [LegadoChapter] {
        if s.isRSS { return [LegadoChapter(title: try LegadoRSS.info(s, url: tocURL).name, url: tocURL)] }
        if s.isJsSource { return try LegadoJsSource.toc(s, tocURL: tocURL, book: book) }
        let ctx = LegadoContext(source: s)
        var b = book
        if b["bookUrl"] == nil { b["bookUrl"] = tocURL }
        b["tocUrl"] = tocURL; b["origin"] = s.bookSourceUrl; b["originName"] = s.bookSourceName
        ctx.book = b
        let rules = s.ruleToc ?? [:]
        let hasPreUpdateJs: Bool
        if let pre = rules["preUpdateJs"]?.trimmingCharacters(in: .whitespacesAndNewlines), !pre.isEmpty {
            hasPreUpdateJs = true
            let code = pre.hasPrefix("@js:") ? String(pre.dropFirst(4)) : pre.replacingOccurrences(of: "<js>", with: "").replacingOccurrences(of: "</js>", with: "")
            _ = try? ctx.evalJS(code, result: nil, baseURL: tocURL)
        } else {
            hasPreUpdateJs = false
        }
        let formatJs = rules["formatJs"]?.trimmingCharacters(in: .whitespacesAndNewlines).legadoNonBlank
        let bookName = b["name"] as? String ?? ""
        var out: [LegadoChapter] = []
        var next: [String] = [tocURL]
        var seen = Set<String>()
        var unusedPrefetched = hasPreUpdateJs ? nil : prefetched
        while let u = next.first, seen.count < 100 {
            if LegadoCancelToken.current?.isCancelled == true { throw CancellationError() }
            next.removeFirst()
            guard seen.insert(u).inserted else { continue }
            let resp: LegadoResponse
            if let cached = unusedPrefetched {
                unusedPrefetched = nil
                ctx.src = cached.text
                resp = cached
            } else {
                let r = try LegadoURL.request(u, ctx: ctx, base: s.bookSourceUrl)
                resp = try loginChecked(s, try r.fetch(source: s), ctx: ctx)
            }
            let base = resp.url.absoluteString
            let page = LegadoAnalyzer(resp.text, baseURL: base, ctx: ctx)
            for el in try page.elements(rules["chapterList"] ?? "") {
                let a = LegadoAnalyzer(el, baseURL: base, ctx: ctx)
                let isVolumeStr = ((try? a.string(rules["isVolume"] ?? "")) ?? "").lowercased()
                let isVolume = isVolumeStr == "true" || isVolumeStr == "1"
                let isVipStr = ((try? a.string(rules["isVip"] ?? "")) ?? "").lowercased()
                let isPayStr = ((try? a.string(rules["isPay"] ?? "")) ?? "").lowercased()
                let chTime = (try? a.string(rules["updateTime"] ?? "")) ?? ""
                var title = ((try? a.string(rules["chapterName"] ?? "")) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                let cu = (try? a.string(rules["chapterUrl"] ?? "")) ?? ""
                guard !title.isEmpty, (!isVolume || !cu.isEmpty) else { continue }
                if let fjs = formatJs {
                    let code = fjs.hasPrefix("@js:") ? String(fjs.dropFirst(4)) : fjs.replacingOccurrences(of: "<js>", with: "").replacingOccurrences(of: "</js>", with: "")
                    if let formatted = (try? ctx.evalJS(code, result: title, baseURL: base, extra: ["index": out.count, "title": title])).map(LegadoAnalyzer.textOf), !formatted.isEmpty {
                        title = formatted
                    }
                }
                title = LegadoReplaceStore.shared.applyTitle(title, bookName: bookName, sourceURL: s.bookSourceUrl, sourceName: s.bookSourceName)
                out.append(LegadoChapter(title: title, url: cu.isEmpty ? base : LegadoURL.absolute(cu, base: base), index: out.count, isVolume: isVolume, isVip: isVipStr == "true" || isVipStr == "1", isPay: isPayStr == "true" || isPayStr == "1", updateTime: chTime))
            }
            if let nr = rules["nextTocUrl"], !nr.isEmpty {
                for n in (try? page.strings(nr)) ?? [] {
                    let abs = LegadoURL.absolute(n, base: base)
                    if !abs.isEmpty, !seen.contains(abs), abs != base { next.append(abs) }
                }
            }
        }
        return out
    }

    /// Chapter text, following `nextContentUrl` (up to 30 pages). Supports webJs/sourceRegex, title, subContent, `@js:` replaceRegex, inline images & ReplaceRule.
    static func content(_ s: LegadoSource, chapter: LegadoChapter, nextChapterURL: String?, book: [String: Any] = [:]) throws -> String {
        if s.isMedia { throw LegadoError.rule("媒体源必须进入原生播放，不能当作文本缓存") }
        if s.isRSS { return try LegadoRSS.content(s, url: chapter.url) }
        if s.isJsSource { return try LegadoJsSource.content(s, chapter: chapter, nextChapterURL: nextChapterURL, book: book) }
        let ctx = LegadoContext(source: s)
        ctx.book = book
        ctx.chapter = ["title": chapter.title, "url": chapter.url, "index": chapter.index ?? 0, "isVolume": chapter.isVolume, "isVip": chapter.isVip, "isPay": chapter.isPay]
        ctx.nextChapterURL = nextChapterURL
        let rules = s.ruleContent ?? [:]
        let webJs = rules["webJs"]?.legadoNonBlank
        let sourceRegex = rules["sourceRegex"]?.legadoNonBlank
        var parts: [String] = []
        var extractedTitle = ""
        var subText = ""
        var url: String? = chapter.url
        var seen = Set<String>()
        while let u = url, seen.count < 30, seen.insert(u).inserted {
            if LegadoCancelToken.current?.isCancelled == true { throw CancellationError() }
            let r = try LegadoURL.request(u, ctx: ctx, base: s.bookSourceUrl)
            let resp = try loginChecked(s, try r.fetch(source: s, contentWebJs: webJs, contentSourceRegex: sourceRegex), ctx: ctx)
            var base = resp.url.absoluteString
            if let fragment = URL(string: u)?.fragment, !fragment.isEmpty {
                base = base.components(separatedBy: "#")[0] + "#" + fragment
            }
            let a = LegadoAnalyzer(resp.text, baseURL: base, ctx: ctx)
            let raw = try a.strings(rules["content"] ?? "").joined(separator: "\n")
            parts.append(LegadoContent.cleanPreservingImages(raw, baseURL: base))
            if extractedTitle.isEmpty, let tr = rules["title"], !tr.isEmpty {
                extractedTitle = (try? a.string(tr)) ?? ""
            }
            if subText.isEmpty, let sr = rules["subContent"], !sr.isEmpty, let rawSub = try? a.string(sr), !rawSub.isEmpty {
                subText = LegadoContent.clean(rawSub)
            }
            url = nil
            if let nr = rules["nextContentUrl"], !nr.isEmpty, let n = try? a.string(nr), !n.isEmpty {
                let abs = LegadoURL.absolute(n.components(separatedBy: "\n")[0], base: base)
                if abs != nextChapterURL, !seen.contains(abs) { url = abs }
            }
        }
        var text = parts.filter { !$0.isEmpty }.joined(separator: "\n")
        if !subText.isEmpty { text = text.isEmpty ? subText : text + "\n\n" + subText }
        if let rr = rules["replaceRegex"]?.trimmingCharacters(in: .whitespacesAndNewlines), !rr.isEmpty {
            if rr.lowercased().contains("@js:") || rr.lowercased().contains("<js>") {
                let a = LegadoAnalyzer(text, baseURL: chapter.url, ctx: ctx)
                text = try a.string(rr)
            } else {
                for piece in rr.components(separatedBy: "\n") where !piece.isEmpty {
                    let firstOnly = piece.hasSuffix("###")
                    let p = piece.hasPrefix("##") ? String(piece.dropFirst(2)) : piece
                    let kv = p.components(separatedBy: "##")
                    text = LegadoAnalyzer.replace(text, kv[0], kv.count > 1 ? kv[1] : "", firstOnly: firstOnly)
                }
            }
        }
        let bookName = book["name"] as? String ?? ""
        text = LegadoReplaceStore.shared.applyContent(text, bookName: bookName, sourceURL: s.bookSourceUrl, sourceName: s.bookSourceName)
        text = LegadoContent.cleanPreservingImages(text, baseURL: chapter.url)
        if !extractedTitle.isEmpty && !text.hasPrefix(extractedTitle) {
            text = extractedTitle + "\n" + text
        }
        guard !text.isEmpty else { throw LegadoError.empty("正文为空") }
        return text
    }

    static func contentBatch(_ s: LegadoSource, chapters: [LegadoChapter], book: [String: Any] = [:]) throws -> [String: String] {
        guard !chapters.isEmpty, !s.isMedia, !s.isRSS else { return [:] }
        if s.isJsSource { return try LegadoJsSource.contentBatch(s, chapters: chapters, book: book) }
        guard let rawRule = s.ruleContent?["contentBatch"]?.trimmingCharacters(in: .whitespacesAndNewlines), !rawRule.isEmpty else { return [:] }
        let code = rawRule.hasPrefix("@js:") ? String(rawRule.dropFirst(4)) : rawRule.replacingOccurrences(of: "<js>", with: "").replacingOccurrences(of: "</js>", with: "")
        let ctx = LegadoContext(source: s)
        ctx.book = book
        let batch = LegadoBatchContext(chapters: chapters)
        ctx.batch = batch
        let chArr = chapters.map { ["title": $0.title, "url": $0.url, "index": $0.index ?? 0] as [String: Any] }
        _ = try ctx.evalJS(code, result: chArr, baseURL: s.bookSourceUrl, extra: ["chapters": chArr])
        let bookName = book["name"] as? String ?? ""
        var out: [String: String] = [:]
        for (u, raw) in batch.asMap() {
            let c = LegadoReplaceStore.shared.applyContent(LegadoContent.cleanPreservingImages(raw, baseURL: u), bookName: bookName, sourceURL: s.bookSourceUrl, sourceName: s.bookSourceName)
            if !c.isEmpty { out[u] = c }
        }
        return out
    }

    private static func clean(_ s: String) -> String {
        s.replacingOccurrences(of: "\n", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func cleanAuthor(_ s: String) -> String {
        clean(s).replacingOccurrences(of: #"^(作\s*者\s*[：:]\s*)"#, with: "", options: .regularExpression)
    }

    // MARK: login

    struct LoginField: Hashable {
        var name: String
        var type: String          // text / password / select / button
        var options: [String]
        var action: String?
        var defaultValue: String
    }

    /// `loginUrl` as JS (function definitions), without the @js: / <js> wrapper; nil when it is a plain URL.
    static func loginJS(_ s: LegadoSource) -> String? {
        if let raw = s.loginUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            var t = raw
            if t.hasPrefix("@js:") { t.removeFirst(4) }
            else if t.hasPrefix("<js>") { t = t.replacingOccurrences(of: "<js>", with: "").replacingOccurrences(of: "</js>", with: "") }
            else if t.hasPrefix("http") || t.hasPrefix("/") { return nil }
            return t
        }
        if s.isJsSource && LegadoJsSource.hasLogin(s) { return s.mainJs }
        return nil
    }

    /// The loginUi form (Legado accepts non-strict JSON, so it goes through JS first).
    static func loginFields(_ s: LegadoSource) -> [LoginField] {
        guard let ui = s.loginUi?.trimmingCharacters(in: .whitespacesAndNewlines), !ui.isEmpty else { return [] }
        let ctx = LegadoContext(source: s)
        guard let v = try? ctx.js.eval("JSON.parse(JSON.stringify(" + ui + "))", [:]) as? [Any] else { return [] }
        return v.compactMap { $0 as? [String: Any] }.map { d in
            let options = (d["chars"] as? [Any])?.map { "\($0)" } ?? []
            return LoginField(name: d["name"] as? String ?? "", type: (d["type"] as? String ?? "text").lowercased(), options: options,
                action: d["action"] as? String, defaultValue: d["default"].map { "\($0)" } ?? options.first ?? "")
        }
    }

    /// Runs `loginJS + call` (a button action or `login()`), like Legado's login page.
    static func runLogin(_ s: LegadoSource, _ call: String) throws -> String {
        let ctx = LegadoContext(source: s)
        ctx.interactive = true
        let code = (loginJS(s) ?? "") + "\n" + call
        return LegadoAnalyzer.textOf(try ctx.evalJS(code, result: nil, baseURL: s.bookSourceUrl))
    }

    /// Login page URL for sources whose loginUrl is an address.
    static func loginPage(_ s: LegadoSource) -> URL? {
        guard loginJS(s) == nil, let t = s.loginUrl else { return nil }
        return LegadoURL.resolve(t, base: s.bookSourceUrl)
    }

    // MARK: async

    /// Runs a book-source operation on its own thread with an 8 MB stack: GCD workers have 512 KB, less than the
    /// JS engine's own stack limit, so deep recursion in a big jsLib would overflow the real stack and crash.
    /// Bridges Swift Task cancellation to `LegadoCancelToken` so in-flight HTTP / WebView / retry work aborts promptly.
    static func run<T: Sendable>(defaultTimeout: TimeInterval? = nil, _ work: @escaping @Sendable () throws -> T) async throws -> T {
        try Task.checkCancellation()
        let token = LegadoCancelToken(defaultTimeout: defaultTimeout)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                let t = Thread {
                    do {
                        let result = try token.bind { try work() }
                        cont.resume(returning: result)
                    } catch {
                        cont.resume(throwing: error)
                    }
                }
                t.stackSize = 8 << 20
                t.qualityOfService = .userInitiated
                t.start()
            }
        } onCancel: {
            token.cancel()
        }
    }
}

private extension String {
    var legadoNonBlank: String? {
        let t = trimmingCharacters(in: .whitespacesAndNewlines)
        return t.isEmpty ? nil : t
    }
}
