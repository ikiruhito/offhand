#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""Offhand 有线版服务器中转：手机 App 主动连入，MCP/AI 循环在本机连入。

链路：agent_loop / mcp_server (PhoneBridge)
      -> 127.0.0.1:47822（控制端，只绑本机，外网连不进来）
      -> 本中转
      -> 手机 App 连入的连接（手机端口默认 47823，对外监听）
      -> 手机经 USB usbmux 转发到 Windows 接收端

帧格式与 mcp_server.py 一致：4 字节大端长度（含 opcode）+ opcode + payload。
中转按完整帧做基础协议校验后转发，不解析动作语义。

安全边界（如实写清）：
- 控制端只绑本机，能发命令的只有服务器本机进程；键鼠指令同样如此。
- 手机端口对外监听且 App 目前没有令牌字段，任何人连上手机端口都能冒充
  手机（收到动作帧、回假截图），但拿不到控制权。正式长期用之前应给
  App 加配对令牌；下午验证阶段先这样，验证完可关掉中转。
"""
import argparse
import socket
import struct
import threading
import time

MAX_FRAME_LENGTH = 32 * 1024 * 1024
CONTROLLER_FIXED_LENGTHS = {
    0x02: 2,
    0x03: 4,
    0x04: 1,
    0x05: 2,
    0x06: 0,
    0x07: 0,
    0x08: 3,
}


def log(msg):
    print("[%s] %s" % (time.strftime("%H:%M:%S"), msg), flush=True)


def recv_exact(sock, count):
    chunks = []
    remaining = count
    while remaining:
        part = sock.recv(remaining)
        if not part:
            raise ConnectionError("peer closed")
        chunks.append(part)
        remaining -= len(part)
    return b"".join(chunks)


def read_raw_frame(sock):
    header = recv_exact(sock, 4)
    length = struct.unpack(">I", header)[0]
    if length < 1 or length > MAX_FRAME_LENGTH:
        raise ValueError("bad frame length %d" % length)
    body = recv_exact(sock, length)
    return header + body, body[0]


def validate_controller_frame(raw, opcode):
    """校验控制端到手机的方向；坏帧抛 ValueError，由循环按帧丢弃。

    返回可能要规范化后的完整 raw 帧，不在这里做跨帧拼接或修复。
    """
    if opcode < 0x01 or opcode > 0x09:
        raise ValueError("opcode 0x%02x not allowed" % opcode)

    payload = raw[5:]
    if opcode == 0x01:
        return raw

    if opcode == 0x09:
        # 远程命令：4B id + 2B timeoutSec + 非空 UTF-8 命令。
        if len(payload) < 7 or len(payload) > 6 + 65536:
            raise ValueError(
                "opcode 0x09 payload length %d invalid" % len(payload)
            )
        timeout_sec = struct.unpack(">H", payload[4:6])[0]
        if timeout_sec > 600:
            raise ValueError("command timeout %d > 600" % timeout_sec)
        if not payload[6:]:
            raise ValueError("command must not be empty")
        return raw

    expected = CONTROLLER_FIXED_LENGTHS.get(opcode)
    if expected is None:
        raise ValueError("opcode 0x%02x not allowed" % opcode)
    if len(payload) != expected:
        raise ValueError(
            "opcode 0x%02x payload length %d, expected %d"
            % (opcode, len(payload), expected)
        )

    if opcode == 0x08:
        width = struct.unpack(">H", payload[:2])[0]
        quality = payload[2]
        if width > 4096:
            raise ValueError("screenshot width %d > 4096" % width)
        if quality != 0 and not (1 <= quality <= 100):
            raise ValueError("screenshot quality %d invalid" % quality)
        if quality == 0:
            # quality=0 按协议约定规范化为 80，帧长不变。
            payload = payload[:2] + bytes((80,))
            raw = raw[:5] + payload

    return raw


def set_socket_option(sock, level, option, value):
    try:
        sock.setsockopt(level, option, value)
    except (OSError, ValueError):
        # 不同平台支持的 TCP 保活参数不同，不支持时忽略。
        pass


def configure_accepted_socket(conn):
    """开启可支持的 keepalive 参数，同时保留低延迟设置。"""
    set_socket_option(conn, socket.SOL_SOCKET, socket.SO_KEEPALIVE, 1)
    set_socket_option(conn, socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)

    if hasattr(socket, "TCP_KEEPIDLE"):
        set_socket_option(
            conn, socket.IPPROTO_TCP, socket.TCP_KEEPIDLE, 20
        )
    # macOS 使用 TCP_KEEPALIVE 表示空闲时间。
    if hasattr(socket, "TCP_KEEPALIVE"):
        set_socket_option(
            conn, socket.IPPROTO_TCP, socket.TCP_KEEPALIVE, 20
        )
    if hasattr(socket, "TCP_KEEPINTVL"):
        set_socket_option(
            conn, socket.IPPROTO_TCP, socket.TCP_KEEPINTVL, 10
        )
    if hasattr(socket, "TCP_KEEPCNT"):
        set_socket_option(
            conn, socket.IPPROTO_TCP, socket.TCP_KEEPCNT, 3
        )


class Relay(object):
    def __init__(self):
        self.lock = threading.Lock()
        self.phone = None
        self.controller = None

    def set_peer(self, role, sock):
        with self.lock:
            old = getattr(self, role)
            setattr(self, role, sock)
        if old is not None and old is not sock:
            try:
                old.close()
            except OSError:
                pass

    def clear_peer(self, role, sock):
        with self.lock:
            if getattr(self, role) is sock:
                setattr(self, role, None)

    def peer_of(self, role):
        with self.lock:
            return getattr(self, "controller" if role == "phone" else "phone")


def pump(relay, role, sock):
    """把 role 一侧的合法帧转发给对侧；坏帧只丢弃本帧并继续解析。"""
    try:
        while True:
            raw, opcode = read_raw_frame(sock)

            if role == "controller":
                try:
                    raw = validate_controller_frame(raw, opcode)
                except ValueError as exc:
                    log(
                        "controller bad frame dropped: opcode=0x%02x "
                        "payload=%d bytes: %s"
                        % (opcode, max(0, len(raw) - 5), exc)
                    )
                    continue
            else:
                # 手机到控制端只可能出现 pong、截图和远程命令响应。
                if opcode not in (0x87, 0x88, 0x89):
                    log(
                        "phone -> controller bad frame dropped: "
                        "opcode=0x%02x payload=%d bytes"
                        % (opcode, max(0, len(raw) - 5))
                    )
                    continue

            peer = relay.peer_of(role)
            if peer is None:
                log("%s frame opcode=0x%02x dropped: peer not connected"
                    % (role, opcode))
                continue
            try:
                peer.sendall(raw)
            except OSError as exc:
                log("%s -> peer send failed: %s" % (role, exc))
    except (ConnectionError, ValueError, OSError) as exc:
        log("%s disconnected: %s" % (role, exc))
    finally:
        relay.clear_peer(role, sock)
        try:
            sock.close()
        except OSError:
            pass


def serve(relay, role, host, port):
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    srv.bind((host, port))
    srv.listen(5)
    log("%s listening on %s:%d" % (role, host, port))
    while True:
        conn, addr = srv.accept()
        configure_accepted_socket(conn)
        log("%s connected from %s:%d" % (role, addr[0], addr[1]))
        relay.set_peer(role, conn)
        threading.Thread(target=pump, args=(relay, role, conn),
                         daemon=True).start()


def main():
    parser = argparse.ArgumentParser(description="Offhand wired relay")
    parser.add_argument("--phone-host", default="0.0.0.0",
                        help="手机 App 连入的监听地址（默认对外）")
    parser.add_argument("--phone-port", type=int, default=47823,
                        help="手机 App 里填的服务器端口（默认 47823）")
    parser.add_argument("--controller-port", type=int, default=47822,
                        help="MCP/PhoneBridge 连的本机端口（默认 47822，"
                             "与 mcp_server.py 默认值一致）")
    args = parser.parse_args()

    relay = Relay()
    # 控制端永远只绑本机：能发键鼠或远程命令的入口不出服务器。
    threading.Thread(
        target=serve,
        args=(relay, "controller", "127.0.0.1", args.controller_port),
        daemon=True).start()
    serve(relay, "phone", args.phone_host, args.phone_port)


if __name__ == "__main__":
    main()

