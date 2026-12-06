#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""face_worker —— 人脸索引的**计算侧**（独立进程；全仓唯一 import onnxruntime 的地方）

为什么要单独一个进程（决策 50）：
  1. 主服务（src/eagle_face.py）保持零第三方依赖：缺运行时是「能力整体降级」，
     而不是 server.py 启动即崩；
  2. 探针实测 DirectML 会在动态尺寸上静默崩溃，进程隔离才杀得掉、重启得回来；
  3. 依赖装在库外目录（pip install --target），删一个目录就是卸载。

主服务只用标准库读这里写出的 index.json；一切需要 numpy 的活都在这里：
检测 / 对齐 / 嵌入 / 聚类 / 合并 / 拆分 / 封面裁切。

用法（stdout 一律 JSON Lines，stderr 留给诊断）：

    python -X utf8 src/face_worker.py probe --cache DIR
    python -X utf8 src/face_worker.py scan  --lib LIB --cache DIR [--fake] [--limit N] [--force]
    python -X utf8 src/face_worker.py edit  --cache DIR --op merge --src p2 --dst p1
    python -X utf8 src/face_worker.py edit  --cache DIR --op split --person p1 --rows 3,7,9
    python -X utf8 src/face_worker.py edit  --cache DIR --op move  --person p1 --rows 3,7 --dst p2

落盘（全部在库外，库内一个字节都不写）：

    <cache>/index.json    条目 / 人脸 / 人物 / assign（人可读，主服务读它）
    <cache>/embs.npy      [N 张脸; P 个质心] x dim 的 float32，已 L2 归一化
    <cache>/crops/<pid>.webp   人物封面（对齐后的 112x112 脸）

--fake 是**测试缝**：不 import onnxruntime，用确定性伪嵌入跑通整条 I/O 契约，
让回归闸门在没有 250MB 运行时的机器上也能跑。
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import os
import sys
import time
from pathlib import Path

np = None
DST = None

HERE = Path(__file__).resolve().parent
if str(HERE) not in sys.path:
    sys.path.insert(0, str(HERE))

from eagle_atomic import atomic_write_json, jload   # noqa: E402
from eagle_library import Library, load_item        # noqa: E402
from eagle_thumb import ensure_heif                 # noqa: E402

# 模型文件最小合理体积：单一来源是安装器的 eagle_face_setup.MIN_BYTES（同仓、零依赖）；
# 万一安装器不可用再退回同值常量 —— 只判 is_file() 会把 131 字节 Git LFS 指针当就绪。
try:
    from eagle_face_setup import MIN_BYTES as MIN_MODEL_BYTES   # noqa: E402
except Exception:                                               # pragma: no cover
    MIN_MODEL_BYTES = 1 << 20

# ArcFace 5 点对齐模板（112x112）—— 与探针 final_gate.py 逐字一致
_DST_COORDS = ((38.2946, 51.6963), (73.5318, 51.5014), (56.0252, 71.7366),
               (41.5493, 92.3655), (70.7299, 92.2041))

INDEX_V = 1
IMG_EXT = (".jpg", ".jpeg", ".png", ".webp", ".bmp", ".tif", ".tiff", ".avif", ".heic", ".heif")


def _ensure_np():
    global np, DST
    if np is None:
        import numpy as _np
        np = _np
    if DST is None:
        DST = np.array(_DST_COORDS, dtype=np.float64)
    return np
# 决策 24 的质量门 + 决策 24 的聚类阈值；detThresh 是**检测**阈值（比质量门松）
DEFAULTS = {"score": 0.65, "minWidth": 32, "cos": 0.45,
            "detThresh": 0.5, "detSize": 640, "stableCos": 0.50}


# --------------------------------------------------------------------------
# 小工具
# --------------------------------------------------------------------------

def _emit(ev: dict) -> None:
    """一行一个事件，立刻 flush（主服务按行读 stdout）。"""
    sys.stdout.write(json.dumps(ev, ensure_ascii=False) + "\n")
    sys.stdout.flush()


def _index_path(cache) -> Path:
    return Path(cache) / "index.json"


def _embs_path(cache) -> Path:
    return Path(cache) / "embs.npy"


def _crops_dir(cache) -> Path:
    return Path(cache) / "crops"


def _models_dir(cache) -> Path:
    return Path(cache) / "runtime" / "models"


def load_manifest(cache, models_dir=None) -> dict:
    """读模型清单；没有就退回内置默认（buffalo_l 研究包）。"""
    p = (Path(models_dir) if models_dir else _models_dir(cache)) / "models.json"
    if p.is_file():
        try:
            man = jload(p)
            if isinstance(man, dict):
                return man
        except Exception:
            pass
    return {"active": "buffalo_l", "packs": {"buffalo_l": {
        "label": "InsightFace buffalo_l（研究用途，不可商用）",
        "license": "non-commercial", "dim": 512, "detType": "scrfd",
        "files": {"det": "det_10g.onnx", "rec": "w600k_r50.onnx"}}}}


