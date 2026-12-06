//! Thin C-ABI layout & view-meta wrappers for `trove-ffi`.
//!
//! All 500k hot-path layout computation (masonry / grid / justified / list / lenses)
//! and CSR spatial bucketing live in `trove_core::layout` (compiled at `opt-level = "s"`)
//! while `trove-ffi` remains at `opt-level = "z"` for compact bundle size (`<= 25.0 MiB` soft budget).

use serde_json::Value;
use std::cell::RefCell;
use std::collections::{HashMap, HashSet};
use std::ffi::CString;
use std::os::raw::c_char;

pub use trove_core::layout::{
    TroveCardRect, TroveCardRectV4, TroveLayoutParamsV3, TroveLayoutSummaryV4,
};
use trove_core::layout::{
    compute_layout_v3, compute_layout_v3_rungs, compute_layout_v4_with_sections, ComputedLayoutV3,
    ComputedSectionHeaderV4,
};

use crate::{cstr_opt, ffi_guard, TroveLib, TroveQuery};

thread_local! {
    static LAST_V4_SECTIONS: RefCell<Option<(usize, Vec<ComputedSectionHeaderV4>)>> =
        const { RefCell::new(None) };
}

pub(crate) fn last_v4_sections_for_lib(lib_ptr: usize) -> Vec<ComputedSectionHeaderV4> {
    LAST_V4_SECTIONS.with(|slot| {
        let borrow = slot.borrow();
        match borrow.as_ref() {
            Some((ptr, secs)) if *ptr == lib_ptr => secs.clone(),
            _ => Vec::new(),
        }
    })
}

#[repr(C)]
#[derive(Debug, Clone, Copy)]
pub struct TroveSectionHeader {
    pub key_ptr: *const c_char,
    pub label_ptr: *const c_char,
    pub y: f32,
    pub h: f32,
    pub item_count: u32,
    pub first_rect_idx: u32,
    pub collapsed: u8,
    pub _pad: [u8; 7],
}

#[repr(C)]
pub struct TroveLayoutResult {
    pub rects: *const TroveCardRect,
    pub len: usize,
    pub total_height: f32,
    pub cols: u32,
    pub bucket_h: f32,
    pub bucket_offsets: *const u32,
    pub bucket_indices: *const u32,
    pub bucket_count: u32,
    pub bucket_indices_len: usize,
    pub sections: *const TroveSectionHeader,
    pub section_count: usize,
    pub item_to_rect_pos: *const u32,
    pub item_to_rect_len: usize,
}

#[repr(C)]
struct OwnedLayout {
    result: TroveLayoutResult,
    _backing: Box<[TroveCardRect]>,
    _bucket_offsets: Box<[u32]>,
    _bucket_indices: Box<[u32]>,
    _sections: Box<[TroveSectionHeader]>,
    _section_strings: Vec<CString>,
    _item_to_rect_pos: Box<[u32]>,
}

