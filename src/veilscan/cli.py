"""Typer CLI."""

from __future__ import annotations

import json
from pathlib import Path
from typing import Optional

import typer
from rich.console import Console
from rich.table import Table

from veilscan import __version__
from veilscan.api import analyze_path, list_detectors
from veilscan.config import VeilConfig
from veilscan.image_io import load_rgb, save_rgb
from veilscan.viz import save_location_chart, save_location_overlay, save_overlay

app = typer.Typer(
    no_args_is_help=True,
    add_completion=False,
    help="VeilScan: invisible watermark presence, keyless decode, and forensic hunt.",
)
console = Console(highlight=False)


def _print_json(data: object) -> None:
    """--json is for pipes. Do not wrap numbers in terminal highlight codes."""
    console.print_json(data=data, highlight=False)


def _require_embed_family(family: str) -> str:
    """Reject unknown robustness/embed families with exit 2 (no KeyError traceback)."""
    from veilscan.generators import FAMILIES

    key = (family or "").strip().lower()
    if key not in FAMILIES:
        console.print(
            f"ERROR: unknown --family {family!r}. known: {', '.join(sorted(FAMILIES))}"
        )
        raise typer.Exit(code=2)
    return key


def _require_positive_n(n: int) -> int:
    """Reject n < 1 so selftest/loao/robustness/calibrate do not emit NaN AUC."""
    if int(n) < 1:
        raise typer.BadParameter("must be >= 1", param_hint="--n")
    return int(n)


def _require_positive_size(size: int) -> int:
    """Reject size < 1 so cover synthesis does not hit OpenCV/numpy hard errors."""
    if int(size) < 1:
        raise typer.BadParameter("must be >= 1", param_hint="--size")
    return int(size)


def _require_positive_rounds(rounds: int) -> int:
    """Reject rounds < 1 so wmd-scan does not silently coerce via max(1, rounds)."""
    if int(rounds) < 1:
        raise typer.BadParameter("must be >= 1", param_hint="--rounds")
    return int(rounds)


def _require_positive_steps(steps: int) -> int:
    """Reject steps < 1 so wmd-scan does not silently coerce via max(1, steps)."""
    if int(steps) < 1:
        raise typer.BadParameter("must be >= 1", param_hint="--steps")
    return int(steps)


def _cfg(config: Optional[Path], tier: Optional[str], threshold: Optional[float]) -> VeilConfig:
    cfg = VeilConfig.load(config)
    if tier:
        cfg.tier = tier
    if threshold is not None:
        cfg.threshold = threshold
    return cfg


@app.callback()
def _root() -> None:
    """VeilScan CLI."""


@app.command()
def version() -> None:
    """Print version."""
    console.print(__version__, highlight=False)


@app.command()
def doctor() -> None:
    """Check local stack: OP file, checkpoint hashes, torch/cuda. No network."""
    from veilscan.doctor import run_doctor

    report = run_doctor()
    _print_json(report)
    if not report.get("ok"):
        raise typer.Exit(code=2)


@app.command("list-detectors")
def list_detectors_cmd() -> None:
    """Show registered detectors."""
    table = Table(title="VeilScan detectors")
    table.add_column("name")
    table.add_column("tier")
    for d in list_detectors():
        table.add_row(d["name"], d["tier"])
    console.print(table)


@app.command()
def scan(
    path: Path = typer.Argument(..., exists=True, readable=True),
    json_out: bool = typer.Option(False, "--json", help="Machine-readable report"),
    heatmap: Optional[Path] = typer.Option(None, help="Write overlay PNG here"),
    config: Optional[Path] = typer.Option(None, "--config", "-c"),
    tier: Optional[str] = typer.Option(None, help="fast|frequency|all"),
    threshold: Optional[float] = typer.Option(None),
    detectors: Optional[str] = typer.Option(None, help="Comma-separated detector names"),
    reference_dir: Optional[Path] = typer.Option(None, help="Clean reference images for WMD"),
    policy: str = typer.Option("generator", help="generator|camera|both"),
    loc_map: Optional[Path] = typer.Option(None, "--map", help="Write location-map overlay PNG"),
    loc_chart: Optional[Path] = typer.Option(None, "--map-chart", help="Write location-map chart PNG"),
) -> None:
    """Analyze one image (or refuse directories; use batch)."""
    if path.is_dir():
        raise typer.BadParameter("path is a directory; use `veilscan batch`")
    cfg = _cfg(config, tier, threshold)
    names = [x.strip() for x in detectors.split(",")] if detectors else None
    try:
        result = analyze_path(path, config=cfg, detectors=names, reference_dir=reference_dir, policy=policy)
    except ValueError as exc:
        if "hunt target" in str(exc):
            raise typer.BadParameter(str(exc)) from None
        raise
    if heatmap or loc_map or loc_chart:
        rgb = load_rgb(path)
        if heatmap:
            save_overlay(heatmap, rgb, result.heatmap)
        if loc_map and result.location_map is not None:
            save_location_overlay(loc_map, rgb, result.location_map)
        if loc_chart and result.location_map is not None:
            save_location_chart(loc_chart, result.location_map)
    if json_out:
        _print_json(result.to_json())
        return
    _print_result(path, result, peak_ok=set(cfg.peak_ok))


