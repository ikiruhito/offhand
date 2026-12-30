# SPDX-License-Identifier: GPL-3.0-only
# Offhand 简约对话页面，GPL-3.0。仅使用 Python 标准库与项目内模块。

import base64
import hashlib
import hmac
import html
import http.cookies
import http.server
import json
import os
import re
import secrets
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

from agent_loop import SYSTEM_PROMPT, extract_decision
from mcp_server import MCPServer, PhoneBridge


SESSION_MAX_AGE = 604800
SESSIONS = {}
SESSION_LOCK = threading.Lock()
TASK_LOCK = threading.Lock()
STOP_EVENT = threading.Event()
RUNNING = False
TOOLS_CACHE = None

BASE_DIR = os.path.dirname(os.path.abspath(__file__))
DEFAULT_SKILLS_DIR = os.path.join(BASE_DIR, "skills")


class McpClient:
    """通过 MCPServer.handle 发起 JSON-RPC 2.0 请求。"""

    def __init__(self, bridge=None):
        self.bridge = bridge if bridge is not None else PhoneBridge(timeout=20)
        self.server = MCPServer(bridge=self.bridge)
        self._request_id = 0
        self._closed = False
        try:
            self.initialize()
        except Exception:
            self.close()
            raise

    def _request(self, method, params=None):
        self._request_id += 1
        request = {
            "jsonrpc": "2.0",
            "id": self._request_id,
            "method": method,
            "params": params if params is not None else {},
        }
        response = self.server.handle(request)
        if not isinstance(response, dict):
            raise RuntimeError("MCP 返回格式异常")
        if response.get("error") is not None:
            raise RuntimeError("MCP 请求失败")
        result = response.get("result")
        if result is None:
            result = {}
        if not isinstance(result, dict):
            raise RuntimeError("MCP result 格式异常")
        return result

    def initialize(self):
        return self._request("initialize", {
            "protocolVersion": "2024-11-05",
            "capabilities": {},
            "clientInfo": {"name": "offhand-chat", "version": "1.0"},
        })

    def list_tools(self):
        return self._request("tools/list", {})

    def call_tool(self, name, args):
        result = self._request("tools/call", {
            "name": name,
            "arguments": args if isinstance(args, dict) else {},
        })
        content = result.get("content")
        text = ""
        if isinstance(content, list) and content:
            first = content[0]
            if isinstance(first, dict):
                text = first.get("text", "")
            elif first is not None:
                text = str(first)
        if text == "" and content is not None:
            text = json.dumps(result, ensure_ascii=False)
        if not isinstance(text, str):
            text = json.dumps(text, ensure_ascii=False)
        return {"text": text, "isError": bool(result.get("isError", False))}

    def close(self):
        if self._closed:
            return
        self._closed = True
        close = getattr(self.bridge, "close", None)
        if callable(close):
            try:
                close()
            except Exception:
                pass


def get_tools_result(use_cache=True):
    global TOOLS_CACHE
    try:
        client = McpClient()
        try:
            result = client.list_tools()
        finally:
            client.close()
        TOOLS_CACHE = result
        return result
    except Exception:
        if use_cache and isinstance(TOOLS_CACHE, dict):
            return TOOLS_CACHE
        raise


def _strip_quotes(value):
    value = value.strip()
    if len(value) >= 2 and value[0] == value[-1] and value[0] in ("'", '"'):
        return value[1:-1]
    return value


def load_skills():
    """读取 skill，但只在需要执行时保留正文。"""
    directory = os.environ.get("OFFHAND_SKILLS_DIR") or DEFAULT_SKILLS_DIR
    paths = []
    try:
        if not os.path.isdir(directory):
            return []
        for entry in sorted(os.listdir(directory)):
            full = os.path.join(directory, entry)
            if os.path.isdir(full):
                candidate = os.path.join(full, "SKILL.md")
                if os.path.isfile(candidate):
                    paths.append(candidate)
            elif entry.endswith(".md") and os.path.isfile(full):
                paths.append(full)
    except OSError:
        return []

    found = {}
    for path in paths:
        try:
            with open(path, "r", encoding="utf-8", errors="replace") as f:
                raw = f.read()
        except OSError:
            continue

        lines = raw.splitlines()
        metadata = {}
        body_lines = lines
        if lines and lines[0].strip() == "---":
            end = None
            for index in range(1, len(lines)):
                if lines[index].strip() == "---":
                    end = index
                    break
            if end is not None:
                for line in lines[1:end]:
                    if ":" not in line:
                        continue
                    key, value = line.split(":", 1)
                    key = key.strip()
                    if key in ("name", "description"):
                        metadata[key] = _strip_quotes(value)
                body_lines = lines[end + 1:]

        default_name = (os.path.basename(os.path.dirname(path))
                        if os.path.basename(path) == "SKILL.md"
                        else os.path.splitext(os.path.basename(path))[0])
        name = metadata.get("name", "").strip() or default_name
        description = metadata.get("description", "").strip()
        if name not in found:
            found[name] = {
                "name": name,
                "description": description,
                "body": "\n".join(body_lines),
            }
    return [found[name] for name in sorted(found)]


