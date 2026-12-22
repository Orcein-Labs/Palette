//! Screen capture, pure-Rust PNG decoding, in-place secret redaction,
//! optional atomic raw RGBA8 output, and SHA-256 receipt generation.

use crate::status::{detect_capture_backend, detect_session};
use png::{BitDepth, ColorType, Decoder, Encoder, Transformations};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::fs::{self, File};
use std::io::{BufReader, BufWriter, Write};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RedactRect {
    pub x: i32,
    pub y: i32,
    pub w: i32,
    pub h: i32,
}

impl RedactRect {
    pub fn parse(spec: &str) -> Result<Self, String> {
        let parts: Vec<&str> = spec.split(',').map(|s| s.trim()).collect();
        if parts.len() != 4 {
            return Err(format!("invalid redact rect '{spec}', expected x,y,w,h"));
        }
        let x = parts[0].parse::<i32>().map_err(|_| format!("bad x in '{spec}'"))?;
        let y = parts[1].parse::<i32>().map_err(|_| format!("bad y in '{spec}'"))?;
        let w = parts[2].parse::<i32>().map_err(|_| format!("bad w in '{spec}'"))?;
        let h = parts[3].parse::<i32>().map_err(|_| format!("bad h in '{spec}'"))?;
        Ok(Self { x, y, w, h })
    }
}

#[derive(Debug, Clone)]
pub struct CaptureOptions {
    pub mode: String,
    pub out_path: Option<String>,
    pub raw_out_path: Option<String>,
    pub redacts: Vec<RedactRect>,
}

#[derive(Debug, Clone, Serialize)]
pub struct CaptureResult {
    pub ok: bool,
    pub path: String,
    pub raw_path: Option<String>,
    pub width: u32,
    pub height: u32,
    pub bytes: u64,
    pub sha256: String,
    pub backend: String,
    pub redacted_count: usize,
    pub elapsed_ms: f64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
}

pub fn sha256_hex(data: &[u8]) -> String {
    let mut hasher = Sha256::new();
    hasher.update(data);
    let digest = hasher.finalize();
    let mut out = String::with_capacity(digest.len() * 2);
    for b in digest {
        use std::fmt::Write;
        let _ = write!(&mut out, "{b:02x}");
    }
    out
}

/// Decode a PNG file into tightly-packed row-major RGBA8 bytes (`width * height * 4`).
pub fn decode_png_to_rgba8(path: &Path) -> Result<(u32, u32, Vec<u8>), String> {
    let file = File::open(path).map_err(|e| format!("open png failed: {e}"))?;
    let mut decoder = Decoder::new(BufReader::new(file));
    decoder.set_transformations(Transformations::EXPAND | Transformations::STRIP_16);
    let mut reader = decoder
        .read_info()
        .map_err(|e| format!("png header decode failed: {e}"))?;

    let buf_size = reader
        .output_buffer_size()
        .ok_or_else(|| "png output buffer size overflow".to_string())?;
    let mut buf = vec![0u8; buf_size];
    let info = reader
        .next_frame(&mut buf)
        .map_err(|e| format!("png frame decode failed: {e}"))?;

    if info.bit_depth != BitDepth::Eight {
        return Err(format!("unexpected decoded bit depth: {:?}", info.bit_depth));
    }

    let width = info.width;
    let height = info.height;
    let pixels = (width as usize)
        .checked_mul(height as usize)
        .ok_or_else(|| "image dimensions overflow".to_string())?;
    let src = &buf[..info.buffer_size()];

    let rgba = match info.color_type {
        ColorType::Rgba => src.to_vec(),
        ColorType::Rgb => {
            let mut out = Vec::with_capacity(pixels * 4);
            for chunk in src.chunks_exact(3) {
                out.extend_from_slice(&[chunk[0], chunk[1], chunk[2], 255]);
            }
            out
        }
        ColorType::GrayscaleAlpha => {
            let mut out = Vec::with_capacity(pixels * 4);
            for chunk in src.chunks_exact(2) {
                out.extend_from_slice(&[chunk[0], chunk[0], chunk[0], chunk[1]]);
            }
            out
        }
        ColorType::Grayscale => {
            let mut out = Vec::with_capacity(pixels * 4);
            for &g in src {
                out.extend_from_slice(&[g, g, g, 255]);
            }
            out
        }
        ColorType::Indexed => {
            return Err("unexpected indexed png after EXPAND transform".to_string());
        }
    };

    if rgba.len() != pixels * 4 {
        return Err(format!(
            "decoded RGBA length mismatch: got {}, expected {}",
            rgba.len(),
            pixels * 4
        ));
    }
    Ok((width, height, rgba))
}