@app.command()
def batch(
    path: Path = typer.Argument(..., exists=True, readable=True),
    json_out: bool = typer.Option(False, "--json"),
    config: Optional[Path] = typer.Option(None, "--config", "-c"),
    tier: Optional[str] = typer.Option(None),
    policy: str = typer.Option("generator", help="generator|camera|both"),
) -> None:
    """Scan every image under a folder."""
    from veilscan.image_io import iter_images

    cfg = _cfg(config, tier, None)
    rows = []
    for p in iter_images(path):
        r = analyze_path(p, config=cfg, policy=policy)
        js = r.to_json()
        rows.append({"path": str(p), **{k: js[k] for k in ("present", "score", "confidence", "uncertainty", "policy")}})
        if not json_out:
            flag = "WM" if r.present else "clean"
            console.print(f"{flag:5} {r.score:.3f}  {p}")
    if json_out:
        _print_json(rows)


@app.command()
def decode(
    path: Path = typer.Argument(..., exists=True, readable=True),
    json_out: bool = typer.Option(False, "--json", help="Machine-readable report"),
    out: Optional[Path] = typer.Option(None, "--out", help="HUD + dossier PNG path"),
    no_report: bool = typer.Option(False, "--no-report", help="Skip the PNG artifact"),
    passphrase: Optional[str] = typer.Option(None, "--passphrase", help="Open a VeilScan hide envelope"),
    loc_map: Optional[Path] = typer.Option(None, "--map", help="Write location-map overlay PNG"),
    loc_chart: Optional[Path] = typer.Option(None, "--map-chart", help="Write location-map chart PNG"),
) -> None:
    """Recover keyless plaintext and write a HUD + dossier PNG by default."""
    from veilscan.decode import decode_path as do_decode
    from veilscan.decode.container import load_raw_rgb
    from veilscan.decode.report import default_report_path, render_decode_report

    # scan/hunt already refuse directories; decode used to path.read_bytes() on a
    # folder and raise IsADirectoryError (exit 1 + traceback). Distinct from
    # scan/hunt path checks and from prior CLI family/n/size validators.
    if path.is_dir():
        raise typer.BadParameter("path is a directory; pass a single image file")
    result = do_decode(path, passphrase=passphrase)
    if json_out:
        _print_json(result.to_json())
    elif result.found:
        console.print(f"{path}")
        console.print(f"  FOUND  family={result.family}  layout={result.layout}  conf={result.confidence:.3f}")
        console.print(result.text or "")
        for hs in result.hotspots[:8]:
            console.print(f"  hotspot x={hs.x} y={hs.y} {hs.w}x{hs.h} corr={hs.corr:.3f}")
        for note in result.notes:
            console.print(f"  note: {note}")
    else:
        console.print(f"{path}")
        console.print("  NO KEYLESS PLAINTEXT")
        for hs in result.hotspots[:8]:
            console.print(f"  hotspot x={hs.x} y={hs.y} {hs.w}x{hs.h} corr={hs.corr:.3f}")
        for note in result.notes:
            console.print(f"  note: {note}")
    if loc_map or loc_chart:
        rgb_map, _, _ = load_raw_rgb(path.read_bytes())
        if rgb_map is not None and result.location_map is not None:
            if loc_map:
                save_location_overlay(loc_map, rgb_map, result.location_map)
            if loc_chart:
                save_location_chart(loc_chart, result.location_map)
    if not no_report:
        rgb, _, _ = load_raw_rgb(path.read_bytes())
        if rgb is not None:
            dest = out or default_report_path(path)
            render_decode_report(rgb, result, path, dest)
            console.print(f"  report {dest}")


