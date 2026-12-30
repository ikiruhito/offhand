#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""最小 MCP stdio 服务；通过统一帧协议连接手机 App 的上层中转。"""

import json
import os
import struct
import sys
import threading
import time
from pathlib import Path

MAX_FRAME_LENGTH = 32 * 1024 * 1024

# modifier：1=Ctrl，2=Shift，4=Alt，8=Win。
VK_NAMES = {
    "backspace": 0x08,
    "tab": 0x09,
    "enter": 0x0D,
    "return": 0x0D,
    "shift": 0x10,
    "ctrl": 0x11,
    "control": 0x11,
    "alt": 0x12,
    "pause": 0x13,
    "capslock": 0x14,
    "esc": 0x1B,
    "escape": 0x1B,
    "space": 0x20,
    "pageup": 0x21,
    "pagedown": 0x22,
    "end": 0x23,
    "home": 0x24,
    "left": 0x25,
    "up": 0x26,
    "right": 0x27,
    "down": 0x28,
    "insert": 0x2D,
    "delete": 0x2E,
    "win": 0x5B,
}


def _build_vk_table():
    table = dict(VK_NAMES)
    for code in range(ord("A"), ord("Z") + 1):
        table[chr(code).lower()] = code
    for code in range(ord("0"), ord("9") + 1):
        table[chr(code)] = code
    for number in range(1, 13):
        table["f%d" % number] = 0x6F + number
    return table


VK_TABLE = _build_vk_table()


def resolve_vk(value):
    """把整数 VK 或常见键名解析成 0..255 的 VK。"""
    if value is None:
        raise ValueError("缺少 vk 或 key")
    if isinstance(value, str):
        text = value.strip()
        if text.isdigit():
            vk = int(text, 10)
        else:
            name = text.lower()
            if name.startswith("0x"):
                vk = int(name, 16)
            elif name in VK_TABLE:
                vk = VK_TABLE[name]
            else:
                raise ValueError("不支持的键名: %s" % value)
    else:
        vk = int(value)
    if not 0 <= vk <= 255 or vk == 0:
        raise ValueError("VK 必须在 1..255: %r" % value)
    return vk


def _recv_exact(sock, count):
    chunks = []
    remaining = count
    while remaining:
        part = sock.recv(remaining)
        if not part:
            raise ConnectionError("手机中转 TCP 连接已断开")
        chunks.append(part)
        remaining -= len(part)
    return b"".join(chunks)


def read_frame(sock):
    header = _recv_exact(sock, 4)
    length = struct.unpack(">I", header)[0]
    if length < 1 or length > MAX_FRAME_LENGTH:
        raise ValueError("非法帧长度: %d" % length)
    body = _recv_exact(sock, length)
    return body[0], body[1:]


def write_frame(sock, opcode, payload=b""):
    payload = bytes(payload)
    length = len(payload) + 1
    if length > MAX_FRAME_LENGTH:
        raise ValueError("帧过大")
    sock.sendall(struct.pack(">I", length) + bytes([opcode]) + payload)


