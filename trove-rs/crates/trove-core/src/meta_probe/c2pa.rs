//! Pure-Rust lightweight C2PA Content Credentials parser (ISO 19566-5 JUMBF + RFC 8949 CBOR
//! + RFC 8152 COSE_Sign1 + ASN.1 DER X.509 chain inspection).
//!
//! Security & safety guarantees:
//! - Zero external crypto/CBOR crates; 100% pure Rust standard library + `serde_json`.
//! - Strict bounds checks (`.get(..)` + `checked_add`/`checked_sub`), capped byte budget
//!   (`MAX_C2PA_BYTES = 2 MiB`), capped JUMBF/CBOR recursion depth and node counts.
//! - `verified_chain` reflects offline structural COSE_Sign1 + X.509 DER chain continuity and
//!   validity-window checks (never claims `true` on truncated/malformed/unchained inputs).

use std::collections::BTreeMap;

use super::C2paProbeMeta;

pub(crate) const MAX_C2PA_BYTES: usize = 2 * 1024 * 1024;
const MAX_JUMBF_DEPTH: usize = 16;
const MAX_JUMBF_BOXES: usize = 512;
const MAX_CBOR_DEPTH: usize = 24;
const MAX_CBOR_ITEMS: usize = 4096;
const MAX_ACTIONS: usize = 32;

/// Well-known C2PA JUMBF type UUIDs (ISO 19566-5 / C2PA Spec v1 & v2).
/// `c2cl` (Claim): 6332636c-0011-0010-8000-00aa00389b71
const UUID_C2PA_CLAIM: [u8; 16] = [
    0x63, 0x32, 0x63, 0x6c, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
];
/// `c2cs` (Claim Signature): 63326373-0011-0010-8000-00aa00389b71
const UUID_C2PA_SIGNATURE: [u8; 16] = [
    0x63, 0x32, 0x63, 0x73, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
];
/// `c2ma` (Active/Standard Manifest): 63326d61-0011-0010-8000-00aa00389b71
const UUID_C2PA_MANIFEST: [u8; 16] = [
    0x63, 0x32, 0x6d, 0x61, 0x00, 0x11, 0x00, 0x10, 0x80, 0x00, 0x00, 0xaa, 0x00, 0x38, 0x9b, 0x71,
];

/// Reassemble JPEG APP11 (`0xFF 0xEB`) JPEG XT / ISO 19566-5 packets into contiguous JUMBF boxes.
/// Also preserves non-`JP` raw APP11 segments that directly contain `jumb` / `c2pa`.
pub(crate) fn reassemble_jpeg_app11_jumbf(segments: &[Vec<u8>]) -> Vec<Vec<u8>> {
    let mut grouped: BTreeMap<u16, Vec<(u32, &[u8])>> = BTreeMap::new();
    let mut raw_fallback: Vec<Vec<u8>> = Vec::new();

    for seg in segments {
        if seg.len() >= 16 && &seg[0..2] == b"JP" {
            let en = u16::from_be_bytes([seg[2], seg[3]]);
            let z = u32::from_be_bytes([seg[4], seg[5], seg[6], seg[7]]);
            grouped.entry(en).or_default().push((z, &seg[8..]));
        } else if seg.windows(4).any(|w| w == b"jumb" || w == b"c2pa") {
            raw_fallback.push(seg.clone());
        }
    }

    let mut out = Vec::new();
    for (_en, mut packets) in grouped {
        packets.sort_by_key(|(z, _)| *z);
        let mut combined = Vec::new();
        let mut first = true;
        for (_z, chunk) in packets {
            let slice = if first {
                first = false;
                chunk
            } else {
                // Continuation packets repeat the 8-byte (or 16-byte XLBox) LBox/TBox header.
                let skip = if chunk.len() >= 16
                    && u32::from_be_bytes([chunk[0], chunk[1], chunk[2], chunk[3]]) == 1
                {
                    16
                } else if chunk.len() >= 8 {
                    8
                } else {
                    0
                };
                &chunk[skip..]
            };
            if combined.len().saturating_add(slice.len()) > MAX_C2PA_BYTES {
                let rem = MAX_C2PA_BYTES.saturating_sub(combined.len());
                combined.extend_from_slice(&slice[..rem]);
                break;
            }
            combined.extend_from_slice(slice);
        }
        if !combined.is_empty() {
            out.push(combined);
        }
    }
    out.extend(raw_fallback);
    out
}

/// Locate the starting byte offset of a `jumb` superbox within a container payload
/// (e.g., ISO BMFF `uuid` box body after the 16-byte `C2PA_JUMBF_UUID` + optional FullBox/purpose).
pub(crate) fn slice_from_jumb_start(buf: &[u8]) -> &[u8] {
    if buf.len() >= 8 && &buf[4..8] == b"jumb" {
        return buf;
    }
    let scan_lim = buf.len().min(128);
    if scan_lim >= 8 {
        for off in 0..=(scan_lim - 8) {
            if &buf[off + 4..off + 8] == b"jumb" {
                let lbox = u32::from_be_bytes([buf[off], buf[off + 1], buf[off + 2], buf[off + 3]])
                    as usize;
                if lbox == 0 || lbox == 1 || (lbox >= 8 && off.saturating_add(lbox) <= buf.len()) {
                    return &buf[off..];
                }
            }
        }
    }
    buf
}