def resolve_models(cache, models_dir=None) -> dict:
    """把清单解析成「这一轮实际用哪两个文件、什么维度」。"""
    man = load_manifest(cache, models_dir)
    active = str(man.get("active") or "buffalo_l")
    pack = (man.get("packs") or {}).get(active) or {}
    files = pack.get("files") or {}
    d = Path(models_dir) if models_dir else _models_dir(cache)
    return {"pack": active,
            "label": pack.get("label") or active,
            "license": pack.get("license") or "",
            "detType": pack.get("detType") or "scrfd",
            "dim": int(pack.get("dim") or 512),
            "det": d / str(files.get("det") or "det_10g.onnx"),
            "rec": d / str(files.get("rec") or "w600k_r50.onnx")}


def save_embs(cache, arr: np.ndarray) -> None:
    """原子替换 embs.npy（先写临时文件再 os.replace，读方永远看不到半截）。"""
    p = _embs_path(cache)
    tmp = p.with_name(f".{p.name}.tmp-{os.getpid()}-{os.urandom(4).hex()}.npy")
    try:
        with open(tmp, "wb") as f:
            np.save(f, arr)
            f.flush()
            os.fsync(f.fileno())
        os.replace(str(tmp), str(p))
    except BaseException:
        try:
            tmp.unlink(missing_ok=True)
        except OSError:
            pass
        raise


def l2norm(a: np.ndarray) -> np.ndarray:
    return a / (np.linalg.norm(a, axis=-1, keepdims=True) + 1e-9)


# --------------------------------------------------------------------------
# 检测：SCRFD（buffalo_l / antelopev2 / buffalo_sc 都是这一族）
# --------------------------------------------------------------------------

class ScrfdDetector:
    """SCRFD 多尺度检测头解码。逐字移植自探针 work/faceprobe/final_gate.py（已验）。"""

    def __init__(self, path, providers, size: int = 640) -> None:
        import onnxruntime as ort
        self.size = size
        self.sess = ort.InferenceSession(str(path), providers=providers)
        self.input = self.sess.get_inputs()[0].name
        self.groups = []
        self.group_idx = []          # 每个分组对应的输出下标，见 detect()：不能靠位置 zip
        self._anchors = {}           # (st, na) -> (ax, ay) 预计算锚点，避免每张图重跑 meshgrid
        for gi, o in enumerate(self.sess.get_outputs()):
            shp = list(o.shape)
            c = shp[-1]
            if c not in (1, 4, 10):
                continue
            n = 1
            for x in shp[:-1]:
                if not isinstance(x, int):
                    n = 0
                    break
                n *= x
            if not n:
                continue
            kind = "score" if c == 1 else ("bbox" if c == 4 else "kps")
            self.groups.append((kind, int(round(size / math.sqrt(n / 2.0)))))
            self.group_idx.append(gi)

    def _get_anchors(self, st: int, na: int):
        key = (st, na)
        got = self._anchors.get(key)
        if got is None:
            hh = ww = self.size // st
            ys, xs = np.meshgrid(np.arange(hh), np.arange(ww), indexing="ij")
            ax = np.repeat((xs * st).reshape(-1), na)
            ay = np.repeat((ys * st).reshape(-1), na)
            got = (ax, ay)
            self._anchors[key] = got
        return got

    def detect(self, bgr: np.ndarray, thresh: float, nms: float = 0.4) -> np.ndarray:
        """返回 (N, 15) = x1,y1,x2,y2 + 5 个关键点(x,y) + score，坐标在原图尺度。"""
        from PIL import Image
        size = self.size
        h, w = bgr.shape[:2]
        sc = min(size / w, size / h)
        nw, nh = int(round(w * sc)), int(round(h * sc))
        pad = np.zeros((size, size, 3), np.uint8)
        pad[:nh, :nw] = np.asarray(Image.fromarray(bgr[:, :, ::-1]).resize((nw, nh), Image.BILINEAR))
        blob = ((pad.astype(np.float32) - 127.5) / 128.0).transpose(2, 0, 1)[None]
        outs = self.sess.run(None, {self.input: blob})
        d = {}
        for (kind, st), gi in zip(self.groups, self.group_idx):
            d[(kind, st)] = np.asarray(outs[gi]).reshape(-1)
        B, S, K = [], [], []
        for st in sorted({k[1] for k in d}):
            hh = ww = size // st
            s_ = d[("score", st)]
            na = s_.size // (hh * ww)
            m = s_ >= thresh
            if not m.any():
                continue
            bb = d[("bbox", st)].reshape(-1, 4) * st
            kp = d[("kps", st)].reshape(-1, 10) * st
            ax, ay = self._get_anchors(st, na)
            B.append(np.stack([ax[m] - bb[m, 0], ay[m] - bb[m, 1],
                               ax[m] + bb[m, 2], ay[m] + bb[m, 3]], 1))
            S.append(s_[m])
            K.append(np.stack([v for k in range(5)
                               for v in (ax[m] + kp[m, 2 * k], ay[m] + kp[m, 2 * k + 1])], 1))
        if not B:
            return np.zeros((0, 15), np.float32)
        b = np.concatenate(B)
        s = np.concatenate(S)
        kk = np.concatenate(K)
        x1, y1, x2, y2 = b[:, 0], b[:, 1], b[:, 2], b[:, 3]
        areas = (x2 - x1) * (y2 - y1)
        order = s.argsort()[::-1]
        keep = []
        while order.size:
            i = order[0]
            keep.append(i)
            xx1 = np.maximum(x1[i], x1[order[1:]])
            yy1 = np.maximum(y1[i], y1[order[1:]])
            xx2 = np.minimum(x2[i], x2[order[1:]])
            yy2 = np.minimum(y2[i], y2[order[1:]])
            inter = np.maximum(0, xx2 - xx1) * np.maximum(0, yy2 - yy1)
            order = order[1:][(inter / (areas[i] + areas[order[1:]] - inter + 1e-9)) <= nms]
        out = np.hstack([b[keep], kk[keep], s[keep, None]]).astype(np.float32)
        out[:, [0, 1, 2, 3]] /= sc
        out[:, 4:14] /= sc
        return out


