use base64::{Engine as _, engine::general_purpose::STANDARD};
use chrono::{DateTime, Utc};
use image::{ImageFormat, ImageReader, Rgb, RgbImage, imageops::FilterType};
use ort::{
    environment::Environment,
    session::{Session, builder::GraphOptimizationLevel},
    value::Tensor,
};
use serde::Serialize;
use serde_json::Value;
use std::{
    collections::{HashMap, HashSet},
    io::Cursor,
    path::Path,
    sync::Mutex,
    time::{Duration, Instant},
};

pub const MAX_IMAGE_BYTES: usize = 512 * 1024;
pub const MAX_PIXELS: u64 = 1024 * 1024;
pub const MODEL_VERSION: &str = "ddddocr-1.6.1-rust-ort-v1";
const DET_INPUT_SIZE: usize = 416;
const MIN_VOTES: usize = 4;
const MIN_GAP: usize = 3;

#[derive(Debug)]
pub enum SolverError {
    Input(&'static str),
    DeadlineExceeded,
    Internal(String),
}

pub struct Budget {
    end: Instant,
}

impl Budget {
    pub fn parse(deadline: &str) -> Result<Self, SolverError> {
        let when = DateTime::parse_from_rfc3339(deadline)
            .map_err(|_| SolverError::Input("invalid_deadline"))?;
        let left = when
            .with_timezone(&Utc)
            .signed_duration_since(Utc::now())
            .to_std()
            .map_err(|_| SolverError::Input("deadline_out_of_range"))?;
        if left.is_zero() || left > Duration::from_secs(30) {
            return Err(SolverError::Input("deadline_out_of_range"));
        }
        Ok(Self {
            end: Instant::now() + left,
        })
    }

    pub fn check(&self) -> Result<(), SolverError> {
        if Instant::now() >= self.end {
            Err(SolverError::DeadlineExceeded)
        } else {
            Ok(())
        }
    }
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize)]
pub struct Point {
    pub x: i32,
    pub y: i32,
}

#[derive(Debug, Clone, Copy)]
pub struct BBox {
    pub x1: i32,
    pub y1: i32,
    pub x2: i32,
    pub y2: i32,
}

#[derive(Debug, Clone)]
pub struct Candidate {
    pub box_: BBox,
    pub votes: HashMap<char, usize>,
}

#[derive(Serialize)]
pub struct SolveResponse {
    pub status: &'static str,
    pub reason: &'static str,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub answer: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub clicks: Option<Vec<Point>>,
    pub elapsed_ms: u64,
    pub model_version: &'static str,
}

pub fn decode_image(value: &str) -> Result<RgbImage, SolverError> {
    if value.len() > 700_000 {
        return Err(SolverError::Input("image_too_large"));
    }
    let b64 = if value.starts_with("data:") {
        if let Some(rest) = value
            .strip_prefix("data:image/png;base64,")
            .or_else(|| value.strip_prefix("data:image/jpeg;base64,"))
        {
            rest
        } else {
            return Err(SolverError::Input("invalid_image_type"));
        }
    } else {
        value
    };
    let data = STANDARD
        .decode(b64)
        .map_err(|_| SolverError::Input("invalid_base64"))?;
    if data.is_empty() || data.len() > MAX_IMAGE_BYTES {
        return Err(SolverError::Input("image_too_large"));
    }
    let reader = ImageReader::new(Cursor::new(&data))
        .with_guessed_format()
        .map_err(|_| SolverError::Input("invalid_image"))?;
    match reader.format() {
        Some(ImageFormat::Png | ImageFormat::Jpeg) => {}
        _ => return Err(SolverError::Input("invalid_image_type")),
    }
    let (w, h) = reader
        .into_dimensions()
        .map_err(|_| SolverError::Input("invalid_image"))?;
    if w == 0 || h == 0 || w > 2048 || h > 2048 || (w as u64) * (h as u64) > MAX_PIXELS {
        return Err(SolverError::Input("image_dimensions_exceeded"));
    }
    let img = ImageReader::new(Cursor::new(&data))
        .with_guessed_format()
        .map_err(|_| SolverError::Input("invalid_image"))?
        .decode()
        .map_err(|_| SolverError::Input("invalid_image"))?;
    Ok(img.into_rgb8())
}