/// Parse a raw C2PA JUMBF superbox payload (from JPEG APP11, PNG `caBX`, WebP `C2PA`/`JUMB`,
/// or ISOBMFF `jumb`/`uuid`) into a structured [`C2paProbeMeta`].
pub fn parse_c2pa_jumbf(raw: &[u8]) -> Option<C2paProbeMeta> {
    if raw.is_empty() {
        return None;
    }
    let bounded = &raw[..raw.len().min(MAX_C2PA_BYTES)];
    let data = slice_from_jumb_start(bounded);

    let mut acc = C2paExtractAcc::default();
    let mut visited = 0usize;
    walk_jumbf_boxes(data, None, 0, &mut visited, &mut acc);

    // Fallback check when bytes declare C2PA/JUMBF markers even if box framing was truncated/minimal.
    let raw_has_marker = acc.saw_c2pa_box
        || data
            .windows(4)
            .any(|w| w == b"jumb" || w == b"jumd" || w == b"c2pa");
    if !raw_has_marker {
        return None;
    }

    // Raw text fallback hints for IPTC digitalSourceType URIs if CBOR actions were absent/truncated.
    if acc.raw_source_uris.is_empty() {
        scan_raw_iptc_source_hints(data, &mut acc.raw_source_uris);
    }

    let digital_source_type = classify_digital_source_type(
        &acc.raw_source_uris,
        &acc.actions,
        acc.claim_generator.as_deref(),
    );

    Some(C2paProbeMeta {
        has_c2pa: true,
        issuer: acc.issuer,
        digital_source_type: digital_source_type.to_string(),
        claim_generator: acc.claim_generator,
        actions: acc.actions,
        signed_at: acc.signed_at,
        verified_chain: acc.verified_chain,
    })
}

/// Serialize [`C2paProbeMeta`] to the #24 contract JSON object stored in
/// `asset_domain_meta.meta_json["c2pa"]`.
pub(crate) fn c2pa_meta_to_json_value(meta: &C2paProbeMeta) -> serde_json::Value {
    let mut obj = serde_json::Map::new();
    obj.insert("hasC2pa".into(), serde_json::json!(meta.has_c2pa));
    if let Some(ref iss) = meta.issuer {
        if !iss.trim().is_empty() {
            obj.insert("issuer".into(), serde_json::json!(iss.trim()));
        }
    }
    let dst = if meta.digital_source_type.is_empty() {
        "unknown"
    } else {
        meta.digital_source_type.as_str()
    };
    obj.insert("digitalSourceType".into(), serde_json::json!(dst));
    if let Some(ref cg) = meta.claim_generator {
        if !cg.trim().is_empty() {
            obj.insert("claimGenerator".into(), serde_json::json!(cg.trim()));
        }
    }
    obj.insert("actions".into(), serde_json::json!(meta.actions));
    if let Some(ref sa) = meta.signed_at {
        if !sa.trim().is_empty() {
            obj.insert("signedAt".into(), serde_json::json!(sa.trim()));
        }
    }
    obj.insert("verifiedChain".into(), serde_json::json!(meta.verified_chain));
    serde_json::Value::Object(obj)
}

#[derive(Default)]
struct C2paExtractAcc {
    saw_c2pa_box: bool,
    issuer: Option<String>,
    claim_generator: Option<String>,
    actions: Vec<String>,
    raw_source_uris: Vec<String>,
    signed_at: Option<String>,
    verified_chain: bool,
}

impl C2paExtractAcc {
    fn reset_active_manifest(&mut self) {
        // In a C2PA manifest store, the last manifest superbox is the active manifest.
        // Reset per-manifest fields when entering a subsequent manifest while keeping
        // `saw_c2pa_box = true`.
        self.issuer = None;
        self.claim_generator = None;
        self.actions.clear();
        self.raw_source_uris.clear();
        self.signed_at = None;
        self.verified_chain = false;
    }

    fn push_action(&mut self, act: &str) {
        let trimmed = act.trim();
        if trimmed.is_empty() || self.actions.len() >= MAX_ACTIONS {
            return;
        }
        if !self.actions.iter().any(|a| a == trimmed) {
            self.actions.push(trimmed.to_string());
        }
    }
}

#[derive(Clone, Debug)]
struct JumdDesc {
    uuid: [u8; 16],
    label: Option<String>,
}

fn parse_jumd_box(body: &[u8]) -> Option<JumdDesc> {
    if body.len() < 17 {
        return None;
    }
    let mut uuid = [0u8; 16];
    uuid.copy_from_slice(&body[0..16]);
    let toggles = body[16];
    let label = if (toggles & 0x02) != 0 && body.len() > 17 {
        let rest = &body[17..];
        let end = rest.iter().position(|&b| b == 0).unwrap_or(rest.len());
        let s = std::str::from_utf8(&rest[..end]).ok()?.trim();
        (!s.is_empty()).then(|| s.to_string())
    } else {
        None
    };
    Some(JumdDesc { uuid, label })
}