@app.command()
def inspect(
    path: Path = typer.Argument(..., exists=True, readable=True),
    json_out: bool = typer.Option(False, "--json", help="Scan + decode as one JSON object"),
    out: Optional[Path] = typer.Option(None, "--out", help="HUD + dossier PNG path"),
    no_report: bool = typer.Option(False, "--no-report", help="Skip the PNG artifact"),
    config: Optional[Path] = typer.Option(None, "--config", "-c"),
    threshold: Optional[float] = typer.Option(None),
    policy: str = typer.Option("generator", help="generator|camera|both"),
    passphrase: Optional[str] = typer.Option(None, "--passphrase", help="Open a VeilScan hide envelope"),
    loc_map: Optional[Path] = typer.Option(None, "--map", help="Write location-map overlay PNG"),
    loc_chart: Optional[Path] = typer.Option(None, "--map-chart", help="Write location-map chart PNG"),
) -> None:
    """Scan presence then decode keyless text. One JSON, one HUD stamp."""
    from veilscan.decode import decode_path as do_decode
    from veilscan.decode.container import load_raw_rgb
    from veilscan.decode.report import default_report_path, render_decode_report
    from veilscan.jpeg_meta import core_head_scores, inspect_jpeg_panel
    from veilscan.locate import merge_location_maps
    from veilscan.types import SCHEMA_VERSION

    # Same directory refuse as decode (inspect also read_bytes / analyze on path).
    if path.is_dir():
        raise typer.BadParameter("path is a directory; pass a single image file")
    cfg = _cfg(config, None, threshold)
    scan_res = analyze_path(path, config=cfg, policy=policy)
    dec = do_decode(path, passphrase=passphrase)
    merged_map = merge_location_maps(scan_res.location_map, dec.location_map)
    merged_json = merged_map.to_json() if merged_map is not None else None
    if json_out:
        payload = {
            "schema_version": SCHEMA_VERSION,
            "path": str(path),
            "scan": scan_res.to_json(),
            "decode": dec.to_json(),
            "jpeg": inspect_jpeg_panel(scan_res),
            "heads": core_head_scores(scan_res),
        }
        if merged_json is not None:
            payload["location_map"] = merged_json
        _print_json(payload)
    else:
        _print_result(path, scan_res, peak_ok=set(cfg.peak_ok))
        if dec.found:
            console.print(f"  DECODE FOUND  family={dec.family}  layout={dec.layout}  conf={dec.confidence:.3f}")
            console.print(f"  {dec.text}")
        else:
            console.print("  DECODE NO KEYLESS PLAINTEXT")
        for hs in dec.hotspots[:8]:
            console.print(f"  hotspot x={hs.x} y={hs.y} {hs.w}x{hs.h} corr={hs.corr:.3f}")
    if loc_map or loc_chart:
        rgb_map, _, _ = load_raw_rgb(path.read_bytes())
        loc = merged_json if merged_json is not None else dec.location_map
        if rgb_map is not None and loc is not None:
            if loc_map:
                save_location_overlay(loc_map, rgb_map, loc)
            if loc_chart:
                save_location_chart(loc_chart, loc)
    if not no_report:
        rgb, _, _ = load_raw_rgb(path.read_bytes())
        if rgb is not None:
            dest = out or default_report_path(path)
            render_decode_report(rgb, dec, path, dest, scan=scan_res)
            console.print(f"  report {dest}")


def _hunt_budget(budget_ms: Optional[int], max_pixels: Optional[int], no_budget: bool):
    from veilscan.hunt.budget import HuntBudget

    if no_budget:
        if budget_ms is not None or max_pixels is not None:
            raise typer.BadParameter("--no-budget cannot be combined with --budget-ms or --max-pixels")
        return HuntBudget.unlimited()
    if budget_ms is not None and budget_ms <= 0:
        raise typer.BadParameter("--budget-ms must be positive")
    if max_pixels is not None and max_pixels <= 0:
        raise typer.BadParameter("--max-pixels must be positive")
    return HuntBudget.load(wall_ms=budget_ms, max_pixels=max_pixels)


