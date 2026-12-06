#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""semantic_worker —— 语义索引的独立子进程（CLIP 侧；依赖全部可选）。

为什么单独一个进程
    onnxruntime / PIL / numpy 是可选依赖：装不上、装错了 Python 版本、模型没下，
    都不该让主服务起不来。所以它们只在这个进程里 import，主进程只通过 stdout 的
    JSON 行与它说话（照 face_worker.py 的先例）。子进程按需起、跑完就退。

命令（每条命令往 stdout 打若干 JSON 行，最后一条是结果）
    probe  --base <dir>                        探测依赖 / 模型是否就绪
    build  --lib <库> --cache <索引目录> [--base <dir>] [--limit N] [--force] [--fake]
                                               建 / 增量更新索引（index.json + embs.npy）
    search --cache <索引目录> --text <查询> [--limit N] [--fake]
                                               文本编码 + 点积排序，回 top-k
    fetch  --base <dir> [--force] [--url-base URL] [--text-model F ...]
                                               下载 / 落位 CLIP 模型文件（库外）

--fake 是**测试缝**（照 face_worker 的 --fake）：不 import onnxruntime / PIL / numpy，
用 eagle_semantic.fake_vec 对图片文件字节算确定性伪向量，让「建索引 → 查询 → 排序」
这条链路在无依赖、无模型、无网络的环境里也能端到端跑通。真模型路径缺依赖时如实报
runtime_missing / model_missing，不伪造成功。

模型文件（OpenAI CLIP ViT-B/32，MIT；ONNX 导出）
    默认从 Hugging Face 的 Xenova/clip-vit-base-patch32 取：onnx/text_model.onnx、
    onnx/vision_model.onnx、vocab.json、merges.txt。**本机 huggingface.co 不可达，
    这条下载路径没有实测过**（见交付说明）；离线时可用 --text-model / --image-model /
    --vocab / --merges 指定本地文件，或 --url-base 指镜像。