/// Paint solid opaque black `(0, 0, 0, 255)` over each clamped rect.
/// Returns the number of rects that intersected the image bounds.
pub fn apply_redactions(rgba: &mut [u8], width: u32, height: u32, rects: &[RedactRect]) -> usize {
    let w = width as i64;
    let h = height as i64;
    let stride = width as usize * 4;
    let mut applied = 0usize;

    for r in rects {
        if r.w <= 0 || r.h <= 0 {
            continue;
        }
        let x0 = (r.x as i64).clamp(0, w);
        let y0 = (r.y as i64).clamp(0, h);
        let x1 = (r.x as i64 + r.w as i64).clamp(0, w);
        let y1 = (r.y as i64 + r.h as i64).clamp(0, h);
        if x1 <= x0 || y1 <= y0 {
            continue;
        }
        for y in y0 as usize..y1 as usize {
            let row_start = y * stride;
            for x in x0 as usize..x1 as usize {
                let off = row_start + x * 4;
                rgba[off] = 0;
                rgba[off + 1] = 0;
                rgba[off + 2] = 0;
                rgba[off + 3] = 255;
            }
        }
        applied += 1;
    }
    applied
}

/// Atomically write bytes to `path` via a sibling `.tmp` file + rename.
pub fn write_atomic(path: &Path, data: &[u8]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| format!("create_dir_all failed: {e}"))?;
        }
    }
    let tmp_path = temp_sibling(path);
    {
        let mut f = File::create(&tmp_path).map_err(|e| format!("create tmp failed: {e}"))?;
        f.write_all(data).map_err(|e| format!("write tmp failed: {e}"))?;
        f.sync_all().map_err(|e| format!("sync tmp failed: {e}"))?;
    }
    fs::rename(&tmp_path, path).map_err(|e| {
        let _ = fs::remove_file(&tmp_path);
        format!("rename tmp failed: {e}")
    })
}

fn temp_sibling(path: &Path) -> PathBuf {
    let fname = path
        .file_name()
        .map(|s| s.to_string_lossy().to_string())
        .unwrap_or_else(|| "palette_eye".to_string());
    let pid = std::process::id();
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.subsec_nanos())
        .unwrap_or(0);
    path.with_file_name(format!(".{fname}.{pid}.{nanos}.tmp"))
}

/// Encode RGBA8 pixels to a PNG file atomically.
pub fn encode_rgba8_to_png_atomic(
    path: &Path,
    width: u32,
    height: u32,
    rgba: &[u8],
) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| format!("create_dir_all failed: {e}"))?;
        }
    }
    let tmp_path = temp_sibling(path);
    {
        let file = File::create(&tmp_path).map_err(|e| format!("create tmp png failed: {e}"))?;
        let mut writer = BufWriter::new(file);
        let mut encoder = Encoder::new(&mut writer, width, height);
        encoder.set_color(ColorType::Rgba);
        encoder.set_depth(BitDepth::Eight);
        let mut png_writer = encoder
            .write_header()
            .map_err(|e| format!("png header write failed: {e}"))?;
        png_writer
            .write_image_data(rgba)
            .map_err(|e| format!("png data write failed: {e}"))?;
        png_writer
            .finish()
            .map_err(|e| format!("png finish failed: {e}"))?;
        let inner = writer
            .into_inner()
            .map_err(|e| format!("png flush failed: {e}"))?;
        inner
            .sync_all()
            .map_err(|e| format!("png sync failed: {e}"))?;
    }
    fs::rename(&tmp_path, path).map_err(|e| {
        let _ = fs::remove_file(&tmp_path);
        format!("rename tmp png failed: {e}")
    })
}

fn default_capture_path() -> String {
    let ts = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    format!("/tmp/palette_eye_{ts}_{}.png", std::process::id())
}