@app.command()
def hunt(
    path: Path = typer.Argument(..., exists=True, readable=True),
    json_out: bool = typer.Option(False, "--json", help="Machine-readable HuntResult"),
    out: Optional[Path] = typer.Option(None, "--out", help="Write report.png, findings.json, carved blobs"),
    flag_re: Optional[str] = typer.Option(None, "--flag-re", help="Override flag regex"),
    stop_on_flag: bool = typer.Option(False, "--stop-on-flag"),
    wordlist: Optional[Path] = typer.Option(None, "--wordlist", help="Password list for PATH stego adapters"),
    deep: bool = typer.Option(
        False,
        "--deep",
        help="Wider bit walks: zsteg 0-7, WAV and decoded PCM sample bits 0-2",
    ),
    no_report: bool = typer.Option(False, "--no-report", help="Skip hunt out directory"),
    budget_ms: Optional[int] = typer.Option(None, "--budget-ms", help="Wall budget per file in ms (default in configs/hunt.yaml)"),
    max_pixels: Optional[int] = typer.Option(None, "--max-pixels", help="Largest declared image, in pixels, that gets the pixel passes"),
    no_budget: bool = typer.Option(False, "--no-budget", help="Lift every cap. Only for a file you trust."),
) -> None:
    """Extract hidden payloads from an authorized image, WAV, MP3, FLAC, PDF, archive, or container."""
    from veilscan.hunt import hunt_path as do_hunt
    from veilscan.hunt.hud import default_hunt_dir

    if path.is_dir():
        raise typer.BadParameter("path is a directory; use: veilscan case DIRECTORY")
    dest = out
    if dest is None and not no_report:
        dest = default_hunt_dir(path)
    result = do_hunt(
        path,
        out_dir=dest,
        flag_re=flag_re,
        stop_on_flag=stop_on_flag,
        wordlist=wordlist,
        deep=deep,
        budget=_hunt_budget(budget_ms, max_pixels, no_budget),
    )
    if json_out:
        _print_json(result.to_json())
        return
    console.print(f"{path}")
    console.print(f"  kind={result.kind}  sha256={result.sha256[:12]}...  {result.size} bytes  {result.elapsed_ms:.0f} ms")
    console.print(f"  {result.summary()}")
    if result.flags:
        console.print(f"  FLAGS  {', '.join(result.flags)}")
    else:
        console.print("  FLAGS  (none)")
    # Hits first. A standard part of the format is listed after them as info.
    shown = [*result.hits(), *result.infos()][:12]
    for f in shown:
        mark = "FLAG" if f.flag_hit else ("info" if f.tier == "info" else "hit")
        preview = (f.text or f.evidence or "")[:80].replace("\n", " ")
        console.print(f"  \\[{mark}] {f.family}/{f.method}  {preview}", highlight=False)
    if not result.complete:
        console.print("  incomplete: a budget cap skipped some work (see the notes)")
    for note in result.notes:
        console.print(f"  note: {note}", highlight=False)
    if dest:
        console.print(f"  out {dest}")
        console.print(f"  report {dest / 'report.png'}")


@app.command()
def case(
    folder: Path = typer.Argument(..., exists=True, file_okay=False, readable=True),
    json_out: bool = typer.Option(False, "--json", help="Machine-readable case report"),
    out: Optional[Path] = typer.Option(None, "--out", help="Write case.json plus one hunt folder per file"),
    flag_re: Optional[str] = typer.Option(None, "--flag-re"),
    wordlist: Optional[Path] = typer.Option(None, "--wordlist"),
    deep: bool = typer.Option(False, "--deep"),
    workers: int = typer.Option(1, "--workers", min=1, help="Process pool size. 1 keeps the run in this process."),
    include_text: bool = typer.Option(False, "--include-text", help="Also hunt plain text files"),
    max_files: Optional[int] = typer.Option(None, "--max-files", min=1, help="File cap (default in configs/hunt.yaml)"),
    budget_ms: Optional[int] = typer.Option(None, "--budget-ms", help="Wall budget per file in ms"),
    max_pixels: Optional[int] = typer.Option(None, "--max-pixels"),
    no_budget: bool = typer.Option(False, "--no-budget", help="Lift every per-file cap"),
) -> None:
    """Hunt every carrier in a folder, chosen by content. Writes case.json when --out is set."""
    from veilscan.hunt.case import hunt_case

    report = hunt_case(
        folder,
        out_dir=out,
        flag_re=flag_re,
        deep=deep,
        wordlist=wordlist,
        budget=_hunt_budget(budget_ms, max_pixels, no_budget),
        workers=workers,
        include_text=include_text,
        max_files=max_files,
    )
    if json_out:
        _print_json(report)
        return
    console.print(f"{folder}")
    console.print(
        f"  files={report['file_count']}  skipped={report['skipped_count']}  failed={report['failed_count']}"
        f"  duplicates={report['duplicate_count']}  {report['summary']}",
        highlight=False,
    )
    if report["flags"]:
        console.print(f"  FLAGS  {', '.join(report['flags'])}")
    else:
        console.print("  FLAGS  (none)")
    for row in report["files"][:24]:
        console.print(f"  \\[{row['status']}] {row['rel']}  {row['summary']}", highlight=False)
    for note in report["notes"][:24]:
        console.print(f"  note: {note}", highlight=False)
    if out:
        console.print(f"  out {out}")
        console.print(f"  case {out / 'case.json'}")