fn walk_jumbf_boxes(
    buf: &[u8],
    parent_desc: Option<&JumdDesc>,
    depth: usize,
    visited: &mut usize,
    acc: &mut C2paExtractAcc,
) {
    if depth >= MAX_JUMBF_DEPTH || buf.len() < 8 {
        return;
    }
    let mut pos = 0usize;
    let mut current_desc: Option<JumdDesc> = parent_desc.cloned();
    let mut manifest_count = 0usize;

    while pos.saturating_add(8) <= buf.len() && *visited < MAX_JUMBF_BOXES {
        *visited += 1;
        let lbox = u32::from_be_bytes([buf[pos], buf[pos + 1], buf[pos + 2], buf[pos + 3]]);
        let tbox = [buf[pos + 4], buf[pos + 5], buf[pos + 6], buf[pos + 7]];

        let (hdr_len, box_end) = if lbox == 0 {
            (8usize, buf.len())
        } else if lbox == 1 {
            if pos.saturating_add(16) > buf.len() {
                break;
            }
            let xl = u64::from_be_bytes([
                buf[pos + 8],
                buf[pos + 9],
                buf[pos + 10],
                buf[pos + 11],
                buf[pos + 12],
                buf[pos + 13],
                buf[pos + 14],
                buf[pos + 15],
            ]);
            if xl < 16 {
                break;
            }
            let Ok(xl_usize) = usize::try_from(xl) else {
                break;
            };
            let Some(end) = pos.checked_add(xl_usize) else {
                break;
            };
            (16usize, end.min(buf.len()))
        } else {
            let sz = lbox as usize;
            if sz < 8 {
                break;
            }
            let Some(end) = pos.checked_add(sz) else {
                break;
            };
            (8usize, end.min(buf.len()))
        };

        if box_end <= pos || pos + hdr_len > box_end {
            break;
        }
        let body = &buf[pos + hdr_len..box_end];

        match &tbox {
            b"jumd" => {
                if let Some(desc) = parse_jumd_box(body) {
                    if desc.uuid == UUID_C2PA_CLAIM
                        || desc.uuid == UUID_C2PA_SIGNATURE
                        || desc.uuid == UUID_C2PA_MANIFEST
                        || desc
                            .label
                            .as_deref()
                            .is_some_and(|l| l.starts_with("c2pa") || l.contains("c2pa"))
                    {
                        acc.saw_c2pa_box = true;
                    }
                    current_desc = Some(desc);
                }
            }
            b"jumb" => {
                acc.saw_c2pa_box = true;
                // Peek if this child superbox is a C2PA manifest (`c2ma`), so when a store
                // contains multiple manifests we track the last (active) manifest cleanly.
                if is_manifest_superbox(body) {
                    manifest_count += 1;
                    if manifest_count > 1 {
                        acc.reset_active_manifest();
                    }
                }
                walk_jumbf_boxes(body, None, depth + 1, visited, acc);
            }
            b"cbor" => {
                handle_cbor_box(body, current_desc.as_ref(), acc);
            }
            b"json" => {
                handle_json_box(body, current_desc.as_ref(), acc);
            }
            _ => {}
        }

        pos = box_end;
    }
}

fn is_manifest_superbox(body: &[u8]) -> bool {
    if body.len() < 25 || &body[4..8] != b"jumd" {
        return false;
    }
    let lbox = u32::from_be_bytes([body[0], body[1], body[2], body[3]]) as usize;
    if lbox < 25 || lbox > body.len() {
        return false;
    }
    &body[8..24] == UUID_C2PA_MANIFEST
}

fn handle_cbor_box(body: &[u8], desc: Option<&JumdDesc>, acc: &mut C2paExtractAcc) {
    let Some(val) = decode_cbor(body) else {
        return;
    };
    let label = desc.and_then(|d| d.label.as_deref()).unwrap_or("");
    let uuid = desc.map(|d| d.uuid);

    if uuid == Some(UUID_C2PA_SIGNATURE) || label == "c2pa.signature" {
        acc.saw_c2pa_box = true;
        extract_cose_signature(&val, acc);
        return;
    }

    if uuid == Some(UUID_C2PA_CLAIM)
        || label == "c2pa.claim"
        || label.starts_with("c2pa.claim.")
    {
        acc.saw_c2pa_box = true;
        extract_c2pa_claim(&val, acc);
        return;
    }

    if label.starts_with("c2pa.actions") {
        acc.saw_c2pa_box = true;
        extract_c2pa_actions_cbor(&val, acc);
        return;
    }

    // Heuristic fallback if JUMBF description box label was absent or custom:
    if let CborVal::Map(entries) = &val {
        let has_claim_gen = entries
            .iter()
            .any(|(k, _)| matches!(k.as_str(), Some("claim_generator" | "claim_generator_info")));
        let has_actions = entries.iter().any(|(k, _)| k.as_str() == Some("actions"));
        if has_claim_gen {
            acc.saw_c2pa_box = true;
            extract_c2pa_claim(&val, acc);
        }
        if has_actions {
            acc.saw_c2pa_box = true;
            extract_c2pa_actions_cbor(&val, acc);
        }
    } else if is_cose_sign1_val(&val) {
        acc.saw_c2pa_box = true;
        extract_cose_signature(&val, acc);
    }
}

fn handle_json_box(body: &[u8], desc: Option<&JumdDesc>, acc: &mut C2paExtractAcc) {
    let Ok(val) = serde_json::from_slice::<serde_json::Value>(body) else {
        return;
    };
    let label = desc.and_then(|d| d.label.as_deref()).unwrap_or("");
    if label.starts_with("c2pa.actions") || val.get("actions").is_some() {
        if let Some(arr) = val.get("actions").and_then(|v| v.as_array()) {
            acc.saw_c2pa_box = true;
            for item in arr {
                if let Some(a) = item.get("action").and_then(|v| v.as_str()) {
                    acc.push_action(a);
                }
                if let Some(src) = item.get("digitalSourceType").and_then(|v| v.as_str()) {
                    acc.raw_source_uris.push(src.to_string());
                }
                if acc.signed_at.is_none() {
                    if let Some(w) = item.get("when").and_then(|v| v.as_str()) {
                        if let Some(ts) = clean_iso_timestamp(w) {
                            acc.signed_at = Some(ts);
                        }
                    }
                }
            }
        }
    }
}