fn err_result(backend: String, path: String, elapsed_ms: f64, msg: String) -> CaptureResult {
    CaptureResult {
        ok: false,
        path,
        raw_path: None,
        width: 0,
        height: 0,
        bytes: 0,
        sha256: String::new(),
        backend,
        redacted_count: 0,
        elapsed_ms,
        error: Some(msg),
    }
}

pub fn run_capture(opts: &CaptureOptions) -> CaptureResult {
    let start = Instant::now();
    let session = detect_session();
    let backend = detect_capture_backend(&session);
    let out_str = opts
        .out_path
        .clone()
        .unwrap_or_else(default_capture_path);
    let out_path = PathBuf::from(&out_str);

    if let Some(parent) = out_path.parent() {
        if !parent.as_os_str().is_empty() {
            if let Err(e) = fs::create_dir_all(parent) {
                return err_result(
                    backend,
                    out_str,
                    start.elapsed().as_secs_f64() * 1000.0,
                    format!("create parent dir failed: {e}"),
                );
            }
        }
    }

    let mode_flag = match opts.mode.as_str() {
        "fullscreen" | "" => "-f",
        "active" => "-a",
        other => {
            return err_result(
                backend,
                out_str,
                start.elapsed().as_secs_f64() * 1000.0,
                format!("unsupported capture mode: {other}"),
            );
        }
    };

    let cmd_res = match backend.as_str() {
        "spectacle" => Command::new("spectacle")
            .args(["-b", "-n", mode_flag, "-o", &out_str])
            .output(),
        "grim" => Command::new("grim").arg(&out_str).output(),
        _ => {
            return err_result(
                backend,
                out_str,
                start.elapsed().as_secs_f64() * 1000.0,
                "no supported capture backend (spectacle or grim) found".to_string(),
            );
        }
    };

    match cmd_res {
        Ok(out) if out.status.success() => {}
        Ok(out) => {
            let stderr = String::from_utf8_lossy(&out.stderr).trim().to_string();
            return err_result(
                backend,
                out_str,
                start.elapsed().as_secs_f64() * 1000.0,
                format!("capture backend failed ({}): {stderr}", out.status),
            );
        }
        Err(e) => {
            return err_result(
                backend,
                out_str,
                start.elapsed().as_secs_f64() * 1000.0,
                format!("failed to invoke capture backend: {e}"),
            );
        }
    }

    let (width, height, mut rgba) = match decode_png_to_rgba8(&out_path) {
        Ok(v) => v,
        Err(e) => {
            return err_result(
                backend,
                out_str,
                start.elapsed().as_secs_f64() * 1000.0,
                e,
            );
        }
    };

    let redacted_count = if !opts.redacts.is_empty() {
        let count = apply_redactions(&mut rgba, width, height, &opts.redacts);
        if count > 0 {
            if let Err(e) = encode_rgba8_to_png_atomic(&out_path, width, height, &rgba) {
                return err_result(
                    backend,
                    out_str,
                    start.elapsed().as_secs_f64() * 1000.0,
                    e,
                );
            }
        }
        count
    } else {
        0
    };

    let raw_path_out = if let Some(ref raw_str) = opts.raw_out_path {
        let raw_p = PathBuf::from(raw_str);
        if let Err(e) = write_atomic(&raw_p, &rgba) {
            return err_result(
                backend,
                out_str,
                start.elapsed().as_secs_f64() * 1000.0,
                e,
            );
        }
        Some(raw_str.clone())
    } else {
        None
    };

    let png_bytes = match fs::read(&out_path) {
        Ok(b) => b,
        Err(e) => {
            return err_result(
                backend,
                out_str,
                start.elapsed().as_secs_f64() * 1000.0,
                format!("read final png failed: {e}"),
            );
        }
    };
    let bytes = png_bytes.len() as u64;
    let sha256 = sha256_hex(&png_bytes);

    CaptureResult {
        ok: true,
        path: out_str,
        raw_path: raw_path_out,
        width,
        height,
        bytes,
        sha256,
        backend,
        redacted_count,
        elapsed_ms: start.elapsed().as_secs_f64() * 1000.0,
        error: None,
    }
}
