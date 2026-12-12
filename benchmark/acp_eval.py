"""通过真实 ACP 会话评估 grep 描述，不修改 Harness 的生产配置或搜索实现。"""

from __future__ import annotations

import json
import os
import queue
import secrets
import subprocess
import threading
import time
import urllib.error
import urllib.request
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from typing import Any, Iterator

# 实验端点每分钟只收 25 次请求，预留余量给其他会话，不修改生产重试策略。
_request_lock = threading.Lock()
_last_request_at = 0.0


def pace_request() -> None:
    global _last_request_at
    with _request_lock:
        time.sleep(max(0.0, 6.0 - (time.monotonic() - _last_request_at)))
        _last_request_at = time.monotonic()


def save_json(path: Path, value: Any) -> None:
    os.makedirs(path.parent, mode=0o700, exist_ok=True)
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600)
    with os.fdopen(fd, "w", encoding="utf-8") as handle:
        handle.write(json.dumps(value, ensure_ascii=False, indent=2))


@contextmanager
def model_proxy(base_url: str, key: str, description: str | None = None, thinking: str | None = None) -> Iterator[tuple[str, list[dict], str]]:
    """转发真实模型响应，只覆盖实验描述与明确指定的思考等级，并记录用量。"""
    requests: list[dict] = []
    # 每次运行生成独立的 loopback 代理令牌,避免硬编码共享密钥被复用。
    token = secrets.token_urlsafe(32)

    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_args: Any) -> None:
            return

        def do_POST(self) -> None:
            if self.path != "/v1/chat/completions":
                self.send_error(404)
                return
            if self.headers.get("Authorization") != "Bearer " + token:
                self.send_error(401)
                return
            payload = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
            if description is not None:
                for tool in payload.get("tools", []):
                    if tool["function"]["name"] == "grep":
                        tool["function"]["description"] = description
            if thinking is not None:
                payload["reasoning_effort"] = thinking
            record = {
                "model": payload["model"],
                "reasoning_effort": payload.get("reasoning_effort"),
                "tools_utf8_bytes": len(json.dumps(payload.get("tools", []), ensure_ascii=False).encode()),
                "messages_utf8_bytes": len(json.dumps(payload["messages"], ensure_ascii=False).encode()),
            }
            requests.append(record)
            request = urllib.request.Request(
                base_url.rstrip("/") + "/chat/completions",
                data=json.dumps(payload, ensure_ascii=False).encode(),
                headers={"Authorization": "Bearer " + key, "Content-Type": "application/json"},
            )
            pace_request()
            try:
                with urllib.request.urlopen(request, timeout=600) as response:
                    body = response.read()
                    content_type = response.headers.get("Content-Type", "text/event-stream")
                    status = response.status
            except urllib.error.HTTPError as error:
                body = error.read()
                content_type = "application/json"
                status = error.code
            except (OSError, TimeoutError):
                body = b'{"error":"benchmark upstream transport failed"}'
                content_type = "application/json"
                status = 502
            record["http_status"] = status
            for line in body.decode("utf-8", errors="replace").splitlines():
                if line.startswith("data: ") and line[6:] != "[DONE]":
                    chunk = json.loads(line[6:])
                    if chunk.get("usage"):
                        record["usage"] = chunk["usage"]
            if "application/json" in content_type:
                decoded = json.loads(body)
                if decoded.get("usage"):
                    record["usage"] = decoded["usage"]
            self.send_response(status)
            self.send_header("Content-Type", content_type)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        yield f"http://127.0.0.1:{server.server_port}/v1", requests, token
    finally:
        server.shutdown()
        server.server_close()
        thread.join()


class AcpClient:
    """每题一个独立进程与数据目录，通知由读线程收集，主线程等待请求结果。"""

    def __init__(self, harness: Path, home: Path, endpoint: str, token: str, model: str) -> None:
        os.makedirs(home, mode=0o700, exist_ok=True)
        environ = {name: value for name, value in os.environ.items() if name in {"PATH", "HOME", "TMPDIR", "TMP", "TEMP", "SYSTEMROOT", "SSL_CERT_FILE", "SSL_CERT_DIR"}}
        environ.update(
            KYMIDO_HOME=str(home),
            KYMIDO_CONFIG_CONTENT=".{}",
            KYMIDO_BASE_URL=endpoint,
            KYMIDO_API_KEY_ENV="KYMIDO_API_KEY",
            KYMIDO_API_KEY=token,
            KYMIDO_MODELS=model,
            KYMIDO_MAX_ITERS="16",
        )
        self.stderr = os.fdopen(os.open(home / "stderr.log", os.O_WRONLY | os.O_CREAT | os.O_TRUNC, 0o600), "w", encoding="utf-8")
        self.process = subprocess.Popen(
            [str(harness), "--acp"],
            cwd=home,
            env=environ,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=self.stderr,
            text=True,
            bufsize=1,
        )
        self.responses: queue.Queue[dict | None] = queue.Queue()
        self.events: list[dict] = []
        self.request_id = 0
        self.reader = threading.Thread(target=self._read, daemon=True)
        self.reader.start()

    def _read(self) -> None:
        assert self.process.stdout is not None
        try:
            for line in self.process.stdout:
                self.responses.put(json.loads(line))
        finally:
            self.responses.put(None)

    def call(self, method: str, params: dict, timeout: float = 900) -> dict:
        assert self.process.stdin is not None
        self.request_id += 1
        self.process.stdin.write(
            json.dumps({"jsonrpc": "2.0", "id": self.request_id, "method": method, "params": params}) + "\n"
        )
        self.process.stdin.flush()
        deadline = time.monotonic() + timeout
        while True:
            message = self.responses.get(timeout=max(0.01, deadline - time.monotonic()))
            if message is None:
                raise RuntimeError("ACP process exited before a response")
            if message.get("id") == self.request_id:
                if "error" in message:
                    raise RuntimeError(f"ACP {method}: {message['error']}")
                return message["result"]
            if message.get("method") == "session/update":
                update = message["params"]["update"]
                if update["sessionUpdate"] != "agent_thought_chunk":
                    self.events.append(update)

    def notify(self, method: str, params: dict) -> None:
        assert self.process.stdin is not None
        self.process.stdin.write(json.dumps({"jsonrpc": "2.0", "method": method, "params": params}) + "\n")
        self.process.stdin.flush()

    def close(self) -> None:
        assert self.process.stdin is not None
        self.process.stdin.close()
        try:
            self.process.wait(timeout=10)
        except subprocess.TimeoutExpired:
            self.process.terminate()
            try:
                self.process.wait(timeout=5)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait()
        self.reader.join(timeout=5)
        self.stderr.close()