fn extract_c2pa_claim(val: &CborVal, acc: &mut C2paExtractAcc) {
    let Some(map) = val.unwrap_tag().as_map() else {
        return;
    };
    // Prefer structured `claim_generator_info` (C2PA v1.3+ / v2) over legacy `claim_generator`.
    if let Some(cgi) = cbor_map_get_str(map, "claim_generator_info") {
        let first_info = match cgi.unwrap_tag() {
            CborVal::Array(arr) => arr.first(),
            other => Some(other),
        };
        if let Some(info_map) = first_info.and_then(|v| v.unwrap_tag().as_map()) {
            let name = cbor_map_get_str(info_map, "name")
                .and_then(CborVal::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty());
            let ver = cbor_map_get_str(info_map, "version")
                .and_then(CborVal::as_str)
                .map(str::trim)
                .filter(|s| !s.is_empty());
            if let Some(n) = name {
                acc.claim_generator = Some(match ver {
                    Some(v) => format!("{n} {v}"),
                    None => n.to_string(),
                });
            }
        }
    }
    if acc.claim_generator.is_none() {
        if let Some(cg) = cbor_map_get_str(map, "claim_generator")
            .and_then(CborVal::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            acc.claim_generator = Some(cg.to_string());
        }
    }
    if acc.issuer.is_none() {
        if let Some(creator) = cbor_map_get_str(map, "dc:creator")
            .or_else(|| cbor_map_get_str(map, "issuer"))
            .and_then(CborVal::as_str)
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            acc.issuer = Some(creator.to_string());
        }
    }
    if acc.signed_at.is_none() {
        if let Some(ts_val) = cbor_map_get_str(map, "when")
            .or_else(|| cbor_map_get_str(map, "signed_at"))
            .or_else(|| cbor_map_get_str(map, "dc:date"))
        {
            if let Some(ts) = ts_val.as_str().and_then(clean_iso_timestamp) {
                acc.signed_at = Some(ts);
            }
        }
    }
}

fn extract_c2pa_actions_cbor(val: &CborVal, acc: &mut C2paExtractAcc) {
    let Some(map) = val.unwrap_tag().as_map() else {
        return;
    };
    let Some(actions_arr) = cbor_map_get_str(map, "actions").and_then(|v| v.unwrap_tag().as_array())
    else {
        return;
    };
    for entry in actions_arr {
        let Some(amap) = entry.unwrap_tag().as_map() else {
            continue;
        };
        if let Some(act) = cbor_map_get_str(amap, "action").and_then(CborVal::as_str) {
            acc.push_action(act);
        }
        if let Some(src) = cbor_map_get_str(amap, "digitalSourceType")
            .or_else(|| cbor_map_get_str(amap, "digital_source_type"))
            .and_then(CborVal::as_str)
        {
            acc.raw_source_uris.push(src.to_string());
        }
        if acc.claim_generator.is_none() {
            if let Some(sa) = cbor_map_get_str(amap, "softwareAgent") {
                match sa.unwrap_tag() {
                    CborVal::Text(s) if !s.trim().is_empty() => {
                        acc.claim_generator = Some(s.trim().to_string());
                    }
                    CborVal::Map(m) => {
                        if let Some(n) = cbor_map_get_str(m, "name").and_then(CborVal::as_str) {
                            let n = n.trim();
                            if !n.is_empty() {
                                acc.claim_generator = Some(n.to_string());
                            }
                        }
                    }
                    _ => {}
                }
            }
        }
        if acc.signed_at.is_none() {
            if let Some(w) = cbor_map_get_str(amap, "when").and_then(CborVal::as_str) {
                if let Some(ts) = clean_iso_timestamp(w) {
                    acc.signed_at = Some(ts);
                }
            }
        }
    }
}

fn is_cose_sign1_val(val: &CborVal) -> bool {
    match val {
        CborVal::Tag(18, inner) => inner.as_array().is_some_and(|a| a.len() == 4),
        CborVal::Array(a) => a.len() == 4 && a[0].as_bytes().is_some() && a[3].as_bytes().is_some(),
        _ => false,
    }
}

