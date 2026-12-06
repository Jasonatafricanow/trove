//! Backward-compatibility re-export shim for Phase 3/4 XML & code probes
//! (canonical implementations now live in `crate::meta_probe::doc_text`).

pub use crate::meta_probe::doc_text::{detect_code_lang_from_ext, strip_xml_dtd_and_extract_text};
