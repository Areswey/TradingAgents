#!/usr/bin/env python3
# SPDX-License-Identifier: Apache-2.0
"""Deterministic protocol test for the packaged bridge; uses no API credentials."""
import contextlib
import json
from pathlib import Path
import queue
import subprocess
import tempfile
import threading
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

ROOT = Path(__file__).resolve().parents[2]
BRIDGE = ROOT / "desktop/dist/TradingAgents.app/Contents/Resources/TradingAgentsBridge"
requests = []
hold = threading.Event()

class Model(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        requests.append(body)
        messages = body["messages"]
        user = next(m["content"] for m in reversed(messages) if m["role"] == "user")
        if isinstance(user, list):
            user = "".join(i.get("text", "") for i in user)
        toolnames = [t["function"]["name"] for t in body.get("tools", [])]
        if "等很久" in user:
            hold.set()
            time.sleep(3)
        self.send_response(200)
        self.send_header("content-type", "text/event-stream")
        self.end_headers()

        def chunk(delta, finish=None):
            packet = {"id":"local-result","object":"chat.completion.chunk","created":42,"model":"fixture",
                      "choices":[{"index":0,"delta":delta,"finish_reason":finish}]}
            self.wfile.write(("data: "+json.dumps(packet,ensure_ascii=False)+"\n\n").encode())
            self.wfile.flush()

        try:
            if ("研究计划" in user and "calc" not in toolnames):
                assert "quote" not in toolnames and "run_agent" not in toolnames
                response = "## 研究计划\n1. "+("核对微软" if "微软" in user else "核对苹果")+"的数据范围。\n2. 核对来源与限制。"
                for part in (response[:8], response[8:]):
                    chunk({"content":part})
                chunk({},"stop")
            elif "需要澄清" in user and "ask_user" in toolnames:
                tool={"questions":[{"header":"品种","question":"请选择市场","options":[{"label":"美股"},{"label":"港股"}]}]}
                chunk({"tool_calls":[{"index":0,"id":"ask-1","type":"function","function":{"name":"ask_user","arguments":json.dumps(tool,ensure_ascii=False)}}]})
                chunk({},"tool_calls")
            elif "执行已确认" in user and "calc" in toolnames and messages[-1]["role"]!="tool":
                chunk({"tool_calls":[{"index":0,"id":"calc-1","type":"function","function":{"name":"calc","arguments":json.dumps({"expression":"2+3","values":{}})}}]})
                chunk({},"tool_calls")
            else:
                if messages[-1]["role"]=="tool":
                    assert "5" in str(messages[-1].get("content"))
                    response="已由原版计算工具核对：2＋3＝5 [e1]。"
                elif "继续追问" in user:
                    assert any("港股" in str(m.get("content")) for m in messages[:-1])
                    response="承接上一轮：你选择了港股。"
                else:
                    response="中文版研究回复。已接收："+user
                chunk({"content":response[:6]});chunk({"content":response[6:]});chunk({},"stop")
            self.wfile.write(b"data: [DONE]\n\n")
        except (BrokenPipeError,ConnectionResetError):
            pass

class Client:
    def __init__(self,home):
        self.p=subprocess.Popen([str(BRIDGE),str(home)],stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True,encoding="utf-8")
        self.inbox=queue.Queue()
        def pump():
            for line in self.p.stdout:
                self.inbox.put(json.loads(line))
        threading.Thread(target=pump,daemon=True).start()
        self.seen=[]
        self.next=0

    def send(self,action,**kwargs):
        self.next+=1
        rid=str(self.next)
        self.p.stdin.write(json.dumps(dict(request=rid,action=action,**kwargs),ensure_ascii=False)+"\n")
        self.p.stdin.flush()
        return rid

    def until(self,fn,timeout=15):
        end=time.monotonic()+timeout
        while (delay:=end-time.monotonic())>0:
            try:
                ob=self.inbox.get(timeout=delay)
            except queue.Empty:
                break
            self.seen.append(ob)
            if fn(ob):return ob
        raise AssertionError(f"Expected message not received: {self.seen[-5:]}")

    def command(self,action,**kwargs):
        q=self.send(action,**kwargs)
        return self.until(lambda e:e.get("request")==q)

    def close(self):
        if self.p.poll() is None:
            self.command("quit")
            self.p.wait(6)

def run():
    assert BRIDGE.is_file(), "先运行 build-mac.sh"
    with tempfile.TemporaryDirectory(prefix="ta-desktop-smoke-") as path, ThreadingHTTPServer(("127.0.0.1",0), Model) as model:
        threading.Thread(target=model.serve_forever,daemon=True).start()
        home=Path(path)
        key="not-a-real-test-secret-2411"
        c=Client(home)
        try:
            assert not c.command("hello")["state"]["ready"]
            no=c.command("ask",text="还未配置")
            assert no["kind"]=="error" and not requests
            invalid=c.command("configure",provider="openai-compatible",model="fixture",endpoint="https://alice:secret@example.com")
            assert invalid["kind"]=="error" and not requests
            valid=c.command("configure",provider="openai-compatible",model="fixture",endpoint=f"http://127.0.0.1:{model.server_port}/v1",key=key)
            assert valid["state"]["ready"] and key not in str(valid) and not requests
            assert (home/"credentials.json").stat().st_mode & 0o077==0
            a=c.send("ask",text="给我研究计划",mode="plan")
            first=c.until(lambda e:e["kind"]=="done")
            assert first["saved"] and len(first["plan"]["steps"])==2
            assert not any(t["function"]["name"] in ("calc","quote","run_agent") for t in requests[-1].get("tools",[]))
            c.send("ask",text="改为微软研究计划",mode="plan")
            second=c.until(lambda e:e["kind"]=="done")
            assert "微软" in second["plan"]["steps"][0]
            bad=c.command("approve",token=first["plan"]["token"])
            assert bad["kind"]=="error"
            before=len(requests)
            token=second["plan"]["token"]
            c.send("approve",token=token)
            c.send("approve",token=token)
            completed=c.until(lambda e:e["kind"]=="done")
            assert completed["status"]=="已完成" and completed["saved"] and "[1]" in completed["text"],completed
            assert completed["sources"][0]["source"]=="computed"
            assert len(requests)==before+2
            c.command("new")
            c.send("ask",text="这里需要澄清",mode="auto")
            d=c.until(lambda e:e["kind"]=="done")
            assert d["questions"][0]["question"]=="请选择市场"
            c.send("ask",text="港股",mode="auto")
            d=c.until(lambda e:e["kind"]=="done")
            session=d["session"]
            assert session and "港股" in d["text"]
            assert any(o["kind"]=="delta" for o in c.seen)
            c.close()
            c=Client(home)
            assert c.command("hello")["state"]["ready"]
            before=len(requests)
            opened=c.command("open",id=session)
            assert any("港股" in m["text"] for m in opened["messages"])
            assert len(requests)==before
            c.send("ask",text="继续追问",mode="auto")
            d=c.until(lambda e:e["kind"]=="done")
            assert d["saved"] and "上一轮" in d["text"]
            c.send("ask",text="这次请等很久",mode="auto")
            assert hold.wait(5)
            assert c.command("stop")["kind"]=="ok"
            assert c.until(lambda e:e["kind"]=="done")["status"]=="已停止"
            assert key not in str(c.seen)
            before=len(requests)
            assert c.command("configure",provider="openai-compatible",model="fixture",endpoint=f"http://127.0.0.1:{model.server_port}/v1",key="another-test-key-2411")["kind"]=="ok"
            assert c.command("open",id=session)["kind"]=="ok"
            refused=c.command("ask",text="不该发送")
            assert refused["kind"]=="error" and "另一套" in refused["message"] and len(requests)==before
        finally:
            with contextlib.suppress(Exception):c.close()
            if c.p.poll() is None:c.p.kill()
    print("PASS: 未配置拦截、密钥保护、中文流式、计划无取数、修订审批与防重、原引擎工具及引用、歧义、多轮恢复、停止。")

if __name__=="__main__":
    run()