fn pack_computed_layout_v3(computed: ComputedLayoutV3) -> *mut TroveLayoutResult {
    let mut sections = Vec::with_capacity(computed.sections.len());
    let mut section_strings = Vec::with_capacity(computed.sections.len() * 2);
    for s in computed.sections {
        let kc = CString::new(s.key.as_str()).unwrap_or_else(|_| CString::new("group").unwrap());
        let lc = CString::new(s.label.as_str()).unwrap_or_else(|_| CString::new("").unwrap());
        let key_ptr = kc.as_ptr();
        let label_ptr = lc.as_ptr();
        section_strings.push(kc);
        section_strings.push(lc);
        sections.push(TroveSectionHeader {
            key_ptr,
            label_ptr,
            y: s.y,
            h: s.h,
            item_count: s.item_count,
            first_rect_idx: s.first_rect_idx,
            collapsed: s.collapsed,
            _pad: [0; 7],
        });
    }

    let rects_ptr = computed.rects.as_ptr();
    let rects_len = computed.rects.len();
    let bucket_offsets_ptr = computed.bucket_offsets.as_ptr();
    let bucket_indices_ptr = computed.bucket_indices.as_ptr();
    let bucket_indices_len = computed.bucket_indices.len();
    let item_to_rect_pos = if computed.item_to_rect_pos.is_empty() {
        std::ptr::null()
    } else {
        computed.item_to_rect_pos.as_ptr()
    };
    let item_to_rect_len = computed.item_to_rect_pos.len();
    let sec_slice = sections.into_boxed_slice();
    let sec_ptr = if sec_slice.is_empty() {
        std::ptr::null()
    } else {
        sec_slice.as_ptr()
    };
    let sec_len = sec_slice.len();

    let owned = Box::new(OwnedLayout {
        result: TroveLayoutResult {
            rects: rects_ptr,
            len: rects_len,
            total_height: computed.total_height,
            cols: computed.cols,
            bucket_h: computed.bucket_h,
            bucket_offsets: bucket_offsets_ptr,
            bucket_indices: bucket_indices_ptr,
            bucket_count: computed.bucket_count,
            bucket_indices_len,
            sections: sec_ptr,
            section_count: sec_len,
            item_to_rect_pos,
            item_to_rect_len,
        },
        _backing: computed.rects,
        _bucket_offsets: computed.bucket_offsets,
        _bucket_indices: computed.bucket_indices,
        _sections: sec_slice,
        _section_strings: section_strings,
        _item_to_rect_pos: computed.item_to_rect_pos,
    });
    Box::into_raw(owned) as *mut TroveLayoutResult
}

fn parse_stacks_json(sj_opt: Option<&str>) -> (HashMap<String, u16>, HashSet<String>) {
    let mut stack_counts: HashMap<String, u16> = HashMap::new();
    let mut hidden_ids: HashSet<String> = HashSet::new();
    if let Some(sj) = sj_opt {
        if let Ok(v) = serde_json::from_str::<Value>(sj) {
            if let Some(obj) = v.get("counts").and_then(|x| x.as_object()) {
                for (k, c) in obj {
                    if let Some(n) = c.as_u64() {
                        stack_counts.insert(k.clone(), n.min(u16::MAX as u64) as u16);
                    }
                }
            }
            if let Some(arr) = v.get("hidden").and_then(|x| x.as_array()) {
                for x in arr {
                    if let Some(id) = x.as_str() {
                        hidden_ids.insert(id.to_string());
                    }
                }
            }
        }
    }
    (stack_counts, hidden_ids)
}

fn parse_triage_json(tj_opt: Option<&str>) -> HashMap<String, u8> {
    if let Some(tj) = tj_opt {
        if let Ok(m) = serde_json::from_str::<HashMap<String, u8>>(tj) {
            return m;
        }
    }
    HashMap::new()
}

#[no_mangle]
pub extern "C" fn trove_lib_set_view_meta_json(
    lib: *mut TroveLib,
    collapsed_groups_json_utf8: *const c_char,
    stacks_json_utf8: *const c_char,
    triage_json_utf8: *const c_char,
) -> u64 {
    ffi_guard(0, || {
        if lib.is_null() {
            return 0;
        }
        let handle = unsafe { &*lib };
        let collapsed_groups: HashSet<String> = cstr_opt(collapsed_groups_json_utf8)
            .and_then(|s| serde_json::from_str::<Vec<String>>(s).ok())
            .map(|v| v.into_iter().collect())
            .unwrap_or_default();
        let (stack_counts, hidden_ids) = parse_stacks_json(cstr_opt(stacks_json_utf8));
        let triage_map = parse_triage_json(cstr_opt(triage_json_utf8));
        let mut vm = handle.write_view_meta();
        vm.collapsed_groups = collapsed_groups;
        vm.stack_counts = stack_counts;
        vm.hidden_ids = hidden_ids;
        vm.triage_map = triage_map;
        vm.meta_rev = vm.meta_rev.wrapping_add(1);
        vm.meta_rev
    })
}