fn overlaps(a: BBox, b: BBox) -> bool {
    let left = a.x1.max(b.x1);
    let top = a.y1.max(b.y1);
    let right = a.x2.min(b.x2);
    let bottom = a.y2.min(b.y2);
    let inter = (right - left).max(0) as f64 * (bottom - top).max(0) as f64;
    let area_a = (a.x2 - a.x1).max(0) as f64 * (a.y2 - a.y1).max(0) as f64;
    let area_b = (b.x2 - b.x1).max(0) as f64 * (b.y2 - b.y1).max(0) as f64;
    let union = area_a + area_b - inter;
    union > 0.0 && inter / union >= 0.6
}

/// Global ordered assignment avoiding greedy candidate reuse.
/// Matches `assign_targets` in `ocr/solver.py` exactly.
pub fn assign_targets(
    targets: &[char],
    candidates: &[Candidate],
    min_votes: usize,
    min_gap: usize,
) -> Option<Vec<Point>> {
    let k = targets.len();
    let n = candidates.len();
    if !(1..=3).contains(&k) || n < k || n > 12 {
        return None;
    }

    let mut solutions: Vec<(usize, Vec<usize>)> = Vec::new();
    let mut chosen = Vec::with_capacity(k);
    let mut used = vec![false; n];

    fn backtrack(
        depth: usize,
        targets: &[char],
        candidates: &[Candidate],
        min_votes: usize,
        score: usize,
        used: &mut [bool],
        chosen: &mut Vec<usize>,
        solutions: &mut Vec<(usize, Vec<usize>)>,
    ) {
        if depth == targets.len() {
            solutions.push((score, chosen.clone()));
            return;
        }
        let word = targets[depth];
        for (i, cand) in candidates.iter().enumerate() {
            if used[i] {
                continue;
            }
            let v = cand.votes.get(&word).copied().unwrap_or(0);
            if v < min_votes {
                continue;
            }
            used[i] = true;
            chosen.push(i);
            backtrack(
                depth + 1,
                targets,
                candidates,
                min_votes,
                score + v,
                used,
                chosen,
                solutions,
            );
            chosen.pop();
            used[i] = false;
        }
    }

    backtrack(
        0,
        targets,
        candidates,
        min_votes,
        0,
        &mut used,
        &mut chosen,
        &mut solutions,
    );

    if solutions.is_empty() {
        return None;
    }
    solutions.sort_by(|a, b| b.0.cmp(&a.0));
    if solutions.len() > 1 && solutions[0].0 - solutions[1].0 < min_gap {
        return None;
    }

    let mut clicks = Vec::with_capacity(k);
    let mut seen = HashSet::with_capacity(k);
    for &idx in &solutions[0].1 {
        let b = candidates[idx].box_;
        let pt = Point {
            x: (b.x1 + b.x2) / 2,
            y: (b.y1 + b.y2) / 2,
        };
        if !seen.insert(pt) {
            return None;
        }
        clicks.push(pt);
    }
    Some(clicks)
}

fn crop_rgb(img: &RgbImage, x1: u32, y1: u32, x2: u32, y2: u32) -> RgbImage {
    let w = x2.saturating_sub(x1);
    let h = y2.saturating_sub(y1);
    let mut out = RgbImage::new(w, h);
    for y in 0..h {
        for x in 0..w {
            out.put_pixel(x, y, *img.get_pixel(x1 + x, y1 + y));
        }
    }
    out
}

