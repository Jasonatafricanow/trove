//! Native Gemma-compatible BPE tokenizer for SigLIP 2 text encoding.
//!
//! Reads Hugging Face `tokenizer.json` directly using `serde_json`, interns all
//! vocabulary & merge pieces onto compact `u32` symbol IDs (dropping ~750k heap
//! `String`s from RAM), caches a binary representation (`tokenizer.tbin`) beside
//! it for fast warm loads, and runs zero-allocation in-place BPE merges on `Vec<u32>`.

use bincode::Options;
use serde::{Deserialize, Serialize};
use serde_json::Value;
use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{BufReader, BufWriter, Read, Seek, SeekFrom};
use std::path::Path;
use std::time::UNIX_EPOCH;

const TBIN_MAGIC: [u8; 8] = *b"TGEM2\0\0\0";
const NON_VOCAB_ID: i32 = i32::MIN;

#[derive(Serialize, Deserialize)]
struct CachedTokenizerBin {
    magic: [u8; 8],
    src_size: u64,
    src_mtime_secs: u64,
    char_syms: Vec<(char, u32)>,
    byte_syms: Vec<u32>,
    byte_tokens: Vec<i32>,
    sym_to_id: Vec<i32>,
    non_vocab_bytes: Vec<(u32, Vec<u8>)>,
    /// Ordered by rank (`index == rank`): `(left_sym, right_sym, merged_sym)`.
    merges: Vec<(u32, u32, u32)>,
    pad_id: i32,
    eos_id: i32,
    unk_id: i32,
    replace_space_with: String,
    prepend_space: bool,
}

#[derive(Debug, Clone)]
pub struct GemmaTokenizer {
    char_syms: HashMap<char, u32>,
    byte_syms: [u32; 256],
    byte_tokens: [i32; 256],
    /// Dense symbol -> vocab `i32` ID (`NON_VOCAB_ID` if intermediate merge piece not in vocab).
    sym_to_id: Vec<i32>,
    /// Rare fallback bytes only for non-vocab intermediate merge pieces (empty for Gemma/SigLIP2).
    non_vocab_bytes: HashMap<u32, Box<[u8]>>,
    /// Interned BPE merge table: `(left_sym, right_sym) -> (rank, merged_sym)`.
    merges: HashMap<(u32, u32), (u32, u32)>,
    pad_id: i32,
    eos_id: i32,
    unk_id: i32,
    replace_space_with: String,
    prepend_space: bool,
}

impl GemmaTokenizer {
    /// Load a tokenizer from a Hugging Face `tokenizer.json` path, using a
    /// sibling `tokenizer.tbin` binary cache when valid.
    pub fn load(json_path: &Path) -> Result<Self, String> {
        let meta = fs::metadata(json_path)
            .map_err(|e| format!("failed to stat tokenizer.json: {e}"))?;
        let src_size = meta.len();
        let src_mtime_secs = meta
            .modified()
            .ok()
            .and_then(|t| t.duration_since(UNIX_EPOCH).ok())
            .map(|d| d.as_secs())
            .unwrap_or(0);

        let bin_path = json_path.with_extension("tbin");
        if let Ok(tok) = Self::try_load_tbin(&bin_path, src_size, src_mtime_secs) {
            return Ok(tok);
        }

        let raw = fs::read_to_string(json_path)
            .map_err(|e| format!("failed to read tokenizer.json: {e}"))?;
        let parsed = Self::from_json_str(&raw)?;
        let _ = parsed.write_tbin(&bin_path, src_size, src_mtime_secs);
        Ok(parsed)
    }

