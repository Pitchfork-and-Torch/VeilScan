"""Container text, carve, strings, and raw flag harvest. Every kind gets these."""

from __future__ import annotations

from veilscan.hunt import archives
from veilscan.hunt.carve import STREAM_KINDS, carve
from veilscan.hunt.chunks import extract_chunks
from veilscan.hunt.context import ARCHIVE_KINDS, HuntContext
from veilscan.hunt.flags import find_flags, find_flags_bytes
from veilscan.hunt.passes import ANY, hunt_pass
from veilscan.hunt.strings import extract_strings
from veilscan.hunt.transforms import encoded_shape
from veilscan.hunt.types import HuntFinding

_MAX_ARTIFACT = 8 * 1024 * 1024
_MAX_STRING_LADDERS = 64


@hunt_pass("jpeg-notes", {"jpeg"}, 5)
def jpeg_notes(ctx: HuntContext) -> None:
    ctx.note("F5/nsF5 payload extract is not implemented.")


@hunt_pass("chunks", ANY, 10)
def chunks(ctx: HuntContext) -> None:
    for ch in extract_chunks(ctx.data):
        hits = find_flags(ch.text, ctx.cre)
        extra: dict = {"key": ch.key} if ch.key else {}
        if ch.standard:
            extra["standard"] = True
        ctx.emit(
            HuntFinding(
                family=ch.family,
                method=ch.method,
                confidence=0.95 if hits else 0.80,
                evidence=ch.extra or ch.key,
                text=ch.text,
                offset=ch.offset,
                length=len(ch.text),
                flag_hit=bool(hits),
                extra=extra,
            ),
            flags=hits,
        )
        if ctx.done():
            return


def _member_text(raw: bytes) -> str | None:
    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError:
        text = raw.decode("latin-1", "replace") if len(raw) <= 8192 else None
    return text if text and len(text) <= 4096 else None


def _safe(name: str) -> str:
    return "".join(ch if ch.isalnum() or ch in ".-_" else "_" for ch in name)[:120] or "inner"


def report_member(
    ctx: HuntContext,
    *,
    family: str,
    method: str,
    name: str,
    raw: bytes,
    evidence: str,
    label: str,
    parent: str | None,
    artifact_prefix: str,
    own: bool,
    recurse: bool = True,
) -> None:
    """One archive member: a finding, the decode ladder, and a nested hunt."""
    inner_hits = find_flags_bytes(raw, ctx.cre)
    inner_art = None
    if ctx.dest is not None:
        inner_art = f"{artifact_prefix}_{_safe(name)}"
        (ctx.dest / inner_art).write_bytes(raw[:_MAX_ARTIFACT])
        ctx.artifact(inner_art)
    extra: dict = {"member": name}
    if own:
        extra["standard"] = True
    fid = ctx.emit(
        HuntFinding(
            family=family,
            method=method,
            confidence=0.99 if inner_hits else 0.90,
            evidence=evidence,
            text=_member_text(raw),
            artifact_name=inner_art,
            flag_hit=bool(inner_hits),
            extra=extra,
        ),
        parent=parent,
        flags=inner_hits,
        ladder=False,
    )
    if inner_hits:
        return
    if recurse and ctx.child(raw, label, parent=fid):
        return
    ctx.ladder_blob(raw, fid, f"{family}/{method}:{name}")


@hunt_pass("carve", ANY, 20)
def carve_pass(ctx: HuntContext) -> None:
    data = ctx.data
    ignore_spans = list(ctx.state.get("ignore_spans") or [])
    if ctx.kind == "pdf":
        from veilscan.hunt.pdf import pdf_stream_spans

        ignore_spans.extend(pdf_stream_spans(data))
    elif ctx.kind == "tar":
        # Tar stores members as they are. The tar pass reports each one.
        ignore_spans.append((0, len(data)))

    for hit in carve(data, ignore_spans=ignore_spans or None, wordlist=ctx.wordlist):
        blob_flags = find_flags_bytes(hit.payload, ctx.cre)
        # The file's own archive header is the carrier, not hidden content.
        own = hit.offset == 0 and ctx.kind in ARCHIVE_KINDS and hit.kind == ctx.kind
        artifact = None
        if ctx.dest is not None:
            artifact = f"carve_{hit.kind}_{hit.offset}.bin"
            (ctx.dest / artifact).write_bytes(hit.payload[:_MAX_ARTIFACT])
            ctx.artifact(artifact)
        fid = ctx.emit(
            HuntFinding(
                family="carve",
                method=hit.kind,
                confidence=0.97 if hit.inner_files or blob_flags else 0.85,
                evidence=hit.note,
                offset=hit.offset,
                length=hit.length,
                artifact_name=artifact,
                flag_hit=bool(blob_flags),
                extra={"standard": True} if own else {},
            ),
            flags=blob_flags,
        )
        for text in hit.member_notes or []:
            ctx.note(text)
        member_method = f"{hit.kind}-member" if hit.kind in STREAM_KINDS else "zip-member"
        for name, raw in hit.inner_files:
            report_member(
                ctx,
                family="carve",
                method=member_method,
                name=name,
                raw=raw,
                evidence=f"{name} inside {hit.kind} @ {hit.offset}",
                label=f"{'zip' if member_method == 'zip-member' else hit.kind}:{name}",
                parent=fid,
                artifact_prefix=f"{'zip' if member_method == 'zip-member' else hit.kind}_{hit.offset}",
                own=own,
            )
            if ctx.done():
                return
        if hit.kind == "trailing" and not blob_flags:
            if not ctx.child(hit.payload, f"trailing@{hit.offset}", parent=fid):
                ctx.ladder_blob(hit.payload, fid, f"carve/trailing@{hit.offset}")
        if ctx.done():
            return


@hunt_pass("tar", {"tar"}, 22)
def tar_pass(ctx: HuntContext) -> None:
    members = archives.expand(ctx.data, "tar", ctx.budget)
    if not members:
        return
    fid = ctx.emit(
        HuntFinding(
            family="archive",
            method="tar",
            confidence=0.85,
            evidence=f"tar with {len(members)} file members",
            offset=0,
            length=len(ctx.data),
        )
    )
    for member in members:
        if member.note:
            ctx.note(member.note)
        report_member(
            ctx,
            family="archive",
            method="tar-member",
            name=member.name,
            raw=member.data,
            evidence=f"{member.name} inside tar",
            label=f"tar:{member.name}",
            parent=fid,
            artifact_prefix="tar",
            own=True,
        )
        if ctx.done():
            return


@hunt_pass("strings", ANY, 30)
def strings(ctx: HuntContext) -> None:
    ladders = 0
    for s in extract_strings(ctx.data):
        hits = find_flags(s, ctx.cre)
        if hits:
            ctx.emit(
                HuntFinding(
                    family="strings",
                    method="ascii-run",
                    confidence=0.92,
                    evidence="printable run on raw bytes",
                    text=s,
                    flag_hit=True,
                ),
                flags=hits,
            )
            if ctx.done():
                return
        elif ladders < _MAX_STRING_LADDERS and encoded_shape(s):
            # A run that is wholly base64, base32, or hex. Decoded, and
            # reported only when a flag comes out.
            ladders += 1
            ctx.ladder_text(s, None, "strings/ascii-run")


@hunt_pass("raw-flags", ANY, 40)
def raw_flags(ctx: HuntContext) -> None:
    ctx.add_flags(find_flags_bytes(ctx.data, ctx.cre))