/// Rotate an RGB image around its center with `expand=true`, white fill, and bilinear sampling.
fn rotate_expand_white(src: &RgbImage, angle_deg: f32) -> RgbImage {
    if angle_deg == 0.0 {
        return src.clone();
    }
    let rad = -angle_deg.to_radians();
    let (cos_a, sin_a) = (rad.cos(), rad.sin());
    let (sw, sh) = (src.width() as f32, src.height() as f32);
    let dw = (sw * cos_a.abs() + sh * sin_a.abs()).ceil().max(1.0) as u32;
    let dh = (sw * sin_a.abs() + sh * cos_a.abs()).ceil().max(1.0) as u32;
    let scx = (sw - 1.0) * 0.5;
    let scy = (sh - 1.0) * 0.5;
    let dcx = (dw as f32 - 1.0) * 0.5;
    let dcy = (dh as f32 - 1.0) * 0.5;

    let mut dst = RgbImage::from_pixel(dw, dh, Rgb([255, 255, 255]));
    let max_x = src.width() as i32 - 1;
    let max_y = src.height() as i32 - 1;

    for dy in 0..dh {
        let fy = dy as f32 - dcy;
        for dx in 0..dw {
            let fx = dx as f32 - dcx;
            let sx = fx * cos_a + fy * sin_a + scx;
            let sy = -fx * sin_a + fy * cos_a + scy;
            if sx < -0.5 || sy < -0.5 || sx > sw - 0.5 || sy > sh - 0.5 {
                continue;
            }
            let x0 = sx.floor() as i32;
            let y0 = sy.floor() as i32;
            let wx = sx - x0 as f32;
            let wy = sy - y0 as f32;
            let mut rgb = [0.0f32; 3];
            for (oy, ky) in [(0, 1.0 - wy), (1, wy)] {
                let py = (y0 + oy).clamp(0, max_y) as u32;
                for (ox, kx) in [(0, 1.0 - wx), (1, wx)] {
                    let px = (x0 + ox).clamp(0, max_x) as u32;
                    let p = src.get_pixel(px, py).0;
                    let w = kx * ky;
                    rgb[0] += p[0] as f32 * w;
                    rgb[1] += p[1] as f32 * w;
                    rgb[2] += p[2] as f32 * w;
                }
            }
            dst.put_pixel(
                dx,
                dy,
                Rgb([
                    rgb[0].round().clamp(0.0, 255.0) as u8,
                    rgb[1].round().clamp(0.0, 255.0) as u8,
                    rgb[2].round().clamp(0.0, 255.0) as u8,
                ]),
            );
        }
    }
    dst
}

fn color_filter_mask(image: &RgbImage) -> RgbImage {
    let mut clean = RgbImage::from_pixel(image.width(), image.height(), Rgb([255, 255, 255]));
    for (x, y, p) in image.enumerate_pixels() {
        let r = p.0[0] as i16;
        let g = p.0[1] as i16;
        let b = p.0[2] as i16;
        if g < 110 && (b - g > 40 || r - g > 40) {
            clean.put_pixel(x, y, Rgb([0, 0, 0]));
        }
    }
    clean
}

/// Convert RGB image to NCHW float32 grayscale tensor `[1, 1, 64, target_w]` in `[0, 1]`.
fn preprocess_ocr(img: &RgbImage) -> (usize, Vec<f32>) {
    let target_h = 64u32;
    let target_w = ((img.width() as f32 * (target_h as f32 / img.height().max(1) as f32)) as u32)
        .max(1);
    let resized = image::imageops::resize(img, target_w, target_h, FilterType::Lanczos3);
    let mut data = Vec::with_capacity((target_h * target_w) as usize);
    for p in resized.pixels() {
        let gray = 0.299 * p.0[0] as f32 + 0.587 * p.0[1] as f32 + 0.114 * p.0[2] as f32;
        data.push(gray / 255.0);
    }
    (target_w as usize, data)
}

/// Letterbox RGB image onto 416x416 canvas (fill=114), BGR channel order CHW float32.
fn preprocess_det(img: &RgbImage) -> (f32, Vec<f32>) {
    let (h, w) = (img.height() as usize, img.width() as usize);
    let r = (DET_INPUT_SIZE as f32 / h as f32).min(DET_INPUT_SIZE as f32 / w as f32);
    let rw = (w as f32 * r) as u32;
    let rh = (h as f32 * r) as u32;
    let resized = image::imageops::resize(img, rw.max(1), rh.max(1), FilterType::Triangle);

    let plane = DET_INPUT_SIZE * DET_INPUT_SIZE;
    let mut data = vec![114.0f32; 3 * plane];
    for y in 0..rh.min(DET_INPUT_SIZE as u32) as usize {
        for x in 0..rw.min(DET_INPUT_SIZE as u32) as usize {
            let p = resized.get_pixel(x as u32, y as u32).0;
            let idx = y * DET_INPUT_SIZE + x;
            // cv2.imdecode produces BGR
            data[idx] = p[2] as f32;
            data[plane + idx] = p[1] as f32;
            data[2 * plane + idx] = p[0] as f32;
        }
    }
    (r, data)
}

fn ctc_decode(indices: &[usize], charset: &[String]) -> String {
    let mut out = String::new();
    let mut prev: Option<usize> = None;
    for &idx in indices {
        if prev != Some(idx) && idx != 0 {
            if let Some(s) = charset.get(idx) {
                out.push_str(s);
            }
        }
        prev = Some(idx);
    }
    out
}

