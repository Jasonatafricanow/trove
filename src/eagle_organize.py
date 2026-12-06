#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""eagle_organize —— 库元数据组织操作的聚合重导出入口。"""

from __future__ import annotations

from eagle_folder import (  # noqa: F401
    FOLDER_ORDER_BY,
    folder_create,
    folder_delete,
    folder_move,
    folder_rename,
    folder_scope_ids,
    folder_set_order_by,
    folder_sort,
)
from eagle_item_write import tag_set  # noqa: F401
from eagle_meta_tx import (  # noqa: F401
    ALL_OPS,
    RESULT_KEYS,
    meta_apply,
    new_id,
    normalize_result,
    op_result,
)
from eagle_savedfilter import (  # noqa: F401
    list_saved_filters,
    savedfilter_create,
    savedfilter_delete,
    savedfilter_update,
)
from eagle_smartfolder import (  # noqa: F401
    smartfolder_create,
    smartfolder_delete,
    smartfolder_update,
    validate_conditions_or_raise,
)
from eagle_tag import (  # noqa: F401
    library_tags,
    tag_delete,
    tag_merge,
    tag_rename,
    tag_usage,
)
from eagle_taggroup import (  # noqa: F401
    taggroup_create,
    taggroup_delete,
    taggroup_list,
    taggroup_update,
)

__all__ = [
    "folder_create", "new_id",
    "folder_rename", "folder_scope_ids", "folder_delete", "folder_move",
    "folder_sort", "folder_set_order_by", "FOLDER_ORDER_BY",
    "smartfolder_create", "smartfolder_update", "smartfolder_delete",
    "validate_conditions_or_raise",
    "tag_rename", "tag_merge", "tag_delete", "tag_set", "library_tags", "tag_usage",
    "savedfilter_create", "savedfilter_update", "savedfilter_delete", "list_saved_filters",
    "taggroup_create", "taggroup_update", "taggroup_delete", "taggroup_list",
    "meta_apply", "op_result", "normalize_result", "RESULT_KEYS", "ALL_OPS",
]
