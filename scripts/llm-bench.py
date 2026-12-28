#!/usr/bin/env python3
import argparse, base64, hashlib, json, os, random, re, subprocess, sys, time, urllib.request, urllib.error, zlib, struct

BASE = os.environ.get("LLM_BASE", "http://127.0.0.1:18080")
MODEL = os.environ.get("LLM_MODEL", "qwen4-35b-a3b-ja-clean")
LOG = os.environ.get("LLM_LOG", os.path.expanduser("~/.cache/llama-server/llama-server.log"))
PREVIEW = os.environ.get("LLM_PREVIEW") == "1"

TOOLS = [
    {
        "type": "function",
        "function": {
            "name": "read_file",
            "description": "Read a text file from the test repository.",
            "parameters": {
                "type": "object",
                "properties": {"path": {"type": "string"}},
                "required": ["path"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "edit_file",
            "description": "Replace an exact snippet in a file in the test repository.",
            "parameters": {
                "type": "object",
                "properties": {
                    "path": {"type": "string"},
                    "old": {"type": "string"},
                    "new": {"type": "string"},
                },
                "required": ["path", "old", "new"],
            },
        },
    },
    {
        "type": "function",
        "function": {
            "name": "run_tests",
            "description": "Run the test suite in the test repository.",
            "parameters": {"type": "object", "properties": {}},
        },
    },
]

WORDS_JA = ["設計", "検証", "計測", "再現", "修正", "履歴", "共通", "接頭辞", "文脈", "応答", "処理", "時間", "構成", "設定", "会話", "開発", "課題", "結果", "品質", "安定"]
WORDS_EN = ["cache", "prefix", "context", "token", "tool", "result", "latency", "prompt", "server", "model", "build", "test", "error", "fix", "stream", "request", "response", "memory", "swap", "disk"]


def make_chunk(seed: int, idx: int, chars: int) -> str:
    rnd = random.Random(seed * 1000003 + idx)
    parts = []
    n = 0
    while n < chars:
        if rnd.random() < 0.75:
            s = "".join(rnd.choice(WORDS_JA) for _ in range(rnd.randint(8, 18)))
            s = f"項目{idx:04d}: {s}。"
        else:
            s = "".join(rnd.choice(WORDS_EN) + " " for _ in range(rnd.randint(5, 12)))
            s = f"note {idx:04d} {s}."
        parts.append(s)
        n += len(s)
    return " ".join(parts)[:chars]


def build_conversation(name: str, target_tokens: int, seed: int, with_reasoning: bool = False):
    # Approx 1.4 chars per token for this mixed Japanese/English fixture.
    chars = int(target_tokens * 1.85)
    msgs = [{"role": "system", "content": f"あなたは日本語で回答する開発アシスタントです。会話ID={name}。ツール定義と順序を保持し、推測で修正せず確認してから作業してください。" + make_chunk(seed, 0, 300)}]
    i = 1
    while sum(len(json.dumps(m, ensure_ascii=False)) for m in msgs) < chars:
        msgs.append({"role": "user", "content": make_chunk(seed, i, 1200)})
        i += 1
        if sum(len(json.dumps(m, ensure_ascii=False)) for m in msgs) >= chars:
            break
        m = {"role": "assistant", "content": f"了解しました。{make_chunk(seed, i, 300)}"}
        if with_reasoning:
            m["reasoning_content"] = make_chunk(seed, i + 100000, 220)
        msgs.append(m)
        i += 1
    return msgs


def log_trim(lines):
    lines = [l.rstrip("\n") for l in lines if l.strip()]
    keep = []
    for l in lines:
        if re.search(r"(prompt eval time|eval time|total time|n_tokens =|selected slot|f_sim_best|prompt cache|cache state|saving|loading|saved|loaded|evict|skip|reuse|restore|spec|draft|accepted|print_timing|task \d+)", l, re.I):
            keep.append(l)
    return keep[-80:]


def chat(messages, max_tokens=32, temperature=0.7, top_p=0.8, top_k=20, presence_penalty=1.5, thinking="off", model=MODEL, stream=True, extra=None, timeout=900, chat_kwargs=None):
    if chat_kwargs is None:
        if "gemma" in model:
            kwargs = {"enable_thinking": thinking != "off", "preserve_thinking": thinking != "off"}
        elif "muse" in model:
            kwargs = {"reasoning_effort": "low" if thinking != "off" else "off"}
        else:
            # Pi's qwen-chat-template sends both fields on every request.
            kwargs = {"enable_thinking": thinking != "off", "preserve_thinking": True}
    else:
        kwargs = chat_kwargs
    payload = {
        "model": model,
        "messages": messages,
        "tools": TOOLS,
        "max_tokens": max_tokens,
        "temperature": temperature,
        "top_p": top_p,
        "top_k": top_k,
        "presence_penalty": presence_penalty,
        "stream": stream,
        "stream_options": {"include_usage": True},
        "chat_template_kwargs": kwargs,
    }
    if "qwen" in model and thinking != "off":
        payload["thinking_budget_tokens"] = 7168
    if extra:
        payload.update(extra)
    data = json.dumps(payload, ensure_ascii=False).encode()
    use_log = bool(LOG and LOG != "none")
    log_pos = os.path.getsize(LOG) if use_log and os.path.exists(LOG) else 0
    t0 = time.perf_counter()
    req = urllib.request.Request(BASE + "/v1/chat/completions", data=data, headers={"Content-Type": "application/json"})
    result = {"ok": False, "content": "", "reasoning": "", "tool_calls": [], "usage": None, "error": None, "response_model": None}
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            if not stream:
                body = json.loads(resp.read().decode())
                result["usage"] = body.get("usage")
                result["response_model"] = body.get("model")
                result["timings"] = body.get("timings")
                msg = body.get("choices", [{}])[0].get("message", {})
                result["content"] = msg.get("content") or ""
                result["reasoning"] = msg.get("reasoning_content") or ""
                result["tool_calls"] = msg.get("tool_calls") or []
                result["finish_reason"] = body.get("choices", [{}])[0].get("finish_reason")
                result["ttft_ms"] = None
                result["ok"] = True
            else:
                buf = b""
                tc_by_idx = {}
                ttft = None
                finish = None
                while True:
                    chunk = resp.readline()
                    if not chunk:
                        break
                    buf += chunk
                    line = buf.decode("utf-8", "replace").strip()
                    buf = b""
                    if not line.startswith("data:"):
                        continue
                    data_s = line[5:].strip()
                    if data_s == "[DONE]":
                        break
                    try:
                        ev = json.loads(data_s)
                    except Exception:
                        continue
                    if ev.get("usage"):
                        result["usage"] = ev["usage"]
                    if ev.get("model") and result.get("response_model") is None:
                        result["response_model"] = ev.get("model")
                    if ev.get("timings"):
                        result["timings"] = ev.get("timings")
                    for ch in ev.get("choices", []):
                        d = ch.get("delta") or {}
                        got = False
                        if d.get("content"):
                            result["content"] += d["content"]; got = True
                        if d.get("reasoning_content"):
                            result["reasoning"] += d["reasoning_content"]; got = True
                        for tc in d.get("tool_calls") or []:
                            got = True
                            idx = tc.get("index", 0)
                            cur = tc_by_idx.setdefault(idx, {"id": "", "type": "function", "function": {"name": "", "arguments": ""}})
                            if tc.get("id"): cur["id"] += tc["id"]
                            fn = tc.get("function") or {}
                            if fn.get("name"): cur["function"]["name"] += fn["name"]
                            if fn.get("arguments"): cur["function"]["arguments"] += fn["arguments"]
                        if ch.get("finish_reason"):
                            finish = ch["finish_reason"]
                        if got and ttft is None:
                            ttft = time.perf_counter() - t0
                result["finish_reason"] = finish
                result["tool_calls"] = [tc_by_idx[i] for i in sorted(tc_by_idx)]
                result["ttft_ms"] = round((ttft or (time.perf_counter() - t0)) * 1000, 1)
                result["ok"] = True
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", "replace")
        result["error"] = f"HTTP {e.code}: {body[:1000]}"
    except Exception as e:
        result["error"] = repr(e)
    result["total_ms"] = round((time.perf_counter() - t0) * 1000, 1)
    if use_log and os.path.exists(LOG):
        with open(LOG, "rb") as f:
            f.seek(log_pos)
            tail = f.read().decode("utf-8", "replace").splitlines()
        result["log"] = log_trim(tail)
    usage = result.get("usage") or {}
    ct = usage.get("completion_tokens") or 0
    if result.get("ok") and result.get("ttft_ms") is not None and result["total_ms"] > result["ttft_ms"] and ct > 0:
        result["gen_tok_s"] = round(ct / ((result["total_ms"] - result["ttft_ms"]) / 1000.0), 2)
    elif result.get("ok") and ct > 0 and result["total_ms"] > 0:
        result["gen_tok_s"] = round(ct / (result["total_ms"] / 1000.0), 2)
    return result


def summarize(name, extra, r):
    usage = r.get("usage") or {}
    pt = usage.get("prompt_tokens")
    cached = (usage.get("prompt_tokens_details") or {}).get("cached_tokens")
    out = {
        "case": name,
        **extra,
        "ok": r.get("ok"),
        "error": r.get("error"),
        "prompt_tokens": pt,
        "cached_tokens": cached,
        "completion_tokens": usage.get("completion_tokens"),
        "ttft_ms": r.get("ttft_ms"),
        "total_ms": r.get("total_ms"),
        "gen_tok_s": r.get("gen_tok_s"),
        "finish_reason": r.get("finish_reason"),
        "response_model": r.get("response_model"),
        "prompt_tokens_details": usage.get("prompt_tokens_details"),
        "completion_tokens_details": usage.get("completion_tokens_details"),
        "timings": r.get("timings"),
        "tool_calls": [{"id": t.get("id"), "name": (t.get("function") or {}).get("name"), "args": (t.get("function") or {}).get("arguments")} for t in r.get("tool_calls") or []],
        "reasoning_chars": len(r.get("reasoning") or ""),
        "content_chars": len(r.get("content") or ""),
    }
    if PREVIEW:
        out["content_head"] = (r.get("content") or "")[:240]
        out["reasoning_head"] = (r.get("reasoning") or "")[:160]
    out["log"] = r.get("log")
    print(json.dumps(out, ensure_ascii=False), flush=True)
    return out


def cmd_cycle(args):
    # Realistic A -> B -> A cycle, or a fixed-history variant for strict cache comparison.
    # Each new user turn keeps the previous assistant turn (actual response unless --fixed-history).
    def assistant(r, rep, name):
        if args.fixed_history:
            content = f"固定応答 {name}-{rep}: 要点を確認しました。"
            m = {"role": "assistant", "content": content}
            if args.thinking != "off":
                m["reasoning_content"] = f"固定思考 {name}-{rep}: 手順を確認しました。"
            return m
        m = {"role": "assistant", "content": r.get("content") or ""}
        if r.get("reasoning"):
            m["reasoning_content"] = r["reasoning"]
        return m

    for rep in range(args.reps):
        A = build_conversation(f"A{rep}", args.target_tokens, args.seed + rep * 1000, with_reasoning=args.with_reasoning)
        b_tokens = args.b_target_tokens or args.target_tokens
        B = build_conversation(f"B{rep}", b_tokens, args.seed + 500 + rep * 1000, with_reasoning=args.with_reasoning)
        tag = {"rep": rep, "thinking": args.thinking, "target": args.target_tokens, "b_target": b_tokens, "model": args.model, "fixed_history": bool(args.fixed_history)}
        u0 = A + [{"role": "user", "content": "この会話の要点を一つだけ日本語で短く述べてください。"}]
        r1 = chat(u0, max_tokens=args.max_tokens, thinking=args.thinking, model=args.model)
        summarize("A_initial", tag, r1)
        u1 = u0 + [assistant(r1, rep, "A1"), {"role": "user", "content": "追記: 直前の回答を踏まえ、もう一点だけ短く述べてください。"}]
        r2 = chat(u1, max_tokens=args.max_tokens, thinking=args.thinking, model=args.model)
        summarize("A_append", tag, r2)
        ub = B + [{"role": "user", "content": "別タスクです。短く挨拶してください。"}]
        rb = chat(ub, max_tokens=args.max_tokens, thinking=args.thinking, model=args.model)
        summarize("B_switch", tag, rb)
        u2 = u1 + [assistant(r2, rep, "A2"), {"role": "user", "content": "復帰: 先ほどの会話の続きとして、要点をもう一度短く述べてください。"}]
        r4 = chat(u2, max_tokens=args.max_tokens, thinking=args.thinking, model=args.model)
        summarize("A_return", tag, r4)
        u3 = u2 + [assistant(r4, rep, "A3"), {"role": "user", "content": "継続: 最後に確認事項を一つだけ述べてください。"}]
        r5 = chat(u3, max_tokens=args.max_tokens, thinking=args.thinking, model=args.model)
        summarize("A_followup", tag, r5)


def make_png(path, w=96, h=96, rgb=(220, 20, 20)):
    def chunk(typ, data):
        return struct.pack(">I", len(data)) + typ + data + struct.pack(">I", zlib.crc32(typ + data) & 0xffffffff)
    raw = b"".join(b"\x00" + bytes(rgb) * w for _ in range(h))
    png = b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", w, h, 8, 2, 0, 0, 0)) + chunk(b"IDAT", zlib.compress(raw)) + chunk(b"IEND", b"")
    with open(path, "wb") as f:
        f.write(png)
    return path


def cmd_image(args):
    path = args.image or make_png("/tmp/llm-bench-red.png")
    b64 = base64.b64encode(open(path, "rb").read()).decode()
    msgs = [
        {"role": "system", "content": "画像を見て日本語で簡潔に答えてください。"},
        {"role": "user", "content": [
            {"type": "text", "text": "この画像の主な色は何ですか？日本語で一語で答えてください。"},
            {"type": "image_url", "image_url": {"url": "data:image/png;base64," + b64}},
        ]},
    ]
    r = chat(msgs, max_tokens=64, thinking=args.thinking, model=args.model, stream=False)
    content = r.get("content") or ""
    ok = r.get("ok") and ("赤" in content)
    out = summarize("image", {"model": args.model, "thinking": args.thinking, "image_success": ok}, r)
    print("IMAGE_CONTENT:", content)
    return [out]


def cmd_speed(args):
    # 3 short requests after warmup on a fixed ~target-length prompt; mostly measures pp + tg.
    msgs = build_conversation("speed", args.target_tokens, args.seed) + [{"role":"user","content":"ローカルLLMで長い会話の再利用を改善する方法を、日本語で300文字程度にまとめてください。"}]
    results = []
    for i in range(args.reps):
        r = chat(msgs, max_tokens=args.max_tokens, thinking=args.thinking, model=args.model, stream=True)
        results.append(summarize("speed", {"rep": i, "thinking": args.thinking, "target": args.target_tokens, "model": args.model}, r))
    return results


def parse_tool_args(raw):
    try:
        return json.loads(raw)
    except Exception:
        return None


def cmd_tools(args):
    import tempfile, shutil
    repo = tempfile.mkdtemp(prefix="llm-bench-repo-")
    calc = os.path.join(repo, "calc.py")
    test = os.path.join(repo, "test_calc.py")
    with open(calc, "w") as f:
        f.write("def add(a, b):\n    # BUG: should return the sum\n    return a - b\n")
    with open(test, "w") as f:
        f.write("import unittest\nfrom calc import add\n\nclass T(unittest.TestCase):\n    def test_add(self):\n        self.assertEqual(add(2, 3), 5)\n        self.assertEqual(add(-1, 4), 3)\n\nif __name__ == '__main__':\n    unittest.main()\n")

    def run_tests():
        p = subprocess.run([sys.executable, "-m", "unittest", "-q"], cwd=repo, text=True, capture_output=True)
        return p.returncode, (p.stdout + p.stderr)

    stats = {"calls": 0, "ids_valid": True, "args_valid": True, "read_seen": False, "edit_seen": False, "tests_seen": False, "tool_errors": [], "call_ids": [], "duplicate_ids": [], "duplicate_calls": 0}
    seen_ids = set()
    seen_calls = set()

    def execute(tc):
        fn = tc.get("function") or {}
        name = fn.get("name", "")
        raw = fn.get("arguments", "")
        stats["calls"] += 1
        cid = tc.get("id")
        if not cid:
            stats["ids_valid"] = False
        else:
            if cid in seen_ids:
                stats["duplicate_ids"].append(cid)
            seen_ids.add(cid)
            stats["call_ids"].append(cid)
        norm_call = (name, raw)
        if norm_call in seen_calls:
            stats["duplicate_calls"] += 1
        seen_calls.add(norm_call)
        a = parse_tool_args(raw)
        if a is None:
            stats["args_valid"] = False
            return False, "invalid JSON arguments"
        if name == "read_file":
            stats["read_seen"] = True
            p = os.path.join(repo, os.path.basename(a.get("path", "")))
            if not os.path.exists(p):
                return False, f"file not found: {a.get('path')}"
            return True, open(p).read()
        if name == "edit_file":
            stats["edit_seen"] = True
            p = os.path.join(repo, os.path.basename(a.get("path", "")))
            if not os.path.exists(p):
                return False, f"file not found: {a.get('path')}"
            s = open(p).read()
            old, new = a.get("old", ""), a.get("new", "")
            if not old or old not in s:
                return False, "old snippet not found"
            open(p, "w").write(s.replace(old, new, 1))
            return True, "edited"
        if name == "run_tests":
            stats["tests_seen"] = True
            rc, out = run_tests()
            return rc == 0, out
        return False, f"unknown tool {name}"

    msgs = [
        {"role": "system", "content": "あなたはローカルのテスト用リポジトリで日本語の開発課題を解くエージェントです。提供されたツールだけを使い、必ずファイルを読んでから修正し、テストを実行して成功を確認してから最終回答してください。ツールは複数回呼び出してください。"},
        {"role": "user", "content": f"リポジトリ {repo} の calc.py にある add 関数のバグを修正し、test_calc.py が通るようにしてください。手順: 1) read_file で calc.py を読む 2) edit_file で修正する 3) run_tests で確認する。最後に日本語で結果を報告してください。"},
    ]
    events = []
    t0 = time.perf_counter()
    final_content = ""
    for step in range(8):
        r = chat(msgs, max_tokens=args.max_tokens, thinking=args.thinking, model=args.model, stream=True)
        events.append(summarize(f"tool_step_{step}", {"thinking": args.thinking, "model": args.model}, r))
        if not r.get("ok"):
            break
        if not r.get("tool_calls"):
            final_content = r.get("content") or ""
            msgs.append({"role": "assistant", "content": final_content})
            break
        assistant = {"role": "assistant", "content": r.get("content") or "", "tool_calls": r["tool_calls"]}
        if r.get("reasoning"):
            assistant["reasoning_content"] = r["reasoning"]
        msgs.append(assistant)
        for tc in r["tool_calls"]:
            ok, out = execute(tc)
            if not ok:
                stats["tool_errors"].append(f"{tc.get('function',{}).get('name')}: {out[:200]}")
            events[-1]["tool_results"] = events[-1].get("tool_results", []) + [{"id": tc.get("id"), "ok": ok, "out": out[:500]}]
            msgs.append({"role": "tool", "tool_call_id": tc.get("id") or "", "content": out[:4000]})
    rc, out = run_tests()
    japanese_final = bool(final_content and re.search(r"[\u3040-\u30ff]", final_content))
    success = rc == 0 and japanese_final and stats["calls"] >= 2 and stats["ids_valid"] and stats["args_valid"] and stats["read_seen"] and stats["edit_seen"] and stats["tests_seen"]
    print(json.dumps({"kind": "tool_task_summary", "success": success, "tests_pass": rc == 0, "japanese_final": japanese_final, "final_content": final_content[:1000], "stats": stats, "elapsed_s": round(time.perf_counter()-t0, 2), "repo": repo}, ensure_ascii=False), flush=True)
    shutil.rmtree(repo, ignore_errors=True)
    return events


def main():
    ap = argparse.ArgumentParser(description="Synthetic OpenAI-compatible benchmark for the local llama.cpp server")
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("cycle", help="Realistic A-append -> B -> A-return cycles")
    c.set_defaults(func=cmd_cycle)
    c.add_argument("--target-tokens", type=int, default=32000)
    c.add_argument("--b-target-tokens", type=int, default=None)
    c.add_argument("--fixed-history", action="store_true")
    c.add_argument("--thinking", choices=["off", "medium"], default="medium")
    c.add_argument("--reps", type=int, default=3)
    c.add_argument("--seed", type=int, default=100)
    c.add_argument("--max-tokens", type=int, default=32)
    c.add_argument("--model", default=MODEL)
    c.add_argument("--with-reasoning", action="store_true")
    s = sub.add_parser("speed", help="Repeated fixed-prompt speed measurements")
    s.set_defaults(func=cmd_speed)
    s.add_argument("--target-tokens", type=int, default=32000)
    s.add_argument("--thinking", choices=["off", "medium"], default="off")
    s.add_argument("--reps", type=int, default=3)
    s.add_argument("--seed", type=int, default=7)
    s.add_argument("--max-tokens", type=int, default=128)
    s.add_argument("--model", default=MODEL)
    i = sub.add_parser("image", help="Vision input check (Gemma 4)")
    i.set_defaults(func=cmd_image)
    i.add_argument("--image", default=None)
    i.add_argument("--thinking", choices=["off", "medium"], default="off")
    i.add_argument("--model", default="gemma4-26b-a4b-it-qat-q4_0")
    t = sub.add_parser("tools", help="Japanese tool-calling task in a temporary repository")
    t.set_defaults(func=cmd_tools)
    t.add_argument("--thinking", choices=["off", "medium"], default="off")
    t.add_argument("--model", default=MODEL)
    t.add_argument("--max-tokens", type=int, default=2048)
    args = ap.parse_args()
    args.func(args)

if __name__ == "__main__":
    main()