class FakeDetector:
    """测试缝：整图当作一张脸，关键点固定在模板位置（对齐≈恒等）。"""

    def __init__(self, *a, **kw) -> None:
        pass

    def detect(self, bgr: np.ndarray, thresh: float, nms: float = 0.4) -> np.ndarray:
        h, w = bgr.shape[:2]
        kp = DST.reshape(-1)
        return np.concatenate([[0.0, 0.0, float(w), float(h)], kp, [0.9]]).astype(np.float32)[None]


# --------------------------------------------------------------------------
# 对齐 + 嵌入
# --------------------------------------------------------------------------

def umeyama(src: np.ndarray, dst: np.ndarray) -> np.ndarray:
    """相似变换（含缩放）最小二乘解，返回 2x3 的 src->dst 前向矩阵。"""
    ms = src.mean(0)
    md = dst.mean(0)
    s = src - ms
    d = dst - md
    U, S, Vt = np.linalg.svd(d.T @ s / len(src))
    ds = np.ones(2)
    if np.linalg.det(U) * np.linalg.det(Vt) < 0:
        ds[-1] = -1
    R = U @ np.diag(ds) @ Vt
    scale = float((S * ds).sum() / ((s ** 2).sum() / len(src)))
    return np.hstack([scale * R, (md - scale * R @ ms)[:, None]])


def warp(bgr: np.ndarray, M: np.ndarray, size: int = 112) -> np.ndarray:
    """双线性采样把 bgr 按前向矩阵 M 变换到 size x size（纯 numpy，不依赖 cv2）。"""
    Mi = np.linalg.inv(np.vstack([M, [0, 0, 1]]))[:2]
    xs, ys = np.meshgrid(np.arange(size), np.arange(size))
    xr = Mi[0, 0] * xs + Mi[0, 1] * ys + Mi[0, 2]
    yr = Mi[1, 0] * xs + Mi[1, 1] * ys + Mi[1, 2]
    x0 = np.floor(xr).astype(int)
    y0 = np.floor(yr).astype(int)
    fx = (xr - x0).astype(np.float32)[..., None]
    fy = (yr - y0).astype(np.float32)[..., None]
    h, w = bgr.shape[0], bgr.shape[1]
    x0 = np.clip(x0, 0, w - 1)
    y0 = np.clip(y0, 0, h - 1)
    x1 = np.clip(x0 + 1, 0, w - 1)
    y1 = np.clip(y0 + 1, 0, h - 1)
    # 只把采出的 112x112 像素转 float32，不再把整张 24MP 原图复制成 288MB float32
    p00 = bgr[y0, x0].astype(np.float32)
    p01 = bgr[y0, x1].astype(np.float32)
    p10 = bgr[y1, x0].astype(np.float32)
    p11 = bgr[y1, x1].astype(np.float32)
    return (p00 * (1.0 - fx) * (1.0 - fy) + p01 * fx * (1.0 - fy)
            + p10 * (1.0 - fx) * fy + p11 * fx * fy)


class ArcRec:
    """ArcFace 系识别模型（w600k_r50 / w600k_mbf）：BGR 对齐脸 -> L2 归一化的向量。"""

    def __init__(self, path, providers) -> None:
        import onnxruntime as ort
        self.sess = ort.InferenceSession(str(path), providers=providers)
        self.input = self.sess.get_inputs()[0].name

    def blob(self, crop_bgr: np.ndarray) -> np.ndarray:
        rgb = crop_bgr[:, :, ::-1]
        return ((rgb - 127.5) / 127.5).astype(np.float32).transpose(2, 0, 1)[None].copy()

    def embed(self, crop_bgr: np.ndarray) -> np.ndarray:
        e = self.sess.run(None, {self.input: self.blob(crop_bgr)})[0].flatten()
        return e / (np.linalg.norm(e) + 1e-9)


class FakeRec:
    """测试缝：嵌入由像素的 sha1 决定 —— 同图同脸必得同一向量，且已归一化。"""

    def embed(self, crop_bgr: np.ndarray) -> np.ndarray:
        h = hashlib.sha1(np.ascontiguousarray(crop_bgr).tobytes()).digest()
        rng = np.random.default_rng(int.from_bytes(h[:8], "little"))
        e = rng.standard_normal(512).astype(np.float32)
        return e / (np.linalg.norm(e) + 1e-9)


# --------------------------------------------------------------------------
# 聚类（贪心质心；绝不用传递闭包 —— 见决策 24 的链式合并实测）
# --------------------------------------------------------------------------

