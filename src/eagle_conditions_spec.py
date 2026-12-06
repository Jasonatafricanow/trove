"""条件 DSL 的规范层 —— 属性表、方法集合、校验与默认值。

eagle_conditions 按职责拆出来的一层（机械等价重构，行为不变）：

  * 属性/方法/单位登记表 PROPERTY_RULES 与方法集合常量
  * validate_rule / validate_conditions：写入前的 DSL 校验
  * OPTION_LABELS / _METHOD_CN 与 option_label / method_label：中文显示名
  * fields_meta：给前端条件构建器的属性清单
  * default_rule：新建规则的默认值
  * 内部归一化 _canon / _rule_def

本模块只依赖标准库。求值在 eagle_conditions_match，文字描述在
eagle_conditions_text；对外请继续从 eagle_conditions（重导出入口）取名字。
"""

from __future__ import annotations


# ---------------------------------------------------------------- 方法集合
# 出处：Eagle app/js/plugin/handlers/smart-folder-rules.js
STRING_METHODS = ("equal", "startWith", "endWith", "contain", "uncontain",
                  "empty", "not-empty", "regex")
NUMERIC_METHODS = ("=", ">=", "<=", ">", "<", "between")
DATE_METHODS = ("on", "before", "after", "between", "within")
SET_METHODS = ("union", "intersection", "equal", "identity", "empty", "not-empty")

# 这些方法不需要值（Eagle 的 noValueMethods）
NO_VALUE_METHODS = frozenset(("empty", "not-empty", "grayscale"))

MAX_CONDITIONS = 30
MAX_RULES = 30
MAX_ABS_NUMBER = 1e15       # 数值条件值的量级上限（JS 安全整数附近）