    pub fn from_json_str(json_str: &str) -> Result<Self, String> {
        let root: Value = serde_json::from_str(json_str)
            .map_err(|e| format!("invalid tokenizer.json: {e}"))?;

        let mut vocab: HashMap<String, i32> = HashMap::new();
        if let Some(vmap) = root
            .get("model")
            .and_then(|m| m.get("vocab"))
            .and_then(|v| v.as_object())
        {
            vocab.reserve(vmap.len());
            for (tok, id_val) in vmap {
                if let Some(id) = id_val.as_i64() {
                    vocab.insert(tok.clone(), id as i32);
                }
            }
        }

        if let Some(added) = root.get("added_tokens").and_then(|v| v.as_array()) {
            for entry in added {
                if let (Some(content), Some(id)) = (
                    entry.get("content").and_then(|v| v.as_str()),
                    entry.get("id").and_then(|v| v.as_i64()),
                ) {
                    vocab.insert(content.to_string(), id as i32);
                }
            }
        }

        if vocab.is_empty() {
            return Err("tokenizer.json contains empty vocab".to_string());
        }

        let pad_id = root
            .get("padding")
            .and_then(|p| p.get("pad_id"))
            .and_then(|v| v.as_i64())
            .map(|v| v as i32)
            .or_else(|| vocab.get("<pad>").copied())
            .unwrap_or(0);
        let eos_id = vocab.get("<eos>").copied().unwrap_or(1);
        let unk_token = root
            .get("model")
            .and_then(|m| m.get("unk_token"))
            .and_then(|v| v.as_str())
            .unwrap_or("<unk>");
        let unk_id = vocab.get(unk_token).copied().unwrap_or(3);
        let (replace_space_with, prepend_space) = Self::parse_normalizer(root.get("normalizer"));

        // Temporary interning map dropped before returning so ~750k heap Strings are freed immediately.
        let mut piece_to_sym: HashMap<String, u32> = HashMap::with_capacity(vocab.len());
        let mut sym_to_id: Vec<i32> = Vec::with_capacity(vocab.len());
        let mut char_syms: HashMap<char, u32> = HashMap::new();
        let mut non_vocab_bytes: HashMap<u32, Box<[u8]>> = HashMap::new();

        for (tok, &id) in &vocab {
            let sym = sym_to_id.len() as u32;
            sym_to_id.push(id);
            let mut chars = tok.chars();
            if let (Some(ch), None) = (chars.next(), chars.next()) {
                char_syms.insert(ch, sym);
            }
            piece_to_sym.insert(tok.clone(), sym);
        }

        let mut intern = |piece: &str| -> u32 {
            if let Some(&sym) = piece_to_sym.get(piece) {
                return sym;
            }
            let sym = sym_to_id.len() as u32;
            sym_to_id.push(NON_VOCAB_ID);
            non_vocab_bytes.insert(sym, piece.as_bytes().to_vec().into_boxed_slice());
            piece_to_sym.insert(piece.to_string(), sym);
            sym
        };

        let mut byte_tokens = [unk_id; 256];
        let mut byte_syms = [0u32; 256];
        for b in 0u16..=255 {
            let key = format!("<0x{:02X}>", b);
            if let Some(&id) = vocab.get(&key) {
                byte_tokens[b as usize] = id;
            }
            byte_syms[b as usize] = intern(&key);
        }

        let mut merges: HashMap<(u32, u32), (u32, u32)> = HashMap::new();
        if let Some(arr) = root
            .get("model")
            .and_then(|m| m.get("merges"))
            .and_then(|v| v.as_array())
        {
            merges.reserve(arr.len());
            let mut merged_buf = String::with_capacity(32);
            for (rank, item) in arr.iter().enumerate() {
                let pair_opt = match item {
                    Value::Array(pair) if pair.len() == 2 => {
                        pair[0].as_str().zip(pair[1].as_str())
                    }
                    Value::String(line) => line.split_once(' '),
                    _ => None,
                };
                if let Some((a, b)) = pair_opt {
                    let a_sym = intern(a);
                    let b_sym = intern(b);
                    merged_buf.clear();
                    merged_buf.push_str(a);
                    merged_buf.push_str(b);
                    let m_sym = intern(&merged_buf);
                    merges.insert((a_sym, b_sym), (rank as u32, m_sym));
                }
            }
        }

        Ok(Self {
            char_syms,
            byte_syms,
            byte_tokens,
            sym_to_id,
            non_vocab_bytes,
            merges,
            pad_id,
            eos_id,
            unk_id,
            replace_space_with,
            prepend_space,
        })
    }