def run_task(
    harness: Path,
    corpus: Path,
    task: dict,
    description: str,
    out_dir: Path,
    base_url: str,
    api_key: str,
    model: str,
    thinking: str,
) -> dict:
    """答案与工具轨迹共同评分，失败和超时不伪装为模型正确率。"""
    os.makedirs(out_dir, mode=0o700, exist_ok=True)
    start = time.monotonic()
    with model_proxy(base_url, api_key, description, thinking) as (endpoint, requests, token):
        client = AcpClient(harness, out_dir / "home", endpoint, token, model)
        try:
            client.call("initialize", {"protocolVersion": 1, "clientCapabilities": {}, "clientInfo": {"name": "grep-benchmark", "version": "1"}})
            client.notify("notifications/initialized", {})
            session = client.call("session/new", {"cwd": str(corpus), "mcpServers": []})
            terminal = client.call(
                "session/prompt",
                {
                    "sessionId": session["sessionId"],
                    "prompt": [{"type": "text", "text": task["question"]}],
                },
                timeout=900,
            )
        finally:
            client.close()
            save_json(out_dir / "acp_events.json", client.events)
            save_json(out_dir / "model_requests.json", requests)
    if not requests or any(record.get("http_status") != 200 for record in requests):
        raise RuntimeError("Model transport failed; inspect model_requests.json instead of scoring accuracy")
    answer = "".join(
        event["content"]["text"]
        for event in client.events
        if event["sessionUpdate"] == "agent_message_chunk"
    )
    calls = [event for event in client.events if event["sessionUpdate"] == "tool_call"]
    tool_results = [event for event in client.events if event["sessionUpdate"] == "tool_call_update"]
    grep_calls = [event for event in calls if event["title"].startswith("grep ")]
    safe_tools = all(event["title"].startswith(("grep ", "read ")) for event in calls)
    completed_tool_ids = {event["toolCallId"] for event in tool_results if event.get("status") == "completed"}
    grep_succeeded = any(event["toolCallId"] in completed_tool_ids for event in grep_calls)
    found = [fact for fact in task["expected"] if fact.casefold() in answer.casefold()]
    completed = terminal.get("stopReason") == "end_turn"
    failed_tool_calls = sum(event.get("status") == "failed" for event in tool_results)
    facts_complete = len(found) == len(task["expected"])
    evidence_ok = completed and grep_succeeded
    row = {
        "id": task["id"],
        "hard": int(evidence_ok and facts_complete),
        "soft": len(found) / len(task["expected"]) if completed else 0.0,
        "predicted_answer": answer,
        "question": task["question"],
        "task_description": task["question"],
        "task_type": "grep_code_search",
        "reference_text": "Expected answer facts: " + json.dumps(task["expected"], ensure_ascii=False),
        "target_system_prompt": description,
        "target_user_prompt": task["question"],
        "n_turns": len(requests),
        "grep_calls": len(grep_calls),
        "failed_tool_calls": failed_tool_calls,
        "safe_tools_only": safe_tools,
        "stop_reason": terminal.get("stopReason"),
        "elapsed_seconds": round(time.monotonic() - start, 3),
        "found_facts": found,
        "model_requests": requests,
    }
    conversation = [
        {"role": "system", "content": "Experiment: grep tool description\n" + description},
        {"role": "user", "content": task["question"]},
    ]
    conversation.extend({"role": "tool", "content": json.dumps(event, ensure_ascii=False)} for event in client.events if event["sessionUpdate"].startswith("tool_call"))
    conversation.append({"role": "assistant", "content": answer})
    save_json(out_dir / "conversation.json", conversation)
    save_json(out_dir / "score.json", row)
    print(json.dumps({key: row[key] for key in ("id", "hard", "soft", "grep_calls", "stop_reason", "elapsed_seconds")}), flush=True)
    return row