class PhoneBridge(object):
    """线程安全的手机中转客户端；动作无 ACK，截图会等到 0x88。"""

    def __init__(self, host=None, port=None, timeout=60.0):
        self.host = host or os.environ.get("OFFHAND_PHONE_HOST", "127.0.0.1")
        self.port = int(
            port if port is not None else os.environ.get("OFFHAND_PHONE_PORT", "47822")
        )
        self.timeout = float(timeout)
        self.sock = None
        self.lock = threading.RLock()
        self.shot_dir = Path("offhand_screenshots")
        self.shot_counter = 0
        self.command_counter = 0

    def _close_unlocked(self):
        sock = self.sock
        self.sock = None
        if sock is not None:
            try:
                sock.close()
            except OSError:
                pass

    def _ensure_unlocked(self):
        if self.sock is not None:
            return
        sock = None
        try:
            sock = __import__("socket").create_connection(
                (self.host, self.port), timeout=self.timeout
            )
            sock.settimeout(self.timeout)
            self.sock = sock
        except Exception:
            if sock is not None:
                sock.close()
            raise

    def _send_unlocked(self, opcode, payload=b""):
        self._ensure_unlocked()
        write_frame(self.sock, opcode, payload)

    def _send(self, opcode, payload=b""):
        with self.lock:
            try:
                self._send_unlocked(opcode, payload)
            except Exception:
                self._close_unlocked()
                raise

    def close(self):
        with self.lock:
            self._close_unlocked()

    def screenshot(self, width=1280, quality=80):
        width = int(width)
        quality = int(quality)
        if not 0 <= width <= 65535:
            raise ValueError("width 必须在 0..65535，0 表示原宽")
        if not 1 <= quality <= 100:
            raise ValueError("quality 必须在 1..100")

        with self.lock:
            try:
                self._send_unlocked(0x08, struct.pack(">HB", width, quality))
                while True:
                    opcode, payload = read_frame(self.sock)
                    if opcode == 0x88:
                        break
                    # 忽略 pong、远程命令响应 0x89 或其它帧，继续等当前截图。
            except Exception:
                self._close_unlocked()
                raise

            self.shot_dir.mkdir(parents=True, exist_ok=True)
            self.shot_counter += 1
            filename = "shot_%d_%04d.jpg" % (
                int(time.time() * 1000),
                self.shot_counter,
            )
            path = (self.shot_dir / filename).resolve()
            path.write_bytes(payload)
            return str(path)

    def run_command(self, command, timeout=60):
        """在电脑后台执行 PowerShell 命令，并等待同 id 的 0x89 响应。"""
        if not isinstance(command, str) or not command:
            raise ValueError("command 必须是非空字符串")
        try:
            timeout_sec = int(timeout)
        except (TypeError, ValueError):
            raise ValueError("timeout 必须在 1..600 之间") from None
        if isinstance(timeout, bool) or not 1 <= timeout_sec <= 600:
            raise ValueError("timeout 必须在 1..600 之间")

        command_bytes = command.encode("utf-8")
        if not command_bytes or len(command_bytes) > 65536:
            raise ValueError("command UTF-8 字节数必须在 1..65536 之间")

        with self.lock:
            # self.lock 同时保护递增计数器和整条帧的收发，避免响应串线。
            self.command_counter = (
                self.command_counter + 1
            ) & 0xFFFFFFFF
            command_id = self.command_counter
            payload = (
                struct.pack(">IH", command_id, timeout_sec) + command_bytes
            )

            try:
                self._send_unlocked(0x09, payload)
                sock = self.sock
                old_timeout = sock.gettimeout()
                sock.settimeout(timeout_sec + 30)
                try:
                    while True:
                        opcode, response_payload = read_frame(sock)
                        if opcode != 0x89:
                            # 忽略 pong、0x88 截图帧及无关帧，继续等命令响应。
                            continue
                        if len(response_payload) < 4:
                            raise ValueError("远程命令响应过短")
                        response_id = struct.unpack(
                            ">I", response_payload[:4]
                        )[0]
                        if response_id != command_id:
                            # 其他命令的迟到响应不属于当前请求。
                            continue
                        if len(response_payload) < 9:
                            raise ValueError("远程命令响应格式错误")

                        _, exit_code, flags = struct.unpack(
                            ">IiB", response_payload[:9]
                        )
                        output = response_payload[9:].decode(
                            "utf-8", errors="replace"
                        )
                        result = "exitCode=%d\n%s" % (exit_code, output)
                        if flags & 0x01:
                            result += "\n（输出已截断，超过 256KiB 上限）"
                        return result
                finally:
                    # 无论成功或异常都恢复等待前的 socket 超时。
                    sock.settimeout(old_timeout)
            except Exception:
                self._close_unlocked()
                raise

    def mouse_move(self, dx, dy):
        dx = int(dx)
        dy = int(dy)
        if not -32768 <= dx <= 32767 or not -32768 <= dy <= 32767:
            raise ValueError("dx/dy 必须在 int16 范围内")
        self._send(0x03, struct.pack(">hh", dx, dy))
        return "已发送鼠标相对移动 (%d, %d)" % (dx, dy)

    def click(self, button="left", count=1):
        names = {"left": 1, "right": 2, "middle": 4}
        if isinstance(button, str) and button.lower() in names:
            mask = names[button.lower()]
        else:
            mask = int(button)
        if mask not in (1, 2, 4):
            raise ValueError("button 只能是 left/right/middle 或 1/2/4")
        count = int(count)
        if not 1 <= count <= 20:
            raise ValueError("count 必须在 1..20")

        # 按下/释放分帧发送，状态最终一定回到 0。
        self._send(0x04, bytes([mask]))
        try:
            time.sleep(0.03)
        finally:
            self._send(0x04, b"\x00")
        for _ in range(count - 1):
            self._send(0x04, bytes([mask]))
            try:
                time.sleep(0.03)
            finally:
                self._send(0x04, b"\x00")
        return "已点击 %s × %d" % (button, count)

    def type_text(self, text):
        if not isinstance(text, str):
            raise TypeError("text 必须是字符串")
        self._send(0x01, text.encode("utf-8"))
        return "已发送文本，UTF-8 长度 %d 字节" % len(text.encode("utf-8"))

    def key(self, vk=None, modifier=0, key_name=None):
        resolved = resolve_vk(vk if vk is not None else key_name)
        modifier = int(modifier)
        if not 0 <= modifier <= 255:
            raise ValueError("modifier 必须在 0..255")
        self._send(0x02, bytes([modifier, resolved]))
        return "已发送按键 VK=0x%02X modifier=0x%02X" % (resolved, modifier)

    def stop(self):
        self._send(0x06)
        return "已发送停止/全释放"


