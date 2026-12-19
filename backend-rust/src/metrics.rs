use std::{
    sync::{
        Arc,
        atomic::{AtomicU64, Ordering},
    },
    time::Instant,
};
#[derive(Default)]
struct Counter {
    count: AtomicU64,
    nanoseconds: AtomicU64,
    errors: AtomicU64,
    abstained: AtomicU64,
}
#[derive(Default)]
pub struct Metrics {
    counters: [Counter; 6],
}
pub struct Measurement {
    metrics: Arc<Metrics>,
    index: usize,
    start: Instant,
    pub success: bool,
    pub abstained: bool,
}
impl Metrics {
    pub fn measure(self: &Arc<Self>, index: usize) -> Measurement {
        Measurement {
            metrics: self.clone(),
            index,
            start: Instant::now(),
            success: false,
            abstained: false,
        }
    }
    pub fn prometheus(&self) -> String {
        let mut out = String::new();
        for (i, name) in [
            "provider_read",
            "provider_authenticate",
            "provider_captcha",
            "provider_write",
            "ocr_login",
            "ocr_booking",
        ]
        .iter()
        .enumerate()
        {
            let c = &self.counters[i];
            let count = c.count.load(Ordering::Relaxed);
            let errors = c.errors.load(Ordering::Relaxed);
            let abstained = c.abstained.load(Ordering::Relaxed);
            out.push_str(&format!("libseat_{name}_duration_count {count}\nlibseat_{name}_duration_seconds_sum {:.6}\n",c.nanoseconds.load(Ordering::Relaxed)as f64/1e9));
            if i >= 4 {
                out.push_str(&format!(
                    "libseat_{name}_solved_total {}\nlibseat_{name}_abstained_total {abstained}\n",
                    count.saturating_sub(errors)
                ));
            }
        }
        let errors = self.counters[..4]
            .iter()
            .map(|c| c.errors.load(Ordering::Relaxed))
            .sum::<u64>();
        out.push_str(&format!("libseat_provider_errors_total {errors}\n"));
        out
    }
}
impl Drop for Measurement {
    fn drop(&mut self) {
        let c = &self.metrics.counters[self.index];
        c.count.fetch_add(1, Ordering::Relaxed);
        c.nanoseconds.fetch_add(
            self.start.elapsed().as_nanos().min(u64::MAX as u128) as u64,
            Ordering::Relaxed,
        );
        if !self.success {
            c.errors.fetch_add(1, Ordering::Relaxed);
        }
        if self.abstained {
            c.abstained.fetch_add(1, Ordering::Relaxed);
        }
    }
}
