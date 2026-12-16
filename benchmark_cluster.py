import argparse
import json
import os
import sys
import time
import urllib.error
import urllib.request

BASE_URL = "http://127.0.0.1:8080"
API_URL = f"{BASE_URL}/v1"
MODEL_ALIAS = "local-cluster"
API_KEY = os.environ.get("LLAMA_API_KEY", "local-dev")
AUTH = {"Authorization": f"Bearer {API_KEY}"}

BENCH_PROMPT = (
    "Write a concise C# class implementing a thread-safe token bucket rate limiter "
    "with async WaitAsync support and brief XML doc comments."
)


def http_get_json(url: str, timeout: float = 3.0) -> tuple[int, dict]:
    req = urllib.request.Request(url, method="GET", headers=AUTH)
    try:
        with urllib.request.urlopen(req, timeout=timeout) as resp:
            body = resp.read().decode("utf-8", errors="replace")
            return resp.status, json.loads(body) if body else {}
    except urllib.error.HTTPError as e:
        body = e.read().decode("utf-8", errors="replace")
        try:
            return e.code, json.loads(body)
        except Exception:
            return e.code, {"error": body}
    except Exception as e:
        return 0, {"error": str(e)}


def get_loaded_model_name() -> str:
    status, props = http_get_json(f"{BASE_URL}/props")
    if status == 200 and "model_path" in props:
        return os.path.basename(props["model_path"])
    status, models = http_get_json(f"{API_URL}/models")
    if status == 200 and models.get("data"):
        return models["data"][0].get("id", "unknown")
    return "unavailable"


def run_streaming_benchmark(max_tokens: int = 200, unique_salt: str = "") -> dict:
    prompt = f"{unique_salt}\n{BENCH_PROMPT}".strip()
    payload = {
        "model": MODEL_ALIAS,
        "messages": [
            {"role": "system", "content": "You are a concise senior C# engineer."},
            {"role": "user", "content": prompt},
        ],
        "max_tokens": max_tokens,
        "temperature": 0.2,
        "stream": True,
        "stream_options": {"include_usage": True},
    }

    req = urllib.request.Request(
        f"{API_URL}/chat/completions",
        data=json.dumps(payload).encode("utf-8"),
        headers={"Content-Type": "application/json", **AUTH},
        method="POST",
    )

    t_start = time.perf_counter()
    t_first_token = None
    chunk_count = 0
    usage = {}
    timings = {}

    with urllib.request.urlopen(req, timeout=600) as resp:
        for raw_line in resp:
            line = raw_line.decode("utf-8", errors="replace").strip()
            if not line.startswith("data: "):
                continue
            data_str = line[6:]
            if data_str == "[DONE]":
                break

            chunk = json.loads(data_str)
            if chunk.get("usage"):
                usage = chunk["usage"]
            if chunk.get("timings"):
                timings = chunk["timings"]

            choices = chunk.get("choices") or []
            if choices:
                delta = choices[0].get("delta") or {}
                if delta.get("content"):
                    if t_first_token is None:
                        t_first_token = time.perf_counter()
                    chunk_count += 1

    t_end = time.perf_counter()
    ttft_ms = ((t_first_token or t_end) - t_start) * 1000.0
    gen_sec = max(t_end - (t_first_token or t_start), 1e-6)
    comp_tokens = usage.get("completion_tokens", chunk_count)

    return {
        "ttft_ms": ttft_ms,
        "total_sec": t_end - t_start,
        "prompt_tokens": usage.get("prompt_tokens", 0),
        "completion_tokens": comp_tokens,
        "client_gen_tps": comp_tokens / gen_sec,
        "server_prompt_tps": timings.get("prompt_per_second", 0.0),
        "server_gen_tps": timings.get("predicted_per_second", 0.0),
        "cached_tokens": timings.get("cache_n", 0),
    }