"""

from __future__ import annotations

import argparse
import json
import os
import re
import sys
import time
import urllib.request
from array import array
from pathlib import Path

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from eagle_semantic import (  # noqa: E402
    CLIP_DIM, FAKE_DIM, INDEX_V, fake_vec, load_npy, topk, write_npy,
)

# 模型清单：名字 → 默认下载相对路径（--url-base 之下的相对路径）
_MODEL_BASE = "https://huggingface.co/Xenova/clip-vit-base-patch32/resolve/main/"
_MODEL_FILES = (("text_model.onnx", "onnx/text_model.onnx"),
                ("image_model.onnx", "onnx/vision_model.onnx"),
                ("vocab.json", "vocab.json"),
                ("merges.txt", "merges.txt"))
# CLIP 文本侧的固定 token（vocab.json 里也有，这里兜底）
_BOS = "<|startoftext|>"
_EOS = "<|endoftext|>"
_CONTEXT = 77
_LANCZOS = None   # PIL 的 resample 枚举在用到时再取（PIL 不在时不能碰）


def _emit(ev) -> None:
    sys.stdout.write(json.dumps(ev, ensure_ascii=False) + "\n")
    sys.stdout.flush()


# --------------------------------------------------------------------------
# 模型与运行时
# --------------------------------------------------------------------------
def _models_dir(args) -> Path:
    base = getattr(args, "base", None)
    if base:
        return Path(base) / "models"
    return Path(args.cache).parent / "models"


def _model_paths(args) -> dict:
    """四个模型文件的实际路径：显式给的优先，否则 <models>/<名字>。"""
    md = _models_dir(args)
    return {"text_model": Path(getattr(args, "text_model", None) or (md / "text_model.onnx")),
            "image_model": Path(getattr(args, "image_model", None) or (md / "image_model.onnx")),
            "vocab": Path(getattr(args, "vocab", None) or (md / "vocab.json")),
            "merges": Path(getattr(args, "merges", None) or (md / "merges.txt"))}


def _deps() -> dict:
    out = {}
    for mod in ("numpy", "PIL", "onnxruntime"):
        try:
            __import__(mod)
            out[mod] = True
        except Exception:
            out[mod] = False
    return out


def _session(path, device="auto"):
    """起一个 onnxruntime 会话（providers 按 device 选；失败回 CPU）。"""
    import onnxruntime as ort
    avail = list(ort.get_available_providers())
    want = []
    if device in ("auto", "coreml") and "CoreMLExecutionProvider" in avail:
        want.append("CoreMLExecutionProvider")
    if device in ("auto", "dml") and "DmlExecutionProvider" in avail:
        want.append("DmlExecutionProvider")
    want.append("CPUExecutionProvider")
    return ort.InferenceSession(str(path), providers=want), avail


def op_probe(args) -> int:
    deps = _deps()
    missing = [m for m, v in deps.items() if not v]
    paths = _model_paths(args)
    miss = [name for name, p in paths.items() if not p.is_file()]
    providers = []
    if deps.get("onnxruntime"):
        try:
            import onnxruntime as ort
            providers = list(ort.get_available_providers())
        except Exception:
            providers = []
    _emit({"t": "ok", "ok": not missing, "deps": deps,
           "reason": ("缺少 " + ", ".join(missing)) if missing else None,
           "modelsReady": not miss, "missing": miss,
           "models": str(_models_dir(args)), "providers": providers, "dim": CLIP_DIM,
           "paths": {k: str(v) for k, v in paths.items()}})
    return 0


def op_fetch(args) -> int:
    """下载 / 落位模型文件到库外 models/（幂等；已有且非 --force 就跳过）。"""
    md = _models_dir(args)
    md.mkdir(parents=True, exist_ok=True)
    base = (args.url_base or _MODEL_BASE)
    if not base.endswith("/"):
        base += "/"
    plan = []
    for name, rel in _MODEL_FILES:
        local = {"text_model.onnx": args.text_model, "image_model.onnx": args.image_model,
                 "vocab.json": args.vocab, "merges.txt": args.merges}.get(name)
        plan.append((name, Path(local) if local else None, base + rel))
    for name, local, url in plan:
        dest = md / name
        if dest.is_file() and not args.force:
            _emit({"t": "progress", "phase": "fetch", "name": name, "state": "skip"})
            continue
        try:
            tmp = dest.with_name(f".{dest.name}.tmp-{os.getpid()}-{os.urandom(4).hex()}")
            if local is not None:
                tmp.write_bytes(Path(local).read_bytes())
                os.replace(tmp, dest)
                src = str(local)
            else:
                _emit({"t": "progress", "phase": "fetch", "name": name, "state": "get", "url": url})
                req = urllib.request.Request(url, headers={"User-Agent": "Trove-Semantic/1.0"})
                with urllib.request.urlopen(req, timeout=120) as r, open(tmp, "wb") as f:
                    while True:
                        chunk = r.read(1 << 20)
                        if not chunk:
                            break
                        f.write(chunk)
                os.replace(tmp, dest)
                src = url
            _emit({"t": "progress", "phase": "fetch", "name": name, "state": "ok",
                   "bytes": dest.stat().st_size, "src": src})
        except Exception as e:
            try:
                tmp.unlink(missing_ok=True)
            except OSError:
                pass
            _emit({"t": "error", "code": "fetch_failed",
                   "message": "%s: %s: %s" % (name, type(e).__name__, e)})
            return 1
    _emit({"t": "done", "phase": "fetch", "models": str(md),
           "files": [p.name for p in sorted(md.iterdir())]})
    return 0


# --------------------------------------------------------------------------
# CLIP BPE 分词器（纯标准库；不引 transformers）
# --------------------------------------------------------------------------
def bytes_to_unicode() -> dict:
    """GPT-2 / CLIP 的 bytes → unicode 映射（让任意字节都能进 vocab）。"""
    bs = list(range(ord("!"), ord("~") + 1)) + list(range(ord("\u00a1"), ord("\u00ac") + 1)) \
        + list(range(ord("\u00ae"), ord("\u00ff") + 1))
    cs = bs[:]
    n = 0
    for b in range(256):
        if b not in bs:
            bs.append(b)
            cs.append(256 + n)
            n += 1
    return dict(zip(bs, [chr(c) for c in cs]))


def _get_pairs(word):
    pairs = set()
    prev = word[0]
    for ch in word[1:]:
        pairs.add((prev, ch))
        prev = ch
    return pairs


class ClipBPE:
    """CLIP 的字节级 BPE：vocab.json + merges.txt → token id 序列。

    分词正则用标准库近似 CLIP 原版（原版依赖 regex 的 \\p{L}）：ASCII 单词 / 数字 /
    标点走同一套切分，CJK 之类非 ASCII 字符退化为「每字符一个 token」——与 CLIP 对
    CJK 的实际切分一致。**未与真 vocab.json 对拍过**（本机拿不到文件）。
    """

    def __init__(self, vocab_path, merges_path) -> None:
        self.encoder = json.loads(Path(vocab_path).read_text(encoding="utf-8"))
        self.b2u = bytes_to_unicode()
        self.ranks = {}
        text = Path(merges_path).read_text(encoding="utf-8")
        for i, line in enumerate(text.split("\n")):
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split()
            if len(parts) != 2:
                continue
            self.ranks[(parts[0], parts[1])] = i
        self.cache: dict = {}
        self.pat = re.compile(
            r"<\|startoftext\|>|<\|endoftext\|>|'s|'t|'re|'ve|'m|'ll|'d"
            r"|[A-Za-z]+|[0-9]|[^\sA-Za-z0-9]+")

    def bpe(self, token: str) -> str:
        if token in self.cache:
            return self.cache[token]
        if not token:
            return token
        word = tuple(token[:-1]) + (token[-1] + "</w>",)
        pairs = _get_pairs(word)
        if not pairs:
            return token + "</w>"
        while True:
            bigram = min(pairs, key=lambda p: self.ranks.get(p, float("inf")))
            if bigram not in self.ranks:
                break
            first, second = bigram
            new_word = []
            i = 0
            while i < len(word):
                try:
                    j = word.index(first, i)
                except ValueError:
                    new_word.extend(word[i:])
                    break
                new_word.extend(word[i:j])
                i = j
                if i < len(word) - 1 and word[i] == first and word[i + 1] == second:
                    new_word.append(first + second)
                    i += 2
                else:
                    new_word.append(word[i])
                    i += 1
            word = tuple(new_word)
            if len(word) == 1:
                break
            pairs = _get_pairs(word)
        out = " ".join(word)
        self.cache[token] = out
        return out

    def encode(self, text: str, context: int = _CONTEXT) -> list:
        ids = [self.encoder.get(_BOS, 49406)]
        for token in self.pat.findall(re.sub(r"\s+", " ", text).strip().lower()):
            mapped = "".join(self.b2u[b] for b in token.encode("utf-8"))
            for piece in self.bpe(mapped).split(" "):
                i = self.encoder.get(piece)
                if i is not None:
                    ids.append(i)
        ids.append(self.encoder.get(_EOS, 49407))
        ids = ids[:context]
        return ids + [0] * (context - len(ids))


# --------------------------------------------------------------------------
# 嵌入
# --------------------------------------------------------------------------
def _l2(v):
    import math
    n = math.sqrt(sum(float(x) * float(x) for x in v))
    if n <= 0.0:
        return [0.0] * len(v)
    return [float(x) / n for x in v]


_CLIP_MEAN = None
_CLIP_STD = None


def _preprocess(im, np):
    global _LANCZOS, _CLIP_MEAN, _CLIP_STD
    from PIL import Image
    if _LANCZOS is None:
        _LANCZOS = getattr(Image, "Resampling", Image).LANCZOS
    if _CLIP_MEAN is None:
        _CLIP_MEAN = np.array([0.48145466, 0.4578275, 0.40821073], dtype=np.float32)
        _CLIP_STD = np.array([0.26862954, 0.26130258, 0.27577711], dtype=np.float32)
    w, h = im.size
    s = 224.0 / min(w, h)
    im = im.resize((max(224, int(round(w * s))), max(224, int(round(h * s)))), _LANCZOS)
    w, h = im.size
    left, top = (w - 224) // 2, (h - 224) // 2
    im = im.crop((left, top, left + 224, top + 224))
    a = np.asarray(im, dtype=np.float32) / 255.0
    return np.transpose((a - _CLIP_MEAN) / _CLIP_STD, (2, 0, 1))[None, ...]


def _pick_embedding(np, outs, sess, dim):
    """从会话输出里挑出 [*, dim] 的嵌入（ONNX 导出的输出名不统一，按形状挑）。"""
    best = None
    for o in outs:
        a = np.asarray(o)
        if a.ndim == 2 and a.shape[-1] == dim:
            return a.reshape(-1, dim)[0]
        if best is None:
            best = a
    return np.asarray(best).reshape(-1)[:dim]


class _ClipRunner:
    """真模型路径：按需只加载图像或文本会话，避免 search 时白加载数百 MB 图像编码器。"""

    def __init__(self, args, *, load_image: bool = True, load_text: bool = True) -> None:
        import numpy as np
        self.np = np
        paths = _model_paths(args)
        required = []
        if load_image:
            required.append("image_model")
        if load_text:
            required.extend(("text_model", "vocab", "merges"))
        for name in required:
            p = paths[name]
            if not p.is_file():
                raise RuntimeError("model_missing: %s" % p)
        dev = getattr(args, "device", "auto")
        self.img_sess = _session(paths["image_model"], dev)[0] if load_image else None
        self.img_input = self.img_sess.get_inputs()[0].name if self.img_sess else None
        self.txt_sess = _session(paths["text_model"], dev)[0] if load_text else None
        self.txt_input = self.txt_sess.get_inputs()[0].name if self.txt_sess else None
        self.tok = ClipBPE(paths["vocab"], paths["merges"]) if load_text else None

    def image_vec(self, path) -> list:
        from PIL import Image
        with Image.open(str(path)) as raw:
            im = raw.convert("RGB")
            x = _preprocess(im, self.np)
        outs = self.img_sess.run(None, {self.img_input: x})
        return _l2(_pick_embedding(self.np, outs, self.img_sess, CLIP_DIM))

    def text_vec(self, text: str) -> list:
        ids = self.tok.encode(text)
        x = self.np.asarray([ids], dtype=self.np.int64)
        outs = self.txt_sess.run(None, {self.txt_input: x})
        return _l2(_pick_embedding(self.np, outs, self.txt_sess, CLIP_DIM))


def _embed_image(path, backend, runner=None):
    if backend == "fake":
        return fake_vec(Path(path).read_bytes(), FAKE_DIM)
    return runner.image_vec(path)


# --------------------------------------------------------------------------
# 建索引
# --------------------------------------------------------------------------
def _load_index(cache: Path) -> dict:
    try:
        data = json.loads((cache / "index.json").read_text(encoding="utf-8"))
    except Exception:
        return {}
    if not isinstance(data, dict) or int(data.get("version") or 0) != INDEX_V:
        return {}
    return data


def _any_thumb(d: Path):
    try:
        with os.scandir(d) as it:
            for f in it:
                if f.is_file() and f.name.endswith("_thumbnail.png"):
                    return Path(f.path)
    except OSError:
        pass
    return None


def _scan_one_item(e):
    iid = e.name[:-5]
    try:
        m = json.loads((Path(e.path) / "metadata.json").read_text(encoding="utf-8"))
    except Exception:
        return None
    if not isinstance(m, dict):
        return None
    name = str(m.get("name") or "")
    p = Path(e.path) / (name + "_thumbnail.png")
    if not p.is_file():
        p = _any_thumb(Path(e.path))
    if p is None:
        return None
    return iid, p, int(m.get("size") or 0), int(m.get("mtime") or 0)


def _iter_items(lib: Path):
    """库内条目 → (id, 缩略图路径, size, mtime)。"""
    from concurrent.futures import ThreadPoolExecutor
    images = Path(lib) / "images"
    try:
        with os.scandir(images) as it:
            entries = sorted(
                (e for e in it if e.is_dir() and e.name.endswith(".info")),
                key=lambda e: e.name,
            )
    except OSError:
        return
    if len(entries) >= 200:
        workers = max(2, min(8, os.cpu_count() or 4))
        with ThreadPoolExecutor(max_workers=workers) as ex:
            for row in ex.map(_scan_one_item, entries, chunksize=32):
                if row is not None:
                    yield row
    else:
        for e in entries:
            row = _scan_one_item(e)
            if row is not None:
                yield row


def op_build(args) -> int:
    lib = Path(args.lib)
    cache = Path(args.cache)
    if not lib.is_dir():
        _emit({"t": "error", "code": "bad_library", "message": "库目录不存在：%s" % lib})
        return 1
    cache.mkdir(parents=True, exist_ok=True)
    t0 = time.time()
    backend = "fake" if args.fake else "clip"
    runner = None
    if backend == "fake":
        dim = FAKE_DIM
    else:
        try:
            runner = _ClipRunner(args, load_image=True, load_text=False)
        except Exception as e:
            code = "model_missing" if "model_missing" in str(e) else "runtime_missing"
            _emit({"t": "error", "code": code, "message": "%s: %s" % (type(e).__name__, e)})
            return 1
        dim = CLIP_DIM
    old = {} if args.force else _load_index(cache)
    old_items = old.get("items") or {}
    old_embs, old_rows, old_dim = (None, 0, 0)
    if not args.force and old_items:
        old_embs, old_rows, old_dim = load_npy(cache / "embs.npy")
    work = []
    for iid, thumb, size, mt in _iter_items(lib):
        work.append((iid, thumb, size, mt))
        if args.limit and len(work) >= args.limit:
            break
    total = len(work)
    out = array("f")
    items = {}
    skipped = cached = 0
    last = 0.0
    _emit({"t": "progress", "phase": "scan", "done": 0, "total": total,
           "skipped": 0, "cached": 0, "backend": backend, "dim": dim})
    for iid, thumb, size, mt in work:
        o = old_items.get(iid)
        if (old_embs is not None and o is not None and old_dim == dim
                and int(o[0]) == size and int(o[1]) == mt):
            r = int(o[2])
            if 0 <= r < old_rows:
                out.extend(old_embs[r * dim:(r + 1) * dim])
                items[iid] = [size, mt, len(items)]
                cached += 1
                continue
        try:
            vec = _embed_image(thumb, backend, runner)
        except Exception as e:
            _emit({"t": "skip", "id": iid, "reason": "%s: %s" % (type(e).__name__, e)})
            skipped += 1
            continue
        out.extend(vec)
        items[iid] = [size, mt, len(items)]
        now = time.time()
        if len(items) % 200 == 0 or now - last > 1.0:
            last = now
            _emit({"t": "progress", "phase": "embed", "done": len(items), "total": total,
                   "skipped": skipped, "cached": cached})
    write_npy(cache / "embs.npy",
              (out[i:i + dim] for i in range(0, len(out), dim)), dim)
    payload = {"version": INDEX_V, "library": str(lib), "backend": backend, "dim": dim,
               "items": items, "createdAt": time.time(), "seconds": round(time.time() - t0, 2),
               "model": ("fake" if backend == "fake" else "clip-vit-b32-onnx")}
    tmp = cache / f".index.json.tmp-{os.getpid()}-{os.urandom(4).hex()}"
    tmp.write_text(json.dumps(payload, ensure_ascii=False), encoding="utf-8")
    os.replace(tmp, cache / "index.json")
    _emit({"t": "done", "phase": "build", "count": len(items), "total": total,
           "skipped": skipped, "cached": cached, "dim": dim, "backend": backend,
           "seconds": round(time.time() - t0, 2)})
    return 0


# --------------------------------------------------------------------------
# 查询
# --------------------------------------------------------------------------
def op_search(args) -> int:
    cache = Path(args.cache)
    data = _load_index(cache)
    items = data.get("items") or {}
    if not items:
        _emit({"t": "error", "code": "index_missing", "message": "没有索引（先 build）"})
        return 1
    embs, rows, dim = load_npy(cache / "embs.npy")
    if embs is None or rows <= 0:
        _emit({"t": "error", "code": "index_missing", "message": "embs.npy 缺失或损坏"})
        return 1
    backend = data.get("backend") or ("fake" if args.fake else "clip")
    t0 = time.time()
    if backend == "fake":
        qvec = fake_vec(str(args.text).encode("utf-8"), dim)
    else:
        deps = _deps()
        if not deps.get("onnxruntime"):
            _emit({"t": "error", "code": "runtime_missing", "message": "缺少 onnxruntime"})
            return 1
        try:
            runner = _ClipRunner(args, load_image=False, load_text=True)
        except Exception as e:
            code = "model_missing" if "model_missing" in str(e) else "runtime_missing"
            _emit({"t": "error", "code": code, "message": "%s: %s" % (type(e).__name__, e)})
            return 1
        qvec = runner.text_vec(str(args.text))
    row_ids = [None] * rows
    for iid, v in items.items():
        try:
            r = int(v[2])
        except (IndexError, TypeError, ValueError):
            continue
        if 0 <= r < rows:
            row_ids[r] = iid
    hits = topk(qvec, embs, row_ids, dim, max(1, int(args.limit or 60)))
    _emit({"t": "ok", "hits": hits, "backend": backend, "dim": dim,
           "ms": round((time.time() - t0) * 1000.0, 1)})
    return 0


# --------------------------------------------------------------------------
# CLI
# --------------------------------------------------------------------------
def _add_model_args(ap) -> None:
    ap.add_argument("--base", default=None, help="状态根下的 semantic/（模型在 <base>/models）")
    ap.add_argument("--text-model", default=None, help="文本编码器 onnx 路径（默认 <models>/text_model.onnx）")
    ap.add_argument("--image-model", default=None, help="图像编码器 onnx 路径（默认 <models>/image_model.onnx）")
    ap.add_argument("--vocab", default=None, help="CLIP vocab.json 路径")
    ap.add_argument("--merges", default=None, help="CLIP merges.txt 路径")
    ap.add_argument("--device", default="auto", help="auto / coreml / dml / cpu")


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(description="语义索引子进程（CLIP ONNX；依赖全可选）")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("probe", help="探测依赖 / 模型")
    _add_model_args(p)
    p.add_argument("--cache", default=None)

    p = sub.add_parser("fetch", help="下载 / 落位模型文件（库外）")
    _add_model_args(p)
    p.add_argument("--cache", default=None)
    p.add_argument("--url-base", default=None, help="镜像基址（默认 HF 的 Xenova/clip-vit-base-patch32）")
    p.add_argument("--force", action="store_true")

    p = sub.add_parser("build", help="建 / 增量更新索引")
    _add_model_args(p)
    p.add_argument("--lib", required=True)
    p.add_argument("--cache", required=True)
    p.add_argument("--limit", type=int, default=0, help="只处理前 N 个条目（0 = 全部）")
    p.add_argument("--force", action="store_true", help="忽略增量全部重算")
    p.add_argument("--fake", action="store_true", help="测试缝：假向量，不碰 onnxruntime")

    p = sub.add_parser("search", help="文本查询")
    _add_model_args(p)
    p.add_argument("--cache", required=True)
    p.add_argument("--text", required=True)
    p.add_argument("--limit", type=int, default=60)
    p.add_argument("--fake", action="store_true")

    args = ap.parse_args(argv)
    try:
        if args.cmd == "probe":
            return op_probe(args)
        if args.cmd == "fetch":
            return op_fetch(args)
        if args.cmd == "build":
            return op_build(args)
        if args.cmd == "search":
            return op_search(args)
    except Exception as e:
        _emit({"t": "error", "code": "internal", "message": "%s: %s" % (type(e).__name__, e)})
        return 1
    return 2


if __name__ == "__main__":
    sys.exit(main())
