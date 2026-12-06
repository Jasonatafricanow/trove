#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""通用 action CLI —— 从 src/eagle_action_registry.py 派生（P1-7「一份定义派生多端」的 CLI 腿）。

    python -X utf8 tools/action.py --list
    python -X utf8 tools/action.py --lib <库> folder.create --param name=新组
    python -X utf8 tools/action.py --lib <库> folder.create --param name=新组 --write
    python -X utf8 tools/action.py --lib <库> tag.set --json '{"iid":"...","tags":["a"]}' --write
    python -X utf8 tools/action.py --lib <库> trash.empty --write

写 action 默认只预览（打印 would_change，一个字节都不写）；--write 才落盘。参数校验 /
journal / 撤销与 HTTP（POST /api/action）和 MCP 写工具同源：三者都调
eagle_action_engine.run_action，各自不再维护一份参数表。
"""
from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "src"))

import eagle_action_engine as eae  # noqa: E402
import eagle_action_registry as ear  # noqa: E402


def parse_value(raw: str, type_str: str):
    """把命令行文本拧成注册表声明的类型（bool/int/float/dict/list，其余按字符串）。

    list 允许两种写法：JSON（[a,b]）或逗号分隔（a,b）—— 后者是给 Chinese/空格
    参数用的，省得每次都转义引号。
    """
    t = str(type_str or "str").split("|")[0].strip()
    if t == "bool":
        return raw.strip().lower() in ("1", "true", "yes", "y", "on")
    if t == "int":
        return int(raw)
    if t == "float":
        return float(raw)
    if t == "dict":
        return json.loads(raw)
    if t == "list" or t.startswith("list["):
        s = raw.strip()
        if s[:1] in ("[", "{"):
            return json.loads(s)
        return [x.strip() for x in raw.split(",") if x.strip()]
    return raw


def build_params(spec: dict, pairs, js=None) -> dict:
    """--json 打底、--param 覆盖；未知键在这里就报错（run_action 的校验兜底不变）。"""
    out = {}
    if js:
        got = json.loads(js)
        if not isinstance(got, dict):
            raise ValueError("--json 必须是一个对象")
        out.update(got)
    for item in pairs or ():
        if "=" not in item:
            raise ValueError("--param 要写 k=v：%r" % item)
        k, _, v = item.partition("=")
        if k not in spec:
            raise ValueError("未知参数 %r（可用：%s）" % (k, ", ".join(sorted(spec))))
        out[k] = parse_value(v, spec[k].get("type"))
    return out


def print_table() -> int:
    rows = ear.list_actions()
    for a in rows:
        ps = ", ".join("%s%s:%s" % (n, "*" if s.get("required") else "", s.get("type"))
                       for n, s in sorted(a["params"].items()))
        print("%-24s %s  %s" % (a["name"], "写" if a["needs_write"] else "读", a["doc"]))
        if ps:
            print("    " + ps)
    print("\n共 %d 条（写 %d / 读 %d）；参数带 * 是必填"
          % (len(rows), sum(1 for a in rows if a["needs_write"]),
             sum(1 for a in rows if not a["needs_write"])))
    return 0


def main(argv=None) -> int:
    argv = list(sys.argv if argv is None else argv)
    ap = argparse.ArgumentParser(description="通用 action CLI（注册表单一定义，默认只预览）")
    ap.add_argument("action", nargs="?", help="action 名，如 folder.create")
    ap.add_argument("--lib", help="库路径")
    ap.add_argument("--param", action="append", default=[], metavar="K=V",
                    help="参数，可重复；类型按注册表拧")
    ap.add_argument("--json", help="参数对象（JSON），与 --param 合并（--param 优先）")
    ap.add_argument("--write", action="store_true", help="真写库（写 action 默认只预览）")
    ap.add_argument("--list", action="store_true", help="列出全部 action 后退出")
    args = ap.parse_args(argv[1:])

    if args.list:
        return print_table()
    if not args.action:
        ap.error("要么给 --list，要么给 action 名")
    if not args.lib:
        ap.error("执行 action 需要 --lib")
    lib = Path(args.lib).expanduser().resolve()
    if not (lib / "metadata.json").is_file() or not (lib / "images").is_dir():
        print("不是 Eagle 库（缺 metadata.json 或 images/）：%s" % lib, file=sys.stderr)
        return 2
    try:
        a = ear.get_action(args.action)
    except KeyError as e:
        print(str(e).strip("'"), file=sys.stderr)
        return 2
    try:
        params = build_params(a["params"], args.param, args.json)
    except ValueError as e:
        print(e, file=sys.stderr)
        return 2
    dry = bool(a["needs_write"]) and not args.write
    try:
        r = eae.run_action(args.action, lib, params=params, dry_run=dry)
    except KeyError as e:
        print(str(e).strip("'"), file=sys.stderr)
        return 2
    except ValueError as e:
        print(e, file=sys.stderr)
        return 2
    except Exception as e:  # noqa: BLE001
        print("%s: %s" % (type(e).__name__, e), file=sys.stderr)
        return 1
    data = dict(r) if isinstance(r, dict) else {"result": r}
    data["action"] = args.action
    data["dry_run"] = dry
    print(json.dumps(data, ensure_ascii=False, indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main())