def _catalog_model():
    path = os.environ.get("OFFHAND_MODEL_CATALOG", "").strip()
    if not path:
        return {}
    try:
        with open(path, "r", encoding="utf-8") as f:
            data = json.load(f)
    except Exception:
        return {}

    profiles = data.get("services", {}).get("llm", {}).get("profiles", [])
    if not isinstance(profiles, list):
        return {}
    for profile in profiles:
        if not isinstance(profile, dict):
            continue
        models = profile.get("models", [])
        if not isinstance(models, list):
            continue
        for item in models:
            if isinstance(item, dict) and item.get("supports_vision") is True:
                model = item.get("model")
                if model:
                    return {
                        "base": profile.get("base_url", ""),
                        "key": profile.get("api_key", ""),
                        "model": model,
                    }
    return {}


def get_model_config():
    base = os.environ.get("OFFHAND_AI_BASE", "").strip()
    key = os.environ.get("OFFHAND_AI_KEY", "")
    model = os.environ.get("OFFHAND_AI_MODEL", "").strip()
    if not (base and key and model):
        fallback = _catalog_model()
        base = base or str(fallback.get("base") or "").strip()
        key = key or str(fallback.get("key") or "")
        model = model or str(fallback.get("model") or "").strip()
    if not (base and key and model):
        raise RuntimeError("模型配置不完整")
    return base, key, model


def model_label():
    try:
        return get_model_config()[2]
    except Exception:
        return os.environ.get("OFFHAND_AI_MODEL", "").strip() or "未配置"


def _chat_endpoint(base):
    base = base.rstrip("/")
    if base.endswith("/chat/completions"):
        return base
    return base + "/chat/completions"


def call_model(system_prompt, user_prompt, data_url):
    """调用 OpenAI 兼容视觉模型；密钥只用于请求头。"""
    base, key, model = get_model_config()
    payload = {
        "model": model,
        "messages": [
            {"role": "system", "content": system_prompt},
            {"role": "user", "content": [
                {"type": "text", "text": user_prompt},
                {"type": "image_url", "image_url": {"url": data_url}},
            ]},
        ],
        "temperature": 0.2,
        "max_tokens": 1200,
    }
    body = json.dumps(payload, ensure_ascii=False).encode("utf-8")
    request = urllib.request.Request(
        _chat_endpoint(base),
        data=body,
        method="POST",
        headers={
            "Content-Type": "application/json",
            "Authorization": "Bearer " + key,
        },
    )
    try:
        with urllib.request.urlopen(request, timeout=180) as response:
            raw = response.read()
    except urllib.error.HTTPError as exc:
        raise RuntimeError("模型服务返回 HTTP %s" % exc.code) from None
    except (urllib.error.URLError, TimeoutError, OSError):
        raise RuntimeError("模型服务连接失败或超时") from None

    try:
        result = json.loads(raw.decode("utf-8"))
        content = result["choices"][0]["message"]["content"]
    except Exception:
        raise RuntimeError("模型响应格式异常") from None

    if isinstance(content, str):
        return content
    if isinstance(content, list):
        parts = []
        for item in content:
            if isinstance(item, dict) and isinstance(item.get("text"), str):
                parts.append(item["text"])
        if parts:
            return "\n".join(parts)
    raise RuntimeError("模型响应没有文本内容")


def _strings_in(value):
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for item in value.values():
            yield from _strings_in(item)
    elif isinstance(value, list):
        for item in value:
            yield from _strings_in(item)