fn argmax_slice(s: &[f32]) -> usize {
    let mut best_i = 0;
    let mut best_v = f32::NEG_INFINITY;
    for (i, &v) in s.iter().enumerate() {
        if v > best_v {
            best_v = v;
            best_i = i;
        }
    }
    best_i
}

struct GridTable {
    gx: Vec<f32>,
    gy: Vec<f32>,
    stride: Vec<f32>,
}

impl GridTable {
    fn new(size: usize) -> Self {
        let mut gx = Vec::new();
        let mut gy = Vec::new();
        let mut stride = Vec::new();
        for &s in &[8usize, 16, 32] {
            let cells = size / s;
            for y in 0..cells {
                for x in 0..cells {
                    gx.push(x as f32);
                    gy.push(y as f32);
                    stride.push(s as f32);
                }
            }
        }
        Self { gx, gy, stride }
    }
}

struct OcrModel {
    session: Session,
    input_name: String,
    charset: Vec<String>,
}

impl OcrModel {
    fn classify_tensor(&mut self, w: usize, data: &[f32]) -> Result<String, SolverError> {
        let tensor = Tensor::from_array(([1usize, 1, 64, w], data.to_vec()))
            .map_err(|e| SolverError::Internal(e.to_string()))?;
        let outputs = self
            .session
            .run(ort::inputs![self.input_name.as_str() => tensor])
            .map_err(|e| SolverError::Internal(e.to_string()))?;
        let (shape, values) = outputs[0]
            .try_extract_tensor::<f32>()
            .map_err(|e| SolverError::Internal(e.to_string()))?;
        let dims: Vec<usize> = shape.iter().map(|&d| d as usize).collect();
        let indices = match dims.as_slice() {
            [seq, 1, classes] => (0..*seq)
                .map(|t| argmax_slice(&values[t * classes..(t + 1) * classes]))
                .collect::<Vec<_>>(),
            [1, seq, classes] => (0..*seq)
                .map(|t| argmax_slice(&values[t * classes..(t + 1) * classes]))
                .collect::<Vec<_>>(),
            [seq, classes] => (0..*seq)
                .map(|t| argmax_slice(&values[t * classes..(t + 1) * classes]))
                .collect::<Vec<_>>(),
            _ => return Err(SolverError::Internal("unexpected OCR output shape".into())),
        };
        Ok(ctc_decode(&indices, &self.charset))
    }

    fn classify(&mut self, img: &RgbImage) -> Result<String, SolverError> {
        let (w, data) = preprocess_ocr(img);
        self.classify_tensor(w, &data)
    }
}

struct DetModel {
    session: Session,
    input_name: String,
    grid: GridTable,
}