def cluster(embs: np.ndarray, th: float, order) -> tuple:
    """按 order 顺序贪心归簇，返回 (质心列表, 每个脸所属簇号)。

    使用可扩容的连续 float32 矩阵存放质心，避免原实现对每张脸反复 `np.asarray(cents)`
    拷贝整张矩阵（O(F·C·D) 内存分配）。
    """
    n_embs = len(embs)
    assign = [0] * n_embs
    if n_embs == 0:
        return [], assign
    dim = embs.shape[1]
    cap = 64
    c_mat = np.empty((cap, dim), dtype=np.float32)
    n_c = 0
    for i in order:
        e = embs[i]
        if n_c:
            sims = c_mat[:n_c] @ e
            j = int(np.argmax(sims))
            if sims[j] > th:
                assign[i] = j
                c = c_mat[j] * 0.9 + e * 0.1
                c_mat[j] = c / (np.linalg.norm(c) + 1e-9)
                continue
        if n_c == cap:
            cap *= 2
            grown = np.empty((cap, dim), dtype=np.float32)
            grown[:n_c] = c_mat
            c_mat = grown
        c_mat[n_c] = e
        assign[i] = n_c
        n_c += 1
    return [c_mat[k].copy() for k in range(n_c)], assign


def _quality(f: dict) -> float:
    return float(f.get("q") or 0.0) * float(f.get("w") or 0.0)


# --------------------------------------------------------------------------
# scan
# --------------------------------------------------------------------------

def _collect_items(lib: Library, limit: int = 0) -> list:
    """把库里「有原文件、且是图片」的条目按 id 排序列出。

    limit <= 0 表示不限制（返回整库）；> 0 时最多返回前 limit 条。
    """
    out = []
    for iid in sorted(lib.items):
        m = lib.items[iid]
        src = m.get("_original")
        if not src:
            continue
        if Path(src).suffix.lower() not in IMG_EXT:
            continue
        try:
            st = os.stat(src)
        except OSError:
            continue
        out.append((iid, Path(src), round(st.st_mtime, 3), int(st.st_size)))
        if limit and limit > 0 and len(out) >= limit:
            break
    return out


def _models_ready(model: dict) -> tuple:
    """模型是否就绪：det / rec 都存在且体积 > MIN_MODEL_BYTES。

    与 eagle_face_setup.models_ready 同一判据（只判 is_file() 会把 131 字节的
    Git LFS 指针 / 半截下载误报成就绪，真正加载时才炸）。返回 (ok, reason)。
    """
    for k in ("det", "rec"):
        p = Path(model[k])
        try:
            size = p.stat().st_size
        except OSError:
            return False, "模型文件不存在：%s" % p
        if size <= MIN_MODEL_BYTES:
            return False, ("模型文件体积异常（%d 字节，应 > %d）：%s；疑似 Git LFS 指针或"
                           "下载不完整，请在设置面板重新安装模型"
                           % (size, MIN_MODEL_BYTES, p))
    return True, ""