@app.command()
def gym(
    out: Optional[Path] = typer.Option(None, "--out", help="Fixture directory (temp if omitted)"),
    json_out: bool = typer.Option(False, "--json"),
    negatives: bool = typer.Option(False, "--negatives", help="Hunt clean files instead and report false positives"),
    n_per_kind: int = typer.Option(16, "--n-per-kind", min=1, help="Clean files per kind for --negatives"),
    deep: bool = typer.Option(False, "--deep", help="Run --negatives at --deep (reported, not gated)"),
    covers: Optional[Path] = typer.Option(None, "--covers", help="Folder of real files to add to --negatives. Never written into git."),
) -> None:
    """Plant eval fixtures and score hunt extract TPR. Not a hiding product."""
    import tempfile

    from veilscan.hunt.gym import run_gym

    dest = out or Path(tempfile.mkdtemp(prefix="veilscan-gym-"))
    if negatives:
        from veilscan.hunt.negatives import run_negatives

        report = run_negatives(dest, n_per_kind, deep=deep, covers=covers)
        if json_out:
            _print_json(report)
        else:
            console.print(
                f"negatives n={report['n']} flag_fp={report['flag_fp']} hit_fp={report['hit_fp']}"
                f" hit_fpr={report['hit_fpr']:.4f}  {dest}",
                highlight=False,
            )
            for row in report["false_positives"]:
                console.print(f"  FP   {row['name']}  {row['status']}  {', '.join(row['hits'][:4])}", highlight=False)
        # One false flag fails. The hit bar is gated at default depth only.
        if report["flag_fp"] or (not deep and report["hit_fpr"] > 0.02):
            raise typer.Exit(code=2)
        return
    report = run_gym(dest)
    if json_out:
        _print_json(report)
        return
    console.print(
        f"gym n={report['n']} hits={report['hits']} tpr={report['tpr']:.3f}  {dest}",
        highlight=False,
    )
    for row in report["cases"]:
        if row.get("skipped"):
            flag = "SKIP"
            extra = row["skipped"]
        elif row["hit"]:
            flag = "OK"
            extra = row["flag"]
        else:
            flag = "MISS"
            extra = row["flag"]
        console.print(f"  {flag:4} {row['name']}  {extra}")
    if report.get("required_miss"):
        raise typer.Exit(code=2)


@app.command("embed-text")
def embed_text_cmd(
    inp: Path = typer.Argument(..., exists=True, readable=True),
    out: Path = typer.Argument(...),
    message: str = typer.Option(..., "--message", "-m", help="UTF-8 plaintext to plant"),
    layout: str = typer.Option("r-bit0-msb", "--layout"),
    family: str = typer.Option(
        "lsb", "--family", "-f", help="lsb | png-text | png-ztxt | png-itxt | jpeg-com"
    ),
) -> None:
    """Eval-only: plant keyless plaintext so decode can be tested. Not a hiding product."""
    from veilscan.decode.embed_text import embed_text_path

    path = embed_text_path(inp, out, message, layout_id=layout, family=family)
    console.print(f"wrote {path} family={family} layout={layout}")


@app.command()
def hide(
    inp: Path = typer.Argument(..., exists=True, readable=True),
    out: Path = typer.Argument(...),
    message: Optional[str] = typer.Option(None, "--message", "-m", help="UTF-8 plaintext to embed"),
    message_file: Optional[Path] = typer.Option(None, "--message-file", help="Read the message from a file"),
    method: str = typer.Option("auto", "--method", help="auto | lsb | png-chunk | trailer"),
    passphrase: Optional[str] = typer.Option(None, "--passphrase", help="Optional PBKDF2 authenticated encryption"),
    layout: str = typer.Option("r-bit0-msb", "--layout"),
) -> None:
    """Embed a UTF-8 message in a lossless image or as a file trailer. Not a watermark stripper."""
    from veilscan.hide import HideError, hide_path

    if message is not None and message_file is not None:
        raise typer.BadParameter("use --message or --message-file, not both")
    if message_file is not None:
        text = message_file.read_text(encoding="utf-8")
    elif message is not None:
        text = message
    else:
        raise typer.BadParameter("message is required (--message or --message-file)")
    try:
        path = hide_path(inp, out, text, method=method, passphrase=passphrase, layout_id=layout)
    except HideError as exc:
        console.print(f"ERROR: {exc}")
        raise typer.Exit(code=2) from None
    except KeyError as exc:
        console.print(f"ERROR: {exc}")
        raise typer.Exit(code=2) from None
    console.print(f"wrote {path} method={method}")