/// Inspect a RFC 8152 `COSE_Sign1` structure (`Tag(18, [protected, unprotected, payload, sig])`),
/// extracting `x5chain` certificate issuer, RFC 3161 `sigTst` timestamp, and chain continuity.
fn extract_cose_signature(val: &CborVal, acc: &mut C2paExtractAcc) {
    let arr = match val {
        CborVal::Tag(18, inner) => inner.as_array(),
        CborVal::Array(a) => Some(a.as_slice()),
        _ => None,
    };
    let Some(elems) = arr else {
        return;
    };
    if elems.len() != 4 {
        return;
    }
    let Some(protected_bytes) = elems[0].as_bytes() else {
        return;
    };
    let unprotected_map = elems[1].unwrap_tag().as_map();
    let Some(sig_bytes) = elems[3].as_bytes() else {
        return;
    };

    let protected_val = if !protected_bytes.is_empty() {
        decode_cbor(protected_bytes)
    } else {
        None
    };
    let protected_map = protected_val.as_ref().and_then(|v| v.unwrap_tag().as_map());

    // COSE header label 1 = alg (ES256=-7, ES384=-35, ES512=-36, PS256=-37, PS384=-38, PS512=-39, EdDSA=-8)
    let alg_valid = protected_map
        .and_then(|m| cbor_map_get_int(m, 1))
        .and_then(CborVal::as_i64)
        .is_some_and(|alg| matches!(alg, -7 | -8 | -35 | -36 | -37 | -38 | -39));

    // COSE header label 33 = x5chain (single DER cert bstr OR array of DER cert bstrs)
    let x5chain_val = protected_map
        .and_then(|m| cbor_map_get_int(m, 33))
        .or_else(|| unprotected_map.and_then(|m| cbor_map_get_int(m, 33)));

    let mut cert_ders: Vec<&[u8]> = Vec::new();
    if let Some(xc) = x5chain_val {
        match xc.unwrap_tag() {
            CborVal::Bytes(b) if !b.is_empty() => cert_ders.push(b.as_slice()),
            CborVal::Array(list) => {
                for item in list.iter().take(16) {
                    if let Some(b) = item.as_bytes().filter(|b| !b.is_empty()) {
                        cert_ders.push(b);
                    }
                }
            }
            _ => {}
        }
    }

    // Parse X.509 DER certificate chain
    let mut parsed_certs: Vec<X509Minimal> = Vec::with_capacity(cert_ders.len());
    let mut all_certs_valid = !cert_ders.is_empty();
    for der in &cert_ders {
        if let Some(cert) = parse_x509_minimal(der) {
            parsed_certs.push(cert);
        } else {
            all_certs_valid = false;
            break;
        }
    }

    if let Some(leaf) = parsed_certs.first() {
        let best_issuer = leaf
            .subject_org
            .as_deref()
            .or(leaf.subject_cn.as_deref())
            .or(leaf.issuer_org.as_deref())
            .or(leaf.issuer_cn.as_deref())
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map(str::to_string);
        if best_issuer.is_some() {
            acc.issuer = best_issuer;
        }
    }

    // Verify structural chain continuity: valid COSE alg, non-empty signature (>= 32 B),
    // >= 2 well-formed DER X.509 certs where each cert's issuer matches the next cert's subject
    // and every cert has a sane validity window (notBefore <= notAfter).
    let chain_links_ok = parsed_certs.len() >= 2
        && parsed_certs.iter().all(|c| c.validity_ok)
        && parsed_certs
            .windows(2)
            .all(|w| !w[0].issuer_raw.is_empty() && w[0].issuer_raw == w[1].subject_raw);
    acc.verified_chain = alg_valid && sig_bytes.len() >= 32 && all_certs_valid && chain_links_ok;

    // Extract timestamp from unprotected `sigTst` / `sigTst2` (RFC 3161 TSTInfo) or `"time"`
    if let Some(umap) = unprotected_map {
        if let Some(ts) = extract_cose_timestamp(umap) {
            acc.signed_at = Some(ts);
        }
    }
}

fn extract_cose_timestamp(umap: &[(CborVal, CborVal)]) -> Option<String> {
    if let Some(sig_tst) =
        cbor_map_get_str(umap, "sigTst").or_else(|| cbor_map_get_str(umap, "sigTst2"))
    {
        if let Some(tmap) = sig_tst.unwrap_tag().as_map() {
            if let Some(tokens) =
                cbor_map_get_str(tmap, "tstTokens").and_then(|v| v.unwrap_tag().as_array())
            {
                for tok in tokens {
                    if let Some(tentry) = tok.unwrap_tag().as_map() {
                        if let Some(der) = cbor_map_get_str(tentry, "val").and_then(CborVal::as_bytes)
                        {
                            if let Some(ts) = find_der_generalized_time_iso(der) {
                                return Some(ts);
                            }
                        }
                    }
                }
            }
        }
    }
    for key in ["time", "signedAt", "signed_at", "timestamp"] {
        if let Some(v) = cbor_map_get_str(umap, key) {
            if let Some(ts) = v.as_str().and_then(clean_iso_timestamp) {
                return Some(ts);
            }
        }
    }
    None
}

fn scan_raw_iptc_source_hints(data: &[u8], out: &mut Vec<String>) {
    const MARKERS: &[(&[u8], &str)] = &[
        (b"compositeWithTrainedAlgorithmicMedia", "compositeWithTrainedAlgorithmicMedia"),
        (b"trainedAlgorithmicMedia", "trainedAlgorithmicMedia"),
        (b"trainedAlgorithmicData", "trainedAlgorithmicData"),
        (b"algorithmicMedia", "algorithmicMedia"),
        (b"digitalCapture", "digitalCapture"),
        (b"negativeFilm", "negativeFilm"),
        (b"positiveFilm", "positiveFilm"),
    ];
    for &(needle, label) in MARKERS {
        if data.windows(needle.len()).any(|w| w == needle) {
            out.push(label.to_string());
        }
    }
}

fn classify_digital_source_type(
    source_uris: &[String],
    actions: &[String],
    claim_generator: Option<&str>,
) -> &'static str {
    let has_ai_uri = source_uris.iter().any(|u| {
        let low = u.to_ascii_lowercase();
        low.contains("trainedalgorithmicmedia")
            || low.contains("trainedalgorithmicdata")
            || low.contains("algorithmicmedia")
            || low.contains("compositesynthetic")
            || low.contains("ai_generated")
    });
    if has_ai_uri {
        return "ai_generated";
    }

    let has_edit_action = actions.iter().any(|a| {
        let low = a.to_ascii_lowercase();
        matches!(
            low.as_str(),
            "c2pa.edited"
                | "c2pa.cropped"
                | "c2pa.color_adjustments"
                | "c2pa.filtered"
                | "c2pa.drawing"
                | "c2pa.inpainted"
                | "c2pa.placed"
                | "c2pa.resized"
                | "c2pa.retouched"
                | "c2pa.transcoded"
        )
    });
    if has_edit_action {
        return "edited";
    }

    let has_camera_uri = source_uris.iter().any(|u| {
        let low = u.to_ascii_lowercase();
        low.contains("digitalcapture")
            || low.contains("negativefilm")
            || low.contains("positivefilm")
    });
    if has_camera_uri {
        return "camera";
    }

    if let Some(cg) = claim_generator {
        let low = cg.to_ascii_lowercase();
        if low.contains("openai")
            || low.contains("dall-e")
            || low.contains("dall·e")
            || low.contains("sora")
            || low.contains("firefly")
            || low.contains("midjourney")
            || low.contains("stable diffusion")
            || low.contains("comfyui")
            || low.contains("imagen")
            || low.contains("ideogram")
        {
            return "ai_generated";
        }
    }

    "unknown"
}