impl DetModel {
    fn detect(&mut self, img: &RgbImage) -> Result<Vec<BBox>, SolverError> {
        let (ratio, data) = preprocess_det(img);
        let tensor = Tensor::from_array(([1usize, 3, DET_INPUT_SIZE, DET_INPUT_SIZE], data))
            .map_err(|e| SolverError::Internal(e.to_string()))?;
        let outputs = self
            .session
            .run(ort::inputs![self.input_name.as_str() => tensor])
            .map_err(|e| SolverError::Internal(e.to_string()))?;
        let (shape, values) = outputs[0]
            .try_extract_tensor::<f32>()
            .map_err(|e| SolverError::Internal(e.to_string()))?;
        let dims: Vec<usize> = shape.iter().map(|&d| d as usize).collect();
        if dims.len() != 3 || dims[0] != 1 || dims[2] < 6 {
            return Err(SolverError::Internal("unexpected det output shape".into()));
        }
        let num_anchors = dims[1];
        let stride_row = dims[2];
        if num_anchors != self.grid.stride.len() {
            return Err(SolverError::Internal("det anchor count mismatch".into()));
        }

        let mut dets: Vec<(f32, f32, f32, f32, f32)> = Vec::new(); // x1,y1,x2,y2,score
        for i in 0..num_anchors {
            let row = &values[i * stride_row..(i + 1) * stride_row];
            let obj = row[4];
            let mut best_cls = 0.0f32;
            for &c in &row[5..] {
                if c > best_cls {
                    best_cls = c;
                }
            }
            let score = obj * best_cls;
            if score <= 0.1 {
                continue;
            }
            let s = self.grid.stride[i];
            let cx = (row[0] + self.grid.gx[i]) * s;
            let cy = (row[1] + self.grid.gy[i]) * s;
            let bw = row[2].exp() * s;
            let bh = row[3].exp() * s;
            dets.push((
                (cx - bw * 0.5) / ratio,
                (cy - bh * 0.5) / ratio,
                (cx + bw * 0.5) / ratio,
                (cy + bh * 0.5) / ratio,
                score,
            ));
        }

        dets.sort_by(|a, b| b.4.partial_cmp(&a.4).unwrap_or(std::cmp::Ordering::Equal));
        let mut keep: Vec<BBox> = Vec::new();
        let mut suppressed = vec![false; dets.len()];
        let (img_w, img_h) = (img.width() as i32, img.height() as i32);

        for i in 0..dets.len() {
            if suppressed[i] {
                continue;
            }
            let (ax1, ay1, ax2, ay2, _) = dets[i];
            let area_a = (ax2 - ax1 + 1.0) * (ay2 - ay1 + 1.0);
            keep.push(BBox {
                x1: (ax1 as i32).clamp(0, img_w),
                y1: (ay1 as i32).clamp(0, img_h),
                x2: (ax2 as i32).clamp(0, img_w),
                y2: (ay2 as i32).clamp(0, img_h),
            });
            for j in (i + 1)..dets.len() {
                if suppressed[j] {
                    continue;
                }
                let (bx1, by1, bx2, by2, _) = dets[j];
                let xx1 = ax1.max(bx1);
                let yy1 = ay1.max(by1);
                let xx2 = ax2.min(bx2);
                let yy2 = ay2.min(by2);
                let w = (xx2 - xx1 + 1.0).max(0.0);
                let h = (yy2 - yy1 + 1.0).max(0.0);
                let inter = w * h;
                let area_b = (bx2 - bx1 + 1.0) * (by2 - by1 + 1.0);
                if inter / (area_a + area_b - inter) > 0.45 {
                    suppressed[j] = true;
                }
            }
        }
        Ok(keep)
    }
}

struct Models {
    old: OcrModel,
    beta: OcrModel,
    det: DetModel,
}

pub struct Engine {
    models: Mutex<Models>,
}

fn load_session(
    env: &Environment,
    path: &Path,
    threads: usize,
) -> Result<(Session, String), String> {
    let session = Session::builder(env)
        .map_err(|e| format!("session builder: {e}"))?
        .with_optimization_level(GraphOptimizationLevel::Level3)
        .map_err(|e| format!("opt level: {e}"))?
        .with_intra_threads(threads)
        .map_err(|e| format!("intra threads: {e}"))?
        .with_inter_threads(1)
        .map_err(|e| format!("inter threads: {e}"))?
        .commit_from_file(path)
        .map_err(|e| format!("load {}: {e}", path.display()))?;
    let input_name = session
        .inputs()
        .first()
        .map(|i| i.name().to_string())
        .ok_or_else(|| format!("model {} has no inputs", path.display()))?;
    Ok((session, input_name))
}

fn load_charset(path: &Path) -> Result<Vec<String>, String> {
    let text = std::fs::read_to_string(path).map_err(|e| format!("read {}: {e}", path.display()))?;
    serde_json::from_str(&text).map_err(|e| format!("parse {}: {e}", path.display()))
}

impl Engine {
    pub fn load(model_dir: &Path, threads: usize) -> Result<Self, String> {
        let env = ort::environment::init()
            .with_name("libseat-ocr")
            .build()
            .map_err(|e| format!("ort environment: {e}"))?;
        let (old_sess, old_in) = load_session(&env, &model_dir.join("common_old.onnx"), threads)?;
        let (beta_sess, beta_in) = load_session(&env, &model_dir.join("common.onnx"), threads)?;
        let (det_sess, det_in) = load_session(&env, &model_dir.join("common_det.onnx"), threads)?;
        let old_charset = load_charset(&model_dir.join("charset_old.json"))?;
        let beta_charset = load_charset(&model_dir.join("charset_beta.json"))?;

        let mut models = Models {
            old: OcrModel {
                session: old_sess,
                input_name: old_in,
                charset: old_charset,
            },
            beta: OcrModel {
                session: beta_sess,
                input_name: beta_in,
                charset: beta_charset,
            },
            det: DetModel {
                session: det_sess,
                input_name: det_in,
                grid: GridTable::new(DET_INPUT_SIZE),
            },
        };

        // Warm up sessions before accepting traffic
        let warm = RgbImage::from_pixel(120, 40, Rgb([255, 255, 255]));
        models.old.classify(&warm).map_err(|e| format!("{e:?}"))?;
        models.beta.classify(&warm).map_err(|e| format!("{e:?}"))?;
        models.det.detect(&warm).map_err(|e| format!("{e:?}"))?;

        Ok(Self {
            models: Mutex::new(models),
        })
    }