@app.command()
def embed(
    inp: Path = typer.Argument(..., exists=True),
    out: Path = typer.Argument(...),
    family: str = typer.Option("lsb", "--family", "-f"),
    seed: int = typer.Option(0, "--seed"),
) -> None:
    """Embed a synthetic eval watermark (not a product hiding tool)."""
    from veilscan.generators import embed as do_embed

    rgb = load_rgb(inp)
    marked = do_embed(rgb, family, seed=seed)
    save_rgb(out, marked)
    console.print(f"wrote {out} family={family}")


@app.command()
def eval_folders(
    clean: Path = typer.Option(..., exists=True, file_okay=False),
    wm: Path = typer.Option(..., exists=True, file_okay=False),
) -> None:
    """AUC / TPR on two folders of images."""
    from veilscan.eval.harness import run_folder_eval

    report = run_folder_eval(clean, wm)
    _print_json(report)


@app.command()
def selftest(
    n: int = typer.Option(6, help="Covers per family"),
    size: int = typer.Option(128),
    json_out: bool = typer.Option(False, "--json"),
    per_detector: bool = typer.Option(False, "--per-detector", help="Also print per-head AUC by family"),
) -> None:
    """Generate synthetic covers, embed several families, report AUC."""
    from veilscan.eval.harness import run_synthetic
    from veilscan.registry import all_detectors, ensure_loaded

    ensure_loaded()
    n = _require_positive_n(n)
    size = _require_positive_size(size)
    names = [d.name for d in all_detectors() if d.name != "wmd"]
    report = run_synthetic(n=n, size=size, detectors=names, per_detector=per_detector)
    if json_out:
        _print_json(report)
        return
    table = Table(title="VeilScan selftest (synthetic)")
    table.add_column("family")
    table.add_column("AUC", justify="right")
    table.add_column("mean cover", justify="right")
    table.add_column("mean marked", justify="right")
    table.add_column("F1", justify="right")
    for fam, row in report["families"].items():
        table.add_row(
            fam,
            f"{row['auc']:.3f}",
            f"{row['mean_cover']:.3f}",
            f"{row['mean_marked']:.3f}",
            f"{row['f1']:.3f}",
        )
    console.print(table)
    ov = report["overall"]
    console.print(
        f"overall AUC={ov['auc']:.3f}  TPR@5%FPR={ov['tpr_at_fpr_5']:.3f}  F1={ov['f1']:.3f}"
    )
    if per_detector and report.get("detectors"):
        _print_detector_auc(report["detectors"])


@app.command()
def loao(
    n: int = typer.Option(3, help="Covers per held-out family"),
    size: int = typer.Option(128),
    json_out: bool = typer.Option(False, "--json"),
) -> None:
    """Leave-one-family-out report (classical path; deep train-holdout is Phase 2)."""
    from veilscan.eval.harness import run_loao
    from veilscan.registry import all_detectors, ensure_loaded

    ensure_loaded()
    n = _require_positive_n(n)
    size = _require_positive_size(size)
    names = [d.name for d in all_detectors() if d.name != "wmd"]
    report = run_loao(n=n, size=size, detectors=names)
    if json_out:
        _print_json(report)
        return
    console.print(report["protocol"])
    table = Table(title="LOAO ensemble (held-out family vs matched covers)")
    table.add_column("held out")
    table.add_column("AUC", justify="right")
    table.add_column("mean cover", justify="right")
    table.add_column("mean marked", justify="right")
    for fam, row in report["held_out_ensemble"].items():
        table.add_row(fam, f"{row['auc']:.3f}", f"{row['mean_cover']:.3f}", f"{row['mean_marked']:.3f}")
    console.print(table)
    console.print(f"deep_loao={report['deep_loao']}")
    if report.get("detectors"):
        _print_detector_auc(report["detectors"])


def _print_detector_auc(heads: dict) -> None:
    table = Table(title="Per-detector AUC by family")
    fams = sorted({f for rec in heads.values() for f in rec})
    table.add_column("detector")
    for f in fams:
        table.add_column(f, justify="right")
    for name in sorted(heads):
        row = [name]
        for f in fams:
            cell = heads[name].get(f)
            row.append(f"{cell['auc']:.3f}" if cell else "-")
        table.add_row(*row)
    console.print(table)


@app.command()
def robustness(
    family: str = typer.Option("dct"),
    n: int = typer.Option(4),
    all_families: bool = typer.Option(False, "--all-families"),
    json_out: bool = typer.Option(True, "--json/--table"),
) -> None:
    """JPEG / resize / noise sweep. Retention vs identity AUC."""
    from veilscan.eval.harness import run_robustness, run_robustness_all

    n = _require_positive_n(n)
    if all_families:
        report = run_robustness_all(n=n)
    else:
        fam = _require_embed_family(family)
        report = run_robustness(n=n, family=fam)
    _print_json(report)