def cmd_scan(a) -> int:
    _ensure_np()
    cache = Path(a.cache)
    cache.mkdir(parents=True, exist_ok=True)
    _crops_dir(cache).mkdir(parents=True, exist_ok=True)
    t_start = time.perf_counter()

    lib = Library(Path(a.lib))
    limit = int(a.limit or 0)
    if limit < 0:
        _emit({"t": "error", "code": "bad_limit",
               "message": "--limit 不能为负数（0 表示不限制）"})
        return 2
    items = _collect_items(lib, 0)                 # 索引口径 = 整库，不再按 limit 截断
    scan_items = items if (limit == 0 or limit >= len(items)) else items[:limit]
    params = dict(DEFAULTS)
    params["cos"] = float(a.cos)
    params["score"] = float(a.score)

    # ---- 旧索引（增量用）----
    old = {}
    old_embs = None
    if _index_path(cache).is_file():
        try:
            old = jload(_index_path(cache)) or {}
        except Exception:
            old = {}
    if _embs_path(cache).is_file():
        try:
            old_embs = np.load(_embs_path(cache))
        except Exception:
            old_embs = None
    old_items = old.get("items") or {}
    old_faces = old.get("faces") or []
    model = resolve_models(cache, a.models)
    if a.fake:
        model = dict(model, detType="fake", det="fake", rec="fake", pack="fake", dim=512)
    # 换模型包（或维度）→ 旧向量与新模型不可比，必须整库重算
    reusable = (bool(old_embs is not None) and not a.force
                and (old.get("model") or {}).get("pack") == model["pack"])

    def reuse_ok(iid, mt, sz):
        if not reusable:
            return None
        rec = old_items.get(iid)
        if not isinstance(rec, dict) or rec.get("m") != mt or rec.get("s") != sz:
            return None
        rows = rec.get("r")
        if not isinstance(rows, list) or any(r >= len(old_faces) or r >= old_embs.shape[0] for r in rows):
            return None
        return rows

    todo = []
    for iid, src, mt, sz in scan_items:
        if reuse_ok(iid, mt, sz) is None:
            todo.append((iid, src, mt, sz))
    scanned_ids = {t[0] for t in todo}
    # limit 只限制「本次处理多少条」：scan_items 之外、旧行又不可复用（m/s 已变）的条目
    # 必须排除在索引之外、留给下次扫 —— 否则会写出「m/s 是新的、r 为空」的假记录，
    # 下次扫描 reuse_ok 会把它当成「已复用 0 张脸」，这些条目的脸与人物名永久丢失。
    index_items = [(iid, src, mt, sz) for iid, src, mt, sz in items
                   if reuse_ok(iid, mt, sz) is not None or iid in scanned_ids]

    _emit({"t": "start", "total": len(items), "todo": len(todo),
           "reuse": len(index_items) - len(todo), "fake": bool(a.fake),
           "pack": model["pack"], "library": str(lib.path)})

    if a.fake:
        det = FakeDetector()
        rec = FakeRec()
    else:
        ok, why = _models_ready(model)
        if not ok:
            _emit({"t": "error", "code": "model_missing", "message": why})
            return 2
        import onnxruntime as ort
        avail = ort.get_available_providers()
        if a.device == "cpu":
            providers = ["CPUExecutionProvider"]
        elif a.device == "coreml" and "CoreMLExecutionProvider" in avail:
            providers = ["CoreMLExecutionProvider", "CPUExecutionProvider"]
        elif a.device == "dml" and "DmlExecutionProvider" in avail:
            providers = ["DmlExecutionProvider", "CPUExecutionProvider"]
        elif "CoreMLExecutionProvider" in avail:
            providers = ["CoreMLExecutionProvider", "CPUExecutionProvider"]
        elif "DmlExecutionProvider" in avail:
            providers = ["DmlExecutionProvider", "CPUExecutionProvider"]
        else:
            providers = ["CPUExecutionProvider"]
        det = ScrfdDetector(model["det"], providers, params["detSize"])
        rec = ArcRec(model["rec"], providers)

    # ---- 逐条目：解码 -> 检测 -> 质量门 -> 对齐 -> 嵌入 ----
    new_by_id = {}
    n_faces = 0
    t_decode = t_det = t_emb = 0.0
    kept_crops = {}
    _MAX_MEM_CROPS = 256
    from PIL import Image, ImageOps
    ensure_heif()
    for k, (iid, src, mt, sz) in enumerate(todo):
        try:
            t0 = time.perf_counter()
            with Image.open(src) as im:
                im = ImageOps.exif_transpose(im)
                bgr = np.asarray(im.convert("RGB"))[:, :, ::-1].copy()
            t_decode += time.perf_counter() - t0
        except Exception as e:
            new_by_id[iid] = []
            _emit({"t": "skip", "id": iid, "reason": "%s: %s" % (type(e).__name__, e)})
            continue
        t0 = time.perf_counter()
        fs = det.detect(bgr, params["detThresh"])
        t_det += time.perf_counter() - t0
        got = []
        for f in fs:
            score = float(f[14])
            width = float(f[2] - f[0])
            if score < params["score"] or width < params["minWidth"]:
                continue
            M = umeyama(f[4:14].reshape(5, 2).astype(np.float64), DST)
            crop = warp(bgr, M)
            t0 = time.perf_counter()
            emb = rec.embed(crop)
            t_emb += time.perf_counter() - t0
            c_idx = len(got)
            got.append({"b": [round(float(v), 2) for v in f[:4]], "q": round(score, 4),
                        "w": round(width, 2), "emb": emb})
            if len(kept_crops) < _MAX_MEM_CROPS:
                kept_crops[(iid, c_idx)] = crop.astype(np.uint8)
        new_by_id[iid] = got
        n_faces += len(got)
        done = k + 1
        if done % 10 == 0 or done == len(todo):
            _emit({"t": "progress", "done": done, "total": len(todo), "faces": n_faces,
                   "elapsed": round(time.perf_counter() - t_start, 1)})

    # ---- 装配最终矩阵（复用旧行 + 新行，按 id 排序保持稳定）----
    faces = []
    embs = []
    rows_of = {}
    for iid, src, mt, sz in index_items:
        rows = reuse_ok(iid, mt, sz)
        start = len(faces)
        if rows is not None:
            for r in rows:
                d = dict(old_faces[r])
                d.pop("cover", None)   # 旧封面标记必须清掉，否则同一人物会留下多个 cover
                faces.append(d)
                embs.append(old_embs[r])
        else:
            for g in new_by_id.get(iid, []):
                faces.append({"i": iid, "b": g["b"], "q": g["q"], "w": g["w"]})
                embs.append(g["emb"])
        rows_of[iid] = list(range(start, len(faces)))

    E = np.asarray(embs, np.float32) if embs else np.zeros((0, model["dim"]), np.float32)
    E = l2norm(E) if len(E) else E
    F = len(faces)

    # ---- 聚类 + 旧人物身份继承（否则每次重扫都会把用户起的名丢掉）----
    order = sorted(range(F), key=lambda i: -_quality(faces[i]))
    cents, cl = cluster(E, params["cos"], order) if F else ([], [])
    members = {}
    for i, c in enumerate(cl):
        members.setdefault(c, []).append(i)

    old_people = old.get("people") or []
    old_cents = None
    if old_embs is not None and old_people:
        f_old = len(old_faces)
        if old_embs.shape[0] >= f_old + len(old_people):
            old_cents = l2norm(np.asarray(old_embs[f_old:f_old + len(old_people)], np.float32))

    used = set()
    taken = {}
    if old_cents is not None:
        for c in sorted(members, key=lambda c: -len(members[c])):
            sims = old_cents @ np.asarray(cents[c], np.float32)
            j = int(np.argmax(sims))
            if float(sims[j]) >= DEFAULTS["stableCos"] and j not in used:
                used.add(j)
                taken[c] = old_people[j]
    next_id = 1
    next_seq = 1
    for p in old_people:
        pid = str(p.get("id") or "")
        if pid.startswith("p") and pid[1:].isdigit():
            next_id = max(next_id, int(pid[1:]) + 1)
        next_seq = max(next_seq, int(p.get("seq") or 0) + 1)

    people = []
    pid_of_cluster = {}
    cent_rows = []          # 质心矩阵必须按 people 顺序落盘：people[i].row == F + i
    for c in sorted(members, key=lambda c: -len(members[c])):
        ms = members[c]
        keep = taken.get(c)
        if keep:
            pid, seq, name = str(keep.get("id")), int(keep.get("seq") or 0), str(keep.get("name") or "")
        else:
            pid, seq, name = "p%d" % next_id, next_seq, ""
            next_id += 1
            next_seq += 1
        cover = max(ms, key=lambda i: _quality(faces[i]))
        pid_of_cluster[c] = pid
        cent_rows.append(cents[c])
        people.append({"id": pid, "name": name, "seq": seq, "n": len(ms),
                       "row": F + len(people), "cover": cover})
        faces[cover]["cover"] = True
    for i, c in enumerate(cl):
        faces[i]["p"] = pid_of_cluster[c]

    # ---- 封面裁切（仅对有界缓存命中的直接用，其余按覆盖框从原图懒裁切，避免常驻上万份 uint8 数组）----
    by_id = {it[0]: it for it in index_items}
    new_crop_of_row = {}
    for iid, src, mt, sz in index_items:
        rows = rows_of[iid]
        if reuse_ok(iid, mt, sz) is None:
            for c_idx, r in enumerate(rows):
                c_arr = kept_crops.pop((iid, c_idx), None)
                if c_arr is not None:
                    new_crop_of_row[r] = c_arr
    kept_crops.clear()
    for p in people:
        out = _crops_dir(cache) / ("%s.webp" % p["id"])
        crop = new_crop_of_row.get(p["cover"])
        try:
            if crop is None:
                f = faces[p["cover"]]
                iid = f["i"]
                src = by_id[iid][1]
                with Image.open(src) as im:
                    im = ImageOps.exif_transpose(im)
                    bgr = np.asarray(im.convert("RGB"))[:, :, ::-1].copy()
                x1, y1, x2, y2 = f["b"]
                side = max(x2 - x1, y2 - y1) * 1.6
                cx, cy = (x1 + x2) / 2, (y1 + y2) / 2
                kp = np.array([[cx - side * 0.20, cy - side * 0.05],
                               [cx + side * 0.20, cy - side * 0.05],
                               [cx, cy + side * 0.14],
                               [cx - side * 0.13, cy + side * 0.30],
                               [cx + side * 0.13, cy + side * 0.30]], dtype=np.float64)
                crop = warp(bgr, umeyama(kp, DST)).astype(np.uint8)
            Image.fromarray(crop[:, :, ::-1]).save(str(out), "WEBP", quality=82)
        except Exception:
            pass

    # ---- 落盘 ----
    assign = {}
    for iid, src, mt, sz in index_items:
        pids = []
        for r in rows_of[iid]:
            pid = faces[r].get("p")
            if pid and pid not in pids:
                pids.append(pid)
        assign[iid] = pids

    mat = np.vstack([E, l2norm(np.asarray(cent_rows, np.float32))]) if cent_rows else E
    save_embs(cache, mat.astype(np.float32))
    out = {
        "v": INDEX_V,
        "library": str(lib.path),
        "built": round(time.time(), 3),
        "model": {"pack": model["pack"], "label": model.get("label") or model["pack"],
                  "license": model.get("license") or "", "det": str(model["det"]),
                  "rec": str(model["rec"]), "detType": model.get("detType"),
                  "dim": int(model["dim"])},
        "params": params,
        "counts": {"items": len(index_items), "faces": F, "people": len(people),
                   "imagesWithFace": sum(1 for v in assign.values() if v)},
        "items": {iid: {"m": mt, "s": sz, "r": rows_of[iid]} for iid, src, mt, sz in index_items},
        "faces": faces,
        "people": people,
        "assign": assign,
        "timing": {"decodeMsPerImg": round(t_decode / max(1, len(todo)) * 1000, 2),
                   "detMsPerImg": round(t_det / max(1, len(todo)) * 1000, 2),
                   "embMsPerFace": round(t_emb / max(1, n_faces) * 1000, 3)},
    }
    atomic_write_json(out, _index_path(cache))
    _emit({"t": "done", "items": len(index_items), "scanned": len(todo), "faces": F,
           "people": len(people), "reused": len(index_items) - len(todo),
           "elapsed": round(time.perf_counter() - t_start, 1)})
    return 0