# ---------------------------------------------------------------- 属性表
# field: 在我们 item 元数据里的字段名（None 表示要特殊处理）
# unsupported: 我们的库里没有这个数据（Eagle 有），求值恒为 False，UI 里会标灰
PROPERTY_RULES: dict[str, dict] = {
    "name":       {"label": "标题", "kind": "string", "methods": STRING_METHODS,
                   "valueType": "string", "field": "name"},
    "url":        {"label": "链接", "kind": "string", "methods": STRING_METHODS,
                   "valueType": "string", "field": "url"},
    "annotation": {"label": "注释", "kind": "string", "methods": STRING_METHODS,
                   "valueType": "string", "field": "annotation"},
    "folderName": {"label": "文件夹名", "kind": "string", "methods": STRING_METHODS,
                   "valueType": "string", "field": None},
    "comments":   {"label": "评论", "kind": "string", "methods": STRING_METHODS,
                   "valueType": "string", "field": "comments", "unsupported": True},
    # 相机：值来自**库外** EXIF 索引（eagle_exif 解析原图，eagle_library.load_items
    # 注入的 _exif_camera）。解析不出 / 没接索引 → 字段缺席 → 恒不命中，与 person 的
    # _people 同一套做法，match_rule 一行都不用改。
    "camera":     {"label": "相机", "kind": "string", "methods": STRING_METHODS,
                   "valueType": "string", "field": "_exif_camera"},

    "width":      {"label": "宽度", "kind": "number", "methods": NUMERIC_METHODS,
                   "valueType": "number_pair", "field": "width"},
    "height":     {"label": "高度", "kind": "number", "methods": NUMERIC_METHODS,
                   "valueType": "number_pair", "field": "height"},
    "fileSize":   {"label": "文件大小", "kind": "number", "methods": NUMERIC_METHODS,
                   "valueType": "number_pair", "field": "size",
                   "unit": ("kb", "mb"), "unitDefault": "mb"},
    "duration":   {"label": "时长", "kind": "number", "methods": NUMERIC_METHODS,
                   "valueType": "number_pair", "field": "duration",
                   "unit": ("s", "m", "h"), "unitDefault": "s"},
    "bpm":        {"label": "BPM", "kind": "number", "methods": NUMERIC_METHODS,
                   "valueType": "number_pair", "field": "bpm", "unsupported": True},
    # ISO / 光圈 / 焦距 / 快门：同样是 EXIF 派生值。口径在 eagle_exif.read_exif 里
    # 归一：ISO 是整数；光圈是 FNumber 本身（f/1.8 → 1.8）；焦距是毫米数（35mm → 35）；
    # **快门是秒**（1/250 → 0.004），所以比较值按秒写。
    "iso":        {"label": "ISO", "kind": "number", "methods": NUMERIC_METHODS,
                   "valueType": "number_pair", "field": "_exif_iso"},
    "aperture":   {"label": "光圈", "kind": "number", "methods": NUMERIC_METHODS,
                   "valueType": "number_pair", "field": "_exif_aperture"},
    "focalLength": {"label": "焦距", "kind": "number", "methods": NUMERIC_METHODS,
                    "valueType": "number_pair", "field": "_exif_focalLength"},
    "shutter":    {"label": "快门", "kind": "number", "methods": NUMERIC_METHODS,
                   "valueType": "number_pair", "field": "_exif_shutter"},

    "createTime": {"label": "创建日期", "kind": "date", "methods": DATE_METHODS,
                   "valueType": "number_pair", "field": "btime"},
    "btime":      {"label": "添加日期", "kind": "date", "methods": DATE_METHODS,
                   "valueType": "number_pair", "field": "btime"},
    "mtime":      {"label": "修改日期", "kind": "date", "methods": DATE_METHODS,
                   "valueType": "number_pair", "field": "mtime"},
    "timestamp":  {"label": "时间戳", "kind": "date", "methods": DATE_METHODS,
                   "valueType": "number_pair", "field": "mtime"},

    "tags":       {"label": "标签", "kind": "set", "methods": SET_METHODS,
                   "valueType": "string_array", "field": "tags"},
    "folders":    {"label": "文件夹", "kind": "set", "methods": SET_METHODS,
                   "valueType": "string_array", "field": "folders"},
    # 人物：值来自**库外**人脸索引（eagle_library.load_items 注入的 _people），
    # 没建索引时集合为空 → 恒不命中。求值走 _match_set，match_rule 一行都不用改。
    "person":     {"label": "人物", "kind": "set", "methods": SET_METHODS,
                   "valueType": "string_array", "field": "_people"},

    "type":       {"label": "类型", "kind": "enum", "methods": ("equal", "unequal"),
                   "valueType": "string", "field": "ext", "options": (
                       "video", "audio", "font", "image", "office", "raw", "url",
                       "jpg", "jpeg", "png", "gif", "svg", "psd", "ai", "pdf",
                       "bmp", "ico", "tif", "webp", "avif")},
    "rating":     {"label": "评分", "kind": "enum", "methods": ("equal", "unequal", "contain"),
                   "valueType": "string", "field": "star",
                   "options": ("none", "1", "2", "3", "4", "5")},
    "shape":      {"label": "形状", "kind": "enum", "methods": ("equal", "unequal"),
                   "valueType": "string", "field": None,
                   "options": ("landscape", "portrait", "square",
                               "panoramic-landscape", "panoramic-portrait", "custom"),
                   "extra": (("width", "number"), ("height", "number"))},
    "color":      {"label": "颜色", "kind": "color",
                   "methods": ("similar", "accuracy", "grayscale"),
                   "valueType": "string", "field": "palettes"},
    "fontActivated": {"label": "字体已激活", "kind": "enum",
                      "methods": ("activate", "deactivate"), "valueType": None,
                      "field": None, "unsupported": True},
}


# Eagle 自己的属性名是 type（值域里装的是扩展名），我们旧的查询 token 语言
# 里叫 ext（`ext:jpg`）。两个名字都收，统一归一到 type，免得写规则的人记两套。
PROPERTY_ALIASES = {"ext": "type"}


def _canon(prop):
    """把别名归一成规范属性名。非字符串原样返回，交给 _rule_def 判「不认识」。"""
    if not isinstance(prop, str):
        return prop
    return PROPERTY_ALIASES.get(prop, prop)


# ---------------------------------------------------------------- 校验
def _rule_def(prop: str) -> dict | None:
    # 非字符串（JSON 数组/对象/数字）不能拿去做 dict 键：list/dict 不可哈希会抛
    # TypeError 逃出只捕 ValueError 的调用方，HTTP 落 500；这里直接判「不认识」，
    # 与 _canon 的意图配套（t-verify 报告的 d2 P2 部分修）。
    if not isinstance(prop, str):
        return None
    return PROPERTY_RULES.get(_canon(prop))