    fn parse_normalizer(norm: Option<&Value>) -> (String, bool) {
        let mut replace_with = "▁".to_string();
        let mut prepend_space = false;

        fn visit(v: &Value, replace_with: &mut String, prepend_space: &mut bool) {
            let kind = v.get("type").and_then(|t| t.as_str()).unwrap_or("");
            match kind {
                "Replace" => {
                    let is_space = v
                        .get("pattern")
                        .and_then(|p| p.get("String"))
                        .and_then(|s| s.as_str())
                        == Some(" ");
                    if is_space {
                        if let Some(c) = v.get("content").and_then(|s| s.as_str()) {
                            *replace_with = c.to_string();
                        }
                    }
                }
                "Prepend" => {
                    if let Some(p) = v.get("prepend").and_then(|s| s.as_str()) {
                        if p == "▁" || p == " " {
                            *prepend_space = true;
                        }
                    }
                }
                "Sequence" => {
                    if let Some(arr) = v.get("normalizers").and_then(|s| s.as_array()) {
                        for child in arr {
                            visit(child, replace_with, prepend_space);
                        }
                    }
                }
                _ => {}
            }
        }

        if let Some(n) = norm {
            visit(n, &mut replace_with, &mut prepend_space);
        }
        (replace_with, prepend_space)
    }

    fn try_load_tbin(bin_path: &Path, src_size: u64, src_mtime_secs: u64) -> Result<Self, String> {
        let f = File::open(bin_path).map_err(|e| e.to_string())?;
        let file_len = f.metadata().map_err(|e| e.to_string())?.len();
        if file_len < TBIN_MAGIC.len() as u64 {
            return Err("truncated tokenizer.tbin".to_string());
        }
        let mut reader = BufReader::new(f);
        let mut magic = [0u8; 8];
        reader.read_exact(&mut magic).map_err(|e| e.to_string())?;
        if magic != TBIN_MAGIC {
            return Err("invalid tokenizer.tbin magic".to_string());
        }
        reader.seek(SeekFrom::Start(0)).map_err(|e| e.to_string())?;
        let cached: CachedTokenizerBin = bincode::DefaultOptions::new()
            .with_fixint_encoding()
            .allow_trailing_bytes()
            .with_limit(file_len.saturating_add(64))
            .deserialize_from(&mut reader)
            .map_err(|e| e.to_string())?;
        if cached.magic != TBIN_MAGIC
            || cached.src_size != src_size
            || cached.src_mtime_secs != src_mtime_secs
            || cached.byte_syms.len() != 256
            || cached.byte_tokens.len() != 256
        {
            return Err("stale tokenizer.tbin".to_string());
        }

        let mut byte_syms = [0u32; 256];
        byte_syms.copy_from_slice(&cached.byte_syms);
        let mut byte_tokens = [cached.unk_id; 256];
        byte_tokens.copy_from_slice(&cached.byte_tokens);

        let mut char_syms = HashMap::with_capacity(cached.char_syms.len());
        for (ch, sym) in cached.char_syms {
            char_syms.insert(ch, sym);
        }
        let mut non_vocab_bytes = HashMap::with_capacity(cached.non_vocab_bytes.len());
        for (sym, bytes) in cached.non_vocab_bytes {
            non_vocab_bytes.insert(sym, bytes.into_boxed_slice());
        }
        let mut merges = HashMap::with_capacity(cached.merges.len());
        for (rank, (a, b, m)) in cached.merges.into_iter().enumerate() {
            merges.insert((a, b), (rank as u32, m));
        }

        Ok(Self {
            char_syms,
            byte_syms,
            byte_tokens,
            sym_to_id: cached.sym_to_id,
            non_vocab_bytes,
            merges,
            pad_id: cached.pad_id,
            eos_id: cached.eos_id,
            unk_id: cached.unk_id,
            replace_space_with: cached.replace_space_with,
            prepend_space: cached.prepend_space,
        })
    }