# --------------------------------------------------------------------------
# edit：合并 / 拆分（需要 numpy，所以也在本进程里做）
# --------------------------------------------------------------------------

def _load(cache):
    if not _index_path(cache).is_file():
        raise SystemExit("索引不存在：%s" % _index_path(cache))
    idx = jload(_index_path(cache))
    embs = np.load(_embs_path(cache)) if _embs_path(cache).is_file() else None
    if embs is None or embs.shape[0] != len(idx.get("faces") or []) + len(idx.get("people") or []):
        raise SystemExit("索引与嵌入矩阵不一致，先重扫")
    return idx, embs


def _save(cache, idx, embs) -> None:
    save_embs(cache, embs.astype(np.float32))
    atomic_write_json(idx, _index_path(cache))


def _rebuild_people(idx, embs) -> np.ndarray:
    """按 faces[].p 重建 people（数量 / 质心行 / 封面），返回新的嵌入矩阵。"""
    faces = idx["faces"]
    F = len(faces)
    groups = {}
    for i, f in enumerate(faces):
        f.pop("cover", None)
        groups.setdefault(str(f.get("p")), []).append(i)
    old = {str(p["id"]): p for p in idx.get("people") or []}
    people = []
    centroids = []
    for pid, ms in groups.items():
        prev = old.get(pid) or {}
        centroids.append(l2norm(embs[ms].mean(0).astype(np.float32)))
        cover = max(ms, key=lambda i: _quality(faces[i]))
        faces[cover]["cover"] = True
        people.append({"id": pid, "name": prev.get("name") or "",
                       "seq": int(prev.get("seq") or 0), "n": len(ms),
                       "row": F + len(people),
                       "cover": cover})
    idx["people"] = people
    mat = np.vstack([l2norm(embs[:F]), np.asarray(centroids, np.float32)]) if (F and centroids) else embs
    # assign 重建
    assign = {iid: [] for iid in (idx.get("assign") or {})}
    for f in faces:
        a = assign.setdefault(f["i"], [])
        pid = f.get("p")
        if pid not in a:
            a.append(pid)
    idx["assign"] = assign
    idx["counts"] = dict(idx.get("counts") or {},
                         faces=F, people=len(people),
                         imagesWithFace=sum(1 for v in assign.values() if v))
    return mat