def validate_rule(rule: dict) -> tuple[bool, str]:
    """返回 (是否合法, 错误信息)。照 Eagle 的 validateRule 走一遍。"""
    if not isinstance(rule, dict):
        return False, "规则必须是对象"
    prop = rule.get("property")
    d = _rule_def(prop)
    if d is None:
        return False, f"不认识的属性：{prop}"
    method = rule.get("method")
    if method not in d["methods"]:
        return False, f"{d['label']} 不支持方法 {method}"
    if method in NO_VALUE_METHODS:
        return True, ""
    if d["valueType"] is None:
        return True, ""
    val = rule.get("value")
    if val is None:
        return False, f"{d['label']} 需要一个值"
    vt = d["valueType"]
    if vt == "string":
        if not isinstance(val, str):
            return False, f"{d['label']} 的值必须是字符串"
    elif vt == "number_pair":
        if isinstance(val, (int, float)) and not isinstance(val, bool):
            val = [val]
        if not isinstance(val, list) or not val:
            return False, f"{d['label']} 的值必须是数字数组"
        if method == "between" and len(val) < 2:
            return False, f"{d['label']} 的 between 需要两个数字"
        for x in val:
            if isinstance(x, bool) or not isinstance(x, (int, float)):
                return False, f"{d['label']} 的值里出现非数字：{x!r}"
            if not -MAX_ABS_NUMBER <= x <= MAX_ABS_NUMBER:
                # 超大整数会在求值时 float() 溢出，必须在校验层拒掉（400 而不是 500）
                return False, f"{d['label']} 的值超出范围：{x!r}"
    elif vt == "string_array":
        if not isinstance(val, list) or any(not isinstance(x, str) for x in val):
            return False, f"{d['label']} 的值必须是字符串数组"
    unit = d.get("unit")
    if unit:
        u = rule.get("unit") or d.get("unitDefault") or unit[0]
        if u not in unit:
            return False, f"{d['label']} 的单位只能是 {'/'.join(unit)}"
    extra = d.get("extra")
    if extra:
        for fname, ftype in extra:
            if rule.get("value") == "custom" and fname in ("width", "height"):
                if fname not in rule:
                    return False, "自定义形状需要宽高"
                if isinstance(rule[fname], bool) or not isinstance(rule[fname], (int, float)):
                    return False, f"{fname} 必须是数字"
    return True, ""


def validate_conditions(conditions) -> tuple[bool, str]:
    """整棵条件树的校验：条数上限、match / boolean 取值、每条规则。"""
    if isinstance(conditions, dict):
        conditions = [conditions]
    if not isinstance(conditions, list) or not conditions:
        return False, "条件不能为空"
    if len(conditions) > MAX_CONDITIONS:
        return False, f"条件最多 {MAX_CONDITIONS} 组"

    def walk(cond, depth: int) -> tuple[bool, str]:
        if depth > 8:
            return False, "嵌套层级太深（最多 8 层）"
        if not isinstance(cond, dict):
            return False, "条件必须是对象"
        rules = cond.get("rules")
        if not isinstance(rules, list) or not rules:
            return False, "条件里至少要有一条规则"
        if len(rules) > MAX_RULES:
            return False, f"每组最多 {MAX_RULES} 条规则"
        if cond.get("match") not in ("AND", "OR"):
            return False, 'match 只能是 "AND" 或 "OR"'
        boolean = cond.get("boolean", "TRUE")
        if boolean not in ("TRUE", "FALSE"):
            return False, 'boolean 只能是 "TRUE" 或 "FALSE"'
        for r in rules:
            if isinstance(r, dict) and "rules" in r:      # 嵌套组
                ok, err = walk(r, depth + 1)
                if not ok:
                    return False, err
                continue
            ok, err = validate_rule(r)
            if not ok:
                return False, err
        return True, ""

    for c in conditions:
        ok, err = walk(c, 0)
        if not ok:
            return False, err
    return True, ""


# 枚举型属性的取值 → 中文。前端下拉和 describe() 共用这一份，
# 免得同一批取值在两处各写一遍、改一处漏一处。
OPTION_LABELS: dict[str, dict[str, str]] = {
    "type": {
        "video": "视频", "audio": "音频", "font": "字体", "image": "图片",
        "office": "办公文档", "raw": "相机原始", "url": "网页",
        "jpg": "JPG", "jpeg": "JPEG", "png": "PNG", "gif": "GIF", "svg": "SVG",
        "psd": "PSD", "ai": "AI", "pdf": "PDF", "bmp": "BMP", "ico": "ICO",
        "tif": "TIFF", "webp": "WebP", "avif": "AVIF",
    },
    "rating": {"none": "未评分", "1": "★1", "2": "★2", "3": "★3", "4": "★4", "5": "★5"},
    "shape": {
        "landscape": "横图", "portrait": "竖图", "square": "方图",
        "panoramic-landscape": "全景横", "panoramic-portrait": "全景竖", "custom": "自定义比例",
    },
}


