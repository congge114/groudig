import WebKit

@MainActor final class WebReader:NSObject,WKNavigationDelegate,NSWindowDelegate {
    private let panel=NSWindow(contentRect:NSRect(x:0,y:0,width:1100,height:660),styleMask:[.titled,.closable,.resizable,.miniaturizable],backing:.buffered,defer:false)
    private let cursor=ActionPointer.desktop
    private let client=Helium(research:true)
    private var job:Task<Void,Never>?
    private var selected:(source:WKWebView,href:String,tab:WKWebView)?
    private var views=[WKWebView]()
    var sourceRead:((URL,Int)->Void)?
    var update:((String)->Void)?
    var finished:((String)->Void)?
    private struct Link {
        let view:WKWebView
        let index:Int
        let title:String
        let href:String
        let host:String
    }
    private func browser()->WKWebView {
        let config=WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.preferences.javaScriptCanOpenWindowsAutomatically=false
        let w=WKWebView(frame:panel.contentView!.bounds,configuration:config)
        w.navigationDelegate=self
        w.pageZoom=0.9
        views.append(w)
        return w
    }
    private func show(_ w:WKWebView,_ label:String) {
        panel.contentView=w
        panel.title="Groudig   ·   "+label
        update?(label)
    }
    private func allowed(_ url:URL?)->Bool {
        guard let url,url.scheme=="https",url.user==nil,url.password==nil,url.port==nil || url.port==443,
              let h=url.host?.lowercased(),h.contains("."),h.last?.isLetter==true,
              ![".local",".localhost",".internal",".home",".lan"].contains(where:h.hasSuffix) else {return false}
        return true
    }
    func webView(_ webView:WKWebView,decidePolicyFor action:WKNavigationAction,decisionHandler:@escaping(WKNavigationActionPolicy)->Void) {
        if let link=selected,webView===link.source,action.request.httpMethod=="GET",
           action.request.url?.absoluteString==link.href,allowed(action.request.url) {
            selected=nil
            decisionHandler(.cancel)
            link.tab.load(action.request)
            return
        }
        decisionHandler(action.targetFrame?.isMainFrame==true && action.request.httpMethod=="GET" && allowed(action.request.url) && !action.shouldPerformDownload ? .allow:.cancel)
    }
    func webView(_ webView:WKWebView,decidePolicyFor response:WKNavigationResponse,decisionHandler:@escaping(WKNavigationResponsePolicy)->Void){
        decisionHandler(allowed(response.response.url) && response.response.mimeType=="text/html" ? .allow:.cancel)
    }
    func windowWillClose(_ notification:Notification){
        cursor.rest()
        job?.cancel();client.close()
        if job != nil {finished?("已停止网页阅读。")}
        job=nil
    }
    func close(){
        cursor.rest()
        finished=nil;job?.cancel();job=nil;client.close()
        views.forEach{$0.stopLoading()}
        panel.close()
    }
    func run(_ query:String) {
        panel.isReleasedWhenClosed=false;panel.delegate=self;panel.center()
        let first=browser()
        show(first,"正在搜索 "+query)
        panel.orderFrontRegardless()
        first.load(URLRequest(url:searchURL(query,0)))
        job=Task {
            let result:String
            do {
                try await withCheckedThrowingContinuation { (c:CheckedContinuation<Void,Error>) in client.connect{c.resume(with:$0)} }
                result=try await read(query,first)
            } catch {result=error.localizedDescription}
            guard !Task.isCancelled else {return}
            job=nil;client.close();finished?(result)
        }
    }
    private func searchURL(_ q:String,_ n:Int)->URL {
        var u=URLComponents(string:n==1 ? "https://search.yahoo.com/search":"https://html.duckduckgo.com/html/")!
        u.queryItems=[URLQueryItem(name:n==1 ? "p":"q",value:q)]
        return u.url!
    }
    private func links(_ w:WKWebView) async throws ->[Link] {
        let script="""
        [...document.querySelectorAll('a.result__a, #web h3 a, #web a:has(h3), #web .compTitle a')].slice(0,12)
        .map(a=>[String([...document.links].indexOf(a)),a.innerText.slice(0,160),a.href])
        """
        for _ in 0..<24 {
            try await Task.sleep(nanoseconds:200_000_000)
            guard let rows=try? await w.evaluateJavaScript(script) as? [[String]],!rows.isEmpty else {continue}
            return rows.compactMap { row in
                guard row.count==3,let i=Int(row[0]),i>=0,let url=URL(string:row[2]),allowed(url) else {return nil}
                var target=url
                if url.host=="rd.search.yahoo.com",let part=row[2].components(separatedBy:"/RU=").dropFirst().first,
                   let value=String(part.prefix(while:{$0 != "/"})).removingPercentEncoding,let u=URL(string:value){target=u}
                if let q=URLComponents(url:url,resolvingAgainstBaseURL:false)?.queryItems?.first(where:{$0.name=="uddg"})?.value,let u=URL(string:q){target=u}
                guard allowed(target),let host=target.host,!host.contains("duckduckgo.com"),host != "rd.search.yahoo.com" else {return nil}
                return Link(view:w,index:i,title:row[1],href:row[2],host:host)
            }
        }
        return []
    }
    private func visit(_ link:Link) async throws ->(URL,String)? {
        let source=link.view
        show(source,"打开 "+link.host)
        let ref="document.links["+String(link.index)+"]"
        guard let href=try? await source.evaluateJavaScript(ref+".href") as? String,href==link.href else {return nil}
        _=try? await source.evaluateJavaScript("(()=>{let a="+ref+";a.scrollIntoView({block:'center'});a.style.outline='3px solid #39adff';a.style.outlineOffset='4px'})()")
        try await Task.sleep(nanoseconds:180_000_000)
        let encoded=String(decoding:try JSONEncoder().encode(link.href),as:UTF8.self)
        let locate="""
        (()=>{const a=\(ref);if(!a||a.href!==\(encoded))return null;
        const r=[...a.getClientRects()].find(r=>r.width>0&&r.height>0&&r.top>=0&&r.bottom<=innerHeight);
        if(!r)return null;
        const x=r.left+Math.min(38,r.width/2),y=r.top+r.height/2;
        return a.contains(document.elementFromPoint(x,y))?[x/innerWidth,y/innerHeight]:null})()
        """
        let w=browser()
        defer {selected=nil}
        do {
            defer {cursor.rest()}
            guard panel.isVisible && !panel.isMiniaturized && panel.isOnActiveSpace else {return nil}
            var clickPoint:CGPoint?
            do {
                func destination() async ->CGPoint? {
                    guard let pos=try? await source.evaluateJavaScript(locate) as? [Double],pos.count==2 else {return nil}
                    let bounds=panel.convertToScreen(source.convert(source.bounds,to:nil))
                    return CGPoint(x:bounds.minX+pos[0]*bounds.width,y:bounds.maxY-pos[1]*bounds.height)
                }
                var origin=CGPoint(x:panel.frame.midX,y:panel.frame.maxY)
                for _ in 0..<3 {
                    guard let target=await destination() else {return nil}
                    try await cursor.glide(from:origin,to:target,label:"打开网页")
                    try await Task.sleep(nanoseconds:400_000_000)
                    if let current=await destination(),abs(current.x-target.x)<2,abs(current.y-target.y)<2 {
                        clickPoint=current
                        break
                    }
                    origin=target
                }
            }
            try Task.checkCancellation()
            guard let clickPoint,source.window===panel else {return nil}
            selected=(source,href,w)
            try cursor.clickWindow(panel,at:clickPoint)
            try await Task.sleep(nanoseconds:160_000_000)
        }
        for _ in 0..<12 where selected != nil {try await Task.sleep(nanoseconds:50_000_000)}
        guard selected==nil else {return nil}
        show(w,"加载 "+link.host)
        let script="""
        (()=>{const root=document.querySelector('article')||document.querySelector('main,[role=main]')||document.body;
        if(!root||document.readyState==='loading'||document.querySelector('input[type=password]')?.offsetHeight)return '';
        const block=[...root.querySelectorAll('h1,h2,h3,p,li,blockquote,td,pre')].filter(e=>e.offsetHeight&&!e.closest('nav,aside,footer,form,header,[role=navigation]')&&!e.querySelector('li,p'));
        return block.map(e=>e.innerText.trim()).filter(Boolean).join('\\n')})()
        """
        var previous=""
        for _ in 0..<35 {
            try await Task.sleep(nanoseconds:300_000_000)
            guard let url=w.url,allowed(url),let host=url.host,!["html.duckduckgo.com","search.yahoo.com","rd.search.yahoo.com"].contains(host),
                  let body=try? await w.evaluateJavaScript(script) as? String,body.count>=650 else {continue}
            guard previous==body else {previous=body;continue}
            guard body.count<=48000,!body.lowercased().contains("verify you are human") else {return nil}
            show(w,"阅读 "+host+" · "+String(body.count)+" 字符")
            for pos in [0.28,0.62,0.92] {
                _=try? await w.evaluateJavaScript("window.scrollTo({top:document.body.scrollHeight*"+String(pos)+",behavior:'smooth'})")
                try await Task.sleep(nanoseconds:600_000_000)
            }
            return (url,body)
        }
        return nil
    }
    private func read(_ query:String,_ first:WKWebView) async throws ->String {
        let expansion=try? await client.webPrompt(["phase":"expand","query":query])
        let extra=(expansion?["terms"] as? [String] ?? []).filter{WebSearch.url($0) != nil}
        var candidates=[Link]()
        var seen=Set<String>()
        for (n,q) in ([query]+Array(extra.prefix(2))).enumerated() {
            try Task.checkCancellation()
            let w=n==0 ? first:browser()
            if n>0 {show(w,"检索 "+q);w.load(URLRequest(url:searchURL(q,n)))}
            for l in try await links(w) where seen.insert(l.href).inserted {candidates.append(l)}
            try await Task.sleep(nanoseconds:420_000_000)
        }
        guard !candidates.isEmpty else {throw Problem("搜索页未提供可读链接，暂时无法核实正文。")}
        update?("正在挑选来源")
        let results=candidates.enumerated().map{[$0.offset.description,$0.element.host,$0.element.title]}
        let ranking=try await client.webPrompt(["phase":"rank","query":query,"results":results])
        let ids=ranking["ids"] as? [Int] ?? []
        var articles=[Obj](),hosts=[String](),tried=Set<Int>()
        for id in ids.prefix(12) where candidates.indices.contains(id) && tried.insert(id).inserted {
            try Task.checkCancellation()
            let link=candidates[id]
            guard !hosts.contains(link.host) else {continue}
            if let (url,body)=try await visit(link),let host=url.host,!hosts.contains(host) {
                hosts.append(host)
                sourceRead?(url,body.count)
                articles.append(["id":hosts.count,"host":host,"text":body])
                update?("已读 "+String(hosts.count)+" 篇 · "+host)
                if hosts.count>=5 {break}
            }

        }
        guard !articles.isEmpty else {throw Problem("未能读取相关网页正文，无法核实结论。")}
        update?("正在核对 "+String(articles.count)+" 篇正文")
        let report=try await client.webPrompt(["phase":"read","query":query,"articles":articles])
        guard let summary=report["summary"] as? String,!summary.isEmpty else {throw Problem("未能汇总正文。")}
        let sources=hosts.enumerated().map{"["+String($0.offset+1)+"] "+$0.element.replacingOccurrences(of:"^www[.]",with:"",options:.regularExpression)}
        return (hosts.count<3 ? "可读来源有限。":"")+String(summary.prefix(360))+"\n"+sources.joined(separator:"  ")
    }
}
