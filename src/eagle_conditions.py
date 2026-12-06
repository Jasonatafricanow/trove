#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_conditions —— 条件 DSL 的聚合重导出入口。"""

from __future__ import annotations

from eagle_conditions_match import (  # noqa: F401
    compile_conditions,
    match_condition,
    match_rule,
    matches,
)
from eagle_conditions_spec import (  # noqa: F401
    DATE_METHODS,
    MAX_CONDITIONS,
    MAX_RULES,
    NO_VALUE_METHODS,
    NUMERIC_METHODS,
    OPTION_LABELS,
    PROPERTY_ALIASES,
    PROPERTY_RULES,
    SET_METHODS,
    STRING_METHODS,
    default_rule,
    fields_meta,
    method_label,
    option_label,
    validate_conditions,
    validate_rule,
)
from eagle_conditions_text import (  # noqa: F401
    count_rules,
    describe,
    unsupported_properties,
)
from eagle_types import (  # noqa: F401
    COLOR_ACCURACY,
    COLOR_CHANNEL_GUARD,
    COLOR_MAIN_RATIO,
    COLOR_SIMILAR,
    TYPE_SETS,
    color_near_rgb,
    is_grayscale_rgb,
    local_date_of,
    palette_color,
    shape_of,
)
