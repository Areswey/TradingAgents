// SPDX-License-Identifier: Apache-2.0
import AppKit
import Foundation
import SwiftUI

struct Source: Decodable, Identifiable {
    let n: Int
    let tool, label, source: String
    let asOf: String?
    var id: Int { n }
}
struct ChatMessage: Decodable, Identifiable {
    let id, role: String
    var text: String
    var status: String?
    var sources: [Source]?
}
struct SavedChat: Decodable, Identifiable {
    let id, title, updated: String
    let turns: Int
}
struct ResearchPlan: Decodable {
    let token: String
    let steps: [String]
}
struct Clarification: Decodable, Identifiable {
    struct Choice: Decodable, Identifiable {
        let label: String
        let note: String?
        var id: String { label }
    }
    let question, header: String
    let options: [Choice]
    var id: String { header + question }
}
struct Settings: Decodable {
    let version, model, provider, endpoint: String
    let ready, tauric: Bool
    let configNotice: String?
    let sessions: [SavedChat]
}
struct Wire: Decodable {
    let kind: String
    let request, session, turn, message, text, status: String?
    let protocolVersion: Int?
    let state: Settings?
    let messages: [ChatMessage]?
    let sources: [Source]?
    let plan: ResearchPlan?
    let questions: [Clarification]?
    enum CodingKeys: String, CodingKey {
        case kind, request, session, turn, message, text, status, state, messages, sources, plan, questions
        case protocolVersion = "protocol"
    }
}

@MainActor
final class Workspace: ObservableObject {
    @Published var settings: Settings?
    @Published var waiting = false
    @Published var busy = false
    @Published var messages: [ChatMessage] = []
    @Published var session: String?
    @Published var draft = ""
    @Published var query = ""
    @Published var mode = "auto"
    @Published var plan: ResearchPlan?
    @Published var questions: [Clarification] = []
    @Published var note = ""
    @Published var progress = ""
    @Published var error = ""
    @Published var showSettings = false
    @Published var savingConfig = false
    @Published var ready = false

    private var process: Process?
    private var writer: FileHandle?
    private var reader: FileHandle?
    private var pending: [String: String] = [:]
    private var incoming = Data()
    private var runningTurn: String?
    private var queuedDelta = ""
    private var deltaFlushScheduled = false