@app.command()
def calibrate(
    n: int = typer.Option(6),
    size: int = typer.Option(96),
    out: Path = typer.Option(Path("configs/calibration.json")),
) -> None:
    """Fit affine-logit maps on synthetic pairs. Writes JSON (does not train nets)."""
    from veilscan.calibrate import fit_calibration, save_calibration

    n = _require_positive_n(n)
    size = _require_positive_size(size)
    data = fit_calibration(n=n, size=size)
    save_calibration(data, out)
    console.print(f"wrote {out} ensemble a={data['ensemble']['a']:.3f} b={data['ensemble']['b']:.3f}")


@app.command("wmd-scan")
def wmd_scan(
    suspects: Path = typer.Argument(..., exists=True, file_okay=False),
    reference_dir: Path = typer.Option(..., "--reference-dir", exists=True, file_okay=False),
    rounds: int = typer.Option(2),
    steps: int = typer.Option(4),
) -> None:
    """Dataset WMD prune (Pan et al. idea). Detection only. Needs a clean reference folder."""
    from veilscan.detectors.blackbox import wmd_prune_scan
    from veilscan.image_io import iter_images, load_rgb
    from veilscan.config import resolve_device, VeilConfig

    rounds = _require_positive_rounds(rounds)
    steps = _require_positive_steps(steps)
    cfg = VeilConfig.load()
    sus = [load_rgb(p) for p in iter_images(suspects)[:32]]
    refs = [load_rgb(p) for p in iter_images(reference_dir)[:16]]
    try:
        report = wmd_prune_scan(
            sus, refs, rounds=rounds, steps=steps, device=resolve_device(cfg.device, probe_torch=True)
        )
    except ImportError as exc:
        console.print(f"ERROR: {exc}")
        raise typer.Exit(code=2) from None
    _print_json(report)


@app.command("export-onnx")
def export_onnx_cmd(
    out: Path = typer.Option(Path("checkpoints/residual_cnn.onnx")),
    ckpt: Path | None = typer.Option(None),
) -> None:
    """Export ResidualCNN (untrained or checkpoint) to ONNX."""
    from veilscan.export import export_residual_cnn

    try:
        path = export_residual_cnn(out, ckpt)
    except ImportError as exc:
        console.print(f"ERROR: {exc}")
        raise typer.Exit(code=2) from None
    console.print(f"wrote {path}")



@app.command()
def bench(
    n: int = typer.Option(None, help="Override protocol n (pytest uses 2; real cut is 20 then 50)"),
    size: int = typer.Option(None),
    protocol: Optional[Path] = typer.Option(None, "--protocol", "-p"),
    json_out: Optional[Path] = typer.Option(None, "--json-out"),
    write_operating_point: bool = typer.Option(False, "--write-operating-point"),
    attacks: Optional[str] = typer.Option(None, help="Comma list, default protocol attacks"),
    styles: Optional[str] = typer.Option(None, help="Comma list sine,photo"),
    covers: Optional[Path] = typer.Option(None, "--covers", help="Folder of real camera images. Never written into git."),
    corpus_id: Optional[str] = typer.Option(None, "--corpus-id", help="camera = BSDS sidecar. Other slugs write their own json/OP files."),
) -> None:
    """Frozen bench. Generator by default. --covers DIR is the camera adapter."""
    from veilscan.eval.bench import ROOT, load_camera_cover_pack, load_protocol, run_bench, write_outputs

    # Reject before run_bench so --n 0 / --size -1 do not emit NaN FPR locks
    # (distinct from selftest/loao/calibrate --n/--size and wmd-scan rounds/steps).
    if n is not None:
        n = _require_positive_n(n)
    if size is not None:
        size = _require_positive_size(size)

    proto = load_protocol(protocol)
    atk = [x.strip() for x in attacks.split(",")] if attacks else None
    st = [x.strip() for x in styles.split(",")] if styles else None
    plates = None
    json_path = json_out
    op_path = None
    slug = (corpus_id or "").strip() or None
    if covers:
        want_n = int(n if n is not None else proto.get("n", 20))
        want_size = int(size if size is not None else proto.get("size", 128))
        plates, jpeg_flags = load_camera_cover_pack(covers, want_n, want_size, seed=int(proto.get("seed", 20260822)))
        slug = slug or "camera"
        if json_path is None:
            json_path = ROOT / "docs" / "bench" / f"{slug}.json"
        if write_operating_point:
            frozen = (ROOT / "data" / "covers" / "camera").resolve()
            if slug == "camera":
                if covers.resolve() != frozen:
                    console.print("ERROR: refusing to overwrite the BSDS camera OP from a different --covers folder. Pass --corpus-id.")
                    raise typer.Exit(code=2)
                op_path = ROOT / "configs" / "operating_point.camera.json"
            else:
                op_path = ROOT / "configs" / f"operating_point.{slug}.json"
    report = run_bench(
        proto,
        n=n,
        size=size,
        attacks=atk,
        styles=st,
        covers=plates,
        corpus_id=slug,
        jpeg_container=(jpeg_flags if covers else None),
    )
    written = write_outputs(
        report,
        json_path=json_path,
        md_path=(json_path.with_suffix(".md") if json_path is not None else None),
        operating_point_path=op_path,
        write_operating_point=bool(write_operating_point),
    )
    op = report.get("operating_point") or {}
    ab = report.get("ab") or {}
    console.print(f"bench n={report['n']} size={report['size']} corpus={report.get('corpus')} corpus_id={report.get('corpus_id')} protocol={report.get('protocol_id')}")
    console.print(f"operating_point id={op.get('id')} status={op.get('status')} threshold={op.get('threshold')} fusion={op.get('fusion_mode')}")
    locks = (report.get("fpr_at_locks") or {}).get("locks") or {}
    if locks:
        bits = [f"{k}={v.get('fpr')}@{v.get('threshold')}" for k, v in locks.items()]
        console.print("fpr_at_locks " + " ".join(bits))
    nested = ab.get("nested_holdout") or {}
    if nested:
        console.print(f"nested_holdout legacy_fpr={nested.get('legacy_fpr')} or_fpr={nested.get('or_fpr')} flip={nested.get('flip_default')}")
    for k, v in written.items():
        console.print(f"  wrote {k} {v}")


