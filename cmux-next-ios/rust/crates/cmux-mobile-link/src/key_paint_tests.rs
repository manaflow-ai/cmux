use super::*;

#[test]
fn buckets_and_percentiles_by_tag() {
    let mut m = Meter::default();
    for i in 0..100u32 {
        m.record(10 + i, "lte", "direct", Duration::from_millis(u64::from(i) * 200));
    }
    m.record(40, "wifi", "direct", Duration::from_secs(30));
    let s = m.snapshot();
    assert_eq!(s.tags.len(), 2);
    let lte = s.tags.iter().find(|t| t.net == "lte").unwrap();
    assert_eq!((lte.n, lte.p50, lte.p95, lte.p99, lte.max), (100, 59, 104, 108, 109));
    assert_eq!(lte.buckets.iter().sum::<u64>(), 100);
    // 10..=16 in the 16 ms bucket.
    assert_eq!(lte.buckets[1], 7);
    assert_eq!(lte.spikes, 0);
    assert_eq!(s.period, None);
}

#[test]
fn spikes_every_ten_seconds_name_the_keepalive() {
    let mut m = Meter::default();
    let mut t = 0u64;
    // A key every 120 ms for 2 minutes; the key at each 10 s tick (skipping some) spikes.
    while t < 120_000 {
        let tick = t % 10_000 < 120 && (t / 10_000) % 3 != 1;
        m.record(if tick { 420 } else { 70 }, "lte", "direct", Duration::from_millis(t + (t / 7) % 40));
        t += 120;
    }
    let s = m.snapshot();
    let p = s.period.expect("a period");
    assert!((9_800..=10_200).contains(&p.ms), "{p:?}");
    assert!(p.timer.unwrap().contains("keepalive"), "{p:?}");
    assert!(s.gap_buckets.iter().sum::<u64>() as usize == s.gaps_ms.len());
}

#[test]
fn random_spikes_have_no_period() {
    let mut m = Meter::default();
    // splitmix64: spikes at irregular times.
    let mut x: u64 = 0x9E37_79B9_7F4A_7C15;
    let mut t = 0u64;
    for _ in 0..40 {
        x = x.wrapping_add(0x9E37_79B9_7F4A_7C15);
        let mut z = x;
        z = (z ^ (z >> 30)).wrapping_mul(0xBF58_476D_1CE4_E5B9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94D0_49BB_1331_11EB);
        t += 1_500 + (z ^ (z >> 31)) % 23_000;
        m.record(300, "lte", "turn", Duration::from_millis(t));
    }
    assert_eq!(m.snapshot().period, None, "{:?}", m.snapshot().gaps_ms);
}

#[test]
fn a_slow_link_is_not_a_spike_storm() {
    // lossy-3's shape: every key 150-350 ms; one key every 10 s takes 900.
    let mut m = Meter::default();
    let mut t = 0u64;
    let mut x = 7u64;
    while t < 120_000 {
        x = x.wrapping_mul(6_364_136_223_846_793_005).wrapping_add(1_442_695_040_888_963_407);
        let ms = if t % 10_000 < 100 { 900 } else { 150 + ((x >> 33) % 200) as u32 };
        m.record(ms, "lte", "direct", Duration::from_millis(t));
        t += 100;
    }
    let s = m.snapshot();
    let lte = &s.tags[0];
    assert!(lte.spikes < 40, "{} spikes over {} ms", lte.spikes, lte.spike_over_ms);
    assert!((350..=500).contains(&lte.spike_over_ms), "{}", lte.spike_over_ms);
    let p = s.period.expect("the 10 s spikes still show");
    assert!((9_800..=10_200).contains(&p.ms), "{p:?}");
}

#[test]
fn bounded() {
    let mut m = Meter::default();
    for i in 0..20_000u64 {
        m.record(
            if i % 3 == 0 { 400 } else { 30 },
            &format!("n{}", i % 40),
            "direct",
            Duration::from_millis(i * 50),
        );
    }
    let s = m.snapshot();
    assert!(s.tags.len() <= MAX_TAGS + 1);
    assert!(s.spikes.len() <= MAX_SPIKES);
    assert!(s.tags.iter().all(|t| t.n >= 1));
    assert_eq!(s.tags.iter().map(|t| t.n).sum::<u64>(), 20_000);
}
