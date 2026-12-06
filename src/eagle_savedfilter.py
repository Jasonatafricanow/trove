#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_savedfilter —— 已存筛选（Eagle 3.6.11）

改库根 saved-filters.json，形状与 Eagle 一致：**顶层数组**
    [{"id": "...", "name": "...", "rule": {...}}, ...]

Eagle 侧证据（ref/eagle-frontend/app.bundle.js:46882-47100 的 $scope.SavedFilter）：
init 时文件不存在就 writeFileAtomic 写 []，存在就 JSON.parse 后**直接当数组用**
（没有 .savedFilters 包一层）；create() 在「筛选 chip 数为 0 且没有关键词」时直接
return（空筛选不存），否则 push {name, rule}；edit() 只改 name；delete() 按下标
splice；apply() 把 rule 合进 filterRules 并把 keyword 回填搜索框。
**本库的 saved-filters.json 真实样本是 2 字节 {}（不是数组）**，所以读的时候对
非数组 / 坏 JSON 一律当空，写的时候才落成数组。

我方多存一个 id：Eagle 用对象引用寻址（同进程内），我们跨 HTTP 必须有稳定键；
Eagle 读文件时多余字段不影响它。Eagle 写的旧条目（没有 id）在读取时按
legacy-<下标> 现算一个，**不写回**；只有用户真的改到那条时才落盘。

rule 的键 = 我方查询状态里「属于筛选」的那几个（导航位置不存）：
    q          搜索框原文（含 tag:/ext:/w>= 这类前缀语法）
    f          {colors, shapes, star, adv{wMin,hMin,pxMin,sizeMin,sizeMax,dateFrom,dateTo}}
               左键选中的筛选 chip（dateFrom/dateTo 是本地 "YYYY-MM-DD" 串，走 btime 区间）
    ex         {tag, folder, ext, star, colors, shapes, people} 右键排除项
    conditions 条件树（eagle_conditions DSL；落盘前过同一套校验，非法条件直接拒）
不存 view / sf / group / scope / sort —— 那些是「在哪看」，不是「筛什么」。
ex 里也有 tag / folder / ext 键，但语义是「排除这些」（下传成 tag!=X 这类记号），属于筛选。

旧条目兼容只做一层：Eagle 的 rule 用 keyword 装关键词，读取时映射成 q；它的
filterRules 其它字段（颜色/评分等的键名）我方读不懂，不做猜测式还原 —— 用户真去编辑
那条时，该条会被规范化成我方形状。**没被碰到的其它条目按磁盘原文原样写回**，
不会因为一次编辑丢掉读不懂的字段。