fn clean_iso_timestamp(raw: &str) -> Option<String> {
    let s = raw.trim();
    if s.len() >= 10
        && s.as_bytes()[0..4].iter().all(u8::is_ascii_digit)
        && s.as_bytes()[4] == b'-'
    {
        Some(s.to_string())
    } else {
        None
    }
}

// ============================================================================
// Pure-Rust RFC 8949 CBOR Decoder (Strict Bounds / Recursion / Node Cap)
// ============================================================================

#[derive(Debug, Clone)]
enum CborVal {
    Uint(u64),
    NegInt(i128),
    Bytes(Vec<u8>),
    Text(String),
    Array(Vec<CborVal>),
    Map(Vec<(CborVal, CborVal)>),
    Tag(u64, Box<CborVal>),
    Simple,
}

impl CborVal {
    fn unwrap_tag(&self) -> &CborVal {
        let mut cur = self;
        let mut hops = 0usize;
        while let CborVal::Tag(_, inner) = cur {
            cur = inner;
            hops += 1;
            if hops >= MAX_CBOR_DEPTH {
                break;
            }
        }
        cur
    }

    fn as_str(&self) -> Option<&str> {
        match self.unwrap_tag() {
            CborVal::Text(s) => Some(s.as_str()),
            _ => None,
        }
    }

    fn as_bytes(&self) -> Option<&[u8]> {
        match self.unwrap_tag() {
            CborVal::Bytes(b) => Some(b.as_slice()),
            _ => None,
        }
    }

    fn as_array(&self) -> Option<&[CborVal]> {
        match self.unwrap_tag() {
            CborVal::Array(a) => Some(a.as_slice()),
            _ => None,
        }
    }

    fn as_map(&self) -> Option<&[(CborVal, CborVal)]> {
        match self.unwrap_tag() {
            CborVal::Map(m) => Some(m.as_slice()),
            _ => None,
        }
    }

    fn as_i64(&self) -> Option<i64> {
        match self.unwrap_tag() {
            CborVal::Uint(u) => i64::try_from(*u).ok(),
            CborVal::NegInt(n) => i64::try_from(*n).ok(),
            _ => None,
        }
    }
}

fn cbor_map_get_str<'a>(map: &'a [(CborVal, CborVal)], key: &str) -> Option<&'a CborVal> {
    map.iter()
        .find(|(k, _)| k.as_str() == Some(key))
        .map(|(_, v)| v)
}

fn cbor_map_get_int<'a>(map: &'a [(CborVal, CborVal)], key: i64) -> Option<&'a CborVal> {
    map.iter()
        .find(|(k, _)| k.as_i64() == Some(key))
        .map(|(_, v)| v)
}

struct CborCursor<'a> {
    buf: &'a [u8],
    pos: usize,
    items: usize,
}

fn decode_cbor(buf: &[u8]) -> Option<CborVal> {
    let mut cur = CborCursor {
        buf,
        pos: 0,
        items: 0,
    };
    cur.read_value(0)
}

impl<'a> CborCursor<'a> {
    fn read_u8(&mut self) -> Option<u8> {
        let b = *self.buf.get(self.pos)?;
        self.pos += 1;
        Some(b)
    }