def screenshot_data_url(text):
    """从截图工具文本中找到 jpg 路径并读取文件。"""
    candidates = []
    try:
        parsed = json.loads(text)
        candidates.extend(_strings_in(parsed))
    except Exception:
        pass

    candidates.append(text.strip())
    patterns = [
        r"[A-Za-z]:[\\/][^\r\n\"']+?\.jpe?g",
        r"/[^\r\n\"']+?\.jpe?g",
        r"[^\s\"'`,;，。]+\.jpe?g",
    ]
    for pattern in patterns:
        candidates.extend(re.findall(pattern, text, flags=re.IGNORECASE))

    tried = set()
    for candidate in candidates:
        if not isinstance(candidate, str):
            continue
        candidate = candidate.strip().strip("`").strip()
        if candidate in tried or not re.search(r"\.jpe?g$", candidate, re.IGNORECASE):
            continue
        tried.add(candidate)
        if os.path.isfile(candidate):
            try:
                with open(candidate, "rb") as f:
                    encoded = base64.b64encode(f.read()).decode("ascii")
                return "data:image/jpeg;base64," + encoded
            except OSError:
                continue
    raise RuntimeError("截图结果中没有可读取的 jpg 文件")


def take_screenshot(client):
    args = {"width": 1280, "quality": 75}
    result = client.call_tool("screenshot", args)
    return args, result


def truncate_text(text, limit=2000):
    text = text if isinstance(text, str) else str(text)
    if len(text) <= limit:
        return text
    return text[:limit] + "…"


def normalize_decision(decision):
    if not isinstance(decision, dict):
        raise ValueError("模型决策格式异常")

    action = decision.get("action", decision.get("type", decision.get("tool", "")))
    args = {}

    if isinstance(action, dict):
        nested = action
        action = nested.get("action", nested.get("type", nested.get("name", "")))
        nested_args = nested.get("args", nested.get("arguments", {}))
        if isinstance(nested_args, dict):
            args.update(nested_args)

    for key in ("args", "arguments", "parameters"):
        if isinstance(decision.get(key), dict):
            args.update(decision[key])

    reserved = {
        "action", "type", "tool", "args", "arguments", "parameters",
        "thought", "reason", "reasoning", "explanation", "message",
    }
    for key, value in decision.items():
        if key not in reserved:
            args.setdefault(key, value)

    action = str(action or "").strip().lower().replace("-", "_")
    aliases = {
        "move": "mouse_move",
        "type": "type_text",
        "press": "key",
        "press_key": "key",
        "powershell": "run_command",
        "command": "run_command",
        "shell": "run_command",
        "run": "run_command",
    }
    action = aliases.get(action, action)
    return action, args


def stop_with_new_bridge():
    """另开 bridge 发送停止工具调用，用于打断当前任务连接。"""
    bridge = None
    client = None
    try:
        bridge = PhoneBridge(timeout=20)
        client = McpClient(bridge=bridge)
        client.call_tool("stop", {})
    except Exception:
        pass
    finally:
        if client is not None:
            client.close()
        elif bridge is not None:
            close = getattr(bridge, "close", None)
            if callable(close):
                try:
                    close()
                except Exception:
                    pass


LOGIN_PAGE = r"""<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>Offhand</title>
<style>
:root{--bg:#fff;--fg:#111;--border:#e5e5e5;--sub:#777}body{margin:0;background:var(--bg);color:var(--fg);font:14px/1.5 system-ui,-apple-system,sans-serif}
main{max-width:320px;margin:22vh auto 0;padding:20px}h1{font-size:18px;font-weight:600;margin:0 0 20px}form{display:flex;flex-direction:column;gap:10px}
input,button{box-sizing:border-box;font:inherit;padding:10px 12px;border:1px solid var(--border);border-radius:9px}input{background:var(--bg);color:var(--fg)}button{background:var(--fg);color:var(--bg);cursor:pointer}.error{color:#777;min-height:21px;margin:0}
@media(prefers-color-scheme:dark){:root{--bg:#111;--fg:#eee;--border:#333;--sub:#999}}
</style></head><body><main><h1>Offhand</h1>
<form method="post" action="/login"><input type="password" name="password" placeholder="访问密码" autocomplete="current-password" required>
<button type="submit">登录</button><p class="error"><!--ERROR--></p></form></main></body></html>"""