写路径与标签同一套：ensure_writable 守卫 → Journal 字节级撤销日志 →
atomic_write_json 原子落盘。文件不存在时 Journal.backup 自己记进 created，
撤销时删掉，所以这里不需要为「第一次创建」写分支。
"""

from __future__ import annotations

import math
import re
from pathlib import Path

from eagle_conditions import validate_conditions
from eagle_core import atomic_write_json, jload, ts_name
from eagle_meta_tx import (OP_SAVEDFILTER_CREATE, OP_SAVEDFILTER_DELETE,
                           OP_SAVEDFILTER_UPDATE, new_id, op_result)
from eagle_write import Journal, ensure_writable

SAVED_FILE = "saved-filters.json"
MAX_FILTERS = 200
MAX_NAME = 60
_ADV_KEYS = ("wMin", "hMin", "pxMin", "sizeMin", "sizeMax")
# 时间维度（A1-1）：与数值 adv 键并列，但值是本地日期串 "YYYY-MM-DD"（前端 input[type=date]）。
_ADV_DATE_KEYS = ("dateFrom", "dateTo")
_DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")


def savedfilter_path(lib) -> Path:
    """库根 saved-filters.json 的绝对路径。"""
    return Path(lib).expanduser().resolve() / SAVED_FILE


# 右键排除项的空形状：与前端 state.js 的 emptyEx() 逐键对应（多存的键读不出来也不该有）
_EX_KEYS_LIST = ("colors", "shapes", "people")
_EX_KEYS_TEXT = ("tag", "folder", "ext")


def _empty_ex() -> dict:
    return {"tag": None, "folder": None, "ext": None, "star": None,
            "colors": [], "shapes": [], "people": []}


def _empty_rule() -> dict:
    return {"q": "", "f": {"colors": [], "shapes": [], "star": None, "adv": {}},
            "ex": _empty_ex(), "conditions": None}


def _num(v):
    """只认正数（bool 不算数字）。"""
    if isinstance(v, bool) or not isinstance(v, (int, float)):
        return None
    # Infinity 也是「正数」，落盘后 JSON 非法（Eagle 读不回来），必须挡掉
    return v if v > 0 and math.isfinite(v) else None


MAX_LIST_VALUES = 50


def _clean_list(v, what: str, strict: bool) -> list:
    """colors / shapes / people 这类多值项：只收字符串或数字；超过 MAX_LIST_VALUES
    时写路径直接报错（不再静默丢用户的第 51 个选择），读路径只能截断降级。"""
    vals = [str(x) for x in v
            if isinstance(x, (str, int, float)) and not isinstance(x, bool)]
    if len(vals) > MAX_LIST_VALUES:
        if strict:
            raise ValueError(f"{what} 最多 {MAX_LIST_VALUES} 项")
        vals = vals[:MAX_LIST_VALUES]
    return vals


def _coerce_rule(rule, strict: bool = True):
    """把任意 rule 收成 {q, f, conditions}。

    strict=True（写路径）：rule 不是对象、或 conditions 非法 → raise ValueError。
    strict=False（读路径）：坏东西一律降级成空值，绝不因为一条坏数据让整个清单读不出来。
    """
    if not isinstance(rule, dict):
        if strict:
            raise ValueError("已存筛选的 rule 必须是对象")
        return None
    out = _empty_rule()
    q = rule.get("q")
    if not isinstance(q, str):
        kw = rule.get("keyword")          # Eagle 旧形状：关键词叫 keyword
        q = kw if isinstance(kw, str) else ""
    out["q"] = q.strip()
    f = rule.get("f")
    if isinstance(f, dict):
        for k in ("colors", "shapes"):
            v = f.get(k)
            if isinstance(v, list):
                out["f"][k] = _clean_list(v, f"f.{k}", strict)
        st = f.get("star")
        if not isinstance(st, bool) and isinstance(st, (int, float)) and 0 <= st <= 5:
            out["f"]["star"] = int(st)
        adv = f.get("adv")
        if isinstance(adv, dict):
            for k in _ADV_KEYS:
                n = _num(adv.get(k))
                if n is not None:
                    out["f"]["adv"][k] = n
            # 日期键只认规范的 YYYY-MM-DD：别的形状（含时间串 / 相对词）一律丢掉，
            # 前端 advTokens() 是按字面拼 btime>= 的，脏值会让筛选静默变成 0 条。
            for k in _ADV_DATE_KEYS:
                v = adv.get(k)
                if isinstance(v, str) and _DATE_RE.match(v.strip()):
                    out["f"]["adv"][k] = v.strip()
    ex = rule.get("ex")
    if isinstance(ex, dict):
        for k in _EX_KEYS_TEXT:
            v = ex.get(k)
            if isinstance(v, str) and v.strip():
                out["ex"][k] = v.strip()
        st = ex.get("star")
        if not isinstance(st, bool) and isinstance(st, (int, float)) and 0 <= st <= 5:
            out["ex"]["star"] = int(st)
        for k in _EX_KEYS_LIST:
            v = ex.get(k)
            if isinstance(v, list):
                out["ex"][k] = _clean_list(v, f"ex.{k}", strict)
    conds = rule.get("conditions")
    if conds:
        if isinstance(conds, dict):      # 兼容单组对象写法，落盘统一成数组
            conds = [conds]
        ok, err = validate_conditions(conds)
        if ok:
            out["conditions"] = conds
        elif strict:
            raise ValueError(f"已存筛选条件非法：{err}")
    return out


def rule_is_empty(rule) -> bool:
    """关键词 / chip / 条件树 / 排除项全空 = 没有可存的筛选（与 Eagle 的 create() 同口径）。"""
    if not isinstance(rule, dict):
        return True
    f = rule.get("f") or {}
    adv = f.get("adv") or {}
    ex = rule.get("ex") or {}
    return not (rule.get("q") or rule.get("conditions") or f.get("colors")
                or f.get("shapes") or f.get("star") is not None or adv
                or ex.get("tag") or ex.get("folder") or ex.get("ext")
                or ex.get("star") is not None or ex.get("colors")
                or ex.get("shapes") or ex.get("people"))


def _read(lib: Path, for_write: bool = False) -> tuple:
    """读成 (raw, items)。

    raw 是磁盘上的**原始数组**（连读不懂的成员一起），写回时按它原样落盘 ——
    一次编辑不该顺手删掉别的条目里读不懂的字段，也不该丢掉数组里的非对象成员。
    items 是 [{id, name, rule(原文), _raw(原始对象引用)}]，_raw 就是 raw 里的同一个对象，
    所以改 items 里的 _raw 就等于改 raw。
    """
    p = savedfilter_path(lib)
    if not p.is_file():
        return [], []
    try:
        data = jload(p)
    except Exception as e:                     # noqa: BLE001 —— 坏 JSON 要能降级
        if for_write:
            # 绝不拿一份读不懂的文件去覆盖：那会把用户的已存筛选直接抹掉。
            raise ValueError(f"{SAVED_FILE} 不是合法 JSON（{e}）；先修好它再保存，本次不写盘")
        return [], []
    if not isinstance(data, list):
        return [], []
    raw = list(data)
    out = []
    for i, e in enumerate(raw):
        if not isinstance(e, dict):
            continue
        fid = e.get("id")
        fid = fid.strip() if isinstance(fid, str) and fid.strip() else f"legacy-{i}"
        name = e.get("name")
        out.append({"id": fid, "name": name.strip() if isinstance(name, str) else "",
                    "rule": e.get("rule") if isinstance(e.get("rule"), dict) else {},
                    "_raw": e})
    return raw, out


def _view(e: dict) -> dict:
    """GET 的对外形状：rule 是规范化后的可执行视图，另带 legacy 标记。"""
    return {"id": e["id"], "name": e["name"],
            "rule": _coerce_rule(e["rule"], strict=False) or _empty_rule(),
            "legacy": e["id"].startswith("legacy-")}


def list_saved_filters(lib) -> list:
    """只读：已存筛选清单。**不写文件**（缺 id 的旧条目也不补写）。"""
    return [_view(e) for e in _read(Path(lib))[1]]


def _commit(lib: Path, raw: list, op: str, journal_dir=None) -> tuple:
    """把原始数组 raw 落盘（只改被改到的那条），返回 (touched, journal 路径)。"""
    p = savedfilter_path(lib)
    jdir = Path(journal_dir) if journal_dir else (lib.parent / "m2-journal")
    jdir.mkdir(parents=True, exist_ok=True)
    journal = Journal(jdir / f"{ts_name()}-{op}.json")
    journal.backup(p, lib)                     # 不存在 → 记 created，撤销时删掉
    atomic_write_json(raw, p)
    touched = [SAVED_FILE]
    return touched, str(journal.save(lib, op, touched))


def _check_name(name) -> str:
    name = (name or "").strip()
    if not name:
        raise ValueError("已存筛选名不能为空")
    if len(name) > MAX_NAME:
        raise ValueError(f"已存筛选名最多 {MAX_NAME} 个字符")
    return name


def savedfilter_create(lib, name, rule, journal_dir=None, force: bool = False) -> dict:
    """新建一条已存筛选。空筛选（关键词/chip/条件树全无）与 Eagle 一样直接拒。"""
    lib = Path(lib).expanduser().resolve()
    ensure_writable(lib, force=force)
    name = _check_name(name)
    norm = _coerce_rule(rule, strict=True)
    if rule_is_empty(norm):
        raise ValueError("当前没有可保存的筛选（关键词 / 筛选 chip / 条件树至少要有一个）")
    raw, items = _read(lib, for_write=True)
    if len(items) >= MAX_FILTERS:
        raise ValueError(f"已存筛选最多 {MAX_FILTERS} 条")
    fid = new_id({e["id"] for e in items})
    raw.append({"id": fid, "name": name, "rule": norm})
    touched, jp = _commit(lib, raw, OP_SAVEDFILTER_CREATE, journal_dir)
    return op_result(updated=1, journal=jp, touched=touched, notes=[],
                     ids=[fid], result={"id": fid, "name": name, "count": len(items)})


def savedfilter_update(lib, fid, patch, journal_dir=None, force: bool = False) -> dict:
    """改一条已存筛选（patch 只认 name / rule；没给的字段不动）。"""
    lib = Path(lib).expanduser().resolve()
    ensure_writable(lib, force=force)
    if not isinstance(patch, dict):
        raise ValueError("patch 必须是对象")
    fid = str(fid or "").strip()
    raw, items = _read(lib, for_write=True)
    node = next((e for e in items if e["id"] == fid), None)
    if node is None:
        raise ValueError(f"已存筛选不存在：{fid}")
    changed = False
    if patch.get("name") is not None:
        nm = _check_name(patch.get("name"))
        if node["name"] != nm:
            node["_raw"]["name"] = node["name"] = nm
            changed = True
    if patch.get("rule") is not None:
        norm = _coerce_rule(patch.get("rule"), strict=True)
        if rule_is_empty(norm):
            raise ValueError("当前没有可保存的筛选（关键词 / 筛选 chip / 条件树至少要有一个）")
        if node["rule"] != norm:
            node["rule"] = node["_raw"]["rule"] = norm
            changed = True
    if str(node["_raw"].get("id") or "").strip() != fid:
        node["_raw"]["id"] = fid                # 旧条目缺 id / id 不对时补正
        changed = True
    if not changed:
        return op_result(updated=0, journal=None, touched=[], notes=["没有字段变化，未写盘"],
                         ids=[fid], result={"id": fid, "name": node["name"]})
    touched, jp = _commit(lib, raw, OP_SAVEDFILTER_UPDATE, journal_dir)
    return op_result(updated=1, journal=jp, touched=touched, notes=[],
                     ids=[fid], result={"id": fid, "name": node["name"]})


def savedfilter_delete(lib, fid, journal_dir=None, force: bool = False) -> dict:
    """删一条已存筛选。"""
    lib = Path(lib).expanduser().resolve()
    ensure_writable(lib, force=force)
    fid = str(fid or "").strip()
    raw, items = _read(lib, for_write=True)
    node = next((e for e in items if e["id"] == fid), None)
    if node is None:
        raise ValueError(f"已存筛选不存在：{fid}")
    raw.remove(node["_raw"])
    touched, jp = _commit(lib, raw, OP_SAVEDFILTER_DELETE, journal_dir)
    return op_result(updated=1, journal=jp, touched=touched, notes=[],
                     ids=[fid], result={"id": fid, "name": node["name"]})