    var usable: Bool { ready && !busy && !waiting }
    var canSend: Bool { usable && settings?.ready == true && !draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    func connect() {
        guard process?.isRunning != true else { return }
        error = ""; note = ""; incoming = Data(); pending = [:]
        guard let exe=Bundle.main.url(forAuxiliaryExecutable: "TradingAgentsBridge")
          ?? Bundle.main.resourceURL?.appendingPathComponent("TradingAgentsBridge"),
              FileManager.default.isExecutableFile(atPath:exe.path) else {
            error="安装包缺少研究后台，请重新安装。"; return
        }
        let task=Process()
        let into=Pipe(), from=Pipe()
        let env=ProcessInfo.processInfo.environment
        let fallback=FileManager.default.urls(for:.applicationSupportDirectory,in:.userDomainMask).first!.appendingPathComponent("TradingAgents Desktop")
        task.executableURL=exe
        task.arguments=[env["TRADINGAGENTS_DESKTOP_HOME"] ?? fallback.path]
        task.environment=["PATH":"/usr/bin:/bin","HOME":NSHomeDirectory(),"LANG":"zh_CN.UTF-8"]
        task.standardInput=into;task.standardOutput=from;task.standardError=FileHandle.nullDevice
        writer=into.fileHandleForWriting;reader=from.fileHandleForReading
        reader?.readabilityHandler={ [weak self] handle in
            let chunk=handle.availableData
            if chunk.isEmpty { handle.readabilityHandler=nil }
            DispatchQueue.main.async { [weak self] in self?.ingest(chunk) }
        }
        task.terminationHandler={ [weak self] _ in
            DispatchQueue.main.async { [weak self] in
                guard let self else {return}
                self.reader?.readabilityHandler=nil
                self.ready=false;self.busy=false;self.waiting=false;self.savingConfig=false
                if self.error.isEmpty { self.error="研究后台已断开。未保存的回答不会自动重发。" }
            }
        }
        do {
            try task.run()
            process=task
            send("hello")
        } catch {
            self.error="研究后台无法启动。请检查安装包。"
        }
    }
    func disconnect() {
        if process?.isRunning == true { send("quit");try? writer?.close() }
    }
    private func send(_ action:String,_ fields:[String:String]=[:]) {
        let id=UUID().uuidString
        var request=fields
        request["request"]=id;request["action"]=action;pending[id]=action
        do {
            var data=try JSONSerialization.data(withJSONObject:request)
            data.append(10)
            guard let writer else{throw CocoaError(.fileWriteUnknown)}
            try writer.write(contentsOf:data)
        } catch {
            pending.removeValue(forKey:id);waiting=false;savingConfig=false
            self.error="无法连接研究后台。请重新连接后重试。"
        }
    }
    func submit(_ text:String?=nil) {
        let submitted=(text ?? draft).trimmingCharacters(in:.whitespacesAndNewlines)
        guard usable,settings?.ready==true,!submitted.isEmpty else { return }
        guard submitted.count<=25_000 else {error="单条问题不能超过 25,000 字。";return}
        waiting=true;error="";note="";progress="";send("ask",["text":submitted,"mode":mode])
    }
    func open(_ id:String){guard usable,session != id else{return}; waiting=true;send("open",["id":id])}
    func newChat(){guard usable else{return};waiting=true;send("new")}
    func confirm(){guard usable,let plan else{return};waiting=true;error="";send("approve",["token":plan.token])}
    func dismissPlan(){guard usable else{return};send("cancelPlan")}
    func stop(){guard busy else{return};progress="正在停止…";send("stop")}
    func save(provider:String,model:String,key:String,endpoint:String,tauric:String){
        guard usable else{return}
        savingConfig=true; error=""
        send("configure",["provider":provider,"model":model,"key":key,"endpoint":endpoint,"tauric":tauric])
    }
    private func ingest(_ bytes:Data) {
        guard !bytes.isEmpty else{return}
        incoming.append(bytes)
        while let sep=incoming.firstIndex(of:10){
            let line=Data(incoming[..<sep]);incoming.removeSubrange(...sep)
            if let wire=try? JSONDecoder().decode(Wire.self,from:line){handle(wire)}
        }
        if incoming.count>12_000_000 { incoming.removeAll();error="后台返回过大的单条消息。";process?.terminate() }
    }
    private func handle(_ wire:Wire){
        switch wire.kind {
        case "ok":
            let action=wire.request.flatMap{pending.removeValue(forKey:$0)}
            switch action {
            case "hello":
                ready=wire.protocolVersion==1
                if !ready {error="客户端与后台版本不兼容。"}
                if let next=wire.state{settings=next}
                if CommandLine.arguments.contains("--verify-launch"),
                   ProcessInfo.processInfo.environment["TRADINGAGENTS_DESKTOP_HOME"] != nil {
                    let evidence = "startup: bridge=\(ready ? "ready" : "failed") window=\(NSApp.windows.count)\n"
                    FileHandle.standardOutput.write(Data(evidence.utf8))
                    disconnect()
                    NSApp.terminate(nil)
                }
            case "configure":
                savingConfig=false
                if let next=wire.state{settings=next}
                messages=[];session=nil;draft="";plan=nil;questions=[]
                showSettings=false
                note=settings?.ready == true ? "设置已保存。发送研究问题后才会验证服务连通性。" : "需要有效的认证信息后才能研究。"
            case "new","open":
                waiting=false;messages=wire.messages ?? [];session=wire.session;draft="";error="";note="";plan=nil;questions=[]
            case "cancelPlan":
                plan=nil;questions=[];note="计划已取消，未开始研究。"
            default: break
            }
        case "error","fatal":
            let action=wire.request.flatMap{pending.removeValue(forKey:$0)}
            if action=="configure"{savingConfig=false}
            waiting=false
            error=wire.message ?? "操作失败，请重试。"
        case "state": if let next=wire.state {settings=next}
        case "session": session=wire.session
        case "started":
            guard let t=wire.turn else{return}
            session=wire.session
            waiting=false;busy=true;plan=nil;questions=[];draft="";progress="正在研究";note=""
            queuedDelta="";runningTurn=t
            messages.append(ChatMessage(id:t+":q",role:"user",text:wire.text ?? "",status:nil,sources:nil))
            messages.append(ChatMessage(id:t+":a",role:"assistant",text:"",status:nil,sources:nil))
        case "delta":
            guard wire.turn==runningTurn else{return}
            queuedDelta += wire.text ?? ""
            if !deltaFlushScheduled {
                deltaFlushScheduled=true
                DispatchQueue.main.asyncAfter(deadline:.now()+0.05){[weak self] in self?.flushDelta()}
            }
        case "progress":
            guard wire.turn==runningTurn else{return};progress=wire.text ?? ""
        case "notice": note=wire.text ?? ""
        case "storageNotice": note=wire.message ?? ""
        case "done":
            guard let t=wire.turn,t==runningTurn else{return}
            queuedDelta=""
            if let i=messages.lastIndex(where:{$0.id==t+":a"}){
                messages[i].text=wire.text ?? "";messages[i].sources=wire.sources
                messages[i].status=wire.status
            }
            runningTurn=nil;busy=false;waiting=false;progress=""
            plan=wire.plan;questions=wire.questions ?? []
        default: break
        }
    }
    private func flushDelta(){
        deltaFlushScheduled=false
        guard let t=runningTurn,!queuedDelta.isEmpty,let i=messages.lastIndex(where:{$0.id==t+":a"}) else {return}
        messages[i].text+=queuedDelta;queuedDelta=""
    }
}

struct Palette {
    let ink, muted, surface, panel, line, brand, pill: Color
    init(_ mode:ColorScheme){
        if mode == .dark {
            ink=Color(red:0.92,green:0.95,blue:0.99);muted=Color(red:0.65,green:0.72,blue:0.80)
            surface=Color(red:0.07,green:0.10,blue:0.14);panel=Color(red:0.095,green:0.14,blue:0.20)
            line=Color(red:0.20,green:0.27,blue:0.35);brand=Color(red:0.50,green:0.73,blue:1);pill=Color(red:0.13,green:0.20,blue:0.28)
        }else{
            ink=Color(red:0.055,green:0.09,blue:0.16);muted=Color(red:0.28,green:0.34,blue:0.43)
            surface=Color(red:0.98,green:0.985,blue:0.995);panel=Color(red:0.935,green:0.955,blue:0.98)
            line=Color(red:0.79,green:0.84,blue:0.90);brand=Color(red:0.12,green:0.23,blue:0.37);pill=Color(red:0.89,green:0.93,blue:0.98)
        }
    }
}

struct DeskView: View {
    @Environment(\.colorScheme) var scheme
    @StateObject var work=Workspace()
    @FocusState var writing:Bool
    var c:Palette {Palette(scheme)}
    var filtered:[SavedChat]{
        let all=work.settings?.sessions ?? []
        return work.query.isEmpty ? all : all.filter{$0.title.localizedCaseInsensitiveContains(work.query)}
    }
    var body:some View{
        HStack(spacing:0){
            sidebar.frame(width:248)
            Rectangle().fill(c.line).frame(width:1)
            VStack(spacing:0){
                top
                Divider().overlay(c.line)
                timeline
                composer
            }.frame(maxWidth:.infinity,maxHeight:.infinity)
        }
        .background(c.surface)
        .foregroundStyle(c.ink)
        .frame(minWidth:810,minHeight:580)
        .task{work.connect()}
        .sheet(isPresented:$work.showSettings){ConfigView(work:work,c:c)}
        .onReceive(NotificationCenter.default.publisher(for:NSApplication.willTerminateNotification)){_ in work.disconnect()}
    }
    var sidebar:some View{
        VStack(alignment:.leading,spacing:14){
            HStack(spacing:10){
                Image(systemName:"chart.line.uptrend.xyaxis").font(.system(size:18,weight:.semibold)).foregroundStyle(.white)
                    .frame(width:38,height:38).background(Color(red:0.12,green:0.23,blue:0.37),in:RoundedRectangle(cornerRadius:11))
                    .accessibilityHidden(true)
                VStack(alignment:.leading,spacing:2){Text("TradingAgents").font(.headline);Text("智能投研").font(.caption).foregroundStyle(c.muted)}
            }.padding(.top,19)
            Button {work.newChat();writing=true} label:{
                Label("新建研究",systemImage:"square.and.pencil").frame(maxWidth:.infinity,alignment:.leading)
            }.controlSize(.large).keyboardShortcut("n",modifiers:[.command,.shift]).disabled(!work.usable)
            TextField("搜索会话标题",text:$work.query).textFieldStyle(.roundedBorder).accessibilityLabel("搜索会话标题")
            Text("研究历史").font(.caption.weight(.semibold)).foregroundStyle(c.muted)
            ScrollView{
                LazyVStack(alignment:.leading,spacing:4){
                    if filtered.isEmpty{Text(work.query.isEmpty ? "还没有已保存的会话":"没有匹配的标题").font(.caption).foregroundStyle(c.muted).padding(.vertical,10)}
                    ForEach(filtered){chat in
                        Button{work.open(chat.id)}label:{
                            HStack{
                                VStack(alignment:.leading,spacing:3){
                                    Text(chat.title.isEmpty ? "未命名研究":chat.title).lineLimit(1)
                                    Text(String(chat.updated.prefix(10))+"  ·  "+String(chat.turns)+" 轮").font(.caption).foregroundStyle(c.muted)
                                };Spacer(minLength:0)
                            }.padding(8).background(work.session==chat.id ? c.pill:Color.clear,in:RoundedRectangle(cornerRadius:8)).contentShape(Rectangle())
                        }.buttonStyle(.plain).accessibilityAddTraits(work.session==chat.id ? .isSelected:[]).disabled(!work.usable)
                    }
                }
            }
            Divider()
            HStack {
                Button{work.showSettings=true}label:{Label("连接设置",systemImage:"slider.horizontal.3")}.disabled(!work.usable).accessibilityHint("设置模型和可选数据源")
                Spacer()
                Text(work.settings.map{"v"+$0.version} ?? "—").font(.caption.monospaced()).foregroundStyle(c.muted)
            }.padding(.bottom,15)
        }.padding(.horizontal,16).background(c.panel)
    }
    var top:some View{
        HStack{
            VStack(alignment:.leading,spacing:4){Text("研究对话").font(.title3.weight(.semibold));Text(work.settings?.model.isEmpty==false ? work.settings!.model:"尚未配置模型").font(.caption).foregroundStyle(c.muted).lineLimit(1)}
            Spacer()
            Picker("研究模式",selection:$work.mode){Text("自动研究").tag("auto");Text("计划研究").tag("plan")}
                .pickerStyle(.segmented).labelsHidden().frame(width:190).accessibilityLabel("研究模式").disabled(work.busy || work.waiting || work.plan != nil || !work.questions.isEmpty)
            if !work.ready {Button("重新连接"){work.connect()}}
        }.padding(.horizontal,24).padding(.vertical,14)
    }
    var timeline:some View{
        ScrollViewReader{scroll in
            ScrollView{
                LazyVStack(alignment:.leading,spacing:23){
                    if work.messages.isEmpty{welcome}
                    ForEach(work.messages){m in
                        if m.role=="user" {
                            HStack{Spacer(minLength:24);Text(m.text).textSelection(.enabled).padding(13).background(c.pill,in:RoundedRectangle(cornerRadius:13))}
                        }else{
                            VStack(alignment:.leading,spacing:10){
                                Label("研究助手",systemImage:"chart.bar.xaxis").font(.caption.weight(.semibold)).foregroundStyle(c.brand)
                                if !m.text.isEmpty{ResearchText(text:m.text,c:c).textSelection(.enabled)}
                                if let sources=m.sources,!sources.isEmpty{
                                    DisclosureGroup("核对数据来源 · \(sources.count) 项"){
                                        VStack(alignment:.leading,spacing:7){ForEach(sources){s in
                                            Text("[\(s.n)] \(s.label.isEmpty ? s.tool:s.label) · \(s.source)"+(s.asOf.map{" · "+$0} ?? ""))
                                                .font(.callout).foregroundStyle(c.muted).textSelection(.enabled)
                                        }}.padding(.top,9)
                                    }.font(.callout)
                                }
                                if let status=m.status{Text(status).font(.caption).foregroundStyle(c.muted)}
                            }.frame(maxWidth:.infinity,alignment:.leading)
                        }
                    }
                    if work.busy{
                        HStack(spacing:9){ProgressView().controlSize(.small);Text(work.progress.isEmpty ? "正在研究":work.progress).font(.callout).foregroundStyle(c.muted)}
                    }
                    if let plan=work.plan{
                        VStack(alignment:.leading,spacing:11){
                            Label("确认研究计划",systemImage:"list.clipboard").font(.headline)
                            ForEach(Array(plan.steps.enumerated()),id:\.offset){idx,step in Text("\(idx+1). \(step)").font(.callout)}
                            HStack{
                                Button("开始研究"){work.confirm()}.buttonStyle(.borderedProminent).tint(Color(red:0.13,green:0.29,blue:0.49))
                                Button("修改计划"){writing=true}
                                Button("取消计划"){work.dismissPlan()}
                            }.disabled(!work.usable)
                        }.panel(c)
                    }
                    if !work.questions.isEmpty{
                        VStack(alignment:.leading,spacing:11){
                            Label("补充信息",systemImage:"questionmark.bubble").font(.headline)
                            ForEach(work.questions){q in
                                Text(q.question).fixedSize(horizontal:false,vertical:true)
                                if work.questions.count==1 {
                                    ForEach(q.options){option in
                                        Button{work.submit(option.label)}label:{Text(option.label+(option.note.map{" · "+$0} ?? "")).lineLimit(2)}
                                            .disabled(!work.usable)
                                    }
                                }else{
                                    Text(q.options.map(\.label).joined(separator:" / ")).font(.callout).foregroundStyle(c.muted)
                                }
                            }
                            Text("也可以在输入框用中文补充。").font(.caption).foregroundStyle(c.muted)
                            Button("取消补充"){work.dismissPlan()}.disabled(!work.usable)
                        }.panel(c)
                    }
                    Color.clear.frame(height:1).id("end")
                }.frame(maxWidth:800).padding(.horizontal,32).padding(.vertical,25)
                    .frame(maxWidth:.infinity)
            }
            .onChange(of:work.messages.count){_ in scroll.scrollTo("end",anchor:.bottom)}
            .onChange(of:work.plan?.token){_ in scroll.scrollTo("end",anchor:.bottom)}
            .onChange(of:work.questions.count){_ in scroll.scrollTo("end",anchor:.bottom)}
            .overlay(alignment:.bottomTrailing){
                Button{scroll.scrollTo("end",anchor:.bottom)}label:{Image(systemName:"arrow.down").frame(width:25,height:25)}
                    .accessibilityLabel("跳转最新消息").help("跳转最新消息").padding(10).opacity(work.messages.isEmpty ? 0:1)
            }
        }
    }
    var welcome:some View{
        VStack(alignment:.leading,spacing:15){
            Text("T R A D I N G A G E N T S").font(.system(size:10,weight:.semibold,design:.monospaced)).foregroundStyle(c.brand)
            Text("今天想研究什么？").font(.system(size:37,weight:.semibold))
            Text("用中文提出问题、追问或确认研究计划。").font(.title3).foregroundStyle(c.muted)
            Text("由原版研究引擎分析，引用、数据日期和缺项随回答展示。").font(.callout).foregroundStyle(c.muted)
            HStack(spacing:10){
                Button("查询苹果最近五个交易日"){work.draft="请列出苹果公司最近五个完整美股交易日的收盘价。";writing=true}
                Button("比较苹果与微软"){work.draft="比较苹果与微软过去一年的走势和风险。";writing=true}
            }
            if work.ready&&work.settings?.ready != true {
                Button("连接模型后开始"){work.showSettings=true}.buttonStyle(.borderedProminent).tint(Color(red:0.13,green:0.29,blue:0.49))
            }
        }.frame(maxWidth:.infinity,alignment:.leading).padding(.vertical,45)
    }
    var composer:some View{
        VStack(alignment:.leading,spacing:8){
            if !work.error.isEmpty && !work.showSettings{Label(work.error,systemImage:"exclamationmark.circle").font(.callout).foregroundStyle(.red).accessibilityLabel(work.error)}
            if !work.note.isEmpty{Label(work.note,systemImage:"info.circle").font(.caption).foregroundStyle(c.muted)}
            Text(work.questions.isEmpty ? (work.plan==nil ? "研究问题":"修改计划"):"补充回答").font(.caption.weight(.semibold)).foregroundStyle(c.muted)
            TextEditor(text:$work.draft).font(.system(size:15)).scrollContentBackground(.hidden).frame(minHeight:59,maxHeight:90)
                .padding(3).focused($writing).accessibilityLabel("研究问题")
            HStack{
                Text(work.settings?.tauric == true ? "专用数据密钥已配置，覆盖随实际响应显示":"未配置专用数据密钥 · 基础行情与计算按实际覆盖").font(.caption).foregroundStyle(c.muted).lineLimit(1)
                Spacer()
                if work.busy{Button("停止",role:.destructive){work.stop()}.keyboardShortcut(.escape,modifiers:[])}
                else{
                    Button{work.submit()}label:{Label("发送",systemImage:"arrow.up")}
                        .buttonStyle(.borderedProminent).tint(Color(red:0.13,green:0.29,blue:0.49)).controlSize(.large)
                        .keyboardShortcut(.return,modifiers:[.command]).disabled(!work.canSend)
                }
            }
        }.padding(13).background(c.panel,in:RoundedRectangle(cornerRadius:12))
            .overlay(RoundedRectangle(cornerRadius:12).stroke(writing ? c.brand:c.line))
            .frame(maxWidth:800).padding(.horizontal,29).padding(.bottom,17).frame(maxWidth:.infinity)
    }
}

private extension View{
    func panel(_ c:Palette)->some View{
        self.padding(14).frame(maxWidth:.infinity,alignment:.leading).background(c.panel,in:RoundedRectangle(cornerRadius:11))
    }
}

struct ResearchText:View {
    let text:String
    let c:Palette
    struct Block {let kind:Int; let text:String; let rows:[[String]]}
    var blocks:[Block]{
        var out:[Block]=[], lines:[String]=[], table:[[String]]=[], code=false
        func flush(){
            if !lines.isEmpty{out.append(Block(kind:code ? 2:0,text:lines.joined(separator:"\n"),rows:[]));lines=[]}
            if !table.isEmpty{out.append(Block(kind:3,text:"",rows:table));table=[]}
        }
        for line in text.split(separator:"\n",omittingEmptySubsequences:false).map(String.init){
            if line.hasPrefix("```"){flush();code.toggle();continue}
            if code{lines.append(line);continue}
            if line.trimmingCharacters(in:.whitespaces).hasPrefix("|") {
                if !lines.isEmpty{flush()}
                let row=line.split(separator:"|",omittingEmptySubsequences:true).map{$0.trimmingCharacters(in:.whitespaces)}
                if !row.isEmpty && !row.allSatisfy({$0.range(of:"^:?-{2,}:?$",options:.regularExpression) != nil}){ table.append(row) }
                continue
            }
            if !table.isEmpty{flush()}
            if line.hasPrefix("#"){
                flush()
                out.append(Block(kind:1,text:String(line.drop(while:{$0=="#"||$0==" "})),rows:[]))
            }else if line.trimmingCharacters(in:.whitespaces).isEmpty{flush()}
            else{lines.append(line)}
        }
        flush();return out
    }
    func rich(_ s:String)->Text {
        if var value=try? AttributedString(markdown:s,options:.init(interpretedSyntax:.inlineOnlyPreservingWhitespace)) {
            let ranges=value.runs.compactMap{ $0.link == nil ? nil:$0.range }
            for range in ranges{value[range].link=nil}
            return Text(value)
        }
        return Text(s)
    }
    var body:some View{
        VStack(alignment:.leading,spacing:9){
            ForEach(Array(blocks.enumerated()),id:\.offset){_,b in
                if b.kind==3 {
                    ScrollView(.horizontal){
                        Grid(alignment:.leading,horizontalSpacing:15,verticalSpacing:9){
                            ForEach(Array(b.rows.enumerated()),id:\.offset){r,row in
                                GridRow{ForEach(Array(row.enumerated()),id:\.offset){_,cell in rich(cell).font(.callout.weight(r==0 ? .semibold:.regular)).lineLimit(nil)}}
                            }
                        }.padding(11)
                    }.background(c.panel,in:RoundedRectangle(cornerRadius:8))
                }else if b.kind==2{ScrollView(.horizontal){Text(b.text).font(.system(.callout,design:.monospaced)).padding(10)}.background(c.panel,in:RoundedRectangle(cornerRadius:8))}
                else{rich(b.text).font(b.kind==1 ? .headline:.system(size:15)).lineSpacing(4).fixedSize(horizontal:false,vertical:true)}
            }
        }
    }
}

@MainActor final class ConfigDraft:ObservableObject {
    @Published var provider="openai"
    @Published var model=""
    @Published var endpoint=""
    @Published var key=""
    @Published var tauric=""
}

struct ConfigView:View {
    @ObservedObject var work:Workspace
    let c:Palette
    @StateObject private var form=ConfigDraft()
    var body:some View{
        VStack(alignment:.leading,spacing:17){
            Text("连接研究服务").font(.title2.weight(.semibold))
            Text("模型处理对话；行情由原版数据工具读取。凭据仅保存在本机，不随会话同步。").font(.callout).foregroundStyle(c.muted)
            Picker("模型服务",selection:Binding(get:{form.provider},set:{v in
                form.provider=v;form.model=["openai":"gpt-5-mini","deepseek":"deepseek-chat"][v] ?? "";form.key=""
            })){
                Text("OpenAI").tag("openai");Text("DeepSeek").tag("deepseek");Text("Anthropic").tag("anthropic")
                Text("Google Gemini").tag("google");Text("OpenRouter").tag("openrouter");Text("Tauric AI").tag("tauric")
                Text("OpenAI 兼容 / 本机模型").tag("openai-compatible")
            }
            TextField("模型名称",text:$form.model).textFieldStyle(.roundedBorder)
            if form.provider=="openai-compatible"{
                TextField("接口地址，例如 http://127.0.0.1:11434/v1",text:$form.endpoint).textFieldStyle(.roundedBorder)
            }
            SecureField("模型 API 密钥（留空不更改已保存密钥）",text:$form.key).textFieldStyle(.roundedBorder)
            if form.provider != "tauric"{SecureField("Tauric 数据密钥（可选）",text:$form.tauric).textFieldStyle(.roundedBorder)}
            Text("未配置 Tauric 专用数据时，财报、部分新闻与专业分析师受限；不会用示例结果冒充真实取数。").font(.caption).foregroundStyle(c.muted)
            if !work.error.isEmpty{Text(work.error).font(.callout).foregroundStyle(.red)}
            HStack{Spacer();Button("取消"){work.showSettings=false}.keyboardShortcut(.cancelAction)
                Button(work.savingConfig ? "正在保存…":"保存设置"){
                    work.save(provider:form.provider,model:form.model,key:form.key,endpoint:form.endpoint,tauric:form.provider=="tauric" ? "":form.tauric)
                }.keyboardShortcut(.defaultAction).disabled(work.savingConfig||form.model.trimmingCharacters(in:.whitespaces).isEmpty)
            }
        }.padding(25).frame(width:490).background(c.surface)
            .onAppear{if let s=work.settings,!s.provider.isEmpty{
                form.provider=s.provider;form.model=s.model;form.endpoint=s.endpoint
            }else{form.model="gpt-5-mini"}}
    }
}

@main struct TradingAgentsApp:App{
    var body:some Scene{
        Window("TradingAgents 智能投研",id:"workspace"){DeskView()}
            .defaultSize(width:1100,height:740)
    }
}
