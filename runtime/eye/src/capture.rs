//! Screen capture, pure-Rust PNG decoding, in-place secret redaction,
//! optional atomic raw RGBA8 output, and SHA-256 receipt generation.

use crate::policy::{chmod_0600, confine_output_path, create_private_file_excl, ensure_private_subdir};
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
    pub grid_out_path: Option<String>,
    pub grid_step: u32,
    pub redacts: Vec<RedactRect>,
}

#[derive(Debug, Clone, Serialize)]
pub struct CaptureResult {
    pub ok: bool,
    pub path: String,
    pub raw_path: Option<String>,
    pub grid_path: String,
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

#[derive(Debug, Clone, Serialize)]
pub struct GridResult {
    pub ok: bool,
    pub path: String,
    pub width: u32,
    pub height: u32,
    pub step: u32,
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

/// Tiny built-in 5x7 bitmap font for coordinate digits `0-9` and `,`.
/// Each row stores 5 columns in the low 5 bits (bit 4 = leftmost pixel).
fn glyph_5x7(ch: char) -> Option<[u8; 7]> {
    Some(match ch {
        '0' => [0b01110, 0b10001, 0b10011, 0b10101, 0b11001, 0b10001, 0b01110],
        '1' => [0b00100, 0b01100, 0b00100, 0b00100, 0b00100, 0b00100, 0b01110],
        '2' => [0b01110, 0b10001, 0b00001, 0b00110, 0b01000, 0b10000, 0b11111],
        '3' => [0b11110, 0b00001, 0b00001, 0b01110, 0b00001, 0b00001, 0b11110],
        '4' => [0b00010, 0b00110, 0b01010, 0b10010, 0b11111, 0b00010, 0b00010],
        '5' => [0b11111, 0b10000, 0b11110, 0b00001, 0b00001, 0b10001, 0b01110],
        '6' => [0b00110, 0b01000, 0b10000, 0b11110, 0b10001, 0b10001, 0b01110],
        '7' => [0b11111, 0b00001, 0b00010, 0b00100, 0b01000, 0b01000, 0b01000],
        '8' => [0b01110, 0b10001, 0b10001, 0b01110, 0b10001, 0b10001, 0b01110],
        '9' => [0b01110, 0b10001, 0b10001, 0b01111, 0b00001, 0b00010, 0b01100],
        ',' => [0b00000, 0b00000, 0b00000, 0b00000, 0b00110, 0b00010, 0b00100],
        _ => return None,
    })
}

#[inline]
fn blend_pixel(rgba: &mut [u8], stride: usize, width: u32, height: u32, x: u32, y: u32, src: [u8; 3], alpha: u8) {
    if x >= width || y >= height {
        return;
    }
    let off = y as usize * stride + x as usize * 4;
    let a = alpha as u32;
    let inv = 255 - a;
    rgba[off] = ((src[0] as u32 * a + rgba[off] as u32 * inv + 127) / 255) as u8;
    rgba[off + 1] = ((src[1] as u32 * a + rgba[off + 1] as u32 * inv + 127) / 255) as u8;
    rgba[off + 2] = ((src[2] as u32 * a + rgba[off + 2] as u32 * inv + 127) / 255) as u8;
    rgba[off + 3] = 255;
}

fn draw_label(rgba: &mut [u8], width: u32, height: u32, x0: u32, y0: u32, text: &str) {
    if x0 >= width || y0 >= height || text.is_empty() {
        return;
    }
    let stride = width as usize * 4;
    let glyph_count = text.chars().count() as u32;
    let pill_w = glyph_count * 6 + 1;
    let pill_h = 9u32;

    // Dark translucent pill background for high contrast over light or dark windows.
    let x_end = x0.saturating_add(pill_w).min(width);
    let y_end = y0.saturating_add(pill_h).min(height);
    for y in y0..y_end {
        for x in x0..x_end {
            blend_pixel(rgba, stride, width, height, x, y, [8, 12, 18], 210);
        }
    }

    let mut cx = x0.saturating_add(1);
    let cy = y0.saturating_add(1);
    for ch in text.chars() {
        if let Some(rows) = glyph_5x7(ch) {
            for (ry, &bits) in rows.iter().enumerate() {
                for rx in 0..5u32 {
                    if (bits >> (4 - rx)) & 1 == 1 {
                        blend_pixel(
                            rgba,
                            stride,
                            width,
                            height,
                            cx.saturating_add(rx),
                            cy.saturating_add(ry as u32),
                            [80, 245, 255],
                            255,
                        );
                    }
                }
            }
        }
        cx = cx.saturating_add(6);
    }
}

/// Overlay a deterministic coordinate grid with 5x7 bitmap labels onto an RGBA8 buffer.
/// `step` is clamped to `>= 25`. Safe on empty, tiny, or odd-sized buffers.
pub fn draw_coordinate_grid(rgba: &mut [u8], width: u32, height: u32, step: u32) {
    if width == 0 || height == 0 {
        return;
    }
    let expected = match (width as usize)
        .checked_mul(height as usize)
        .and_then(|p| p.checked_mul(4))
    {
        Some(n) => n,
        None => return,
    };
    if rgba.len() < expected {
        return;
    }

    let step = step.max(25);
    let stride = width as usize * 4;
    let minor_rgb = [0u8, 220, 255];
    let minor_alpha = 90u8;
    let major_rgb = [180u8, 245, 255];
    let major_alpha = 158u8;

    // Vertical lines at x = 0, step, 2*step, ...
    let mut x = 0u32;
    while x < width {
        let (rgb, alpha) = if x % 500 == 0 {
            (major_rgb, major_alpha)
        } else {
            (minor_rgb, minor_alpha)
        };
        for y in 0..height {
            blend_pixel(rgba, stride, width, height, x, y, rgb, alpha);
        }
        x = match x.checked_add(step) {
            Some(next) => next,
            None => break,
        };
    }

    // Horizontal lines at y = 0, step, 2*step, ...
    let mut y = 0u32;
    while y < height {
        let (rgb, alpha) = if y % 500 == 0 {
            (major_rgb, major_alpha)
        } else {
            (minor_rgb, minor_alpha)
        };
        for x in 0..width {
            blend_pixel(rgba, stride, width, height, x, y, rgb, alpha);
        }
        y = match y.checked_add(step) {
            Some(next) => next,
            None => break,
        };
    }

    // Top-edge X labels: step, 2*step, ...
    let mut lx = step;
    while lx < width {
        draw_label(rgba, width, height, lx.saturating_add(2), 2, &lx.to_string());
        lx = match lx.checked_add(step) {
            Some(next) => next,
            None => break,
        };
    }

    // Left-edge Y labels: step, 2*step, ...
    let mut ly = step;
    while ly < height {
        draw_label(rgba, width, height, 2, ly.saturating_add(2), &ly.to_string());
        ly = match ly.checked_add(step) {
            Some(next) => next,
            None => break,
        };
    }

    // Compact `x,y` markers at major intersections (`step * 2` intervals).
    if let Some(major) = step.checked_mul(2) {
        let mut iy = major;
        while iy < height {
            let mut ix = major;
            while ix < width {
                let text = format!("{ix},{iy}");
                draw_label(
                    rgba,
                    width,
                    height,
                    ix.saturating_add(2),
                    iy.saturating_add(2),
                    &text,
                );
                ix = match ix.checked_add(major) {
                    Some(next) => next,
                    None => break,
                };
            }
            iy = match iy.checked_add(major) {
                Some(next) => next,
                None => break,
            };
        }
    }
}

/// Standalone PNG -> coordinate-gridded PNG helper.
pub fn run_grid(in_path: &Path, out_path: &Path, step: u32) -> GridResult {
    let start = Instant::now();
    let clamped = step.max(25);
    let raw_out_str = out_path.to_string_lossy().to_string();

    let confined_out = match confine_output_path(&raw_out_str) {
        Ok(p) => p,
        Err(e) => {
            return GridResult {
                ok: false,
                path: raw_out_str,
                width: 0,
                height: 0,
                step: clamped,
                elapsed_ms: start.elapsed().as_secs_f64() * 1000.0,
                error: Some(e),
            };
        }
    };
    let out_str = confined_out.to_string_lossy().to_string();

    let (width, height, mut rgba) = match decode_png_to_rgba8(in_path) {
        Ok(v) => v,
        Err(e) => {
            return GridResult {
                ok: false,
                path: out_str,
                width: 0,
                height: 0,
                step: clamped,
                elapsed_ms: start.elapsed().as_secs_f64() * 1000.0,
                error: Some(e),
            };
        }
    };

    draw_coordinate_grid(&mut rgba, width, height, clamped);
    if let Err(e) = encode_rgba8_to_png_atomic(&confined_out, width, height, &rgba) {
        return GridResult {
            ok: false,
            path: out_str,
            width,
            height,
            step: clamped,
            elapsed_ms: start.elapsed().as_secs_f64() * 1000.0,
            error: Some(e),
        };
    }

    GridResult {
        ok: true,
        path: out_str,
        width,
        height,
        step: clamped,
        elapsed_ms: start.elapsed().as_secs_f64() * 1000.0,
        error: None,
    }
}

/// Atomically write bytes to `path` via an `O_EXCL` + `0600` sibling `.tmp` file + rename.
pub fn write_atomic(path: &Path, data: &[u8]) -> Result<(), String> {
    if let Some(parent) = path.parent() {
        if !parent.as_os_str().is_empty() {
            fs::create_dir_all(parent).map_err(|e| format!("create_dir_all failed: {e}"))?;
        }
    }
    let tmp_path = temp_sibling(path);
    {
        let mut f = create_private_file_excl(&tmp_path)
            .map_err(|e| format!("create tmp failed: {e}"))?;
        f.write_all(data).map_err(|e| format!("write tmp failed: {e}"))?;
        f.sync_all().map_err(|e| format!("sync tmp failed: {e}"))?;
    }
    fs::rename(&tmp_path, path).map_err(|e| {
        let _ = fs::remove_file(&tmp_path);
        format!("rename tmp failed: {e}")
    })?;
    chmod_0600(path)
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
        let file = create_private_file_excl(&tmp_path)
            .map_err(|e| format!("create tmp png failed: {e}"))?;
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
    })?;
    chmod_0600(path)
}