TOOL_DEFINITIONS = [
    {
        "name": "screenshot",
        "description": "请求主屏 JPEG 截图并保存到服务器本地，返回文件路径。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "width": {
                    "type": "integer",
                    "minimum": 0,
                    "maximum": 65535,
                    "default": 1280,
                    "description": "目标宽度，0 为原宽",
                },
                "quality": {
                    "type": "integer",
                    "minimum": 1,
                    "maximum": 100,
                    "default": 80,
                },
            },
        },
    },
    {
        "name": "mouse_move",
        "description": "发送鼠标相对位移。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "dx": {"type": "integer"},
                "dy": {"type": "integer"},
            },
            "required": ["dx", "dy"],
        },
    },
    {
        "name": "click",
        "description": "在当前光标位置点击鼠标；button 为 left/right/middle。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "button": {"type": "string", "default": "left"},
                "count": {"type": "integer", "default": 1},
            },
        },
    },
    {
        "name": "type_text",
        "description": "以 Unicode 方式注入 UTF-8 文本，支持中文。",
        "inputSchema": {
            "type": "object",
            "properties": {"text": {"type": "string"}},
            "required": ["text"],
        },
    },
    {
        "name": "key",
        "description": "单键按下并自动释放；可用 key 名称或 vk 数字。modifier 位：1=Ctrl,2=Shift,4=Alt,8=Win。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "key": {"type": "string"},
                "vk": {"type": "integer"},
                "modifier": {"type": "integer", "default": 0},
            },
        },
    },
    {
        "name": "stop",
        "description": "释放全部已按下鼠标键和键盘键。",
        "inputSchema": {"type": "object", "properties": {}},
    },
    {
        "name": "run_command",
        "description": "在后台异步执行 PowerShell 命令，隐藏窗口且不抢鼠标键盘桌面；适合写 Word/文档、处理文件和查询，stdout 与 stderr 合并后的输出回传。",
        "inputSchema": {
            "type": "object",
            "properties": {
                "command": {
                    "type": "string",
                    "description": "要后台执行的 PowerShell 命令",
                },
                "timeout": {
                    "type": "integer",
                    "minimum": 1,
                    "maximum": 600,
                    "default": 60,
                    "description": "命令超时秒数",
                },
            },
            "required": ["command"],
        },
    },
]


class MCPServer(object):
    def __init__(self, bridge=None):
        self.bridge = bridge or PhoneBridge()

    def call_tool(self, name, arguments):
        args = arguments or {}
        if name == "screenshot":
            path = self.bridge.screenshot(
                width=args.get("width", 1280),
                quality=args.get("quality", 80),
            )
            return "截图已保存: " + path
        if name == "mouse_move":
            return self.bridge.mouse_move(args["dx"], args["dy"])
        if name == "click":
            return self.bridge.click(
                button=args.get("button", "left"),
                count=args.get("count", 1),
            )
        if name == "type_text":
            return self.bridge.type_text(args["text"])
        if name == "key":
            return self.bridge.key(
                vk=args.get("vk"),
                modifier=args.get("modifier", 0),
                key_name=args.get("key"),
            )
        if name == "stop":
            return self.bridge.stop()
        if name == "run_command":
            return self.bridge.run_command(
                args.get("command"), timeout=args.get("timeout", 60)
            )
        raise ValueError("未知工具: %s" % name)

    def handle(self, request):
        method = request.get("method")
        request_id = request.get("id")
        params = request.get("params") or {}
        if not isinstance(params, dict):
            params = {}

        # JSON-RPC notification 无 id，不输出响应。
        if request_id is None:
            return None

        if method == "initialize":
            protocol_version = params.get("protocolVersion", "2024-11-05")
            return {
                "jsonrpc": "2.0",
                "id": request_id,
                "result": {
                    "protocolVersion": protocol_version,
                    "capabilities": {"tools": {}},
                    "serverInfo": {"name": "offhand-wired", "version": "0.1.0"},
                },
            }
        if method == "ping":
            return {"jsonrpc": "2.0", "id": request_id, "result": {}}
        if method == "tools/list":
            return {
                "jsonrpc": "2.0",
                "id": request_id,
                "result": {"tools": TOOL_DEFINITIONS},
            }
        if method == "tools/call":
            try:
                text = self.call_tool(
                    params.get("name", ""), params.get("arguments") or {}
                )
                result = {
                    "content": [{"type": "text", "text": text}],
                    "isError": False,
                }
            except Exception as exc:
                result = {
                    "content": [{"type": "text", "text": "执行失败: %s" % exc}],
                    "isError": True,
                }
            return {"jsonrpc": "2.0", "id": request_id, "result": result}

        return {
            "jsonrpc": "2.0",
            "id": request_id,
            "error": {"code": -32601, "message": "不支持的方法: %s" % method},
        }

    def serve_forever(self):
        # MCP stdio 使用一行一个 JSON 对象；日志绝不能写到 stdout。
        for line in sys.stdin:
            if not line.strip():
                continue
            try:
                request = json.loads(line)
                response = self.handle(request)
            except Exception as exc:
                response = {
                    "jsonrpc": "2.0",
                    "id": None,
                    "error": {"code": -32700, "message": str(exc)},
                }
            if response is not None:
                sys.stdout.write(
                    json.dumps(response, ensure_ascii=False, separators=(",", ":"))
                    + "\n"
                )
                sys.stdout.flush()


def main():
    server = MCPServer()
    try:
        server.serve_forever()
    finally:
        server.bridge.close()


if __name__ == "__main__":
    main()