    fn write_tbin(&self, bin_path: &Path, src_size: u64, src_mtime_secs: u64) -> Result<(), String> {
        let char_syms: Vec<(char, u32)> = self.char_syms.iter().map(|(&c, &s)| (c, s)).collect();
        let non_vocab_bytes: Vec<(u32, Vec<u8>)> = self
            .non_vocab_bytes
            .iter()
            .map(|(&s, b)| (s, b.to_vec()))
            .collect();
        let mut merge_vec: Vec<(u32, u32, u32, u32)> = self
            .merges
            .iter()
            .map(|(&(a, b), &(r, m))| (r, a, b, m))
            .collect();
        merge_vec.sort_unstable_by_key(|x| x.0);
        let merges: Vec<(u32, u32, u32)> =
            merge_vec.into_iter().map(|(_, a, b, m)| (a, b, m)).collect();

        let payload = CachedTokenizerBin {
            magic: TBIN_MAGIC,
            src_size,
            src_mtime_secs,
            char_syms,
            byte_syms: self.byte_syms.to_vec(),
            byte_tokens: self.byte_tokens.to_vec(),
            sym_to_id: self.sym_to_id.clone(),
            non_vocab_bytes,
            merges,
            pad_id: self.pad_id,
            eos_id: self.eos_id,
            unk_id: self.unk_id,
            replace_space_with: self.replace_space_with.clone(),
            prepend_space: self.prepend_space,
        };

        let tmp = bin_path.with_extension(format!("tbin.tmp-{}", std::process::id()));
        {
            let f = File::create(&tmp).map_err(|e| e.to_string())?;
            let writer = BufWriter::new(f);
            bincode::serialize_into(writer, &payload).map_err(|e| e.to_string())?;
        }
        fs::rename(&tmp, bin_path).map_err(|e| {
            let _ = fs::remove_file(&tmp);
            e.to_string()
        })
    }

