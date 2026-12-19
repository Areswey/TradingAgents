// SPDX-License-Identifier: Apache-2.0
import { mkdir } from "node:fs/promises";
import { createHash } from "node:crypto";
import { isAbsolute, join } from "node:path";
import { createInterface } from "node:readline";
import { ENV, Lock, loadSettings, resolvePaths, saveCredential, saveModel, saveServer } from "../../src/config/index.js";
import { HOSTED_PROVIDERS, numberCitations, type Event, type Mode, type Source } from "../../src/contracts/index.js";
import { createEngine, dataToolNames, listSessions, loadCatalog, modelReplayKey, Session, type EngineBuilder, type Turn } from "../../src/engine/index.js";
import { fileOf } from "../../src/engine/session.js";
import { SESSION_ID } from "../../src/engine/engine.js";
import { readLog } from "../../src/store/log.js";
import { readPrivate, writePrivate } from "../../src/store/private-file.js";
import { KEYS } from "../../src/contracts/limits.js";

const version = "1.0.3";
const root = process.argv[2] ?? "";
if (!root || !isAbsolute(root)) process.exit(2);
process.umask(0o077);
await mkdir(root,{recursive:true,mode:0o700});
const paths=resolvePaths({[ENV.home]:root});
const acquired=await Lock.acquire(join(root,"desktop.lock"));
function out(payload: Record<string,unknown>) { process.stdout.write(JSON.stringify(payload)+"\n"); }
if (!(acquired instanceof Lock)) {
  out({kind:"fatal",message:"已有客户端正在使用这份资料。请返回原窗口后重试。"});
  process.exit(2);
}