CHAT_PAGE = r"""<!doctype html>
<html lang="zh-CN"><head><meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>Offhand</title>
<style>
:root{--bg:#fff;--fg:#111;--border:#e5e5e5;--muted:#777;--soft:#f3f3f3;--soft2:#f8f8f8}
@media(prefers-color-scheme:dark){:root{--bg:#111;--fg:#eee;--border:#333;--muted:#999;--soft:#262626;--soft2:#191919}}
*{box-sizing:border-box}body{margin:0;background:var(--bg);color:var(--fg);font:14px/1.55 system-ui,-apple-system,"Segoe UI",sans-serif;padding-bottom:165px}
header{position:sticky;top:0;z-index:2;background:var(--bg);border-bottom:1px solid var(--border)}
.bar,.message,.composer-inner{max-width:720px;margin:0 auto}.bar{padding:10px 14px;display:flex;align-items:center;gap:8px;font-size:12px}.brand{font-weight:600}
.dot{width:7px;height:7px;border-radius:50%;background:#aaa}.dot.busy{background:var(--fg)}.model{color:var(--muted);overflow:hidden;text-overflow:ellipsis;white-space:nowrap}
main{max-width:720px;margin:0 auto;padding:16px 14px 24px}.message{margin-bottom:14px;overflow-wrap:anywhere}
.user{display:flex;justify-content:flex-end}.user span{max-width:85%;background:var(--soft);border-radius:14px;padding:9px 12px;white-space:pre-wrap}
.assistant{white-space:pre-wrap;padding-right:16px}.notice,.tool,.step{font-size:12px;color:var(--muted);white-space:pre-wrap;margin:7px 0}
.tool{border-left:2px solid var(--border);padding:3px 8px}.tool.result{border-left-color:transparent;padding-top:0}
.shot{display:block;max-width:100%;border:1px solid var(--border);border-radius:12px;margin:8px 0}
.composer{position:fixed;z-index:3;left:0;right:0;bottom:0;background:var(--bg);border-top:1px solid var(--border);padding:8px 10px max(10px,env(safe-area-inset-bottom))}
.composer-inner{padding:0 4px}.controls{display:flex;align-items:center;gap:12px;min-height:25px;margin-bottom:6px;font-size:12px;color:var(--muted)}
select{font:inherit;color:var(--fg);background:var(--bg);border:1px solid var(--border);border-radius:7px;padding:2px 6px;max-width:180px}
details{position:relative}summary{cursor:pointer;list-style:none}.tools-pop{position:absolute;bottom:24px;left:0;width:min(620px,calc(100vw - 28px));max-height:200px;overflow:auto;background:var(--bg);border:1px solid var(--border);border-radius:10px;padding:8px 10px;box-shadow:0 4px 20px #0002}
.tool-desc{margin:5px 0;line-height:1.4}.tool-desc b{font-weight:600;color:var(--fg);margin-right:6px}
.input-row{display:flex;align-items:flex-end;gap:6px}textarea{flex:1;min-width:0;resize:none;max-height:160px;min-height:40px;padding:9px 11px;border:1px solid var(--border);border-radius:14px;background:var(--bg);color:var(--fg);font:inherit;outline:none}
button{font:inherit;border:1px solid var(--border);background:var(--bg);color:var(--fg);border-radius:12px;padding:9px 11px;cursor:pointer;white-space:nowrap}
button.primary{background:var(--fg);color:var(--bg);border-color:var(--fg)}button:disabled{opacity:.4;cursor:default}
@media(max-width:480px){button{padding:9px 8px}.controls{gap:8px}select{max-width:135px}}
</style></head><body>
<header><div class="bar"><span class="brand">Offhand</span><span id="statusDot" class="dot"></span><span id="modelName" class="model">…</span></div></header>
<main id="messages"></main>
<div class="composer"><div class="composer-inner">
<div class="controls"><select id="skill" title="选择 Skill"><option value="">无 skill</option></select>
<details><summary id="toolsSummary">MCP 工具</summary><div id="toolsPop" class="tools-pop"></div></details></div>
<div class="input-row"><textarea id="goal" rows="1" placeholder="输入任务…"></textarea>
<button id="send" class="primary" type="button">发送</button><button id="stop" type="button" disabled>停止</button>
<button id="shot" type="button">截图</button></div>
</div></div>
<script>
const messages=document.getElementById('messages'),goalInput=document.getElementById('goal');
const sendBtn=document.getElementById('send'),stopBtn=document.getElementById('stop'),shotBtn=document.getElementById('shot');
const skillSelect=document.getElementById('skill'),statusDot=document.getElementById('statusDot');
let sending=false;
function scrollBottom(){window.scrollTo({top:document.documentElement.scrollHeight,behavior:'auto'});}
function addNode(cls,text){const el=document.createElement('div');el.className=cls;el.textContent=text;messages.appendChild(el);scrollBottom();return el;}
function addUser(text){const row=addNode('message user','');const bubble=document.createElement('span');bubble.textContent=text;row.appendChild(bubble);scrollBottom();}
function shortArgs(value){try{const s=JSON.stringify(value);return s.length>180?s.slice(0,180)+'…':s;}catch(e){return '';}}
function handleEvent(ev){
  if(ev.type==='status'){addNode('message notice',ev.text||'');}
  else if(ev.type==='tool_call'){addNode('message tool','工具 '+ev.name+'  '+shortArgs(ev.args||{}));}
  else if(ev.type==='tool_result'){addNode('message tool result',ev.text||'（空结果）');}
  else if(ev.type==='step'){addNode('message step','步骤 '+ev.step+' · '+ev.action+'  '+shortArgs(ev.args||{}));}
  else if(ev.type==='screenshot'&&ev.data_url){
    const a=document.createElement('a');a.className='message';a.href=ev.data_url;a.target='_blank';a.rel='noopener';
    const img=document.createElement('img');img.className='shot';img.src=ev.data_url;img.alt='截图';a.appendChild(img);messages.appendChild(a);scrollBottom();
  }
  else if(ev.type==='done'){addNode('message assistant',ev.text||'完成。');setBusy(false);}
  else if(ev.type==='error'){addNode('message assistant',ev.text||ev.message||'发生错误');}
}
function setBusy(value){sending=value;sendBtn.disabled=value;stopBtn.disabled=!value;statusDot.classList.toggle('busy',value);}
async function readSSE(response){
  if(!response.ok){const text=await response.text();if(response.status===401){location.reload();}throw new Error(text.slice(0,240)||('HTTP '+response.status));}
  const reader=response.body.getReader(),decoder=new TextDecoder();let buffer='';
  function lines(final){buffer=buffer.replace(/\r/g,'');let at;
    while((at=buffer.indexOf('\n'))>=0){const line=buffer.slice(0,at);buffer=buffer.slice(at+1);if(line.startsWith('data:')){const raw=line.slice(5).replace(/^ /,'');try{handleEvent(JSON.parse(raw));}catch(e){}}}
    if(final&&buffer.trim().startsWith('data:')){try{handleEvent(JSON.parse(buffer.trim().slice(5)));}catch(e){}buffer='';}
  }
  while(true){const part=await reader.read();buffer+=decoder.decode(part.value||new Uint8Array(),{stream:!part.done});lines(part.done);if(part.done)break;}
}
async function sendGoal(){
  if(sending)return;const goal=goalInput.value.trim();if(!goal)return;
  setBusy(true);addUser(goal);goalInput.value='';goalInput.style.height='auto';
  try{const response=await fetch('/api/chat',{method:'POST',headers:{'Content-Type':'application/json'},body:JSON.stringify({goal:goal,max_steps:10,skill:skillSelect.value})});
    await readSSE(response);
  }catch(e){addNode('message assistant','请求失败，请检查服务状态。');}
  finally{setBusy(false);}
}
sendBtn.addEventListener('click',sendGoal);
goalInput.addEventListener('keydown',e=>{if(e.key==='Enter'&&!e.shiftKey&&!e.isComposing&&e.keyCode!==229){e.preventDefault();sendGoal();}});
goalInput.addEventListener('input',()=>{goalInput.style.height='auto';goalInput.style.height=Math.min(goalInput.scrollHeight,160)+'px';});
stopBtn.addEventListener('click',async()=>{stopBtn.disabled=true;try{await fetch('/api/stop',{method:'POST'});addNode('message notice','停止请求已发送。');}catch(e){}statusDot.classList.remove('busy');});
shotBtn.addEventListener('click',async()=>{shotBtn.disabled=true;try{const response=await fetch('/api/screenshot',{method:'POST'});await readSSE(response);}catch(e){addNode('message assistant','截图请求失败。');}finally{shotBtn.disabled=false;}});
async function init(){
  try{const r=await fetch('/api/status');if(r.status===401){location.reload();return;}const d=await r.json();document.getElementById('modelName').textContent=d.model||'未配置';statusDot.classList.toggle('busy',!!d.running);}catch(e){}
  try{const r=await fetch('/api/skills');const list=await r.json();for(const s of list){const option=document.createElement('option');option.value=s.name;option.textContent=s.name;option.title=s.description||'';skillSelect.appendChild(option);}}catch(e){}
  try{const r=await fetch('/api/tools');const d=await r.json();const list=Array.isArray(d.tools)?d.tools:[];document.getElementById('toolsSummary').textContent='MCP 工具（'+list.length+'）';
    const box=document.getElementById('toolsPop');for(const t of list){const row=document.createElement('div');row.className='tool-desc';const b=document.createElement('b');b.textContent=t.name||'';row.appendChild(b);row.appendChild(document.createTextNode(t.description||''));box.appendChild(row);}
  }catch(e){document.getElementById('toolsSummary').textContent='MCP 工具（不可用）';}
}
init();goalInput.focus();
</script></body></html>"""