    /// Encode `text` into a fixed-length vector of token IDs (`max_len`),
    /// appending `<eos>` and padding on the right with `<pad>`.
    pub fn encode(&self, text: &str, lowercase: bool, max_len: usize) -> Vec<i32> {
        if max_len == 0 {
            return Vec::new();
        }
        let lowered = if lowercase {
            text.to_lowercase()
        } else {
            text.to_string()
        };
        let mut normalized = lowered.replace(' ', &self.replace_space_with);
        if self.prepend_space
            && !normalized.is_empty()
            && !normalized.starts_with(&self.replace_space_with)
        {
            normalized.insert_str(0, &self.replace_space_with);
        }

        let mut tokens: Vec<u32> = Vec::with_capacity(normalized.len());
        let mut utf8_buf = [0u8; 4];
        for ch in normalized.chars() {
            if let Some(&sym) = self.char_syms.get(&ch) {
                tokens.push(sym);
            } else {
                let s = ch.encode_utf8(&mut utf8_buf);
                for &b in s.as_bytes() {
                    tokens.push(self.byte_syms[b as usize]);
                }
            }
        }

        // Zero-allocation in-place BPE merge loop over interned `u32` symbols.
        while tokens.len() >= 2 {
            let mut best_rank = u32::MAX;
            let mut best: Option<(u32, u32, u32)> = None;
            for w in tokens.windows(2) {
                let (a, b) = (w[0], w[1]);
                if let Some(&(rank, merged)) = self.merges.get(&(a, b)) {
                    if rank < best_rank {
                        best_rank = rank;
                        best = Some((a, b, merged));
                    }
                }
            }
            let Some((left, right, merged)) = best else {
                break;
            };
            let n = tokens.len();
            let mut read = 0usize;
            let mut write = 0usize;
            while read < n {
                if read + 1 < n && tokens[read] == left && tokens[read + 1] == right {
                    tokens[write] = merged;
                    read += 2;
                } else {
                    tokens[write] = tokens[read];
                    read += 1;
                }
                write += 1;
            }
            tokens.truncate(write);
        }

        let content_cap = max_len.saturating_sub(1);
        let mut ids = Vec::with_capacity(max_len);
        for sym in tokens {
            if ids.len() >= content_cap {
                break;
            }
            let id = self.sym_to_id.get(sym as usize).copied().unwrap_or(NON_VOCAB_ID);
            if id != NON_VOCAB_ID {
                ids.push(id);
            } else if let Some(bytes) = self.non_vocab_bytes.get(&sym) {
                for &b in bytes.iter() {
                    if ids.len() >= content_cap {
                        break;
                    }
                    ids.push(self.byte_tokens[b as usize]);
                }
            } else {
                ids.push(self.unk_id);
            }
        }
        ids.push(self.eos_id);
        while ids.len() < max_len {
            ids.push(self.pad_id);
        }
        ids
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn sample_tokenizer_json() -> String {
        let mut vocab = serde_json::Map::new();
        vocab.insert("<pad>".into(), json!(0));
        vocab.insert("<eos>".into(), json!(1));
        vocab.insert("<bos>".into(), json!(2));
        vocab.insert("<unk>".into(), json!(3));
        vocab.insert("▁".into(), json!(10));
        vocab.insert("a".into(), json!(11));
        vocab.insert("c".into(), json!(12));
        vocab.insert("t".into(), json!(13));
        vocab.insert("ca".into(), json!(14));
        vocab.insert("cat".into(), json!(15));
        vocab.insert("▁cat".into(), json!(16));
        vocab.insert("猫".into(), json!(17));
        vocab.insert("咪".into(), json!(18));
        vocab.insert("猫咪".into(), json!(19));
        vocab.insert("<0xF0>".into(), json!(20));
        vocab.insert("<0x9F>".into(), json!(21));
        vocab.insert("<0x98>".into(), json!(22));
        vocab.insert("<0xBA>".into(), json!(23));

        json!({
            "version": "1.0",
            "padding": {"pad_id": 0, "pad_token": "<pad>"},
            "added_tokens": [
                {"id": 0, "content": "<pad>", "special": true},
                {"id": 1, "content": "<eos>", "special": true},
                {"id": 3, "content": "<unk>", "special": true}
            ],
            "normalizer": {
                "type": "Replace",
                "pattern": {"String": " "},
                "content": "▁"
            },
            "model": {
                "type": "BPE",
                "unk_token": "<unk>",
                "byte_fallback": true,
                "vocab": vocab,
                "merges": [
                    ["c", "a"],
                    ["ca", "t"],
                    ["▁", "cat"],
                    ["猫", "咪"]
                ]
            }
        })
        .to_string()
    }

    #[test]
    fn encode_english_chinese_mixed_emoji_and_padding() {
        let tok = GemmaTokenizer::from_json_str(&sample_tokenizer_json()).unwrap();
        assert_eq!(tok.encode("A Cat", true, 8), vec![11, 16, 1, 0, 0, 0, 0, 0]);
        assert_eq!(tok.encode("猫咪", true, 6), vec![19, 1, 0, 0, 0, 0]);
        assert_eq!(tok.encode("猫咪 cat", true, 8), vec![19, 16, 1, 0, 0, 0, 0, 0]);
        assert_eq!(tok.encode("😺", true, 8), vec![20, 21, 22, 23, 1, 0, 0, 0]);
        let ids_trunc = tok.encode("a cat 猫咪", true, 3);
        assert_eq!(ids_trunc.len(), 3);
        assert_eq!(ids_trunc[2], 1);
    }

    #[test]
    fn tbin_roundtrip_and_corrupt_guard() {
        let dir = std::env::temp_dir().join(format!("trove_tok_test_{}", std::process::id()));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).unwrap();
        let json_path = dir.join("tokenizer.json");
        fs::write(&json_path, sample_tokenizer_json()).unwrap();

        let t1 = GemmaTokenizer::load(&json_path).unwrap();
        let bin_path = dir.join("tokenizer.tbin");
        assert!(bin_path.is_file());
        let t2 = GemmaTokenizer::load(&json_path).unwrap();
        assert_eq!(t1.encode("A Cat 猫咪", true, 16), t2.encode("A Cat 猫咪", true, 16));

        // Corrupt tbin claiming u64::MAX length must be rejected cleanly and rebuilt from JSON
        let mut hostile = Vec::new();
        hostile.extend_from_slice(&TBIN_MAGIC);
        hostile.extend_from_slice(&u64::MAX.to_le_bytes());
        hostile.extend_from_slice(&u64::MAX.to_le_bytes());
        hostile.extend_from_slice(&u64::MAX.to_le_bytes());
        fs::write(&bin_path, &hostile).unwrap();
        let t3 = GemmaTokenizer::load(&json_path).unwrap();
        assert_eq!(t3.encode("A Cat", true, 8), vec![11, 16, 1, 0, 0, 0, 0, 0]);

        let _ = fs::remove_dir_all(&dir);
    }
}