    pub fn solve_login(&self, payload: &Value) -> Result<SolveResponse, SolverError> {
        let started = Instant::now();
        let deadline = payload["deadline"]
            .as_str()
            .ok_or(SolverError::Input("invalid_deadline"))?;
        let budget = Budget::parse(deadline)?;
        let image_b64 = payload["image_base64"]
            .as_str()
            .ok_or(SolverError::Input("invalid_image"))?;
        let image = decode_image(image_b64)?;

        let result = (|| {
            let mut models = self
                .models
                .lock()
                .map_err(|_| SolverError::Internal("model lock poisoned".into()))?;
            budget.check()?;
            let (w, data) = preprocess_ocr(&image);
            let r0 = models
                .old
                .classify_tensor(w, &data)?
                .trim()
                .to_ascii_lowercase();
            budget.check()?;
            let r1 = models
                .beta
                .classify_tensor(w, &data)?
                .trim()
                .to_ascii_lowercase();
            budget.check()?;

            if r0 != r1 || r0.len() != 4 || !r0.bytes().all(|c| c.is_ascii_alphanumeric()) {
                Ok(SolveResponse {
                    status: "abstained",
                    reason: "login_models_disagree_or_invalid",
                    answer: None,
                    clicks: None,
                    elapsed_ms: started.elapsed().as_millis() as u64,
                    model_version: MODEL_VERSION,
                })
            } else {
                Ok(SolveResponse {
                    status: "solved",
                    reason: "dual_model_agreement",
                    answer: Some(r0),
                    clicks: None,
                    elapsed_ms: started.elapsed().as_millis() as u64,
                    model_version: MODEL_VERSION,
                })
            }
        })();

        match result {
            Ok(resp) => Ok(resp),
            Err(SolverError::DeadlineExceeded) => Ok(SolveResponse {
                status: "abstained",
                reason: "deadline_exceeded",
                answer: None,
                clicks: None,
                elapsed_ms: started.elapsed().as_millis() as u64,
                model_version: MODEL_VERSION,
            }),
            Err(e) => Err(e),
        }
    }