class ChatHandler(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    server_version = "OffhandChat/1.0"

    def log_message(self, fmt, *args):
        # 不记录请求体、密码、模型密钥或 goal。
        return

    def _send_bytes(self, status, body, content_type, extra=None):
        if isinstance(body, str):
            body = body.encode("utf-8")
        self.send_response(status)
        self.send_header("Content-Type", content_type)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Robots-Tag", "noindex")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Cache-Control", "no-store")
        if extra:
            for key, value in extra:
                self.send_header(key, value)
        self.end_headers()
        if body:
            self.wfile.write(body)

    def _send_json(self, status, value, extra=None):
        body = json.dumps(value, ensure_ascii=False).encode("utf-8")
        self._send_bytes(status, body, "application/json; charset=utf-8", extra)

    def _send_html(self, status, value, extra=None):
        self._send_bytes(status, value, "text/html; charset=utf-8", extra)

    def _redirect(self, location, extra=None):
        headers = [("Location", location)]
        if extra:
            headers.extend(extra)
        self._send_bytes(303, b"", "text/plain; charset=utf-8", headers)

    def _session_token(self):
        try:
            cookie = http.cookies.SimpleCookie()
            cookie.load(self.headers.get("Cookie", ""))
            morsel = cookie.get("offhand_session")
            return morsel.value if morsel else ""
        except Exception:
            return ""

    def _is_authed(self):
        token = self._session_token()
        if not token:
            return False
        now = time.time()
        with SESSION_LOCK:
            expiry = SESSIONS.get(token)
            if expiry is None:
                return False
            if expiry <= now:
                SESSIONS.pop(token, None)
                return False
            return True

    def _api_auth(self):
        if self._is_authed():
            return True
        self._send_json(401, {"error": "未登录"})
        return False

    def _read_raw(self):
        try:
            length = int(self.headers.get("Content-Length", "0") or "0")
        except ValueError:
            raise ValueError("Content-Length 无效")
        if length < 0 or length > 2 * 1024 * 1024:
            raise ValueError("请求体过大")
        return self.rfile.read(length)

    def _read_json(self):
        raw = self._read_raw()
        try:
            value = json.loads(raw.decode("utf-8"))
        except Exception:
            raise ValueError("JSON 格式错误")
        if not isinstance(value, dict):
            raise ValueError("请求必须是 JSON 对象")
        return value

    def _sse_start(self):
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream; charset=utf-8")
        self.send_header("Cache-Control", "no-cache")
        self.send_header("X-Accel-Buffering", "no")
        self.send_header("Connection", "close")
        self.send_header("X-Robots-Tag", "noindex")
        self.send_header("X-Content-Type-Options", "nosniff")
        self.end_headers()
        self.close_connection = True
        self.wfile.flush()

    def _sse_send(self, value):
        raw = json.dumps(value, ensure_ascii=False, separators=(",", ":"))
        self.wfile.write(("data: " + raw + "\n\n").encode("utf-8"))
        self.wfile.flush()

    def do_GET(self):
        path = urllib.parse.urlsplit(self.path).path
        if path == "/healthz":
            self._send_json(200, {"ok": True})
            return

        if path == "/":
            if not self._is_authed():
                self._send_html(200, LOGIN_PAGE.replace("<!--ERROR-->", ""))
            else:
                self._send_html(200, CHAT_PAGE)
            return

        if path.startswith("/api/"):
            if not self._api_auth():
                return
            if path == "/api/tools":
                try:
                    self._send_json(200, get_tools_result())
                except Exception:
                    self._send_json(502, {"error": "无法获取 MCP 工具清单"})
            elif path == "/api/skills":
                self._send_json(200, [
                    {"name": s["name"], "description": s["description"]}
                    for s in load_skills()
                ])
            elif path == "/api/status":
                try:
                    result = get_tools_result()
                    tools = result.get("tools", [])
                    tool_count = len(tools) if isinstance(tools, list) else 0
                except Exception:
                    tool_count = 0
                self._send_json(200, {
                    "model": model_label(),
                    "running": bool(RUNNING),
                    "tools": tool_count,
                    "skills": len(load_skills()),
                })
            else:
                self._send_json(404, {"error": "Not found"})
            return

        self._send_json(404, {"error": "Not found"})

    def do_POST(self):
        path = urllib.parse.urlsplit(self.path).path
        if path == "/login":
            self._handle_login()
            return
        if path == "/logout":
            token = self._session_token()
            if token:
                with SESSION_LOCK:
                    SESSIONS.pop(token, None)
            self._send_json(200, {"ok": True}, [
                ("Set-Cookie", "offhand_session=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0")
            ])
            return

        if path.startswith("/api/"):
            if not self._api_auth():
                return
            if path == "/api/chat":
                self._handle_chat()
            elif path == "/api/screenshot":
                self._handle_screenshot()
            elif path == "/api/stop":
                STOP_EVENT.set()
                stop_with_new_bridge()
                self._send_json(200, {"ok": True})
            else:
                self._send_json(404, {"error": "Not found"})
            return

        self._send_json(404, {"error": "Not found"})

    def _handle_login(self):
        try:
            raw = self._read_raw()
        except ValueError:
            raw = b""
        content_type = self.headers.get("Content-Type", "")
        password = ""
        if "application/json" in content_type:
            try:
                data = json.loads(raw.decode("utf-8"))
                if isinstance(data, dict) and isinstance(data.get("password"), str):
                    password = data["password"]
            except Exception:
                password = ""
        else:
            values = urllib.parse.parse_qs(
                raw.decode("utf-8", errors="replace"), keep_blank_values=True
            )
            password = values.get("password", [""])[0]

        expected_sha = os.environ.get("OFFHAND_CHAT_PASSWORD_SHA256", "").strip()
        expected_password = os.environ.get("OFFHAND_CHAT_PASSWORD", "")
        ok = False
        if expected_sha:
            actual = hashlib.sha256(password.encode("utf-8")).hexdigest()
            ok = hmac.compare_digest(actual, expected_sha.lower())
        elif expected_password:
            ok = hmac.compare_digest(
                password.encode("utf-8"), expected_password.encode("utf-8")
            )
        else:
            # 仍执行常量时间比较，未配置密码时默认拒绝。
            hmac.compare_digest(password.encode("utf-8"), b"invalid")
            ok = False

        if not ok:
            time.sleep(1)
            page = LOGIN_PAGE.replace("<!--ERROR-->", html.escape("密码不正确"))
            self._send_html(401, page)
            return

        token = secrets.token_urlsafe(32)
        with SESSION_LOCK:
            now = time.time()
            expired = [key for key, expiry in SESSIONS.items() if expiry <= now]
            for key in expired:
                SESSIONS.pop(key, None)
            SESSIONS[token] = now + SESSION_MAX_AGE
        self._redirect("/", [
            ("Set-Cookie",
             "offhand_session=%s; HttpOnly; SameSite=Lax; Path=/; Max-Age=%d"
             % (token, SESSION_MAX_AGE))
        ])

    def _handle_screenshot(self):
        self._sse_start()
        client = None
        try:
            client = McpClient()
            _, result = take_screenshot(client)
            if result["isError"]:
                raise RuntimeError("截图工具返回错误")
            data_url = screenshot_data_url(result["text"])
            self._sse_send({"type": "screenshot", "data_url": data_url, "step": 0})
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            return
        except Exception:
            try:
                self._sse_send({
                    "type": "error",
                    "text": "截图失败。可能原因：手机未连中转、电脑接收端未运行。",
                })
            except Exception:
                pass
        finally:
            if client is not None:
                client.close()

    def _handle_chat(self):
        global RUNNING
        try:
            data = self._read_json()
        except ValueError as exc:
            self._send_json(400, {"error": str(exc)})
            return

        goal = data.get("goal", "")
        if not isinstance(goal, str) or not goal.strip():
            self._send_json(400, {"error": "goal 不能为空"})
            return
        goal = goal.strip()

        try:
            max_steps = int(data.get("max_steps", 10))
        except (TypeError, ValueError):
            max_steps = 10
        max_steps = max(1, min(30, max_steps))
        skill_name = data.get("skill", "")
        if not isinstance(skill_name, str):
            skill_name = ""

        if not TASK_LOCK.acquire(blocking=False):
            self._send_json(409, {"error": "已有任务正在执行"})
            return

        RUNNING = True
        STOP_EVENT.clear()
        try:
            self._sse_start()
        except Exception:
            RUNNING = False
            TASK_LOCK.release()
            return

        try:
            self._run_task(goal, max_steps, skill_name)
        except (BrokenPipeError, ConnectionResetError, ConnectionAbortedError):
            STOP_EVENT.set()
        except Exception:
            STOP_EVENT.set()
            try:
                self._sse_send({
                    "type": "error",
                    "text": "任务执行失败。可能原因：手机未连中转、电脑接收端未运行或模型失败/配置异常。",
                })
            except Exception:
                pass
        finally:
            RUNNING = False
            STOP_EVENT.clear()
            TASK_LOCK.release()

    def _run_task(self, goal, max_steps, skill_name):
        client = None
        stage = "初始化"
        skill_body = ""
        if skill_name:
            for skill in load_skills():
                if skill["name"] == skill_name:
                    skill_body = skill["body"]
                    break

        system_prompt = SYSTEM_PROMPT
        if skill_body.strip():
            system_prompt += "\n\n" + skill_body

        last_result = "（首次截图，暂无上一动作结果）"
        done_text = "已达到最大步数。"
        try:
            self._sse_send({"type": "status", "text": "正在连接并准备工具…"})
            client = McpClient()

            for step_no in range(1, max_steps + 1):
                if STOP_EVENT.is_set():
                    done_text = "已停止。"
                    break

                stage = "截图"
                shot_args = {"width": 1280, "quality": 75}
                self._sse_send({"type": "tool_call", "name": "screenshot", "args": shot_args})
                shot_result = client.call_tool("screenshot", shot_args)
                self._sse_send({
                    "type": "tool_result",
                    "text": truncate_text(shot_result["text"]),
                })
                if shot_result["isError"]:
                    raise RuntimeError("截图工具返回错误")
                data_url = screenshot_data_url(shot_result["text"])
                self._sse_send({
                    "type": "screenshot",
                    "data_url": data_url,
                    "step": step_no,
                })

                if STOP_EVENT.is_set():
                    done_text = "已停止。"
                    break

                stage = "模型调用"
                user_prompt = (
                    "目标：" + goal + "\n"
                    "当前步数：%d/%d\n" % (step_no, max_steps)
                    + "上一步结果：\n" + truncate_text(last_result, 3000)
                )
                content = call_model(system_prompt, user_prompt, data_url)
                decision = extract_decision(content)
                action, args = normalize_decision(decision)
                self._sse_send({
                    "type": "step",
                    "step": step_no,
                    "action": action,
                    "args": args,
                })

                if STOP_EVENT.is_set():
                    done_text = "已停止。"
                    break
                if action == "done":
                    done_text = "已完成。"
                    break

                if action not in (
                    "mouse_move", "click", "type_text", "key", "stop",
                    "run_command",
                ):
                    raise RuntimeError("不支持的模型动作")

                stage = "工具调用"
                self._sse_send({"type": "tool_call", "name": action, "args": args})
                result = client.call_tool(action, args)
                self._sse_send({
                    "type": "tool_result",
                    "text": truncate_text(result["text"]),
                })
                last_result = result["text"]
                if result["isError"]:
                    last_result = "工具返回错误：" + last_result

                if action == "stop":
                    done_text = "已停止。"
                    break

            self._sse_send({"type": "done", "text": done_text})
        except Exception:
            self._sse_send({
                "type": "error",
                "text": (
                    stage + "失败。可能原因：手机未连中转、电脑接收端未运行"
                    "或模型失败/配置异常。"
                ),
            })
        finally:
            if client is not None:
                try:
                    client.call_tool("stop", {})
                except Exception:
                    pass
                client.close()


def main():
    import argparse

    parser = argparse.ArgumentParser(description="Offhand 简约对话服务器")
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--port", type=int, default=47824)
    args = parser.parse_args()

    server = http.server.ThreadingHTTPServer((args.host, args.port), ChatHandler)
    print("Offhand chat listening on %s:%d" % (args.host, args.port))
    try:
        server.serve_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.server_close()


if __name__ == "__main__":
    main()