_METHOD_CN = {
    "equal": "等于", "unequal": "不等于", "startWith": "开头是", "endWith": "结尾是",
    "contain": "包含", "uncontain": "不包含", "empty": "为空", "not-empty": "不为空",
    "regex": "匹配正则", "=": "=", ">=": "≥", "<=": "≤", ">": ">", "<": "<",
    "between": "介于", "on": "当天", "before": "早于", "after": "晚于", "within": "最近",
    "union": "有任意", "intersection": "全包含", "identity": "完全不含",
    "similar": "接近", "accuracy": "精确接近", "grayscale": "是灰度",
    "activate": "已激活", "deactivate": "未激活",
}


def option_label(prop: str, value) -> str:
    """枚举取值的显示名；没有登记就原样返回。"""
    return OPTION_LABELS.get(prop, {}).get(str(value), str(value))


def method_label(method: str) -> str:
    """方法（操作符）的中文名；没有登记就原样返回。"""
    return _METHOD_CN.get(method, method)


def fields_meta() -> list[dict]:
    """给前端条件构建器用的属性清单（含中文标签、方法、选项、默认值）。"""
    out = []
    for prop, d in PROPERTY_RULES.items():
        out.append({
            "property": prop,
            "label": d["label"],
            "kind": d["kind"],
            "methods": list(d["methods"]),
            "valueType": d["valueType"],
            "options": list(d.get("options") or []),
            "unit": list(d.get("unit") or []),
            "unitDefault": d.get("unitDefault"),
            "unsupported": bool(d.get("unsupported")),
            "noValueMethods": sorted(m for m in d["methods"] if m in NO_VALUE_METHODS),
            # 前端点「＋规则」时直接用这个，保证新建出来的规则本身合法
            "default": default_rule(prop),
            "optionLabels": dict(OPTION_LABELS.get(prop, {})),
            # 方法下拉的中文名。前端不自己维护一张操作符对照表，
            # 免得后端加了方法、前端还显示成裸 token。
            "methodLabels": {m: method_label(m) for m in d["methods"]},
        })
    return out


# ---------------------------------------------------------------- 默认值
def default_rule(prop: str) -> dict:
    """新建规则时给的默认值（照 Eagle 的 changeProperty 抄的默认值）。

    唯一的例外是日期：Eagle 新建日期规则时给的是 `before` + 空数组，那是它
    UI 上的中间态，它自己的 validateRule 也会判「需要至少一个数字」。我们这里
    直接给 `within` + [30]，既是合法规则，也是用户真正想要的那个意思（最近 30 天）。
    """
    prop = _canon(prop)
    d = _rule_def(prop) or PROPERTY_RULES["name"]
    kind = d["kind"]
    rule = {"property": prop}
    if prop == "width" or prop == "height":
        rule.update(method=">", value=[480, 0])
    elif prop == "fileSize":
        rule.update(method=">", value=[1, 0], unit="mb")
    elif prop == "duration":
        rule.update(method="<=", value=[30, 0], unit="s")
    elif prop == "bpm":
        rule.update(method=">=", value=[160, 0])
    elif prop == "iso":
        rule.update(method=">", value=[100, 0])
    elif prop == "aperture":
        rule.update(method=">", value=[3.5, 0])
    elif prop == "focalLength":
        rule.update(method=">", value=[20.0, 0])
    elif prop == "shutter":
        # 归一成秒后 1/100 秒 = 0.01（Eagle 写的 100 是「1/100 秒」的意思）
        rule.update(method=">", value=[0.01, 0])
    elif kind == "date":
        rule.update(method="within", value=[30])
    elif kind == "set":
        rule.update(method="intersection", value=[])
    elif prop == "color":
        rule.update(method="similar", value="#0087EF")
    elif prop == "shape":
        rule.update(method="equal", value="landscape")
    elif prop == "rating":
        rule.update(method="equal", value="5")
    elif prop == "type":
        rule.update(method="equal", value="video")
    elif prop == "fontActivated":
        rule.update(method="activate")
    elif kind == "number":
        rule.update(method=">", value=[0, 0])
    else:
        rule.update(method="contain", value="")
    return rule
