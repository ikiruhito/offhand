#!/usr/bin/env python3
# SPDX-License-Identifier: GPL-3.0-only
"""截图 -> OpenAI 兼容视觉模型 -> JSON 动作 -> 同一手机协议 -> 下一回合。"""

import argparse
import base64
import json
import os
import urllib.error
import urllib.request

try:
    from .mcp_server import PhoneBridge
except (ImportError, ValueError):
    from mcp_server import PhoneBridge


SYSTEM_PROMPT = """你是 Offhand 的电脑操作决策器。根据当前屏幕截图决定下一步。
只输出一个 JSON 对象，不要 Markdown，不要解释：
{"action":"动作名","args":{},"done":false}

动作名及 args：
- mouse_move: {"dx":整数,"dy":整数}，只能相对移动，dx/dy 范围 -32768..32767。
- click: {"button":"left|right|middle","count":1}，在当前光标位置点击。
- type_text: {"text":"要输入的文字"}，支持中文。
- key: {"key":"enter"} 或 {"vk":13}；可加 modifier，位为 1=Ctrl、2=Shift、4=Alt、8=Win。
- run_command: {"command":"PowerShell命令","timeout":60}，后台 PowerShell 执行、不抢桌面；优先用命令做文件/文档/查询类任务（后台执行不打扰用户建模），只有必须看界面点按钮才用键鼠；命令里写文件用UTF-8。
- stop: {}，释放输入。
- screenshot: {}，主动再截一张（通常不必使用，系统会自动截图）。

done=true 表示目标已完成，本回合执行 action 后停止；若不需要动作，用 action="done"。
不要臆造当前看不到的按钮。每次只做少量、可观察的操作，避免过大的鼠标移动。
"""


def completions_url(base):
    base = base.rstrip("/")
    if base.endswith("/chat/completions"):
        return base
    return base + "/chat/completions"


def call_model(base, api_key, model, goal, step, last_result, image_path):
    with open(image_path, "rb") as f:
        encoded = base64.b64encode(f.read()).decode("ascii")
    image_url = "data:image/jpeg;base64," + encoded

    user_text = (
        "总目标：%s\n这是第 %d 步。上一动作结果：%s\n"
        "请只根据这张最新截图给出下一个 JSON 动作。"
        % (goal, step, last_result)
    )
    body = {
        "model": model,
        "temperature": 0,
        "messages": [
            {"role": "system", "content": SYSTEM_PROMPT},
            {
                "role": "user",
                "content": [
                    {"type": "text", "text": user_text},
                    {"type": "image_url", "image_url": {"url": image_url}},
                ],
            },
        ],
    }
    request = urllib.request.Request(
        completions_url(base),
        data=json.dumps(body).encode("utf-8"),
        headers={
            "Content-Type": "application/json",
            "Authorization": "Bearer " + api_key,
        },
        method="POST",
    )
    try:
        with urllib.request.urlopen(request, timeout=180) as response:
            raw = response.read()
    except urllib.error.HTTPError as exc:
        detail = exc.read(2000).decode("utf-8", errors="replace")
        raise RuntimeError("模型接口 HTTP %d: %s" % (exc.code, detail))

    data = json.loads(raw.decode("utf-8"))
    content = data["choices"][0]["message"]["content"]
    if isinstance(content, list):
        parts = []
        for part in content:
            if isinstance(part, dict):
                parts.append(str(part.get("text", "")))
        content = "".join(parts)
    return extract_decision(content)


def extract_decision(content):
    if isinstance(content, dict):
        decision = content
    else:
        text = str(content).strip()
        # 兼容少数模型仍用代码块包裹 JSON 的情况。
        if text.startswith("```"):
            lines = text.splitlines()
            if lines:
                lines = lines[1:]
            if lines and lines[-1].strip() == "```":
                lines = lines[:-1]
            text = "\n".join(lines).strip()
        start = text.find("{")
        end = text.rfind("}")
        if start < 0 or end < start:
            raise ValueError("模型没有返回 JSON 对象: %s" % text[:300])
        decision = json.loads(text[start:end + 1])

    if not isinstance(decision, dict) or not isinstance(decision.get("action"), str):
        raise ValueError("模型决策缺少字符串 action")
    args = decision.get("args", {})
    if args is None:
        args = {}
    if not isinstance(args, dict):
        raise ValueError("args 必须是对象")
    decision["args"] = args
    decision["done"] = bool(decision.get("done", False))
    return decision


def execute_decision(bridge, decision):
    """非 dry-run 时通过 mcp_server.PhoneBridge 发送完全相同的协议帧。"""
    action = decision["action"]
    args = decision["args"]

    if action == "done":
        return "模型报告完成"
    if action == "mouse_move":
        return bridge.mouse_move(args["dx"], args["dy"])
    if action == "click":
        return bridge.click(
            button=args.get("button", "left"), count=args.get("count", 1)
        )
    if action == "type_text":
        return bridge.type_text(args["text"])
    if action == "key":
        return bridge.key(
            vk=args.get("vk"),
            modifier=args.get("modifier", 0),
            key_name=args.get("key"),
        )
    if action == "run_command":
        return bridge.run_command(
            args["command"], timeout=args.get("timeout", 60)
        )
    if action == "stop":
        return bridge.stop()
    if action == "screenshot":
        path = bridge.screenshot(
            width=int(args.get("width", 0)), quality=int(args.get("quality", 80))
        )
        return "已额外截图: " + path
    raise ValueError("模型返回了未知动作: %s" % action)


def main():
    parser = argparse.ArgumentParser(description="Offhand 最小回合制 AI 循环")
    parser.add_argument("goal", nargs="?", default="根据屏幕完成当前任务", help="总目标")
    parser.add_argument("--max-steps", type=int, default=20, help="最大回合数")
    parser.add_argument("--width", type=int, default=1280, help="观察截图宽度，0 为原宽")
    parser.add_argument("--quality", type=int, default=75, help="JPEG 质量 1..100")
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="只打印模型动作，不发送任何输入或停止帧；仍会截图并请求模型",
    )
    args = parser.parse_args()
    if args.max_steps < 1:
        parser.error("--max-steps 必须大于 0")

    base = os.environ.get("OFFHAND_AI_BASE", "")
    api_key = os.environ.get("OFFHAND_AI_KEY", "")
    model = os.environ.get("OFFHAND_AI_MODEL", "")
    if not base or not api_key or not model:
        parser.error("必须设置 OFFHAND_AI_BASE、OFFHAND_AI_KEY、OFFHAND_AI_MODEL")

    bridge = PhoneBridge()
    last_result = "尚未执行动作"
    try:
        for step in range(1, args.max_steps + 1):
            image_path = bridge.screenshot(width=args.width, quality=args.quality)
            decision = call_model(
                base, api_key, model, args.goal, step, last_result, image_path
            )
            line = {
                "step": step,
                "screenshot": image_path,
                "dry_run": args.dry_run,
                "decision": decision,
            }
            print(json.dumps(line, ensure_ascii=False), flush=True)

            if args.dry_run:
                last_result = "dry-run：动作只打印，未发送"
            else:
                last_result = execute_decision(bridge, decision)

            if decision["done"]:
                break
    finally:
        if not args.dry_run:
            try:
                bridge.stop()
            except Exception as exc:
                print("退出时发送 stop 失败: %s" % exc, flush=True)
        bridge.close()


if __name__ == "__main__":
    main()