    pub fn solve_booking(&self, payload: &Value) -> Result<SolveResponse, SolverError> {
        let started = Instant::now();
        let deadline = payload["deadline"]
            .as_str()
            .ok_or(SolverError::Input("invalid_deadline"))?;
        let budget = Budget::parse(deadline)?;
        let count = payload["required_count"]
            .as_i64()
            .filter(|&c| (1..=3).contains(&c))
            .ok_or(SolverError::Input("invalid_required_count"))? as usize;
        let image_b64 = payload["image_base64"]
            .as_str()
            .ok_or(SolverError::Input("invalid_image"))?;
        let hint_b64 = payload["hint_image_base64"]
            .as_str()
            .ok_or(SolverError::Input("invalid_image"))?;

        let image = decode_image(image_b64)?;
        let hint = decode_image(hint_b64)?;

        let result = (|| {
            let mut models = self
                .models
                .lock()
                .map_err(|_| SolverError::Internal("model lock poisoned".into()))?;

            budget.check()?;
            let h0: String = models
                .old
                .classify(&hint)?
                .chars()
                .filter(|c| ('\u{4e00}'..='\u{9fff}').contains(c))
                .collect();
            budget.check()?;
            let h1: String = models
                .beta
                .classify(&hint)?
                .chars()
                .filter(|c| ('\u{4e00}'..='\u{9fff}').contains(c))
                .collect();
            if h0 != h1 || h0.chars().count() != count {
                return Ok(SolveResponse {
                    status: "abstained",
                    reason: "hint_models_disagree_or_count_mismatch",
                    answer: None,
                    clicks: None,
                    elapsed_ms: started.elapsed().as_millis() as u64,
                    model_version: MODEL_VERSION,
                });
            }
            let targets: Vec<char> = h0.chars().collect();
            let clean = color_filter_mask(&image);

            let mut boxes: Vec<BBox> = Vec::new();
            for variant in [&clean, &image] {
                budget.check()?;
                for b in models.det.detect(variant)? {
                    if b.x2 - b.x1 < 10 || b.y2 - b.y1 < 10 {
                        continue;
                    }
                    if !boxes.iter().any(|&old| overlaps(b, old)) {
                        boxes.push(b);
                    }
                }
            }
            if boxes.len() < count {
                return Ok(SolveResponse {
                    status: "abstained",
                    reason: "too_few_candidates",
                    answer: None,
                    clicks: None,
                    elapsed_ms: started.elapsed().as_millis() as u64,
                    model_version: MODEL_VERSION,
                });
            }
            if boxes.len() > 12 {
                return Ok(SolveResponse {
                    status: "abstained",
                    reason: "too_many_candidates",
                    answer: None,
                    clicks: None,
                    elapsed_ms: started.elapsed().as_millis() as u64,
                    model_version: MODEL_VERSION,
                });
            }

            let mut candidates = Vec::with_capacity(boxes.len());
            // Check 0° first, then ±15°, then ±30°: identical voting set, faster early-prune.
            let angles = [0.0f32, -15.0, 15.0, -30.0, 30.0];
            let total_evals = 2 * angles.len() * 2; // variants * angles * models

            for b in boxes {
                let px1 = (b.x1 - 3).max(0) as u32;
                let py1 = (b.y1 - 3).max(0) as u32;
                let px2 = ((b.x2 + 3).min(image.width() as i32)).max(0) as u32;
                let py2 = ((b.y2 + 3).min(image.height() as i32)).max(0) as u32;
                let crop_orig = crop_rgb(&image, px1, py1, px2, py2);
                let crop_clean = crop_rgb(&clean, px1, py1, px2, py2);

                let mut votes: HashMap<char, usize> = HashMap::new();
                let mut evals_done = 0usize;
                let mut best_vote = 0usize;

                'box_loop: for angle in angles {
                    for variant in [&crop_orig, &crop_clean] {
                        let remaining = total_evals - evals_done;
                        if best_vote + remaining < MIN_VOTES {
                            // Mathematically impossible for any word in this box to reach MIN_VOTES.
                            break 'box_loop;
                        }
                        let rotated = rotate_expand_white(variant, angle);
                        let (rw, rdata) = preprocess_ocr(&rotated);
                        for is_old in [true, false] {
                            let remaining = total_evals - evals_done;
                            if best_vote + remaining < MIN_VOTES {
                                break 'box_loop;
                            }
                            budget.check()?;
                            let text = if is_old {
                                models.old.classify_tensor(rw, &rdata)?
                            } else {
                                models.beta.classify_tensor(rw, &rdata)?
                            };
                            evals_done += 1;
                            let trimmed = text.trim();
                            let mut chars = trimmed.chars();
                            if let (Some(ch), None) = (chars.next(), chars.next()) {
                                if targets.contains(&ch) {
                                    let entry = votes.entry(ch).or_insert(0);
                                    *entry += 1;
                                    if *entry > best_vote {
                                        best_vote = *entry;
                                    }
                                }
                            }
                        }
                    }
                }
                candidates.push(Candidate { box_: b, votes });
            }

            budget.check()?;
            match assign_targets(&targets, &candidates, MIN_VOTES, MIN_GAP) {
                Some(clicks) => Ok(SolveResponse {
                    status: "solved",
                    reason: "unique_ordered_assignment",
                    answer: None,
                    clicks: Some(clicks),
                    elapsed_ms: started.elapsed().as_millis() as u64,
                    model_version: MODEL_VERSION,
                }),
                None => Ok(SolveResponse {
                    status: "abstained",
                    reason: "weak_or_ambiguous_assignment",
                    answer: None,
                    clicks: None,
                    elapsed_ms: started.elapsed().as_millis() as u64,
                    model_version: MODEL_VERSION,
                }),
            }
        })();

        match result {
            Ok(resp) => Ok(resp),
            Err(SolverError::DeadlineExceeded) => Ok(SolveResponse {
                status: "abstained",
                reason: "deadline_exceeded",
                answer: None,
                clicks: None,
                elapsed_ms: started.elapsed().as_millis() as u64,
                model_version: MODEL_VERSION,
            }),
            Err(e) => Err(e),
        }
    }
}
