import XCTest
@testable import STV

/// 「阅读」书源引擎: rule syntaxes, URL rules, and the search → 详情 → 目录 → 正文 flow against fake sites.
final class LegadoTests: XCTestCase {
    func testExploreCategoriesAndRules() throws {
        var source = htmlSource
        source.exploreUrl = "热门::/search?q={{key}}&p={{page}}&&最新::/new?page={{page}}&&热门::/search?q={{key}}&p={{page}}"
        let categories = try LegadoClient.exploreCategories(source)
        XCTAssertEqual(categories.map(\.title), ["热门", "最新"])
        source.exploreUrl = #"[{"title":"榜单","url":"/rank?page={{page}}"}]"#
        XCTAssertEqual(try LegadoClient.exploreCategories(source).first?.url, "/rank?page={{page}}")
        source.ruleExplore = ["bookList": "class.result-list@class.item", "name": "class.title@text", "bookUrl": "class.title@href"]
        let encoded = try JSONEncoder().encode(source)
        XCTAssertEqual(try JSONDecoder().decode(LegadoSource.self, from: encoded).ruleExplore, source.ruleExplore)
        let arraySource = Data(#"{"bookSourceUrl":"https://book.test","bookSourceName":"test","exploreUrl":[{"title":"榜单","url":"/rank"}],"ruleExplore":{"bookList":"tag.li"}}"#.utf8)
        let imported = try JSONDecoder().decode(LegadoSource.self, from: arraySource)
        XCTAssertEqual(try LegadoClient.exploreCategories(imported).first?.url, "/rank")
    }

    func testTypedExploreControlsPersistInfoMapAndSelectedCategory() throws {
        var source = htmlSource; source.bookSourceUrl = "https://filters.test/" + UUID().uuidString
        source.exploreUrl = #"""
        @js:JSON.stringify([{title:'分组',url:''},{title:'关键词',type:'text',default:'a',action:"source.put('applied',infoMap.get('关键词'))"},{title:'完成',type:'toggle',chars:['off','on'],default:'off'},{title:'排序',type:'select',chars:['hot','new'],default:'new',viewName:"'排序 '+infoMap.get('排序')",style:{layout_flexBasisPercent:1,layout_wrapBefore:true}},{title:'榜单',url:'/rank?sort='+(infoMap.get('排序')||'new')+'&q='+(infoMap.get('关键词')||'a')+'&page={{page}}'}])
        """#
        let initial = try LegadoClient.exploreCategories(source)
        XCTAssertEqual(initial.map(\.type), ["text", "toggle", "select", "url"])
        XCTAssertTrue(initial.allSatisfy { $0.group == "分组" })
        XCTAssertEqual(initial[2].value, "new"); XCTAssertEqual(initial[2].displayTitle, "排序 new")
        XCTAssertEqual(initial[2].flexBasis, 1); XCTAssertTrue(initial[2].wrapBefore)
        try LegadoClient.exploreAction(source, category: initial[0], value: "b")
        try LegadoClient.exploreAction(source, category: initial[1])
        try LegadoClient.exploreAction(source, category: initial[2], value: "hot")
        let refreshed = try LegadoClient.exploreCategories(source)
        XCTAssertEqual(refreshed[0].value, "b"); XCTAssertEqual(refreshed[1].value, "on"); XCTAssertEqual(refreshed[2].value, "hot")
        let ctx = LegadoContext(source: source); ctx.book = ["bookUrl": "unrelated-book"]
        XCTAssertEqual(try ctx.evalJS("source.get('applied')", result: nil, baseURL: source.bookSourceUrl) as? String, "b")
        XCTAssertEqual(try ctx.evalJS("infoMap.get('missing')===null", result: nil, baseURL: source.bookSourceUrl) as? Bool, true)
        let selected = try XCTUnwrap(LegadoClient.refreshedCategory(initial.last, in: refreshed, group: "分组"))
        XCTAssertEqual(selected.selectionKey, initial.last?.selectionKey); XCTAssertNotEqual(selected.url, initial.last?.url)
        XCTAssertTrue(selected.url.contains("sort=hot&q=b"))
        _ = try ctx.evalJS("infoMap.put('关键词','c');infoMap['完成']='off';'ok'", result: nil, baseURL: source.bookSourceUrl)
        XCTAssertEqual(try LegadoClient.exploreCategories(source)[0].value, "c")
        XCTAssertEqual(try LegadoClient.exploreCategories(source)[1].value, "off")
    }

    func testStaleBackgroundScriptCannotOverwriteNewerFilterSelection() throws {
        let source = LegadoSource(bookSourceUrl: "https://filter-race.test/" + UUID().uuidString, bookSourceName: "race", searchUrl: "/s")
        let control = LegadoClient.ExploreCategory(title: "sort", url: "", type: "select", chars: ["new", "hot"])
        try LegadoClient.exploreAction(source, category: control, value: "new")
        LegadoHTTP.transport = { request in
            try LegadoClient.exploreAction(source, category: control, value: "hot")
            return (Data("ok".utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        _ = try LegadoContext(source: source).evalJS("java.ajax('/gate');infoMap.put('other','kept');'ok'", result: nil, baseURL: source.bookSourceUrl)
        let info = LegadoClient.exploreInfo(source)
        XCTAssertEqual(info["sort"], "hot"); XCTAssertEqual(info["other"], "kept")
    }
    func testCosmeticViewNameFailureKeepsUsableCategories() throws {
        var source = htmlSource
        source.exploreUrl = #"[{"title":"筛选","type":"button","viewName":"missingFunction()"},{"title":"榜单","url":"/rank"}]"#
        let cats = try LegadoClient.exploreCategories(source)
        XCTAssertEqual(cats.count, 2); XCTAssertEqual(cats[0].displayTitle, "筛选")
    }

    private var requests: [URLRequest] = []

    override func setUp() {
        requests = []
        let pages: [String: (String, String)] = [
            // HTML site (GBK keyword, UTF-8 pages)
            "https://book.test/search?q=%CE%ED%B8%DB&p=1": ("""
                <html><head><meta charset="utf-8"></head><body><div class="result-list">
                <div class="item"><a class="title" href="/book/1/">雾港</a><span class="author">作者：测试</span><img src="/cover/1.jpg">
                <p class="intro">海边的故事</p><span>最新：第三章 灯塔</span></div>
                <div class="item"><a class="title" href="/book/2/">雾港外传</a><span class="author">作者：别人</span><img src="/cover/2.jpg">
                <p class="intro">番外</p><span>最新：后记</span></div>
                </div></body></html>
                """, "text/html"),
                "https://book.test/book/1/": ("""
                <html><body><h1>雾港</h1><div id="info"><p>作者：测试</p><p>状态：完结</p></div><div id="intro">一个港口的故事</div>
                <a id="toc" href="/book/1/list_1.html">目录</a></body></html>
                """, "text/html"),
                    "https://book.test/book/1/list_1.html": ("""
                <ul id="list"><li><a href="1.html">第一章 雨夜</a></li><li><a href="/book/1/2.html">第二章 渡口</a></li></ul>
                <a class="next" href="list_2.html">下一页</a>
                """, "text/html"),
                        "https://book.test/book/1/list_2.html": ("""
                <ul id="list"><li><a href="3.html">第三章 灯塔</a></li></ul><a class="next" href="list_2.html">下一页</a>
                """, "text/html"),
                            "https://book.test/book/1/1.html": ("""
                <div id="content">　　第一段<br>　　第二段<script>ad()</script></div><a id="next" href="1_2.html">下一页</a>
                """, "text/html"),
                                "https://book.test/book/1/1_2.html": ("""
                <div id="content"><p>第三段 广告abc</p></div><a id="next" href="2.html">下一章</a>
                """, "text/html"),
                                    // JSON API site
                                    "https://api.test/s": (#"{"data":{"list":[{"bookName":"雾港","authorName":"测试","id":7,"cover":"c.jpg","tags":["海","港"]}]}}"#, "application/json"),
                                    "https://api.test/book/7": (#"{"name":"雾港","toc":"https://api.test/toc/7"}"#, "application/json"),
                                    "https://api.test/toc/7": (#"{"chapters":[{"t":"一","u":"/c/1"},{"t":"二","u":"/c/2","vip":true}]}"#, "application/json"),
                                    "https://api.test/c/2": (#"{"content":"<p>甲</p><p>乙</p>"}"#, "application/json"),
                                ]
                                LegadoHTTP.transport = { [weak self] req in
                                    self?.requests.append(req)
                                    let u = req.url!.absoluteString
                                    guard let (body, ct) = pages[u] else {
                                        return (Data(), HTTPURLResponse(url: req.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!)
                                    }
                                    return (Data(body.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": ct])!)
                                }
                            }

                            override func tearDown() { LegadoHTTP.transport = nil }

                            private var htmlSource: LegadoSource {
                                LegadoSource(bookSourceUrl: "https://book.test", bookSourceName: "测试书站",
                                    searchUrl: "/search?q={{key}}&p={{page}},{\"charset\":\"gbk\"}",
                                    ruleSearch: ["bookList": "class.result-list@class.item", "name": "class.title@text", "author": "class.author@text",
                                        "bookUrl": "class.title@href", "coverUrl": "tag.img@src", "intro": "@css:p.intro@text",
                                        "lastChapter": "tag.span.1@text##最新："],
                                    ruleBookInfo: ["name": "tag.h1@text", "author": "id.info@tag.p.0@text", "intro": "id.intro@text", "tocUrl": "id.toc@href",
                                        "kind": "id.info@tag.p.-1@text"],
                                    ruleToc: ["chapterList": "id.list@tag.li", "chapterName": "tag.a@text", "chapterUrl": "tag.a@href", "nextTocUrl": "class.next@href"],
                                    ruleContent: ["content": "id.content@html", "nextContentUrl": "id.next@href", "replaceRegex": "##广告\\S*"])
                            }

                            private var jsonSource: LegadoSource {
                                LegadoSource(bookSourceUrl: "https://api.test", bookSourceName: "接口站",
                                    searchUrl: "https://api.test/s,{\"method\":\"POST\",\"body\":\"kw={{key}}&page={{page}}\"}",
                                    ruleSearch: ["bookList": "$.data.list[*]", "name": "$.bookName", "author": "$.authorName",
                                        "bookUrl": "https://api.test/book/{$.id}", "coverUrl": "$.cover@js:'https://img.test/' + result",
                                        "kind": "{{$.authorName}}-作者", "intro": "@js:java.md5Encode('a')", "lastChapter": "$.tags[*]"],
                                    ruleBookInfo: ["name": "$.name", "tocUrl": "$.toc"],
                                    ruleToc: ["chapterList": "-$.chapters[*]", "chapterName": "$.t", "chapterUrl": "$.u"],
                                    ruleContent: ["content": "$.content"])
                            }

                            func testHTMLSourceFlow() throws {
                                let s = htmlSource
                                let hits = try LegadoClient.search(s, key: "雾港")
                                XCTAssertEqual(requests.first?.url?.absoluteString, "https://book.test/search?q=%CE%ED%B8%DB&p=1", "keyword must be GBK-encoded")
                                XCTAssertEqual(hits.map(\.name), ["雾港", "雾港外传"])
                                XCTAssertEqual(hits[0].author, "测试", "作者： prefix stripped")
                                XCTAssertEqual(hits[0].bookURL, "https://book.test/book/1/")
                                XCTAssertEqual(hits[0].cover, "https://book.test/cover/1.jpg")
                                XCTAssertEqual(hits[0].intro, "海边的故事")
                                XCTAssertEqual(hits[0].latest, "第三章 灯塔")

                                let info = try LegadoClient.info(s, bookURL: hits[0].bookURL)
                                XCTAssertEqual(info.name, "雾港")
                                XCTAssertEqual(info.author, "测试")
                                XCTAssertEqual(info.kind, "状态：完结")
                                XCTAssertEqual(info.tocURL, "https://book.test/book/1/list_1.html")

                                let toc = try LegadoClient.toc(s, tocURL: info.tocURL)
                                XCTAssertEqual(toc.map(\.title), ["第一章 雨夜", "第二章 渡口", "第三章 灯塔"], "follows nextTocUrl once, no loop")
                                XCTAssertEqual(toc.map(\.url), ["https://book.test/book/1/1.html", "https://book.test/book/1/2.html", "https://book.test/book/1/3.html"])

                                let text = try LegadoClient.content(s, chapter: toc[0], nextChapterURL: toc[1].url)
                                XCTAssertEqual(text, "第一段\n第二段\n第三段", "page 2 joined, script dropped, replaceRegex applied, stops before next chapter")
                            }

                            func testJSONSourceFlow() throws {
                                let s = jsonSource
                                let hits = try LegadoClient.search(s, key: "雾港")
                                let req = try XCTUnwrap(requests.first)
                                XCTAssertEqual(req.httpMethod, "POST")
                                XCTAssertEqual(String(decoding: req.httpBody ?? Data(), as: UTF8.self), "kw=%E9%9B%BE%E6%B8%AF&page=1")
                                XCTAssertEqual(hits.count, 1)
                                let h = hits[0]
                                XCTAssertEqual(h.name, "雾港")
                                XCTAssertEqual(h.bookURL, "https://api.test/book/7", "{$.id} template")
                                XCTAssertEqual(h.cover, "https://img.test/c.jpg", "rule then @js: with result")
                                XCTAssertEqual(h.kind, "测试-作者", "{{ }} rule template")
                                XCTAssertEqual(h.intro, "0cc175b9c0f1b6a831c399e269772661", "java.md5Encode")
                                XCTAssertEqual(h.latest, "海\n港")

                                let info = try LegadoClient.info(s, bookURL: h.bookURL)
                                XCTAssertEqual(info.tocURL, "https://api.test/toc/7")
                                let toc = try LegadoClient.toc(s, tocURL: info.tocURL)
                                XCTAssertEqual(toc.map(\.title), ["二", "一"], "- reverses the list")
                                XCTAssertEqual(toc[0].url, "https://api.test/c/2")
                                XCTAssertEqual(try LegadoClient.content(s, chapter: toc[0], nextChapterURL: nil), "甲\n乙")
                            }

                            // MARK: Rule pieces

                            private func an(_ html: String) -> LegadoAnalyzer {
                                LegadoAnalyzer(html, baseURL: "https://x.test/a/", ctx: LegadoContext(source: htmlSource))
                            }

                            func testJsoupIndexesAndAttributes() throws {
                                let a = an("<ul><li class='c a'>1</li><li class='c'>2</li><li class='c'>3</li><li>4 <b>x</b></li></ul>")
                                XCTAssertEqual(try a.strings("tag.li.0@text"), ["1"])
                                XCTAssertEqual(try a.strings("tag.li.-1@ownText"), ["4"])
                                XCTAssertEqual(try a.strings("tag.li!0@text"), ["2", "3", "4 x"])
                                XCTAssertEqual(try a.strings("tag.li[1:2]@text"), ["2", "3"])
                                XCTAssertEqual(try a.strings("tag.li[0,2]@text"), ["1", "3"])
                                // Rules written for longer lists must not crash on short ones.
                                XCTAssertEqual(try a.strings("tag.li[5:9]@text"), [])
                                XCTAssertEqual(try a.strings("tag.li[2:9]@text"), ["3", "4 x"])
                                XCTAssertEqual(try a.strings("tag.li[9:2]@text"), ["4 x", "3"])
                                XCTAssertEqual(try a.strings("tag.p[0:3]@text"), [])
                                XCTAssertEqual(try a.strings("tag.li.7@text"), [])
                                XCTAssertEqual(try a.strings("class.c a@text"), ["1"], "multiple classes")
                                XCTAssertEqual(try a.strings("li.c:eq(1)@text"), ["2"], "css segment with :eq (sibling index)")
                                XCTAssertEqual(try a.strings("@css:ul li:has(b)@text"), ["4 x"], ":has")
                                XCTAssertEqual(try a.strings("@css:li:last-of-type@ownText"), ["4"])
                                XCTAssertEqual(try a.strings("@css:li:containsOwn(3)@text"), ["3"])
                                XCTAssertEqual(try a.strings("@css:li:gt(1)@text"), ["3", "4 x"])
                                XCTAssertEqual(try a.elements("tag.ul@children").count, 4)
                                XCTAssertEqual(try a.string("tag.li.0@text&&tag.li.1@text"), "1\n2")
                                XCTAssertEqual(try a.string("tag.p@text||tag.li.2@text"), "3")
                                XCTAssertEqual(try a.string("@XPath://li[2]/text()"), "2")
                                XCTAssertEqual(try a.string("//li[last()]/b/text()"), "x")
                            }

                            func testRegexAndPutGet() throws {
                                let a = an("<div id='n' data-id='42'>书名：雾港</div>")
                                XCTAssertEqual(try a.string("id.n@text##书名："), "雾港")
                                XCTAssertEqual(try a.string("id.n@text##书名：(.*)##《$1》###"), "《雾港》", "### keeps the first match, replaced")
                                    _ = try a.string("@put:{\"bid\":\"id.n@data-id\"}id.n@text")
                                    XCTAssertEqual(try a.string("@get:{bid}"), "42")
                                    // `@put` at the end of a rule (七猫: `title@put:{"bid":"$.id"}`), visible to a later operation on the same book.
                                    let ctx1 = LegadoContext(source: htmlSource); ctx1.book = ["bookUrl": "https://x.test/b/9"]
                                    let j = LegadoAnalyzer(["title": "雾港", "id": 9] as [String: Any], baseURL: "", ctx: ctx1)
                                    XCTAssertEqual(try j.string("title@put:{\"bid\":\"$.id\"}"), "雾港")
                                    let ctx2 = LegadoContext(source: htmlSource); ctx2.book = ["bookUrl": "https://x.test/b/9"]
                                    XCTAssertEqual(try LegadoAnalyzer("", baseURL: "", ctx: ctx2).string("@js:java.get('bid')"), "9")
                                    let list = LegadoAnalyzer("a=1;b=2;", baseURL: "", ctx: LegadoContext(source: htmlSource))
                                    let items = try list.elements(":(\\w)=(\\d);")
                                    XCTAssertEqual(items.count, 2)
                                    let g = LegadoAnalyzer(items[1], baseURL: "", ctx: LegadoContext(source: htmlSource))
                                    XCTAssertEqual(try g.string("$1-$2"), "b-2")
                                }

                                func testContentCleanup() {
                                    XCTAssertEqual(LegadoContent.clean("前世&lt;br/&gt;今生&lt;p&gt;第三段&lt;/p&gt;"), "前世\n今生\n第三段")
                                    XCTAssertEqual(LegadoContent.clean("<p>甲&amp;乙</p><br>　　丙"), "甲&乙\n丙")
                                }

                                func testJSONPathFeatures() {
                                    let j: [String: Any] = ["a": [["k": 1, "n": "x"], ["k": 2, "n": "y"], ["k": 3, "n": "z"]], "deep": ["b": ["n": "w"]]]
                                    XCTAssertEqual(LegadoJSONPath.read(j, "$.a[-1].n").map(LegadoJSONPath.text), ["z"])
                                    XCTAssertEqual(LegadoJSONPath.read(j, "$.a[0:2].n").map(LegadoJSONPath.text), ["x", "y"])
                                    XCTAssertEqual(LegadoJSONPath.read(j, "$.a[?(@.k > 1)].n").map(LegadoJSONPath.text), ["y", "z"])
                                    XCTAssertEqual(LegadoJSONPath.read(j, "$.a[?(@.n == 'x')].k").map(LegadoJSONPath.text), ["1"])
                                    XCTAssertEqual(LegadoJSONPath.read(j, "$..n").map(LegadoJSONPath.text).sorted(), ["w", "x", "y", "z"])
                                    XCTAssertEqual(LegadoJSONPath.read(j, "deep.b.n").map(LegadoJSONPath.text), ["w"], "no leading $")
                                    XCTAssertEqual(LegadoJSONPath.read(j, "$['deep']['b']['n']").map(LegadoJSONPath.text), ["w"])
                                    XCTAssertEqual(LegadoJSONPath.read([1, 2], "$.[*]").map(LegadoJSONPath.text), ["1", "2"], "dot before bracket")
                                }

                                func testJSSloppyModeAndJavaHelpers() throws {
                                    let a = an("<p>hi</p>")
                                    // Undeclared assignment (sloppy mode), base64, getString re-entry, top-level let in two evaluations.
                                    XCTAssertEqual(try a.string("@js:x = 2; let y = 3; String(x * y)"), "6")
                                    XCTAssertEqual(try a.string("@js:let y = 4; java.base64Decode(java.base64Encode('雾港' + y))"), "雾港4")
                                    XCTAssertEqual(try a.string("@js:java.getString('tag.p@text') + '!'"), "hi!")
                                    XCTAssertEqual(try a.string("<js>result.length > 0 ? 'ok' : 'no'</js>"), "ok")
                                    // Snippets may redeclare the injected names with let / const (光遇聚合 does `let key`).
                                    XCTAssertEqual(try a.string("@js:let key = 'k'; const result2 = key + '!'; result2"), "k!")
                                    XCTAssertEqual(try a.string("@js:var imp = new JavaImporter(); with (imp) { 'ok' }"), "ok")
                                    XCTAssertEqual(try a.string("@js:eval('1 + 2') + new Function('return 4')()"), "7", "eval allowed for book sources")
                                    XCTAssertEqual(try a.string("@js:java.t2s('簡體轉換與龍')"), "简体转换与龙")
                                    XCTAssertEqual(try a.string("@js:java.s2t('简体')"), "簡體")
                                    XCTAssertEqual(try a.string("@js:java.randomUUID().toString().length"), "36")
                                    XCTAssertEqual(try a.string("@js:source.key"), "https://book.test")
                                    XCTAssertEqual(try a.string("@js:var m = source.getLoginHeaderMap(); String(m.get('x')) + ',' + m.containsKey('x')"), "null,false")
                                    // Object.defineProperty keeps working (no accessor keys leak onto Object.prototype).
                                    XCTAssertEqual(try a.string("@js:var o = new Object(); Object.defineProperty(o, 'v', { value: 3 }); o.v"), "3")
                                    // NaN / huge numbers as bytes, empty inflate: no crash.
                                    XCTAssertEqual(LegadoBytes.data([Double.nan, 1e300, 65]), Data([0, 0, 65]))
                                    XCTAssertEqual(try LegadoBytes.inflate(Data(), raw: true), Data())
                                    // 长佩-style chapter name: template, then <js> with {{rule}} filled from the item, then ## cleanup.
                                    let item = LegadoAnalyzer(["order": 3, "name": "第3章 雨夜", "type": "item"] as [String: Any], baseURL: "", ctx: LegadoContext(source: htmlSource))
                                    XCTAssertEqual(try item.string("第{{$.order}}章 {{$.name}}\n<js>\nvol = \"{{$.type}}\"==\"volume\"?\" 📖 \":\"\"\nvol+result+vol\n</js>\n##第\\d+章\\s*(?=第\\d+章)"), "第3章 雨夜")
                                    XCTAssertEqual(try item.string("第{{$.order}}章##第"), "3章", "template then ##")
                                }

                                func testURLRules() throws {
                                    let ctx = LegadoContext(source: htmlSource)
                                    ctx.key = "a b"
                                    ctx.page = 2
                                    XCTAssertEqual(try LegadoURL.request("/s/<x,y,z>?k={{key}}&p={{page * 10}}", ctx: ctx, base: "https://book.test").request.url?.absoluteString,
                                        "https://book.test/s/y?k=a%20b&p=20")
                                    let r = try LegadoURL.request("https://h.test/q,{\"method\":\"POST\",\"body\":{\"k\":\"{{key}}\"},\"headers\":{\"X-A\":\"1\"}}", ctx: ctx, base: "")
                                    XCTAssertEqual(r.request.httpMethod, "POST")
                                    XCTAssertEqual(r.request.value(forHTTPHeaderField: "X-A"), "1")
                                    XCTAssertEqual(String(decoding: r.request.httpBody ?? Data(), as: UTF8.self), #"{"k":"a b"}"#, "JSON bodies keep the raw keyword")
                                    XCTAssertEqual(try LegadoURL.request("@js:'https://j.test/' + page", ctx: ctx, base: "").request.url?.absoluteString, "https://j.test/2")
                                    // The whole URL is a {{JS}} expression containing `,{` and `}}`-like text, followed by options (久久小说).
                                    let jj = try LegadoURL.request("{{(function(){var o={a:1};if(o.a){return 'http://j.test/s'}return ''})()}},{\"method\":\"POST\",\"body\":\"k={{key}}\"}", ctx: ctx, base: "")
                                    XCTAssertEqual(jj.request.url?.absoluteString, "http://j.test/s")
                                    XCTAssertEqual(jj.request.httpMethod, "POST")
                                    XCTAssertEqual(String(decoding: jj.request.httpBody ?? Data(), as: UTF8.self), "k=a%20b")
                                    // Non-strict options (single quotes, line breaks) like PO18.
                                    let po = try LegadoURL.request("https://p.test/s.php,{\n'charset':'utf-8',\n'method':'POST',\n'body':'searchkey={{key}}'\n}", ctx: ctx, base: "")
                                    XCTAssertEqual(po.request.url?.absoluteString, "https://p.test/s.php")
                                    XCTAssertEqual(po.request.httpMethod, "POST")
                                    XCTAssertEqual(String(decoding: po.request.httpBody ?? Data(), as: UTF8.self), "searchkey=a%20b")
                                }

                                func testImportParsesLegadoExport() throws {
                                    let json = #"""
            [{"bookSourceUrl":"https://a.test","bookSourceName":"A","bookSourceType":0,"enabled":true,"searchUrl":"/s?k={{key}}",
                    "ruleSearch":{"bookList":"class.item","name":"tag.a@text","checkKeyWord":123}, "weight": 0},
                {"bookSourceUrl":"https://audio.test","bookSourceName":"听书","bookSourceType":1,"searchUrl":"/s"},
                {"broken": true}]
            """#
                                    let list = try LegadoSourceStore.parse(Data(json.utf8))
                                    XCTAssertEqual(list.map(\.bookSourceName), ["A", "听书"], "broken entries skipped")
                                    XCTAssertEqual(list[0].ruleSearch?["checkKeyWord"], "123", "non-string rule values kept as text")
                                    XCTAssertTrue(list[0].supported)
                                    XCTAssertTrue(list[1].supported, "audio sources dispatch to native media, not the text cache")
                                }

                                /// Rhino `Packages.*` shim and Legado crypto helpers (as used by API sources such as 七猫).
                                func testJavaCompatibilityShim() throws {
                                    let a = an("<p/>")
                                    // MD5 through MessageDigest + java.lang.String bytes (signed bytes → hex).
                                    XCTAssertEqual(try a.string("""
                    @js:var b = Packages.java.security.MessageDigest.getInstance('MD5').digest(new Packages.java.lang.String('a').getBytes('UTF-8'));
                    var h = ''; for (var i = 0; i < b.length; i++) { var x = (b[i] & 0xff).toString(16); h += (x.length < 2 ? '0' : '') + x; } h
                    """), "0cc175b9c0f1b6a831c399e269772661")
                                            // AES-CBC round trip with IV prefix, like 七猫's qmDecode.
                                            XCTAssertEqual(try a.string("""
                        @js:var A = Packages.java.util.Arrays, B = Packages.java.util.Base64;
                        var key = new Packages.javax.crypto.spec.SecretKeySpec(new Packages.java.lang.String('242ccb8230d709e1').getBytes('UTF-8'), 'AES');
                        var iv = [1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16];
                        var c = Packages.javax.crypto.Cipher.getInstance('AES/CBC/PKCS5Padding');
                        c.init(1, key, new Packages.javax.crypto.spec.IvParameterSpec(iv));
                        var enc = iv.concat(c.doFinal(new Packages.java.lang.String('雾港·第一章').getBytes('UTF-8')));
                        var raw = B.getDecoder().decode(B.getEncoder().encodeToString(enc));
                        var d = Packages.javax.crypto.Cipher.getInstance('AES/CBC/PKCS5Padding');
                        d.init(2, key, new Packages.javax.crypto.spec.IvParameterSpec(A.copyOfRange(raw, 0, 16)));
                        String(new Packages.java.lang.String(d.doFinal(A.copyOfRange(raw, 16, raw.length)), 'UTF-8'))
                        """), "雾港·第一章")
                                                    // Legado helper: createSymmetricCrypto (ECB, Base64 in/out).
                                                    XCTAssertEqual(try a.string("@js:var c = java.createSymmetricCrypto('AES/ECB/PKCS5Padding', '1234567890abcdef'); c.decryptStr(c.encryptBase64('hello'))"), "hello")
                                                    // Raw deflate through Inflater(true): data compressed by Apple's zlib (raw deflate).
                                                    let src = Data("一段压缩过的正文。".utf8)
                                                    let comp = try (src as NSData).compressed(using: .zlib) as Data
                                                    let js = "@js:var b = [\(LegadoBytes.json(comp).map(String.init).joined(separator: ","))]; var inf = new Packages.java.util.zip.Inflater(true); inf.setInput(b, 0, b.length); var out = Packages.java.util.Arrays.copyOf(b, \(src.count)); inf.inflate(out); inf.end(); String(new Packages.java.lang.String(out, 'UTF-8'))"
                                                    XCTAssertEqual(try a.string(js), "一段压缩过的正文。")
                                                }

                                                /// Login: loginUi parsing (non-strict JSON), login() → login header on later requests, cache expiry.
                                                func testLoginFlow() throws {
                                                    var src = htmlSource
                                                    src.bookSourceUrl = "https://login.test"
                                                    src.loginUrl = """
function login() {
var info = source.getLoginInfoMap();
source.putLoginHeader(JSON.stringify({ Authorization: 'Bearer ' + info['账号'] }));
cache.put('t', 'v', 1);
return 'ok:' + info['账号'];
}
function hello() { return 'hi' }
"""
                                                    src.loginUi = "[{name:'账号',type:'text'},{name:'密码',type:'password'},{name:'模式',type:'select',chars:['快','慢'],default:'慢'},{name:'打招呼',type:'button',action:'hello()'}]"
                                                    LegadoSourceState.logout(src.bookSourceUrl)
                                                    let f = LegadoClient.loginFields(src)
                                                    XCTAssertEqual(f.map(\.name), ["账号", "密码", "模式", "打招呼"])
                                                    XCTAssertEqual(f[2].options, ["快", "慢"])
                                                    XCTAssertEqual(f[2].defaultValue, "慢")
                                                    XCTAssertEqual(f[3].action, "hello()")
                                                    XCTAssertEqual(try LegadoClient.runLogin(src, "hello()"), "hi")
                                                    LegadoSourceState.setLoginInfo(src.bookSourceUrl, ["账号": "u1"])
                                                    XCTAssertEqual(try LegadoClient.runLogin(src, "login()"), "ok:u1")
                                                    XCTAssertTrue(LegadoSourceState.isLoggedIn(src.bookSourceUrl))
                                                    // Every request of the source now carries the login header.
                                                    let r = try LegadoURL.request("/s", ctx: LegadoContext(source: src), base: src.bookSourceUrl)
                                                    XCTAssertEqual(r.request.value(forHTTPHeaderField: "Authorization"), "Bearer u1")
                                                    XCTAssertEqual(LegadoSourceState.cacheGet(src.bookSourceUrl, "t"), "v")
                                                    Thread.sleep(forTimeInterval: 1.2)
                                                    XCTAssertNil(LegadoSourceState.cacheGet(src.bookSourceUrl, "t"), "cache entry expired")
                                                    LegadoSourceState.logout(src.bookSourceUrl)
                                                    XCTAssertFalse(LegadoSourceState.isLoggedIn(src.bookSourceUrl))
                                                }

                                                /// java.webView runs page JS in a hidden WKWebView (长佩 reads its token from sessionStorage this way).
                                                func testHiddenWebView() async throws {
                                                    let s = htmlSource
                                                    let v = try await LegadoClient.run {
                                                        try LegadoAnalyzer("", baseURL: "", ctx: LegadoContext(source: s)).string(
                                                            "@js:java.webView(\"<script>sessionStorage.setItem('token','abc123')</script>\", 'https://example.invalid/', \"sessionStorage.getItem('token')\")")
                                                    }
                                                    XCTAssertEqual(v, "abc123")
                                                }

                                                /// org.jsoup / java.getElement / result.toArray() as used by 晋江-style sources.
                                                func testJsoupFromScripts() throws {
                                                    let a = an("<div id='n'><h1>雾港</h1><span itemprop='author'>测试</span><a class='x' href='/b/1'>一</a><a class='x' href='/b/2'>二</a></div>")
                                                    XCTAssertEqual(try a.string("@js:var J = org.jsoup.Jsoup.parse(result); J.select('h1').text() + '/' + J.select('span[itemprop=\"author\"]').text()"), "雾港/测试")
                                                    XCTAssertEqual(try a.string("@js:var J = org.jsoup.Jsoup.parse(result); J.select('a.x').attr('href') + ',' + J.select('a.x').size() + ',' + J.select('a.x').get(1).text()"), "/b/1,2,二")
                                                    XCTAssertEqual(try a.string("@js:java.getElement('id.n@tag.a.-1').text()"), "二")
                                                    XCTAssertEqual(try a.string("@js:java.getElement('@css:a.x').first().absUrl('href')"), "https://x.test/b/1")
                                                    // getStringList gives JS a list; getString gives it a newline-joined String (Legado semantics).
                                                    XCTAssertEqual(try a.strings("tag.a@href<js>result.toArray().map(function (x) { return x.split('/').pop() }).join('+')</js>"), ["1+2"])
                                                    XCTAssertEqual(try a.string("tag.a@href@js:result.replace(/\\n/g, ',')"), "/b/1,/b/2")
                                                }

                                                /// hutool AsymmetricCrypto("RSA").setPublicKey(x509).decryptStr(data): text "encrypted" with the private key,
                                                /// 3 blocks of a 1024-bit key (乐读's chapter text). Fixture made with openssl (sign, PKCS#1 v1.5).
                                                func testRSAPublicKeyDecrypt() throws {
                                                    let pub = "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQDoGQyCVF2rCBkJfGfvDXnKrYJcYOn2v75xyKBhHdXM4gEvYIyv8DYhW/jGHpMyaFVdLKeEaSIAoy7UWuGfYk4gt/2fKfcsYu+V/ZKL8ZOeUC9wJNZZQTijILzH3Fi7gYqFZQ3QiDoTjlWl52OhueKjxH2uiBMIuo3QyOgDFPMnNQIDAQAB"
                                                    let ct = "Z8FX7L57KL173hhYS5GzbJ7VwFwHV6S/HYlEhYdytTbaz1oTUAKulKLG+RAEjCF+6Ste1APN2MOIt1Xi4vs6QQj0YM12GOyZy83FYjvgrlO/9dfH2D1RlqV2zfbsWrdFHqwKMXl3ksYNSvdyb0As9iavX9u0zdwL1ReXudAW7ZhGS+ICcMNIE4LDwxkHv98Hz1kJIwt+3QvYsG+ipgEU8tnPpwoQCHop5wZVhlIA7HMsbGHqMe0ihz3srB8VTeUe5Konjxamwr/LBV7ttBxfT8KqQc9pCmbV0bU8yr4CBiRns/7mR/7IKzyFvejS5Ivmrg+v6mylTxJhbp/YJG11NlaYx+M3NvHrf5N5KAeFqxuxGHVoYyhmuuHJ0HDctGFtaWktiqCUNH/FYK+PPQdj6YK8QRrMTI++Dtiyh3OHhi/V5rBLPhJBObPfV8fzZOLaia420gW3YCSCVCbuxgTPWQVgoBU6Gh1puYduGmiceJrouBWWwdOYiE0kQDe4uwgt"
                                                    let a = an("<p/>")
                                                    let out = try a.string("@js:java.createAsymmetricCrypto('RSA').setPublicKey(java.base64DecodeToByteArray('\(pub)')).decryptStr(java.base64DecodeToByteArray('\(ct)'))")
                                                    XCTAssertEqual(out, String(repeating: "雾港的灯塔在岛的最北边，白色的墙皮已经剥落了大半。守塔人每天傍晚爬上一百二十级台阶去点灯。", count: 2))
                                                }

    func testDefaultTimeoutPerOperationAndPrefetchedTOCSkipsDuplicateFetch() async throws {
        var source = htmlSource
        source.ruleBookInfo = ["name": "tag.h1@text", "author": "id.info@tag.p.0@text"]
        source.ruleToc = ["chapterList": "id.list@tag.li", "chapterName": "tag.a@text", "chapterUrl": "tag.a@href"]
        let combinedHTML = """
        <html><body><h1>雾港</h1><div id="info"><p>作者：测试</p></div>
        <ul id="list"><li><a href="1.html">第一章 雨夜</a></li><li><a href="2.html">第二章 渡口</a></li></ul></body></html>
        """
        let lock = NSLock()
        nonisolated(unsafe) var seenTimeouts: [TimeInterval] = []
        nonisolated(unsafe) var fetchCount = 0
        LegadoHTTP.transport = { req in
            lock.lock()
            seenTimeouts.append(req.timeoutInterval)
            fetchCount += 1
            lock.unlock()
            return (Data(combinedHTML.utf8), HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "text/html"])!)
        }

        let (info, resp) = try await LegadoClient.run { try LegadoClient.infoWithResponse(source, bookURL: "https://book.test/book/1/") }
        XCTAssertEqual(info.name, "雾港")
        XCTAssertEqual(info.tocURL, "https://book.test/book/1/")
        XCTAssertEqual(seenTimeouts.last, LegadoHTTP.defaultTimeout)
        let toc = try await LegadoClient.run { try LegadoClient.toc(source, tocURL: info.tocURL, prefetched: resp) }
        XCTAssertEqual(toc.map(\.title), ["第一章 雨夜", "第二章 渡口"])
        XCTAssertEqual(fetchCount, 1)

        _ = try await LegadoClient.run(defaultTimeout: 10) { try LegadoClient.info(source, bookURL: "https://book.test/book/1/") }
        XCTAssertEqual(seenTimeouts.last, 10)
        _ = try await LegadoClient.run(defaultTimeout: 10) { try LegadoClient.info(source, bookURL: #"https://book.test/book/1/,{"timeout":25000}"#) }
        XCTAssertEqual(seenTimeouts.last, 25)
    }

    func testRunCancellationSignalsLegadoCancelToken() async throws {
        let entered = DispatchSemaphore(value: 0)
        let cancelled = DispatchSemaphore(value: 0)
        let task = Task {
            try await LegadoClient.run { () -> Int in
                guard let token = LegadoCancelToken.current else { return 0 }
                token.onCancel { cancelled.signal() }
                entered.signal()
                _ = cancelled.wait(timeout: .now() + 2)
                if token.isCancelled { throw CancellationError() }
                return 1
            }
        }
        XCTAssertEqual(entered.wait(timeout: .now() + 2), .success)
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("expected cancellation")
        } catch is CancellationError {
            // Expected
        }
    }
                                            }


/// Captured public pages from the exact collection reported by the user, not a synthetic success fixture.
final class RealRankRegressionTests: XCTestCase {
    private var root: URL { URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/legado-rank") }
    override func tearDown() { LegadoHTTP.transport = nil }
    /// Multiline request options are part of book identity, not a list of links.
    func testUnsupportedFormatsAreNotBadSources() throws {
        for kind in [2, 3] {
            let raw = "{\"bookSourceUrl\":\"https://example.org\",\"bookSourceType\":\(kind),\"exploreUrl\":\"/catalog\"}"
            let source = try XCTUnwrap(LegadoSourceStore.parse(Data(raw.utf8)).first)
            XCTAssertTrue(source.supported, "image(2) and file(3) book sources are now supported")
        }
        let unknown = try XCTUnwrap(LegadoSourceStore.parse(Data(#"{"bookSourceUrl":"https://example.org","bookSourceType":99,"exploreUrl":"/catalog"}"#.utf8)).first)
        XCTAssertFalse(unknown.supported)
        XCTAssertTrue(try XCTUnwrap(LegadoSourceStore.parse(Data(#"[{"sourceUrl":"https://example.org","ruleArticles":"a"}]"#.utf8)).first).isRSS)
        for raw in [#"{"sites":[],"spider":"x.jar"}"#] {
            XCTAssertThrowsError(try LegadoSourceStore.parse(Data(raw.utf8))) { error in
                XCTAssertTrue(error.localizedDescription.contains("不是坏源"))
            }
        }
    }

    func testMultilinePostBookURLPreservesIdentity() {
        let raw="https://example.org/detail,{\n  \"method\": \"POST\",\n  \"body\": \"book_id=12\"\n}"
        XCTAssertEqual(LegadoClient.firstRequestURL(raw),raw)
        XCTAssertNotEqual(LegadoClient.firstRequestURL(raw),LegadoClient.firstRequestURL(raw.replacingOccurrences(of:"book_id=12",with:"book_id=13")))
        XCTAssertEqual(LegadoClient.firstRequestURL(" /one\n /two "),"/one")
    }

    func testDependentFiltersRegenerateUrlsAndStayScoped() throws {
        let raw: [String:Any] = ["bookSourceUrl":"https://dependent-" + UUID().uuidString + ".example", "exploreUrl":#"@js:var g=infoMap.gender||'male';var ks=g==='female'?['romance','history']:['fantasy','scifi'];JSON.stringify([{title:'gender',type:'select',chars:['male','female'],default:'male'},{title:'kind',type:'select',chars:ks,default:ks[0]},{title:'list',url:'/list?gender='+g+'&kind='+(infoMap.kind||ks[0])+'&page={{page}}'}]);"#]
        let source = try XCTUnwrap(LegadoSourceStore.parse(JSONSerialization.data(withJSONObject: raw)).first)
        var cats = try LegadoClient.exploreCategories(source)
        XCTAssertEqual(cats.first { $0.title == "kind" }?.value, "fantasy")
        try LegadoClient.exploreAction(source, category: XCTUnwrap(cats.first { $0.title == "kind" }), value: "scifi")
        cats = try LegadoClient.exploreCategories(source)
        try LegadoClient.exploreAction(source, category: XCTUnwrap(cats.first { $0.title == "gender" }), value: "female")
        cats = try LegadoClient.exploreCategories(source)
        XCTAssertEqual(cats.first { $0.title == "kind" }?.value, "romance")
        XCTAssertTrue(cats.first { $0.title == "list" }?.url.contains("kind=romance") == true)
        XCTAssertEqual(try LegadoClient.exploreCategories(source).first { $0.title == "gender" }?.value, "female")
        var other = source; other.bookSourceUrl = "https://other-" + UUID().uuidString + ".example"
        XCTAssertEqual(try LegadoClient.exploreCategories(other).first { $0.title == "gender" }?.value, "male")
        other.exploreUrl = "热门::/rank"
        XCTAssertFalse(try LegadoClient.exploreCategories(other).contains { $0.isControl })
    }

    func testOptInTwoRealSourcesFilterRequests() throws {
        guard let path = ProcessInfo.processInfo.environment["STV_COMPAT_COLLECTION"] else { throw XCTSkip("set STV_COMPAT_COLLECTION") }
        let sources = try LegadoSourceStore.parse(Data(contentsOf: URL(fileURLWithPath:path)))
        let wanted = try ["七猫小说", "米读小说"].map { name in try XCTUnwrap(sources.first { $0.bookSourceName == name }) }
        var requests: [[String:Any]] = []; let lock = NSLock()
        let allowed = Set(["gender","book_preference","over","words","sort","page","tag_id","second_channel","status","rank","app","id","keyword"])
        LegadoHTTP.transport = { req in
            let sem = DispatchSemaphore(value:0)
            var reply: (Data?,URLResponse?,Error?) = (nil,nil,nil)
            URLSession.shared.dataTask(with:req) { d,r,e in reply=(d,r,e);sem.signal() }.resume()
            guard sem.wait(timeout:.now()+30) == .success else { throw LegadoError.network("diagnostic request timeout") }
            if let e=reply.2 { throw e }
            let response = try XCTUnwrap(reply.1 as? HTTPURLResponse)
            let u = try XCTUnwrap(req.url), c = URLComponents(url:u,resolvingAgainstBaseURL:false)
            var params:[String:String]=[:]
            for q in c?.queryItems ?? [] where allowed.contains(q.name) { params[q.name]=q.value ?? "" }
            if let body=req.httpBody, let text=String(data:body,encoding:.utf8), let b=URLComponents(string:"https://test.invalid/?"+text) {
                for q in b.queryItems ?? [] where allowed.contains(q.name) { params[q.name]=q.value ?? "" }
            }
            lock.lock();requests.append(["method":req.httpMethod ?? "GET","origin":u.host ?? "","path":u.path,"params":params,"status":response.statusCode]);lock.unlock()
            return (reply.0 ?? Data(),response)
        }
        defer { LegadoHTTP.transport=nil }
        var outcomes:[[String:Any]]=[]
        defer {
            if let dir=ProcessInfo.processInfo.environment["STV_SHOT_DIR"],let data=try? JSONSerialization.data(withJSONObject:["requests":requests,"outcomes":outcomes],options:[.prettyPrinted,.sortedKeys]) {
                try? data.write(to:URL(fileURLWithPath:dir).appendingPathComponent("ios-real-filter-requests.json"))
            }
        }
        for source in wanted {
            let scope="s|"+source.bookSourceUrl
            let saved=LegadoVars.get(scope,"__sourceVariable"),savedInfo=LegadoVars.get(scope,"__exploreInfoMap")
            LegadoVars.put(scope,"__sourceVariable","{}");LegadoVars.put(scope,"__exploreInfoMap","{}")
            defer { LegadoVars.put(scope,"__sourceVariable",saved ?? "{}");LegadoVars.put(scope,"__exploreInfoMap",savedInfo ?? "{}") }
            var cats=try LegadoClient.exploreCategories(source)
            func apply(_ label:String) throws {
                let button=try XCTUnwrap(cats.first { $0.title.replacingOccurrences(of:"● ",with:"").trimmingCharacters(in:.whitespaces)==label })
                try LegadoClient.exploreAction(source,category:button)
                cats=try LegadoClient.exploreCategories(source)
            }
            if source.bookSourceName == "七猫小说" {
                var selected=try XCTUnwrap(cats.first { !$0.isControl && !$0.url.isEmpty })
                try apply(try XCTUnwrap(cats.first { $0.title.hasPrefix("⚙ 筛选") }).title)
                for value in ["完结","50-100万","按评分"] { try apply(value) }
                selected=try XCTUnwrap(LegadoClient.refreshedCategory(selected,in:cats,group:selected.group))
                let books=try LegadoClient.explore(source,category:selected,page:1);XCTAssertFalse(books.isEmpty)
                let male=try XCTUnwrap(requests.last { ($0["path"] as? String)=="/api/v4/tag/index" }?["params"] as? [String:String])
                XCTAssertEqual(male["gender"],"1");XCTAssertEqual(male["over"],"1");XCTAssertEqual(male["words"],"2");XCTAssertEqual(male["sort"],"2");XCTAssertEqual(male["page"],"1")
                try apply("♀ 女频")
                selected=try XCTUnwrap(LegadoClient.refreshedCategory(selected,in:cats,group:selected.group))
                let female=try LegadoClient.explore(source,category:selected,page:1);XCTAssertFalse(female.isEmpty)
                let fp=try XCTUnwrap(requests.last { ($0["path"] as? String)=="/api/v4/tag/index" }?["params"] as? [String:String]);XCTAssertEqual(fp["gender"],"2")
                for value in ["全部状态","全部字数","按热度"] { try apply(value) }
                selected=try XCTUnwrap(LegadoClient.refreshedCategory(selected,in:cats,group:selected.group))
                let reset=try LegadoClient.explore(source,category:selected,page:1);XCTAssertFalse(reset.isEmpty)
                let rp=try XCTUnwrap(requests.last { ($0["path"] as? String)=="/api/v4/tag/index" }?["params"] as? [String:String]);XCTAssertEqual(rp["over"],"-99");XCTAssertEqual(rp["words"],"-99");XCTAssertEqual(rp["sort"],"0");XCTAssertEqual(rp["page"],"1")
                outcomes.append(["source":source.bookSourceName,"male":books.count,"female":female.count,"reset":reset.count,"passed":true])
            } else {
                let control=try XCTUnwrap(cats.first { $0.type=="select" })
                let first=try XCTUnwrap(cats.first { !$0.isControl && !$0.url.isEmpty })
                let male=try LegadoClient.explore(source,category:first,page:1);XCTAssertFalse(male.isEmpty)
                try LegadoClient.exploreAction(source,category:control,value:"女频");cats=try LegadoClient.exploreCategories(source)
                XCTAssertEqual(cats.first { $0.title==control.title }?.value,"女频")
                let femaleCategory=try XCTUnwrap(cats.first { !$0.isControl && !$0.url.isEmpty })
                let female=try LegadoClient.explore(source,category:femaleCategory,page:1);XCTAssertFalse(female.isEmpty)
                let scene=requests.filter { ($0["path"] as? String)=="/fiction/scene/getCategoryV4" }.compactMap { ($0["params"] as? [String:String])?["id"] }
                XCTAssertTrue(scene.contains("281"));XCTAssertTrue(scene.contains("282"))
                XCTAssertGreaterThan(Set(male.map(\.bookURL)).count,1);XCTAssertGreaterThan(Set(female.map(\.bookURL)).count,1)
                outcomes.append(["source":source.bookSourceName,"male":male.count,"female":female.count,"unique":Set(female.map(\.bookURL)).count,"passed":true])
            }
        }
    }

    func testOptInPublicDomainClassicFlow() throws {
        guard let path = ProcessInfo.processInfo.environment["STV_COMPAT_BOOK"] else { throw XCTSkip("set STV_COMPAT_BOOK") }
        let source = try XCTUnwrap(LegadoSourceStore.parse(Data(contentsOf: URL(fileURLWithPath: path))).first)
        XCTAssertTrue(source.supported)
        let category = try XCTUnwrap(LegadoClient.exploreCategories(source).first { $0.action == nil && !$0.url.isEmpty })
        let books = try LegadoClient.explore(source, category: category, page: 1)
        let first = try XCTUnwrap(books.first)
        let info = try LegadoClient.info(source, bookURL: first.bookURL)
        let toc = try LegadoClient.toc(source, tocURL: info.tocURL, book: ["name":first.name])
        let chapter = try XCTUnwrap(toc.first)
        let text = try LegadoClient.content(source, chapter: chapter, nextChapterURL: toc.dropFirst().first?.url, book: ["name":first.name])
        XCTAssertGreaterThan(text.count, 30)
        print("SOURCE_COMPAT_CLASSIC name=\(first.name) books=\(books.count) toc=\(toc.count) content=\(text.count)")
    }

    private static func stableURL(_ raw: String) -> String {
        guard var u = URLComponents(string: raw) else { return raw }
        u.queryItems = u.queryItems?.filter { !["t", "sign"].contains($0.name) }.sorted { $0.name < $1.name }
        return u.string ?? raw
    }

    func testExactUserQimaoFilterActionsRegenerateSameSelectedCategory() throws {
        let source = try XCTUnwrap(LegadoSourceStore.parse(Data(contentsOf: root.appendingPathComponent("source7-exact.json"))).first)
        let scope = "s|" + source.bookSourceUrl
        let saved = LegadoVars.get(scope, "__sourceVariable"), savedInfo = LegadoVars.get(scope, "__exploreInfoMap")
        LegadoVars.put(scope, "__sourceVariable", "{}"); LegadoVars.put(scope, "__exploreInfoMap", "{}")
        defer { LegadoVars.put(scope, "__sourceVariable", saved ?? ""); LegadoVars.put(scope, "__exploreInfoMap", savedInfo ?? "{}") }
        LegadoHTTP.transport = { request in
            let file: String
            if request.url!.path == "/api/v5/category/index" { file = "source7-category-index.json" }
            else if request.url!.path == "/api/v1/leader-board" { file = "source7-rank-index.json" }
            else { throw LegadoError.rule("unrecorded real-source request: " + request.url!.absoluteString) }
            return (try Data(contentsOf: self.root.appendingPathComponent(file)), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!)
        }
        var cats = try LegadoClient.exploreCategories(source)
        let original = try XCTUnwrap(cats.first { $0.title == "爽文" && !$0.isControl })
        try LegadoClient.exploreAction(source, category: XCTUnwrap(cats.first { $0.title.hasPrefix("⚙ 筛选") }))
        cats = try LegadoClient.exploreCategories(source)
        for title in ["完结", "50-100万", "按评分"] {
            try LegadoClient.exploreAction(source, category: XCTUnwrap(cats.first { $0.title == title }))
            cats = try LegadoClient.exploreCategories(source)
        }
        let chosen = try XCTUnwrap(LegadoClient.refreshedCategory(original, in: cats, group: original.group))
        XCTAssertEqual(chosen.selectionKey, original.selectionKey); XCTAssertNotEqual(chosen.url, original.url)
        XCTAssertTrue(chosen.url.hasSuffix(",page,1,2,2)}}"))
        XCTAssertEqual(cats.first { $0.title.hasPrefix("⚙ 筛选") }?.flexBasis, 1)
        let ctx = LegadoContext(source: source); ctx.page = 2
        let request = try LegadoURL.request(chosen.url, ctx: ctx, base: source.bookSourceUrl)
        let query = URLComponents(url: request.request.url!, resolvingAgainstBaseURL: false)?.queryItems ?? []
        for (key, value) in [("page", "2"), ("over", "1"), ("words", "2"), ("sort", "2")] { XCTAssertTrue(query.contains { $0.name == key && $0.value == value }) }
    }

    func testRealRankingThroughDetailAndTOCOffline() throws {
        let sources = try LegadoSourceStore.parse(Data(contentsOf: root.appendingPathComponent("sources.json")))
        let ids = [18, 28, 30, 59, 65, 109, 163]
        for (index, source) in zip(ids, sources) {
            let dir = root.appendingPathComponent(String(index))
            let routes = try JSONSerialization.jsonObject(with: Data(contentsOf: dir.appendingPathComponent("routes.json"))) as! [[String: Any]]
            LegadoHTTP.transport = { request in
                let body = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
                let route = try XCTUnwrap(routes.first { Self.stableURL($0["url"] as? String ?? "") == Self.stableURL(request.url!.absoluteString) && ($0["body"] as? String) == body }, "unrecorded request \(request.url!)")
                return (try Data(contentsOf: dir.appendingPathComponent(route["file"] as! String)), HTTPURLResponse(url: URL(string: route["responseURL"] as? String ?? request.url!.absoluteString)!, statusCode: route["status"] as! Int, httpVersion: nil, headerFields: ["Content-Type": route["contentType"] as! String])!)
            }
            let cats = try LegadoClient.exploreCategories(source)
            let category = try XCTUnwrap(cats.first { $0.action == nil && !$0.url.isEmpty })
            let hits = try LegadoClient.explore(source, category: category, page: 1)
            XCTAssertGreaterThan(hits.count, 1, source.bookSourceName)
            let hit = try XCTUnwrap(hits.first)
            XCTAssertFalse(hit.bookURL.contains("\n"))
            let info = try LegadoClient.info(source, bookURL: hit.bookURL)
            XCTAssertFalse(info.name.isEmpty, source.bookSourceName)
            let toc = try LegadoClient.toc(source, tocURL: info.tocURL)
            XCTAssertGreaterThan(toc.count, 1, source.bookSourceName)
            XCTAssertFalse(toc[0].title.isEmpty)
            XCTAssertTrue(toc[0].url.contains("http"))
            print("[rank-offline] \(index) \(source.bookSourceName): categories=\(cats.count) books=\(hits.count) detail=\(info.name) toc=\(toc.count) first=\(toc[0].title)")
        }
    }

    func testRealCollectionLiveRankingToTOC() throws {
        guard let file = ProcessInfo.processInfo.environment["STV_RANK_LIVE"] else { throw XCTSkip("set STV_RANK_LIVE to downloaded 1335.json") }
        LegadoHTTP.transport = nil
        let sources = try LegadoSourceStore.parse(Data(contentsOf: URL(fileURLWithPath: file)))
        for index in [7, 28, 30, 65] {
            let source = sources[index]
            let cats = try LegadoClient.exploreCategories(source)
            let category = try XCTUnwrap(cats.first { $0.action == nil && !$0.url.isEmpty })
            let hits = try LegadoClient.explore(source, category: category, page: 1)
            let hit = try XCTUnwrap(hits.first, source.bookSourceName)
            let info = try LegadoClient.info(source, bookURL: hit.bookURL)
            let toc = try LegadoClient.toc(source, tocURL: info.tocURL)
            XCTAssertGreaterThan(toc.count, 1)
            print("[rank-live] \(index) \(source.bookSourceName): cats=\(cats.count) books=\(hits.count) detail=\(info.name) toc=\(toc.count)")
        }
    }
}