    fn read_slice(&mut self, len: usize) -> Option<&'a [u8]> {
        let end = self.pos.checked_add(len)?;
        let sl = self.buf.get(self.pos..end)?;
        self.pos = end;
        Some(sl)
    }

    fn read_arg(&mut self, ai: u8) -> Option<u64> {
        match ai {
            0..=23 => Some(ai as u64),
            24 => Some(self.read_u8()? as u64),
            25 => {
                let s = self.read_slice(2)?;
                Some(u16::from_be_bytes([s[0], s[1]]) as u64)
            }
            26 => {
                let s = self.read_slice(4)?;
                Some(u32::from_be_bytes([s[0], s[1], s[2], s[3]]) as u64)
            }
            27 => {
                let s = self.read_slice(8)?;
                Some(u64::from_be_bytes([
                    s[0], s[1], s[2], s[3], s[4], s[5], s[6], s[7],
                ]))
            }
            _ => None,
        }
    }

    fn read_value(&mut self, depth: usize) -> Option<CborVal> {
        if depth >= MAX_CBOR_DEPTH || self.items >= MAX_CBOR_ITEMS {
            return None;
        }
        self.items += 1;
        let ib = self.read_u8()?;
        let major = ib >> 5;
        let ai = ib & 0x1F;

        match major {
            0 => Some(CborVal::Uint(self.read_arg(ai)?)),
            1 => {
                let n = self.read_arg(ai)?;
                Some(CborVal::NegInt(-1i128 - (n as i128)))
            }
            2 => {
                if ai == 31 {
                    let mut out = Vec::new();
                    while *self.buf.get(self.pos)? != 0xFF {
                        let chunk = self.read_value(depth + 1)?;
                        let CborVal::Bytes(b) = chunk else {
                            return None;
                        };
                        if out.len().saturating_add(b.len()) > MAX_C2PA_BYTES {
                            return None;
                        }
                        out.extend_from_slice(&b);
                    }
                    self.pos += 1;
                    Some(CborVal::Bytes(out))
                } else {
                    let len = usize::try_from(self.read_arg(ai)?).ok()?;
                    if len > MAX_C2PA_BYTES {
                        return None;
                    }
                    Some(CborVal::Bytes(self.read_slice(len)?.to_vec()))
                }
            }
            3 => {
                if ai == 31 {
                    let mut out = String::new();
                    while *self.buf.get(self.pos)? != 0xFF {
                        let chunk = self.read_value(depth + 1)?;
                        let CborVal::Text(s) = chunk else {
                            return None;
                        };
                        if out.len().saturating_add(s.len()) > MAX_C2PA_BYTES {
                            return None;
                        }
                        out.push_str(&s);
                    }
                    self.pos += 1;
                    Some(CborVal::Text(out))
                } else {
                    let len = usize::try_from(self.read_arg(ai)?).ok()?;
                    if len > MAX_C2PA_BYTES {
                        return None;
                    }
                    let bytes = self.read_slice(len)?;
                    Some(CborVal::Text(String::from_utf8_lossy(bytes).into_owned()))
                }
            }
            4 => {
                let mut arr = Vec::new();
                if ai == 31 {
                    while *self.buf.get(self.pos)? != 0xFF {
                        if arr.len() >= MAX_CBOR_ITEMS {
                            return None;
                        }
                        arr.push(self.read_value(depth + 1)?);
                    }
                    self.pos += 1;
                } else {
                    let count = usize::try_from(self.read_arg(ai)?).ok()?;
                    if count > MAX_CBOR_ITEMS {
                        return None;
                    }
                    arr.reserve(count.min(256));
                    for _ in 0..count {
                        arr.push(self.read_value(depth + 1)?);
                    }
                }
                Some(CborVal::Array(arr))
            }
            5 => {
                let mut map = Vec::new();
                if ai == 31 {
                    while *self.buf.get(self.pos)? != 0xFF {
                        if map.len() >= MAX_CBOR_ITEMS {
                            return None;
                        }
                        let k = self.read_value(depth + 1)?;
                        let v = self.read_value(depth + 1)?;
                        map.push((k, v));
                    }
                    self.pos += 1;
                } else {
                    let count = usize::try_from(self.read_arg(ai)?).ok()?;
                    if count > MAX_CBOR_ITEMS {
                        return None;
                    }
                    map.reserve(count.min(256));
                    for _ in 0..count {
                        let k = self.read_value(depth + 1)?;
                        let v = self.read_value(depth + 1)?;
                        map.push((k, v));
                    }
                }
                Some(CborVal::Map(map))
            }
            6 => {
                let tag = self.read_arg(ai)?;
                let inner = self.read_value(depth + 1)?;
                Some(CborVal::Tag(tag, Box::new(inner)))
            }
            7 => match ai {
                0..=23 => Some(CborVal::Simple),
                24 => {
                    let _ = self.read_u8()?;
                    Some(CborVal::Simple)
                }
                25 => {
                    let _ = self.read_slice(2)?;
                    Some(CborVal::Simple)
                }
                26 => {
                    let _ = self.read_slice(4)?;
                    Some(CborVal::Simple)
                }
                27 => {
                    let _ = self.read_slice(8)?;
                    Some(CborVal::Simple)
                }
                _ => None,
            },
            _ => None,
        }
    }
}

// ============================================================================
// Pure-Rust Minimal ASN.1 DER X.509 Certificate & GeneralizedTime Parser
// ============================================================================

struct DerElem<'a> {
    tag: u8,
    raw: &'a [u8],
    content: &'a [u8],
    rest: &'a [u8],
}

fn read_der_tlv(buf: &[u8]) -> Option<DerElem<'_>> {
    let tag = *buf.first()?;
    let len_byte = *buf.get(1)?;
    let (hdr_len, content_len) = if (len_byte & 0x80) == 0 {
        (2usize, len_byte as usize)
    } else {
        let num_octets = (len_byte & 0x7F) as usize;
        if num_octets == 0 || num_octets > 4 {
            return None;
        }
        let len_slice = buf.get(2..2 + num_octets)?;
        let mut v = 0usize;
        for &b in len_slice {
            v = (v << 8) | (b as usize);
        }
        (2 + num_octets, v)
    };
    let end = hdr_len.checked_add(content_len)?;
    let raw = buf.get(..end)?;
    let content = buf.get(hdr_len..end)?;
    let rest = buf.get(end..)?;
    Some(DerElem {
        tag,
        raw,
        content,
        rest,
    })
}

struct X509Minimal<'a> {
    issuer_raw: &'a [u8],
    subject_raw: &'a [u8],
    issuer_org: Option<String>,
    issuer_cn: Option<String>,
    subject_org: Option<String>,
    subject_cn: Option<String>,
    validity_ok: bool,
}

fn parse_x509_minimal(der: &[u8]) -> Option<X509Minimal<'_>> {
    // Certificate ::= SEQUENCE { tbsCertificate, signatureAlgorithm, signatureValue }
    let cert = read_der_tlv(der)?;
    if cert.tag != 0x30 {
        return None;
    }
    let tbs = read_der_tlv(cert.content)?;
    if tbs.tag != 0x30 {
        return None;
    }
    let sig_alg = read_der_tlv(tbs.rest)?;
    if sig_alg.tag != 0x30 {
        return None;
    }
    let sig_val = read_der_tlv(sig_alg.rest)?;
    if sig_val.tag != 0x03 || sig_val.content.is_empty() {
        return None;
    }

    // TBSCertificate ::= SEQUENCE {
    //   [0] EXPLICIT version DEFAULT v1,
    //   serialNumber INTEGER,
    //   signature AlgorithmIdentifier,
    //   issuer Name,
    //   validity Validity,
    //   subject Name,
    //   subjectPublicKeyInfo SubjectPublicKeyInfo, ...
    // }
    let mut cur = tbs.content;
    let first = read_der_tlv(cur)?;
    if first.tag == 0xA0 {
        // Explicit [0] version
        cur = first.rest;
    }
    let serial = read_der_tlv(cur)?;
    if serial.tag != 0x02 {
        return None;
    }
    let tbs_sig = read_der_tlv(serial.rest)?;
    if tbs_sig.tag != 0x30 {
        return None;
    }
    let issuer = read_der_tlv(tbs_sig.rest)?;
    if issuer.tag != 0x30 {
        return None;
    }
    let validity = read_der_tlv(issuer.rest)?;
    if validity.tag != 0x30 {
        return None;
    }
    let subject = read_der_tlv(validity.rest)?;
    if subject.tag != 0x30 {
        return None;
    }
    let spki = read_der_tlv(subject.rest)?;
    if spki.tag != 0x30 {
        return None;
    }

    let (issuer_org, issuer_cn) = extract_x509_name_org_cn(issuer.content);
    let (subject_org, subject_cn) = extract_x509_name_org_cn(subject.content);
    let validity_ok = parse_x509_validity_ok(validity.content);

    Some(X509Minimal {
        issuer_raw: issuer.raw,
        subject_raw: subject.raw,
        issuer_org,
        issuer_cn,
        subject_org,
        subject_cn,
        validity_ok,
    })
}

