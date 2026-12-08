use std::hint::black_box;
use std::time::{Duration, Instant};

use cmux_voice::{ProviderConfig, ProviderId, build_request};

const ITERATIONS: usize = 10_000;
const SAMPLES: usize = 9;

fn legacy_request(audio: &[u8]) -> (String, usize) {
    (
        "https://api.openai.com/v1/audio/transcriptions?model=gpt-4o-mini-transcribe".to_owned(),
        audio.len(),
    )
}

fn measure(mut operation: impl FnMut()) -> Duration {
    let mut samples = Vec::with_capacity(SAMPLES);
    for _ in 0..SAMPLES {
        let started = Instant::now();
        for _ in 0..ITERATIONS {
            operation();
        }
        samples.push(started.elapsed());
    }
    samples.sort_unstable();
    samples[SAMPLES / 2]
}

fn main() {
    let audio = vec![0_u8; 1024];
    let Some(resolved) = ProviderConfig {
        id: ProviderId::OpenAi,
        url_override: None,
        model_override: None,
        has_key: true,
    }
    .resolve()
    .resolve()
    .ok() else {
        return;
    };
    let before = measure(|| {
        let request = legacy_request(black_box(&audio));
        let _ = black_box(request);
    });
    let after = measure(|| {
        let request =
            build_request(black_box(&resolved), Some("secret"), "clip.wav", black_box(&audio));
        let _ = black_box(request);
    });
    println!("legacy_p50_ms={:.3}", before.as_secs_f64() * 1_000.0);
    println!("catalog_p50_ms={:.3}", after.as_secs_f64() * 1_000.0);
}
