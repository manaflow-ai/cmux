use super::*;

/// The shaper is one process-wide profile: tests that set it take turns.
static SERIAL: tokio::sync::Mutex<()> = tokio::sync::Mutex::const_new(());

#[test]
fn reads_the_profiles_the_udp_shaper_plays() {
    let lte = LinkProfile::named("lte");
    assert_eq!((lte.rtt_ms, lte.loss_percent, lte.rate_kbit()), (70, 0.5, 12_000));
    let lossy = LinkProfile::named("lossy-3");
    assert_eq!((lossy.rtt_ms, lossy.jitter_ms, lossy.loss_percent), (70, 300, 3.0));
}

/// Periodic loss drops inside its window and never outside it.
#[tokio::test(start_paused = true)]
async fn periodic_loss_drops_only_inside_its_window() {
    let _serial = SERIAL.lock().await;
    let flat = LinkProfile {
        name: "flat".into(),
        up_kbit: 0,
        down_kbit: 0,
        rtt_ms: 0,
        jitter_ms: 0,
        loss_percent: 0.0,
    };
    set_link_profile(Some(flat), 3);
    let loss = PeriodicLoss::parse("1000:100:100").unwrap();
    set_periodic_loss(Some(loss));
    let from: SocketAddr = "127.0.0.1:9".parse().unwrap();
    let mut fates = Vec::new();
    for _ in 0..40 {
        fates.push(shape_by_profile(false, &from, 64).is_some());
        tokio::time::advance(Duration::from_millis(50)).await;
    }
    // 0, 50 ms and 1000, 1050 ms are inside a 100 ms window; the rest are not.
    let lost: Vec<usize> =
        fates.iter().enumerate().filter(|(_, delivered)| !**delivered).map(|(i, _)| i).collect();
    assert_eq!(lost, vec![0, 1, 20, 21]);
    assert_eq!(PeriodicLoss::parse("15000:300:40").map(|loss| loss.burst), Some(Duration::from_millis(300)));
    assert_eq!(PeriodicLoss::parse("100:300:40"), None);
    set_link_profile(None, 0);
}

/// An idle radio holds the next datagram for its wake (promotion up,
/// paging plus promotion down); traffic inside the tail does not wake it.
#[tokio::test(start_paused = true)]
async fn an_idle_radio_holds_the_next_datagram_for_its_wake() {
    let _serial = SERIAL.lock().await;
    let profile = LinkProfile {
        name: "flat".into(),
        up_kbit: 0,
        down_kbit: 0,
        rtt_ms: 70,
        jitter_ms: 0,
        loss_percent: 0.0,
    };
    let model = RadioModel::lte();
    set_link_profile(Some(profile), 7);
    set_radio_model(Some(model));
    let from: SocketAddr = "127.0.0.1:9".parse().unwrap();
    let one_way = Duration::from_millis(35);
    // Never used: the first datagram wakes it.
    assert_eq!(shape_uplink(false, &from, 64), Some(model.promote + one_way));
    tokio::time::advance(model.promote + Duration::from_secs(5)).await;
    assert_eq!(shape_downlink(false, &from, 64), Some(one_way));
    assert_eq!(radio_wakes(), 1);
    tokio::time::advance(model.tail + Duration::from_millis(1)).await;
    let down = shape_downlink(false, &from, 64).unwrap();
    assert!(down >= model.promote + one_way && down < model.paging + model.promote + one_way, "{down:?}");
    // A datagram during the wake waits for the same moment.
    let up = shape_uplink(false, &from, 64).unwrap();
    assert_eq!(up, down);
    assert_eq!(radio_wakes(), 2);
    set_link_profile(None, 0);
}

/// Connected-mode DRX: inside the inactivity timer a datagram coming
/// down is let through; past it, it waits for the next listening slot.
#[tokio::test(start_paused = true)]
async fn a_connected_radio_past_its_inactivity_timer_waits_for_its_slot() {
    let _serial = SERIAL.lock().await;
    let profile = LinkProfile {
        // struct-literal-ok: the test pins every shaping field; moved out of shaped.rs unchanged
        name: "flat".into(),
        up_kbit: 0,
        down_kbit: 0,
        rtt_ms: 70,
        jitter_ms: 0,
        loss_percent: 0.0,
    };
    let model = RadioModel::lte().with_drx(Duration::from_millis(320));
    set_link_profile(Some(profile), 7);
    set_radio_model(Some(model));
    let from: SocketAddr = "127.0.0.1:9".parse().unwrap();
    let one_way = Duration::from_millis(35);
    assert_eq!(shape_uplink(false, &from, 64), Some(model.promote + one_way));
    tokio::time::advance(model.promote).await;
    // A key goes up; its echo, sent half a round trip later, reaches
    // the radio 70 ms after the key: inside the 100 ms timer.
    assert_eq!(shape_uplink(false, &from, 64), Some(one_way));
    tokio::time::advance(one_way).await;
    assert_eq!(shape_downlink(false, &from, 64), Some(one_way));
    // 2 s of quiet. The echo crossed at t0; the radio sleeps from
    // t0 + 100 ms with slots every 320 ms. The next datagram down
    // reaches it at t0 + 2000 ms, 1900 ms into the sleep: it waits
    // 20 ms for the slot at 1920 ms (6 x 320).
    tokio::time::advance(Duration::from_secs(2)).await;
    let down = shape_downlink(false, &from, 64).unwrap();
    assert_eq!(down, one_way + Duration::from_millis(20));
    set_link_profile(None, 0);
}