const lock:Lock=acquired;
type Choice={label:string,note?:string|undefined};
type Question={question:string,header:string,options:Choice[]};
type Plan={token:string,steps:string[]};
type Message={id:string,role:"user"|"assistant",text:string,status?:string,sources?:Source[]|undefined};
type Command={request:string,action:string,id?:string,text?:string,mode?:Mode,token?:string,provider?:string,model?:string,key?:string,endpoint?:string,tauric?:string};
type Pending={turn:Turn,run:Promise<void>};
let current:Session | undefined;
let selected:string | undefined;
let active:Pending | undefined;
let plan:Plan | undefined;
let questions:Question[] | undefined;
let lastMode:Mode="auto";
let closing=false;
const seen=new Set<string>();
let queue=Promise.resolve();
const settings=()=>loadSettings({}, {paths});
const catalog=await loadCatalog({agents:paths.agents,skills:paths.skills},dataToolNames());
const providers=[...HOSTED_PROVIDERS,"openai-compatible"] as const;
const visibleId=(id:unknown):id is string=>typeof id==="string"&&SESSION_ID.test(id);
const status=(value:string)=>({completed:"已完成",capped:"已到限制，结论不完整",cancelled:"已停止",failed:"执行失败"}[value]??"已中断");
const eventText=(kind:string)=>({auth:"模型认证失败。请检查当前服务的密钥和权限。",rate_limited:"当前服务限流或额度不足，请稍后重试。",context:"会话超过当前模型的上下文限制。",provider:"模型服务没有完成请求，请检查配置或网络。"}[kind]??"研究未完成，请查看配置和网络后重试。");
const tidyEndpoint=(raw:string)=> {
  const u = new URL(raw);
  if (u.username || u.password || u.search || u.hash || !["http:","https:"].includes(u.protocol)) throw Error("请输入不含凭据或查询参数的模型地址。");
  if(u.protocol==="http:"&&!["localhost","127.0.0.1","[::1]"].includes(u.hostname)) throw Error("非本机的模型服务须使用 HTTPS。");
  return u.href.replace(/\/+$/,"");
};
function emit(kind:string, fields:Record<string,unknown>={}) { out({kind,session:selected,...fields}); }
async function state() {
  const cfg=await settings();
  return {
    version, ready:Boolean(cfg.model), model:cfg.choice?.model??"", provider:cfg.choice?.provider??"",
    endpoint:cfg.model?.provider==="openai-compatible"?cfg.model.baseURL:"",
    tauric:Boolean(cfg.tauricKey),
    configNotice:cfg.problems.length?"部分设置未能读取或认证资料未就绪。":null,
    sessions:(await listSessions(root)).map(({id,title,updated,turns})=>({id,title,updated,turns})),
  };
}
async function builder() {
  const cfg=await settings();
  const route=cfg.model;
  if(!route) throw Error("先在「连接设置」选择模型并配置认证。");
  if(route.provider==="chatgpt") throw Error("桌面版暂不提供 ChatGPT 订阅登录，请使用已支持的 API 或本机模型；订阅仍可在原命令行使用。");
  const build:EngineBuilder=init=>createEngine({
    ...init,model:route,limits:cfg.limits,version,asks:true,responseLanguage:"zh-CN",
    ...(cfg.tauricKey?{tauricKey:cfg.tauricKey}:{}),
    secrets:cfg.keys,dataDir:root,catalog,
  });
  const binding=createHash("sha256").update(JSON.stringify([modelReplayKey(route),route.apiKey??"",cfg.tauricKey??""])).digest("hex");
  return {build,route,binding};
}
const writeNote=()=>emit("storageNotice",{message:"有会话或证据未能保存，请核对当前结果和资料目录许可。"});
async function closeSession(){ const previous=current; current=undefined; await previous?.close(); }
async function openSession() {
  if(current) return current;
  const {build,route,binding}=await builder();
  const bindingOf=(id:string)=>join(root,"session-bindings",id+".txt");
  if(selected){
    const original=await readPrivate(bindingOf(selected));
    if(original!==binding)throw Error("这份会话使用的是另一套模型或数据配置。可以查看历史；继续研究请恢复原配置或新建会话。");
    current=await Session.resume(root,selected,modelReplayKey(route),build,writeNote);
  }else{
    const fresh=await Session.start(root,build,writeNote);
    try{ await writePrivate(bindingOf(fresh.id),binding); }
    catch(error){await fresh.close();throw error;}
    current=fresh;
  }
  selected=current.id;
  emit("session");
  return current;
}
async function history(id:string):Promise<Message[]> {
  const rows=await readLog(fileOf(root,id)) as {kind:string,turn?:string,status?:string,envelope?:{ts:string,turn?:string,event:Event,parent?:string}}[];
  const committed=new Map(rows.filter(r=>r?.kind==="turn"&&r.turn).map(r=>[r.turn,r.status??"failed"]));
  const messages:Message[]=[];
  const done=new Set<string>();
  for(const row of rows){
    const env=row?.envelope; const t=env?.turn;
    if(row?.kind!=="event"||!t||env.parent)continue;
    const event=env.event;
    if(event.type==="turn.started")messages.push({id:t+":q",role:"user",text: event.question==="请执行已确认的当前研究计划。"? "开始研究":event.question});
    if(done.has(t))continue;
    const st=committed.get(t);
    if(event.type==="turn.completed"&&st){
      done.add(t);
      messages.push({id:t+":a",role:"assistant",text:numberCitations(event.answer,event.sources??[]),sources:event.sources,status:status(st)});
    }else if(event.type==="turn.failed"||event.type==="turn.cancelled"||(event.type==="turn.completed"&&!st)){
      done.add(t);
      messages.push({id:t+":a",role:"assistant",text:"",status:st?status(st):"上一轮没有确认保存"});
    }
  }
  const last=messages.at(-1);
  if(last?.role==="user"&&!committed.has(last.id.slice(0,-2)))messages.push({id:last.id+":unfinished",role:"assistant",text:"",status:"上一轮已中断，未自动重发"});
  return messages;
}
function textPlan(answer:string):string[] {
  const list:string[]=[];
  const lines=answer.split(/\r?\n/);
  const header=lines.findIndex(l=>/^\s*(?:#{1,6}\s*)?(?:\*\*)?研究计划(?:\*\*)?\s*[:：]?\s*$/.test(l));
  if(header<0)return list;
  for(const l of lines.slice(header+1)){
    if(/^\s*#{1,6}\s/.test(l))break;
    const m=l.match(/^\s*\d{1,2}[.、)）]\s*(\S.{0,199})/);
    if(m)list.push(m[1]!);
  }
  return list.slice(0,12);
}
const toolText=(name:string)=>({
  quote:"查询行情",price_history:"读取历史价格",find_instrument:"核对交易标的",company:"读取公司资料",statements:"读取财务报表",news:"查阅新闻",correlation:"计算相关性",
}[name]??"处理研究资料");
async function start(p:string,mode:Mode,approved=false){
  const chat=await openSession();
  if(!chat.saving)throw Error("当前会话不可写。请重开会话或核对资料目录。");
  const turn=chat.ask(p,{mode,planOnly:mode==="plan"&&!approved});
  const pending:Pending={turn,run:Promise.resolve()};
  active=pending;
  lastMode=mode;
  let lines:string[]=[];
  let asks:Question[]=[];
  let sources:Source[]=[];
  emit("started",{turn:turn.id,text:approved?"开始研究":p});
  pending.run=(async()=>{
    try{
      for await(const packet of turn.events){
        const e=packet.event;
        if(e.type==="agent.started"&&packet.parent) emit("progress",{turn:turn.id,text:"分析师参与："+(e.label??e.agent)});
        if(packet.parent)continue;
        if(e.type==="model.text.delta")emit("delta",{turn:turn.id,text:e.text});
        else if(e.type==="question.asked")asks=e.questions;
        else if(e.type==="plan.updated")lines=e.steps.map(x=>x.text);
        else if(e.type==="tool.called"&&e.kind==="data")emit("progress",{turn:turn.id,text:toolText(e.name)});
        else if(e.type==="tool.failed"&&e.error.kind.startsWith("data_"))emit("notice",{text:"有数据未取得："+(e.error.kind==="data_not_configured"?"未配置所需数据源。":e.error.kind==="data_no_data"?"没有覆盖对应品种或时段。":"数据源拒绝、受限或暂不可用。")});
        else if(e.type==="turn.completed")sources=e.sources??[];
      }
      const answer=await turn.outcome;
      questions=answer.status==="completed"&&asks.length?asks:undefined;
      if(mode==="plan"&&answer.status==="completed"&&!questions&&answer.answer.trim()){
        const steps=lines.length?lines:textPlan(answer.answer);
        if(steps.length)plan={token:crypto.randomUUID(),steps};
      }
      const text=answer.status==="failed"&&!answer.answer?eventText(answer.error?.kind??""):numberCitations(answer.answer,sources);
      const outcome=chat.saving?status(answer.status):"未保存 · "+status(answer.status);
      active=undefined;
      emit("done",{turn:turn.id,text,sources,status:outcome,saved:chat.saving,plan:plan??null,questions:questions??[]});
      emit("state",{state:await state()});
    } catch {
      active=undefined;
      emit("done",{turn:turn.id,text:"该轮意外中断，未自动重试。",status:"已中断",saved:false,questions:[]});
    }
  })();
}
function stop(){active?.turn.cancel(); plan=undefined; questions=undefined; }
async function finish(){
  if(closing)return;
  closing=true;
  stop();
  await active?.run.catch(()=>{});
  await closeSession().catch(()=>{});
  await lock.release().catch(()=>{});
  input.close();
  process.exit(0);
}
async function handle(c:Command){
  const ok=(fields:Record<string,unknown>={})=>out({kind:"ok",request:c.request,...fields});
  if(closing)throw Error("客户端正在退出。");
  if(c.action==="hello"){ok({protocol:1,state:await state()});return;}
  if(c.action==="stop"){stop();ok();return;}
  if(c.action==="quit"){ok();await finish();return;}
  if(active)throw Error("请先停止正在执行的研究。");
  switch(c.action){
    case "configure":{
      const model=c.model?.trim(), provider=c.provider as typeof providers[number];
      if(!providers.includes(provider)||!model||model.length>200||/[\u0000-\u001f]/.test(model))throw Error("请输入有效的服务与模型名称。");
      const key=c.key?.trim()||undefined;
      const tauric=c.tauric?.trim()||undefined;
      if([key,tauric].some(v=>v&&(v.length<KEYS.minChars||v.length>4000||/[\r\n]/.test(v))))throw Error("密钥应为不含换行的完整密钥。");
      if(provider==="openai-compatible"){
        let endpoint:string;
        try{endpoint=tidyEndpoint(c.endpoint??"");}catch{throw Error("请输入正确的模型地址。本机允许 HTTP，其他地址需用 HTTPS。");}
        await saveServer({baseURL:endpoint,model},key,paths);
      }else{
        if(key)await saveCredential(provider,key,paths);
        await saveModel({provider,model},paths);
      }
      if(tauric)await saveCredential("tauric",tauric,paths);
      await closeSession();
      selected=undefined; plan=undefined; questions=undefined;
      ok({state:await state()});return;
    }
    case "new":
      await closeSession();
      selected=undefined;plan=undefined;questions=undefined;
      ok({messages:[]});return;
    case "open":{
      if(!visibleId(c.id))throw Error("会话编号无效。");
      const messages=await history(c.id);
      await closeSession();
      selected=c.id;plan=undefined;questions=undefined;
      ok({messages,session:selected});return;
    }
    case "cancelPlan":
      plan=undefined;questions=undefined;
      ok();return;
    case "approve":{
      if(!plan||plan.token!==c.token)throw Error("这份计划已失效。请先重新确认计划。");
      plan=undefined;
      await start("请执行已确认的当前研究计划。","auto",true);
      ok();return;
    }
    case "ask":{
      const p=c.text?.trim();
      if(!p||p.length>25_000)throw Error("请输入 1 至 25,000 字的研究问题。");
      const mode=(plan||questions)?lastMode:(c.mode==="plan"?"plan":"auto");
      plan=undefined;questions=undefined;
      await start(p,mode);ok();return;
    }
    default:throw Error("此操作未开放。");
  }
}
function readable(e:unknown):string{
  if(e instanceof Error){
    if(/logged|IPCs|socket/i.test(e.name))return "后台连接异常，请重开应用。";
    if(e.name==="SessionError") return "无法继续这份会话：资料被占用、损坏或缺失。";
    if((e as NodeJS.ErrnoException).code)return "本机资料无法读取或写入，请核对权限和剩余空间。";
    if(/^[\u3400-\u9fff]/u.test(e.message))return e.message;
  }
  return "操作未完成，请核对服务设置和本机资料权限。";
}
const input=createInterface({input:process.stdin,crlfDelay:Infinity});
input.on("line",raw=>{
  if(raw.length>200_000)return;
  let c:Command;
  try{c=JSON.parse(raw);}catch{return;}
  if(!c||typeof c.request!=="string"||typeof c.action!=="string")return;
  if(seen.has(c.request))return;
  seen.add(c.request);
  if(seen.size>1024){const first=seen.values().next();if(!first.done)seen.delete(first.value);}
  queue=queue.then(()=>handle(c)).catch(e=>out({kind:"error",request:c.request,message:readable(e)}));
});
input.on("close",()=>void finish());
process.on("SIGTERM",()=>void finish());