fn default_capture_path() -> Result<PathBuf, String> {
    let cap_dir = ensure_private_subdir("captures")?;
    let ts = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis())
        .unwrap_or(0);
    Ok(cap_dir.join(format!("palette_eye_{ts}_{}.png", std::process::id())))
}

fn err_result(backend: String, path: String, elapsed_ms: f64, msg: String) -> CaptureResult {
    CaptureResult {
        ok: false,
        path,
        raw_path: None,
        grid_path: String::new(),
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
    let out_path = match opts.out_path.as_deref() {
        Some(p) if !p.trim().is_empty() => match confine_output_path(p) {
            Ok(c) => c,
            Err(e) => {
                return err_result(
                    backend,
                    p.to_string(),
                    start.elapsed().as_secs_f64() * 1000.0,
                    e,
                );
            }
        },
        _ => match default_capture_path() {
            Ok(p) => p,
            Err(e) => {
                return err_result(
                    backend,
                    String::new(),
                    start.elapsed().as_secs_f64() * 1000.0,
                    e,
                );
            }
        },
    };
    let out_str = out_path.to_string_lossy().to_string();

    let confined_raw = match opts.raw_out_path.as_deref() {
        Some(p) if !p.trim().is_empty() => match confine_output_path(p) {
            Ok(c) => Some(c),
            Err(e) => {
                return err_result(
                    backend,
                    out_str,
                    start.elapsed().as_secs_f64() * 1000.0,
                    e,
                );
            }
        },
        _ => None,
    };

    let confined_grid = match opts.grid_out_path.as_deref() {
        Some(p) if !p.trim().is_empty() => match confine_output_path(p) {
            Ok(c) => Some(c),
            Err(e) => {
                return err_result(
                    backend,
                    out_str,
                    start.elapsed().as_secs_f64() * 1000.0,
                    e,
                );
            }
        },
        _ => None,
    };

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

    let _ = chmod_0600(&out_path);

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

    let raw_path_out = if let Some(ref raw_p) = confined_raw {
        if let Err(e) = write_atomic(raw_p, &rgba) {
            return err_result(
                backend,
                out_str,
                start.elapsed().as_secs_f64() * 1000.0,
                e,
            );
        }
        Some(raw_p.to_string_lossy().to_string())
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

    let grid_path = match confined_grid {
        Some(ref grid_p) => {
            draw_coordinate_grid(&mut rgba, width, height, opts.grid_step);
            if let Err(e) = encode_rgba8_to_png_atomic(grid_p, width, height, &rgba) {
                return err_result(
                    backend,
                    out_str,
                    start.elapsed().as_secs_f64() * 1000.0,
                    e,
                );
            }
            grid_p.to_string_lossy().to_string()
        }
        None => String::new(),
    };

    CaptureResult {
        ok: true,
        path: out_str,
        raw_path: raw_path_out,
        grid_path,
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