def _print_result(path: Path, result, peak_ok: set[str] | None = None) -> None:
    flag = "[red]WATERMARK LIKELY[/red]" if result.present else "[green]NO STRONG MARK[/green]"
    console.print(f"{path}")
    pol = getattr(result, "policy", "generator")
    console.print(
        f"  {flag}  score={result.score:.3f}  conf={result.confidence:.3f}  "
        f"unc={result.uncertainty:.3f}  policy={pol}  thr={result.threshold:.3f}"
    )
    cam = getattr(result, "camera", None)
    if cam:
        cflag = "yes" if cam.get("present") else "no"
        console.print(
            f"  camera present={cflag}  thr={cam.get('threshold')}  id={cam.get('operating_point_id')}"
        )
    hint = getattr(result, "family_hint", "none")
    console.print(
        f"  family={hint}  lsb={getattr(result, 'lsb_score', 0):.3f}  "
        f"freq={getattr(result, 'freq_score', 0):.3f}  class={getattr(result, 'class_score', 0):.3f}"
    )
    console.print(f"  {result.explanation}")
    if getattr(result, "jpeg_container", False) or getattr(result, "jpeg_like", False):
        q34 = getattr(result, "jpeg_luma_q_34", None)
        q43 = getattr(result, "jpeg_luma_q_43", None)
        pair = getattr(result, "jpeg_dct_pair_34_43", None)
        pair_s = "n/a" if pair is None else f"{float(pair):.2f}"
        console.print(
            f"  jpeg container={getattr(result, 'jpeg_container', False)}  "
            f"q={getattr(result, 'jpeg_quality_est', None)}  "
            f"sub={getattr(result, 'jpeg_subsampling', None)}  "
            f"freq_w={getattr(result, 'jpeg_freq_weight', 0):.2f}  "
            f"luma_q(3,4)={q34}  luma_q(4,3)={q43}  "
            f"dct_pair(3,4)+(4,3)={pair_s}"
        )
    table = Table(show_header=True)
    table.add_column("detector")
    table.add_column("score", justify="right")
    table.add_column("conf", justify="right")
    table.add_column("skip")
    table.add_column("core")
    table.add_column("note")
    allow = peak_ok or set()

    def _key(r):
        core = r.detector in allow
        return (r.skipped, not core, -r.score)

    for d in sorted(result.detectors, key=_key):
        note = d.explanation if len(d.explanation) < 80 else d.explanation[:77] + "..."
        table.add_row(
            d.detector,
            f"{d.score:.3f}",
            f"{d.confidence:.3f}",
            "yes" if d.skipped else "",
            "yes" if d.detector in allow else "",
            note,
        )
    console.print(table)