#[no_mangle]
pub extern "C" fn trove_layout_compute_v3(
    lib: *const TroveLib,
    q: *const TroveQuery,
    params: *const TroveLayoutParamsV3,
) -> *mut TroveLayoutResult {
    ffi_guard(std::ptr::null_mut(), || {
        if lib.is_null() || q.is_null() || params.is_null() {
            return std::ptr::null_mut();
        }
        let handle = unsafe { &*lib };
        let qry = unsafe { &*q };
        let p = unsafe { &*params };
        let l = handle.read_lib();
        let vm = handle.read_view_meta();
        let computed = compute_layout_v3(
            &l,
            &qry.indices,
            qry.max_idx,
            &vm.collapsed_groups,
            &vm.hidden_ids,
            &vm.stack_counts,
            &vm.triage_map,
            p,
        );
        pack_computed_layout_v3(computed)
    })
}

#[no_mangle]
pub extern "C" fn trove_layout_compute_rungs_v3(
    lib: *const TroveLib,
    q: *const TroveQuery,
    params_array: *const TroveLayoutParamsV3,
    count: usize,
    out_results: *mut *mut TroveLayoutResult,
) -> usize {
    ffi_guard(0, || {
        if lib.is_null()
            || q.is_null()
            || params_array.is_null()
            || out_results.is_null()
            || count == 0
        {
            return 0;
        }
        let handle = unsafe { &*lib };
        let qry = unsafe { &*q };
        let params_slice = unsafe { std::slice::from_raw_parts(params_array, count) };
        let out_slice = unsafe { std::slice::from_raw_parts_mut(out_results, count) };
        let l = handle.read_lib();
        let vm = handle.read_view_meta();
        let computed_vec = compute_layout_v3_rungs(
            &l,
            &qry.indices,
            qry.max_idx,
            &vm.collapsed_groups,
            &vm.hidden_ids,
            &vm.stack_counts,
            &vm.triage_map,
            params_slice,
        );
        for (dst, computed) in out_slice.iter_mut().zip(computed_vec.into_iter()) {
            *dst = pack_computed_layout_v3(computed);
        }
        count
    })
}

#[no_mangle]
pub extern "C" fn trove_layout_free(layout: *mut TroveLayoutResult) {
    ffi_guard((), || {
        if !layout.is_null() {
            unsafe {
                let owned = layout as *mut OwnedLayout;
                drop(Box::from_raw(owned));
            }
        }
    });
}

/// Compute high-precision 64-bit `f64` Y-coordinate layout directly into a caller-owned
/// `TroveCardRectV4` buffer (supports 500k+ items with zero `f32` precision drift and zero extra free fn).
/// Pass `out_rects == NULL` or `rects_cap == 0` to query `total_count` and `total_height` only.
#[no_mangle]
pub extern "C" fn trove_layout_compute_v4(
    lib: *const TroveLib,
    q: *const TroveQuery,
    params: *const TroveLayoutParamsV3,
    out_rects: *mut TroveCardRectV4,
    rects_cap: usize,
    out_summary: *mut TroveLayoutSummaryV4,
) -> usize {
    ffi_guard(0, || {
        if lib.is_null() || q.is_null() || params.is_null() {
            return 0;
        }
        let handle = unsafe { &*lib };
        let qry = unsafe { &*q };
        let p = unsafe { &*params };
        let l = handle.read_lib();
        let vm = handle.read_view_meta();
        let out_slice = if !out_rects.is_null() && rects_cap > 0 {
            Some(unsafe { std::slice::from_raw_parts_mut(out_rects, rects_cap) })
        } else {
            None
        };
        let (summary, sections) = compute_layout_v4_with_sections(
            &l,
            &qry.indices,
            qry.max_idx,
            &vm.collapsed_groups,
            &vm.hidden_ids,
            &vm.stack_counts,
            &vm.triage_map,
            p,
            out_slice,
        );
        LAST_V4_SECTIONS.with(|slot| {
            *slot.borrow_mut() = Some((lib as usize, sections));
        });
        if !out_summary.is_null() {
            unsafe {
                *out_summary = summary;
            }
        }
        summary.total_count
    })
}
