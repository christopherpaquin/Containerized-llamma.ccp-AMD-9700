#!/usr/bin/env python3
"""Small integration helpers around upstream benchmark tools and server APIs."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import platform
import re
import socket
import statistics
import subprocess
import time
import urllib.request
from datetime import datetime
from pathlib import Path
from typing import Any

REPO = Path(__file__).resolve().parent.parent
BASE = os.environ.get("BENCHMARK_URL", "http://localhost:8080").rstrip("/")


def command(args: list[str], timeout: int = 30) -> str:
    result = subprocess.run(
        args, text=True, capture_output=True, timeout=timeout, check=False
    )
    return (result.stdout + result.stderr).strip()


def env_file() -> dict[str, str]:
    values: dict[str, str] = {}
    for line in (REPO / ".env").read_text(encoding="utf-8").splitlines():
        if line and not line.lstrip().startswith("#") and "=" in line:
            key, value = line.split("=", 1)
            values[key.strip()] = value.strip()
    return values


def get_json(path: str) -> Any:
    with urllib.request.urlopen(BASE + path, timeout=10) as response:
        return json.load(response)


def post_json(path: str, body: dict[str, Any], timeout: int = 900) -> Any:
    request = urllib.request.Request(
        BASE + path,
        json.dumps(body).encode(),
        {"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(request, timeout=timeout) as response:
        return json.load(response)


def metric_snapshot() -> dict[str, float]:
    with urllib.request.urlopen(BASE + "/metrics", timeout=10) as response:
        text = response.read().decode()
    names = {
        "processed": "prompt_tokens_total",
        "cached": "prompt_tokens_cached_total",
        "drafted": "spec_decode_num_draft_tokens_total",
        "accepted": "spec_decode_num_accepted_tokens_total",
        "deferred": "requests_deferred",
    }
    result: dict[str, float] = {}
    for key, name in names.items():
        match = re.search(
            rf"^llamacpp:{re.escape(name)} ([0-9.]+)$", text, re.MULTILINE
        )
        result[key] = float(match.group(1)) if match else 0.0
    return result


def rocm_field(text: str, pattern: str) -> str | None:
    match = re.search(pattern, text)
    return match.group(1).strip() if match else None


def metadata(output: Path, run_id: str, bench_type: str, bench_command: str) -> None:
    config = env_file()
    props = get_json("/props")
    gpu = command(["rocm-smi", "--showproductname", "--showmeminfo", "vram"], 10)
    image = command(
        ["docker", "inspect", "llamacpp", "--format", "{{.Config.Image}}"], 10
    )
    model_path = props.get("model_path") or props.get("model_alias")
    model_file = Path(str(model_path)).name
    host_model = Path(config.get("MODELS_DIR", "")) / model_file
    now = datetime.now().astimezone()
    values = {
        "run_id": run_id,
        "timestamp": now.isoformat(),
        "timezone": now.strftime("%Z%z"),
        "hostname": socket.gethostname(),
        "inference_engine": "llamacpp",
        "inference_engine_version": props.get("build_info"),
        "container_image": image.split("@", 1)[0] if "@" in image else image,
        "container_digest": image.split("@", 1)[1] if "@" in image else None,
        "model_name": model_file,
        "model_path_or_repository": str(host_model),
        "quantization": props.get("model_ftype"),
        "model_file_size": host_model.stat().st_size if host_model.exists() else None,
        "gpu": rocm_field(gpu, r"Card Series:\s*(.+)"),
        "gpu_vram_bytes": int(
            rocm_field(gpu, r"VRAM Total Memory \(B\):\s*(\d+)") or 0
        ),
        "rocm_version": command(["hipcc", "--version"], 10).splitlines()[0]
        if command(["hipcc", "--version"], 10)
        else None,
        "driver_version": command(["modinfo", "-F", "version", "amdgpu"], 10) or None,
        "kernel": platform.release(),
        "context_size": int(
            config.get(
                "LLAMACPP_CTX_SIZE",
                props.get("default_generation_settings", {}).get("n_ctx", 0),
            )
        ),
        "parallel_slots": props.get("total_slots"),
        "batch_size": int(config.get("LLAMA_BATCH_SIZE", "2048")),
        "microbatch_size": int(config.get("LLAMA_UBATCH_SIZE", "1024")),
        "flash_attention": config.get("LLAMA_FLASH_ATTN", "auto"),
        "kv_cache_k_type": config.get("LLAMA_CACHE_TYPE_K", "q8_0"),
        "kv_cache_v_type": config.get("LLAMA_CACHE_TYPE_V", "q8_0"),
        "speculative_decoding": config.get("LLAMA_SPEC_TYPE", "none") != "none",
        "speculative_method": config.get("LLAMA_SPEC_TYPE", "none"),
        "speculative_draft_depth": int(config.get("LLAMA_SPEC_DRAFT_N_MAX", "0")),
        "temperature": float(config.get("LLAMA_TEMPERATURE", "0.6")),
        "top_k": int(config.get("LLAMA_TOP_K", "20")),
        "top_p": float(config.get("LLAMA_TOP_P", "0.95")),
        "min_p": float(config.get("LLAMA_MIN_P", "0.05")),
        "repeat_penalty": float(config.get("LLAMA_REPEAT_PENALTY", "1.0")),
        "benchmark_tool": bench_type,
        "benchmark_tool_version": props.get("build_info"),
        "benchmark_command": bench_command,
        "benchmark_type": bench_type,
        "git_commit": command(["git", "rev-parse", "HEAD"]),
        "git_branch": command(["git", "branch", "--show-current"]),
        "git_dirty": bool(command(["git", "status", "--porcelain"])),
    }
    output.write_text(json.dumps(values, indent=2) + "\n", encoding="utf-8")


def make_prefix(target: int, namespace: str) -> str:
    # Size-specific vocabulary prevents one nominally-cold case from reusing
    # another size's prefix while remaining deterministic across reruns.
    identity = hashlib.sha256(f"{namespace}:{target}".encode()).hexdigest()[:12]
    unit = f"cache validation size {target} unique-{identity} content "
    low, high = 1, max(2, target)
    while low < high:
        mid = (low + high + 1) // 2
        count = len(post_json("/tokenize", {"content": unit * mid}).get("tokens", []))
        if count <= target:
            low = mid
        else:
            high = mid - 1
    return unit * low


def chat(messages: list[dict[str, str]]) -> tuple[str, dict[str, Any]]:
    body = {
        "model": "local",
        "stream": False,
        "max_tokens": 16,
        "seed": 42,
        "temperature": 0,
        "cache_prompt": True,
        "chat_template_kwargs": {"enable_thinking": False},
        "messages": messages,
    }
    before = metric_snapshot()
    started = time.monotonic()
    response = post_json("/v1/chat/completions", body)
    elapsed = time.monotonic() - started
    after = metric_snapshot()
    delta = {key: after[key] - before[key] for key in before}
    usage = response.get("usage", {})
    timings = response.get("timings", {})
    delta.update(
        {
            "prompt_tokens": usage.get("prompt_tokens", timings.get("prompt_n")),
            "output_tokens": usage.get("completion_tokens", timings.get("predicted_n")),
            "prompt_tokens_per_second": timings.get("prompt_per_second"),
            "output_tokens_per_second": timings.get("predicted_per_second"),
            "prompt_ms": timings.get("prompt_ms"),
            "end_to_end_latency_ms": elapsed * 1000,
        }
    )
    message = response.get("choices", [{}])[0].get("message", {}).get("content") or "OK"
    return message, delta


def stream_chat(messages: list[dict[str, str]]) -> tuple[str, dict[str, Any]]:
    body = {
        "model": "local",
        "stream": True,
        "return_progress": True,
        "max_tokens": 16,
        "seed": 42,
        "temperature": 0,
        "cache_prompt": True,
        "chat_template_kwargs": {"enable_thinking": False},
        "messages": messages,
    }
    request = urllib.request.Request(
        BASE + "/v1/chat/completions",
        json.dumps(body).encode(),
        {"Content-Type": "application/json"},
    )
    before = metric_snapshot()
    started = time.monotonic()
    first_token = None
    content: list[str] = []
    progress: dict[str, Any] | None = None
    timings: dict[str, Any] = {}
    with urllib.request.urlopen(request, timeout=900) as response:
        for raw in response:
            line = raw.decode().strip()
            if not line.startswith("data: ") or line == "data: [DONE]":
                continue
            event = json.loads(line[6:])
            if isinstance(event.get("prompt_progress"), dict):
                progress = event["prompt_progress"]
            choices = event.get("choices") or [{}]
            delta = choices[0].get("delta", {})
            token = delta.get("content")
            if token:
                if first_token is None:
                    first_token = time.monotonic()
                content.append(token)
            if isinstance(event.get("timings"), dict):
                timings = event["timings"]
    after = metric_snapshot()
    elapsed = time.monotonic() - started
    result = {key: after[key] - before[key] for key in before}
    result.update(
        {
            "ttft_ms": (first_token - started) * 1000 if first_token else None,
            "end_to_end_latency_ms": elapsed * 1000,
            "prompt_progress": progress,
            "prompt_tokens_per_second": timings.get("prompt_per_second"),
            "output_tokens_per_second": timings.get("predicted_per_second"),
        }
    )
    return "".join(content) or "OK", result


def classify(record: dict[str, Any]) -> str:
    cached = float(record.get("cached") or 0)
    processed = float(record.get("processed") or 0)
    if cached == 0:
        return "COLD" if processed else "UNKNOWN"
    ratio = cached / max(1, cached + processed)
    return "FULL CACHE HIT" if ratio >= 0.95 else "PARTIAL CACHE HIT"


def cache_probe(output: Path, sizes: list[int]) -> None:
    slots = get_json("/slots")
    n_ctx_slot = min(int(slot.get("n_ctx", 0)) for slot in slots)
    requested_sizes = sizes
    sizes = [size for size in sizes if size + 512 < n_ctx_slot]
    skipped_sizes = sorted(set(requested_sizes) - set(sizes))
    results: list[dict[str, Any]] = []
    namespace = output.parent.name
    for target in sizes:
        prefix = make_prefix(target, namespace)
        first = [
            {"role": "system", "content": "Stable cache validation system prompt."},
            {"role": "user", "content": prefix + "\nQuestion A: reply OK."},
        ]
        answer, cold = chat(first)
        cold.update(
            {
                "target_tokens": target,
                "scenario": "cold",
                "classification": classify(cold),
            }
        )
        _, warm = chat(
            first
            + [
                {"role": "assistant", "content": answer},
                {"role": "user", "content": "Question B: reply OK."},
            ]
        )
        warm.update(
            {
                "target_tokens": target,
                "scenario": "exact-prefix-append",
                "classification": classify(warm),
            }
        )
        _, miss = chat(
            [
                {
                    "role": "system",
                    "content": "CHANGED early cache validation system prompt.",
                },
                {"role": "user", "content": prefix + "\nQuestion A: reply OK."},
            ]
        )
        miss.update(
            {
                "target_tokens": target,
                "scenario": "intentional-early-miss",
                "classification": "CACHE MISS"
                if not miss.get("cached")
                else classify(miss),
            }
        )
        for row in (cold, warm, miss):
            total = float(row.get("cached") or 0) + float(row.get("processed") or 0)
            row["cache_reuse_percentage"] = (
                100 * float(row.get("cached") or 0) / total if total else None
            )
            results.append(row)

    messages = [{"role": "system", "content": "Stable ten-turn cache validation."}]
    for turn in range(1, 11):
        messages.append(
            {"role": "user", "content": f"Deterministic turn {turn}; reply OK."}
        )
        answer, row = chat(messages)
        row.update(
            {"scenario": "multi-turn", "turn": turn, "classification": classify(row)}
        )
        total = float(row.get("cached") or 0) + float(row.get("processed") or 0)
        row["cache_reuse_percentage"] = (
            100 * float(row.get("cached") or 0) / total if total else None
        )
        results.append(row)
        messages.append({"role": "assistant", "content": answer})
    validations = []
    for target in sizes:
        cold = next(
            row
            for row in results
            if row.get("target_tokens") == target and row["scenario"] == "cold"
        )
        warm = next(
            row
            for row in results
            if row.get("target_tokens") == target
            and row["scenario"] == "exact-prefix-append"
        )
        ratio = float(warm.get("processed") or 0) / max(
            1, float(cold.get("processed") or 0)
        )
        validations.append(
            {
                "target_tokens": target,
                "warm_to_cold_processed_ratio": ratio,
                "pass": ratio < 0.25,
            }
        )
    multi = [
        row
        for row in results
        if row["scenario"] == "multi-turn" and row.get("turn", 0) > 1
    ]
    multi_pass = all(
        float(row.get("processed") or 0) < float(row.get("prompt_tokens") or 0) * 0.5
        for row in multi
    )
    ttft_prefix = make_prefix(3072, namespace + ":ttft") + " dedicated-ttft-probe"
    ttft_messages = [
        {"role": "system", "content": "TTFT cache validation."},
        {"role": "user", "content": ttft_prefix},
    ]
    ttft_answer, ttft_cold = stream_chat(ttft_messages)
    _, ttft_warm = stream_chat(
        ttft_messages
        + [
            {"role": "assistant", "content": ttft_answer},
            {"role": "user", "content": "Append-only follow-up."},
        ]
    )
    output.write_text(
        json.dumps(
            {
                "parallel_slots": len(slots),
                "n_ctx_slot": n_ctx_slot,
                "skipped_sizes": skipped_sizes,
                "results": results,
                "ttft": {"cold": ttft_cold, "warm": ttft_warm},
                "regression": {
                    "exact_prefix": validations,
                    "multi_turn_pass": multi_pass,
                    "pass": all(item["pass"] for item in validations) and multi_pass,
                    "criterion": "warm append processes <25% of corresponding cold tokens; turns 2-10 process <50% of total prompt",
                },
            },
            indent=2,
        )
        + "\n",
        encoding="utf-8",
    )


def normalize(run_dir: Path) -> None:
    metadata_data = json.loads((run_dir / "metadata.json").read_text())
    measurements: dict[str, Any] = {}
    artifacts: dict[str, str] = {}
    raw = run_dir / "llama-bench.raw.json"
    if raw.exists():
        data = json.loads(raw.read_text())
        rows = data if isinstance(data, list) else data.get("results", [])
        measurements["raw"] = rows
        artifacts["llama_bench"] = raw.name
    speed = run_dir / "speed-bench.raw.json"
    if speed.exists():
        data = json.loads(speed.read_text())
        measurements["server"] = data.get("summary", data)
        artifacts["speed_bench"] = speed.name
    cache = run_dir / "cache.json"
    if cache.exists():
        cache_data = json.loads(cache.read_text())
        rows = cache_data.get("results", [])
        measurements["cache"] = rows
        measurements["cache_ttft"] = cache_data.get("ttft")
        measurements["cache_regression"] = cache_data.get("regression")
        artifacts["cache"] = cache.name
    opencode = run_dir / "opencode.json"
    if opencode.exists():
        measurements["opencode"] = json.loads(opencode.read_text())
        artifacts["opencode"] = opencode.name
    telemetry = run_dir / "gpu-telemetry.jsonl"
    if telemetry.exists():
        samples = [
            json.loads(line) for line in telemetry.read_text().splitlines() if line
        ]
        cards = [sample.get("card0", {}) for sample in samples]

        def values(name: str) -> list[float]:
            result = []
            for card in cards:
                try:
                    result.append(
                        float(re.sub(r"[^0-9.-]", "", str(card.get(name, ""))))
                    )
                except ValueError:
                    pass
            return result

        vram = values("VRAM Total Used Memory (B)")
        measurements["gpu"] = {
            "samples": len(cards),
            "peak_vram_gib": max(vram) / 1024**3 if vram else None,
            "average_gpu_utilization_percent": statistics.mean(values("GPU use (%)"))
            if values("GPU use (%)")
            else None,
            "average_memory_activity_percent": statistics.mean(
                values("GPU Memory Read/Write Activity (%)")
            )
            if values("GPU Memory Read/Write Activity (%)")
            else None,
            "average_power_watts": statistics.mean(
                values("Average Graphics Package Power (W)")
            )
            if values("Average Graphics Package Power (W)")
            else None,
            "peak_junction_temperature_c": max(
                values("Temperature (Sensor junction) (C)")
            )
            if values("Temperature (Sensor junction) (C)")
            else None,
        }
        artifacts["gpu_telemetry"] = telemetry.name
    normalized = {
        "schema_version": "1.0",
        "metadata": metadata_data,
        "engine": {
            "name": "llamacpp",
            "settings": {
                k: metadata_data.get(k)
                for k in (
                    "context_size",
                    "parallel_slots",
                    "batch_size",
                    "microbatch_size",
                    "flash_attention",
                    "kv_cache_k_type",
                    "kv_cache_v_type",
                    "speculative_method",
                    "speculative_draft_depth",
                )
            },
        },
        "measurements": measurements,
        "artifacts": artifacts,
    }
    (run_dir / "normalized.json").write_text(json.dumps(normalized, indent=2) + "\n")


def scalar_summary(data: dict[str, Any]) -> dict[str, float | None]:
    result = {
        "prompt_tps": None,
        "output_tps": None,
        "ttft_ms": None,
        "latency_ms": None,
        "cache_reuse_percentage": None,
        "mtp_acceptance_rate": None,
        "peak_vram_gib": None,
    }
    gpu = data.get("measurements", {}).get("gpu", {})
    result["peak_vram_gib"] = (
        gpu.get("peak_vram_gib") if isinstance(gpu, dict) else None
    )
    server = data.get("measurements", {}).get("server", {})
    if isinstance(server, list):
        overall = next((row for row in server if row.get("category") == "overall"), {})
    elif isinstance(server, dict):
        overall = server.get("overall", server.get("Overall", server))
    else:
        overall = {}
    result["prompt_tps"] = overall.get("avg_prompt_t_s", overall.get("avg_prompt_t/s"))
    result["output_tps"] = overall.get("avg_pred_t_s", overall.get("avg_pred_t/s"))
    if overall.get("avg_latency") is not None:
        result["latency_ms"] = float(overall["avg_latency"]) * 1000
    accept = overall.get("accept_rate")
    result["mtp_acceptance_rate"] = (
        float(accept) * 100
        if isinstance(accept, (int, float)) and accept <= 1
        else accept
    )
    raw = data.get("measurements", {}).get("raw", [])
    if isinstance(raw, list):
        prompt_rates = [
            float(row["avg_ts"])
            for row in raw
            if row.get("n_prompt") and row.get("avg_ts") is not None
        ]
        output_rates = [
            float(row["avg_ts"])
            for row in raw
            if row.get("n_gen") and row.get("avg_ts") is not None
        ]
        if prompt_rates and result["prompt_tps"] is None:
            result["prompt_tps"] = max(prompt_rates)
        if output_rates and result["output_tps"] is None:
            result["output_tps"] = max(output_rates)
    cache = data.get("measurements", {}).get("cache", [])
    warm = [
        r.get("cache_reuse_percentage")
        for r in cache
        if r.get("scenario") == "exact-prefix-append"
        and r.get("cache_reuse_percentage") is not None
    ]
    if warm:
        result["cache_reuse_percentage"] = statistics.mean(warm)
    ttft = data.get("measurements", {}).get("cache_ttft", {})
    if isinstance(ttft, dict):
        warm_ttft = ttft.get("warm", {})
        if warm_ttft.get("ttft_ms") is not None:
            result["ttft_ms"] = warm_ttft["ttft_ms"]
        if warm_ttft.get("end_to_end_latency_ms") is not None:
            result["latency_ms"] = warm_ttft["end_to_end_latency_ms"]
    opencode = data.get("measurements", {}).get("opencode", {})
    steps = opencode.get("steps", []) if isinstance(opencode, dict) else []
    warm_steps = [
        float(row["cache_reuse_percentage"])
        for row in steps[1:]
        if row.get("cache_reuse_percentage") is not None
    ]
    if warm_steps and result["cache_reuse_percentage"] is None:
        result["cache_reuse_percentage"] = statistics.mean(warm_steps)
    return result


def report(run_dir: Path, output: Path) -> None:
    data = json.loads((run_dir / "normalized.json").read_text())
    meta = data["metadata"]
    values = scalar_summary(data)
    lines = [
        f"# Performance report: {meta['run_id']}",
        "",
        f"- Model: `{meta['model_name']}` ({meta.get('quantization')})",
        f"- Engine: llama.cpp `{meta.get('inference_engine_version')}`",
        f"- Configuration: ctx {meta.get('context_size')}, parallel {meta.get('parallel_slots')}, batch/ubatch {meta.get('batch_size')}/{meta.get('microbatch_size')}, FA {meta.get('flash_attention')}, KV {meta.get('kv_cache_k_type')}/{meta.get('kv_cache_v_type')}, spec {meta.get('speculative_method')} depth {meta.get('speculative_draft_depth')}",
        "",
        "## Summary",
        "",
    ]
    for label, key, unit in (
        ("Prompt throughput", "prompt_tps", " tok/s"),
        ("Output throughput", "output_tps", " tok/s"),
        ("TTFT", "ttft_ms", " ms"),
        ("End-to-end latency", "latency_ms", " ms"),
        ("Cache reuse", "cache_reuse_percentage", "%"),
        ("MTP acceptance", "mtp_acceptance_rate", "%"),
        ("Peak VRAM", "peak_vram_gib", " GiB"),
    ):
        value = values[key]
        lines.append(
            f"- {label}: {value:.2f}{unit}"
            if isinstance(value, (int, float))
            else f"- {label}: not measured"
        )
    lines += [
        "",
        "Raw and normalized artifacts are in:",
        "",
        f"`performance/results/{run_dir.name}/`",
        "",
    ]
    output.write_text("\n".join(lines), encoding="utf-8")


def history() -> None:
    for path in sorted((REPO / "performance/results").glob("*/normalized.json")):
        data = json.loads(path.read_text())
        meta = data["metadata"]
        values = scalar_summary(data)
        print(
            f"{path.parent.name}\t{meta.get('model_name')}\t{meta.get('benchmark_type')}\t{json.dumps(values, separators=(',', ':'))}"
        )


def compare(left: Path, right: Path, output: Path | None) -> None:
    a = json.loads((left / "normalized.json").read_text())
    b = json.loads((right / "normalized.json").read_text())
    av, bv = scalar_summary(a), scalar_summary(b)
    rows = []
    for key in av:
        old, new = av[key], bv[key]
        if not isinstance(old, (int, float)) or not isinstance(new, (int, float)):
            continue
        absolute = new - old
        relative = 100 * absolute / old if old else None
        verdict = (
            "noise"
            if relative is not None and abs(relative) < 3
            else ("changed" if relative is not None else "n/a")
        )
        rows.append(
            {
                "metric": key,
                "old": old,
                "new": new,
                "absolute": absolute,
                "relative_percent": relative,
                "verdict": verdict,
            }
        )
    text = (
        json.dumps(
            {"left": left.name, "right": right.name, "differences": rows}, indent=2
        )
        + "\n"
    )
    if output:
        output.write_text(text)
    print(text, end="")


def main() -> int:
    parser = argparse.ArgumentParser()
    sub = parser.add_subparsers(dest="command", required=True)
    p = sub.add_parser("metadata")
    p.add_argument("output", type=Path)
    p.add_argument("run_id")
    p.add_argument("bench_type")
    p.add_argument("bench_command")
    p = sub.add_parser("cache")
    p.add_argument("output", type=Path)
    p.add_argument("sizes")
    p = sub.add_parser("normalize")
    p.add_argument("run_dir", type=Path)
    p = sub.add_parser("report")
    p.add_argument("run_dir", type=Path)
    p.add_argument("output", type=Path)
    sub.add_parser("history")
    p = sub.add_parser("compare")
    p.add_argument("left", type=Path)
    p.add_argument("right", type=Path)
    p.add_argument("--output", type=Path)
    args = parser.parse_args()
    if args.command == "metadata":
        metadata(args.output, args.run_id, args.bench_type, args.bench_command)
    elif args.command == "cache":
        cache_probe(args.output, [int(x) for x in args.sizes.split(",")])
    elif args.command == "normalize":
        normalize(args.run_dir)
    elif args.command == "report":
        report(args.run_dir, args.output)
    elif args.command == "history":
        history()
    elif args.command == "compare":
        compare(args.left, args.right, args.output)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