def mode_bench(runs: int, max_tokens: int) -> None:
    health_code, health = http_get_json(f"{BASE_URL}/health")
    if health_code != 200:
        print(f"[ERROR] Server not ready ({BASE_URL}/health -> HTTP {health_code}: {health})")
        sys.exit(1)

    loaded_gguf = get_loaded_model_name()
    print(f"\n=== Endpoint: {API_URL} | Alias: {MODEL_ALIAS} | Active GGUF: {loaded_gguf} ===")
    print(f"{'Run':<5} {'TTFT (ms)':<12} {'Tokens':<9} {'Client tok/s':<15} {'Server Gen tok/s':<18} {'Prompt tok/s':<14} {'Cached'}")
    print("-" * 85)

    results = []
    for i in range(1, runs + 1):
        # Unique salt avoids KV prefix reuse so prompt eval speed is measured honestly
        salt = f"[Run {i} - {time.time_ns()}]"
        res = run_streaming_benchmark(max_tokens=max_tokens, unique_salt=salt)
        results.append(res)
        print(
            f"{i:<5} "
            f"{res['ttft_ms']:<12.1f} "
            f"{res['completion_tokens']:<9} "
            f"{res['client_gen_tps']:<15.2f} "
            f"{res['server_gen_tps']:<18.2f} "
            f"{res['server_prompt_tps']:<14.2f} "
            f"{res['cached_tokens']}"
        )

    avg_ttft = sum(r["ttft_ms"] for r in results) / len(results)
    avg_client = sum(r["client_gen_tps"] for r in results) / len(results)
    avg_server = sum(r["server_gen_tps"] for r in results) / len(results)
    print("-" * 85)
    print(f"AVG   {avg_ttft:<12.1f} {'-':<9} {avg_client:<15.2f} {avg_server:<18.2f}\n")


def mode_failover(max_tokens: int, timeout_sec: float) -> None:
    print(f"\n=== Failover & Recovery Monitor ({API_URL}) ===")
    health_code, _ = http_get_json(f"{BASE_URL}/health")
    if health_code != 200:
        print(f"[ERROR] Server must be healthy (HTTP 200) before starting failover test (got {health_code}).")
        sys.exit(1)

    initial_model = get_loaded_model_name()
    print(f"[1/4] Baseline active model: {initial_model}")
    base_res = run_streaming_benchmark(max_tokens=max_tokens, unique_salt=f"[Baseline {time.time_ns()}]")
    print(f"      Baseline speed: {base_res['server_gen_tps']:.2f} tok/s (TTFT: {base_res['ttft_ms']:.0f} ms)")

    print("\n[2/4] NOW disconnect Wi-Fi or power off a worker laptop (e.g., ThinkPad T590).")
    print(f"      Watching /health for watchdog failover (~45s hysteresis + model reload, timeout {timeout_sec:.0f}s)...")

    watch_start = time.perf_counter()
    outage_start = None

    while True:
        if time.perf_counter() - watch_start > timeout_sec:
            print("\n[ERROR] No failover observed before timeout. Check watchdog.log.")
            sys.exit(2)

        code, body = http_get_json(f"{BASE_URL}/health", timeout=1.5)
        ts = time.strftime("%H:%M:%S")

        if code != 200:
            if outage_start is None:
                outage_start = time.perf_counter()
                print(f"\n[{ts}] Transition detected -> HTTP {code} ({body.get('status', 'restarting')})")
        elif outage_start is not None:
            downtime = time.perf_counter() - outage_start
            current_model = get_loaded_model_name()
            print(f"[{ts}] [3/4] Recovered! HTTP 200 OK after {downtime:.1f}s reload window.")
            print(f"      Active model: {initial_model} -> {current_model}")
            break
        else:
            print(f"[{ts}] Healthy ({initial_model}) - waiting for worker drop...", end="\r")

        time.sleep(0.5)

    print("\n[4/4] Running post-failover benchmark on surviving nodes...")
    post_res = run_streaming_benchmark(max_tokens=max_tokens, unique_salt=f"[PostFailover {time.time_ns()}]")
    print(f"      Post-failover speed: {post_res['server_gen_tps']:.2f} tok/s (TTFT: {post_res['ttft_ms']:.0f} ms)")
    print("      Failover verification complete.\n")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description="Benchmark and test failover on local llama-server cluster.")
    parser.add_argument("--mode", choices=["bench", "failover"], default="bench", help="Test mode to run")
    parser.add_argument("--runs", type=int, default=3, help="Number of benchmark iterations (bench mode)")
    parser.add_argument("--tokens", type=int, default=160, help="Max completion tokens per run")
    parser.add_argument("--timeout", type=float, default=600, help="Seconds to wait for a failover (failover mode)")
    args = parser.parse_args()

    try:
        if args.mode == "bench":
            mode_bench(runs=args.runs, max_tokens=args.tokens)
        else:
            mode_failover(max_tokens=args.tokens, timeout_sec=args.timeout)
    except KeyboardInterrupt:
        print("\nInterrupted.")
        sys.exit(130)