def _render_person_crop(cache: Path, idx: dict, pid: str) -> None:
    """为指定人物（如 split 拆分出的新人物）按其 cover 人脸补写封面裁切图。"""
    lib_str = idx.get("library")
    if not lib_str:
        return
    pinfo = next((p for p in idx.get("people") or [] if str(p.get("id")) == pid), None)
    if not pinfo:
        return
    faces = idx.get("faces") or []
    cov = int(pinfo.get("cover", -1))
    if not (0 <= cov < len(faces)):
        return
    f = faces[cov]
    m = load_item(Path(lib_str), str(f.get("i") or ""))
    src = m.get("_original") if m else None
    if not src:
        return
    try:
        from PIL import Image, ImageOps
        ensure_heif()
        _crops_dir(cache).mkdir(parents=True, exist_ok=True)
        out = _crops_dir(cache) / ("%s.webp" % pid)
        with Image.open(src) as im:
            im = ImageOps.exif_transpose(im)
            bgr = np.asarray(im.convert("RGB"))[:, :, ::-1].copy()
        x1, y1, x2, y2 = f["b"]
        side = max(x2 - x1, y2 - y1) * 1.6
        cx, cy = (x1 + x2) / 2, (y1 + y2) / 2
        kp = np.array([[cx - side * 0.20, cy - side * 0.05],
                       [cx + side * 0.20, cy - side * 0.05],
                       [cx, cy + side * 0.14],
                       [cx - side * 0.13, cy + side * 0.30],
                       [cx + side * 0.13, cy + side * 0.30]], dtype=np.float64)
        crop = warp(bgr, umeyama(kp, DST)).astype(np.uint8)
        Image.fromarray(crop[:, :, ::-1]).save(str(out), "WEBP", quality=82)
    except Exception:
        pass