fn extract_x509_name_org_cn(mut name_content: &[u8]) -> (Option<String>, Option<String>) {
    // OID 2.5.4.10 (organizationName) = 55 04 0A
    // OID 2.5.4.3  (commonName)       = 55 04 03
    const OID_O: [u8; 3] = [0x55, 0x04, 0x0A];
    const OID_CN: [u8; 3] = [0x55, 0x04, 0x03];

    let mut org = None;
    let mut cn = None;
    let mut steps = 0usize;
    while !name_content.is_empty() && steps < 64 {
        steps += 1;
        let Some(rdn_set) = read_der_tlv(name_content) else {
            break;
        };
        name_content = rdn_set.rest;
        if rdn_set.tag != 0x31 {
            continue;
        }
        let mut set_cur = rdn_set.content;
        while !set_cur.is_empty() {
            let Some(atv) = read_der_tlv(set_cur) else {
                break;
            };
            set_cur = atv.rest;
            if atv.tag != 0x30 {
                continue;
            }
            let Some(oid) = read_der_tlv(atv.content) else {
                continue;
            };
            if oid.tag != 0x06 {
                continue;
            }
            let Some(val) = read_der_tlv(oid.rest) else {
                continue;
            };
            // UTF8String (0x0C), PrintableString (0x13), IA5String (0x16), TeletexString (0x14)
            if matches!(val.tag, 0x0C | 0x13 | 0x14 | 0x16) {
                let s = String::from_utf8_lossy(val.content).trim().to_string();
                if s.is_empty() {
                    continue;
                }
                if oid.content == OID_O && org.is_none() {
                    org = Some(s);
                } else if oid.content == OID_CN && cn.is_none() {
                    cn = Some(s);
                }
            }
        }
    }
    (org, cn)
}

fn parse_asn1_time_key(elem: &DerElem<'_>) -> Option<String> {
    let s = std::str::from_utf8(elem.content).ok()?;
    match elem.tag {
        0x17 if s.len() >= 12 && s.as_bytes()[0..12].iter().all(u8::is_ascii_digit) => {
            // UTCTime YYMMDDHHMMSSZ (RFC 5280: >=50 => 19YY, <50 => 20YY)
            let yy: u16 = s[0..2].parse().ok()?;
            let year = if yy >= 50 { 1900 + yy } else { 2000 + yy };
            Some(format!(
                "{year:04}-{}-{}T{}:{}:{}Z",
                &s[2..4],
                &s[4..6],
                &s[6..8],
                &s[8..10],
                &s[10..12]
            ))
        }
        0x18 if s.len() >= 14 && s.as_bytes()[0..14].iter().all(u8::is_ascii_digit) => {
            // GeneralizedTime YYYYMMDDHHMMSSZ
            Some(format!(
                "{}-{}-{}T{}:{}:{}Z",
                &s[0..4],
                &s[4..6],
                &s[6..8],
                &s[8..10],
                &s[10..12],
                &s[12..14]
            ))
        }
        _ => None,
    }
}

fn parse_x509_validity_ok(validity_content: &[u8]) -> bool {
    let Some(not_before) = read_der_tlv(validity_content) else {
        return false;
    };
    let Some(not_after) = read_der_tlv(not_before.rest) else {
        return false;
    };
    let Some(nb) = parse_asn1_time_key(&not_before) else {
        return false;
    };
    let Some(na) = parse_asn1_time_key(&not_after) else {
        return false;
    };
    nb <= na
}

/// Scan DER bytes (e.g., RFC 3161 TSTInfo inside `sigTst`) for an ASN.1 GeneralizedTime (tag `0x18`).
fn find_der_generalized_time_iso(der: &[u8]) -> Option<String> {
    let lim = der.len().min(65_536);
    for i in 0..lim.saturating_sub(16) {
        if der[i] == 0x18 {
            let len = der[i + 1] as usize;
            if (15..=24).contains(&len) && i + 2 + len <= lim {
                let slice = &der[i + 2..i + 2 + len];
                if slice.ends_with(b"Z")
                    && slice.len() >= 15
                    && slice[0..14].iter().all(u8::is_ascii_digit)
                {
                    if let Ok(s) = std::str::from_utf8(slice) {
                        return Some(format!(
                            "{}-{}-{}T{}:{}:{}Z",
                            &s[0..4],
                            &s[4..6],
                            &s[6..8],
                            &s[8..10],
                            &s[10..12],
                            &s[12..14]
                        ));
                    }
                }
            }
        }
    }
    None
}