def cmd_edit(a) -> int:
    _ensure_np()
    cache = Path(a.cache)
    idx, embs = _load(cache)
    faces = idx["faces"]
    if a.op == "merge":
        src, dst = str(a.src), str(a.dst)
        if src == dst:
            _emit({"t": "error", "code": "bad_request", "message": "源与目标相同"})
            return 2
        if not any(str(f.get("p")) == src for f in faces):
            _emit({"t": "error", "code": "not_found", "message": "没有这个人物：%s" % src})
            return 2
        if not any(str(p.get("id")) == dst for p in idx.get("people") or []):
            # dst 写错时原来会静默把 src 的人全指向一个不存在的人物
            _emit({"t": "error", "code": "not_found", "message": "没有这个目标人物：%s" % dst})
            return 2
        for f in faces:
            if str(f.get("p")) == src:
                f["p"] = dst
    elif a.op == "split":
        pid = str(a.person)
        rows = [int(x) for x in str(a.rows).split(",") if x.strip()]
        ids = {str(f.get("p")) for f in faces}
        nid = "p%d" % (max([int(i[1:]) for i in ids if i.startswith("p") and i[1:].isdigit()] or [0]) + 1)
        seq = max([int(p.get("seq") or 0) for p in idx.get("people") or []] or [0]) + 1
        moved = 0
        for r in rows:
            if 0 <= r < len(faces) and str(faces[r].get("p")) == pid:
                faces[r]["p"] = nid
                moved += 1
        if not moved:
            _emit({"t": "error", "code": "bad_request", "message": "没有可拆出的人脸"})
            return 2
        idx.setdefault("people", []).append({"id": nid, "name": "", "seq": seq, "n": moved,
                                             "row": 0, "cover": 0})
    elif a.op == "move":
        # 行级移动：把 pid 名下选定的若干张脸改挂到 dst 名下（前端「选中的照片归到其他人物」）。
        # 与 split 的差别只在新人物是谁 —— split 现造一个 pN，move 挂到已存在的人身上；
        # 与 merge 的差别在粒度 —— merge 搬整个 src，move 只搬 rows 里的那几张。
        pid, dst = str(a.person), str(a.dst)
        rows = [int(x) for x in str(a.rows).split(",") if x.strip()]
        if not dst:
            _emit({"t": "error", "code": "bad_request", "message": "缺少目标人物"})
            return 2
        if pid == dst:
            _emit({"t": "error", "code": "bad_request", "message": "源与目标相同"})
            return 2
        if not any(str(f.get("p")) == pid for f in faces):
            _emit({"t": "error", "code": "not_found", "message": "没有这个人物：%s" % pid})
            return 2
        if dst not in {str(p.get("id")) for p in idx.get("people") or []}:
            _emit({"t": "error", "code": "not_found", "message": "没有这个目标人物：%s" % dst})
            return 2
        moved = 0
        for r in rows:
            if 0 <= r < len(faces) and str(faces[r].get("p")) == pid:
                faces[r]["p"] = dst
                moved += 1
        if not moved:
            _emit({"t": "error", "code": "bad_request", "message": "没有可移动的人脸"})
            return 2
    else:
        _emit({"t": "error", "code": "bad_request", "message": "不认识的 op：%s" % a.op})
        return 2
    mat = _rebuild_people(idx, embs)
    _save(cache, idx, mat)
    if a.op == "split":
        new_pid = (idx.get("people") or [])[-1].get("id")
        if new_pid:
            _render_person_crop(cache, idx, str(new_pid))
    _emit({"t": "done", "op": a.op, "people": len(idx["people"]),
           "faces": len(idx["faces"])})
    return 0


# --------------------------------------------------------------------------
# probe
# --------------------------------------------------------------------------

def cmd_probe(a) -> int:
    cache = Path(a.cache)
    np_ver = None
    try:
        import numpy as _np
        np_ver = getattr(_np, "__version__", None)
    except Exception:
        np_ver = None
    info = {"t": "probe", "cache": str(cache), "python": sys.version.split()[0],
            "numpy": np_ver}
    try:
        import onnxruntime as ort
        info["ort"] = ort.__version__
        info["providers"] = list(ort.get_available_providers())
        info["ok"] = True
    except Exception as e:
        info["ort"] = None
        info["providers"] = []
        info["ok"] = False
        info["reason"] = "%s: %s" % (type(e).__name__, e)
    m = resolve_models(cache, getattr(a, "models", None))
    info["pack"] = m["pack"]
    info["dim"] = m["dim"]
    info["models"] = {"det": str(m["det"]), "rec": str(m["rec"])}
    _ok, _why = _models_ready(m)
    info["modelsReady"] = _ok
    info["indexReady"] = _index_path(cache).is_file()
    _emit(info)
    return 0


def main(argv=None) -> int:
    ap = argparse.ArgumentParser(prog="face_worker", description="Trove 人脸索引计算侧")
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("probe")
    p.add_argument("--cache", required=True)
    p.add_argument("--models", default=None, help="模型目录（默认 <cache>/runtime/models）")
    p.set_defaults(func=cmd_probe)

    s = sub.add_parser("scan")
    s.add_argument("--lib", required=True)
    s.add_argument("--cache", required=True)
    s.add_argument("--fake", action="store_true", help="测试缝：不 import onnxruntime")
    s.add_argument("--force", action="store_true", help="忽略增量，全部重算")
    s.add_argument("--limit", type=int, default=0)
    s.add_argument("--device", choices=("auto", "coreml", "dml", "cpu"), default="auto")
    s.add_argument("--models", default=None, help="模型目录（默认 <cache>/runtime/models）")
    s.add_argument("--cos", type=float, default=DEFAULTS["cos"])
    s.add_argument("--score", type=float, default=DEFAULTS["score"])
    s.set_defaults(func=cmd_scan)

    e = sub.add_parser("edit")
    e.add_argument("--cache", required=True)
    e.add_argument("--op", required=True, choices=("merge", "split", "move"))
    e.add_argument("--src", default="")
    e.add_argument("--dst", default="")
    e.add_argument("--person", default="")
    e.add_argument("--rows", default="")
    e.set_defaults(func=cmd_edit)

    a = ap.parse_args(argv)
    return a.func(a)


if __name__ == "__main__":
    sys.exit(main())
