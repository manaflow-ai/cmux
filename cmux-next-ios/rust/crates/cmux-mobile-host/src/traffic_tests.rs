use super::*;
use bytes::Bytes;
use cmux_mobile_link::{ChannelEvent, Link, LinkConfig, Role};

fn row<'a>(report: &'a Value, name: &str) -> &'a Value {
    report["services"].as_array().unwrap().iter().find(|r| r["service"] == name).unwrap()
}

/// Known bytes through two services' channels on a real link: each kind
/// counts its own, both ways, and the 10 s rate is those bytes over 10 s.
#[tokio::test]
async fn two_services_count_their_own_bytes_and_rate() {
    let (a, b) = tokio::io::duplex(1 << 20);
    let phone = Link::new(a, Role::Phone, LinkConfig::default(), None);
    let mac = Link::new(b, Role::Mac, LinkConfig::default(), None);
    let start = Instant::now();
    let traffic = Traffic::new(start);
    let mut channels = Vec::new();
    for (service, up, down) in [("daemon", 3_000usize, 50_000usize), ("browser", 700, 200_000)] {
        let mut phone_side = phone.open(service, json!({})).await.unwrap();
        let incoming = mac.accept().await.unwrap();
        let kind = Kind::of_service(&incoming.service, &incoming.args);
        let (mut sender, mut receiver) = incoming.channel.split();
        sender.count_into(traffic.meter(kind));
        receiver.count_into(traffic.meter(kind));
        phone_side.send(Bytes::from(vec![1u8; up])).await.unwrap();
        let mut got = 0;
        while got < up {
            match receiver.recv().await {
                Some(ChannelEvent::Data(data)) => got += data.len(),
                other => panic!("{other:?}"),
            }
        }
        sender.send(Bytes::from(vec![2u8; down])).await.unwrap();
        let mut got = 0;
        while got < down {
            match phone_side.recv().await {
                Some(ChannelEvent::Data(data)) => got += data.len(),
                other => panic!("{other:?}"),
            }
        }
        channels.push((phone_side, sender, receiver));
    }
    let report = traffic.report(start + Duration::from_secs(10));
    eprintln!("traffic report: {report}");
    let terminal = row(&report, "terminal");
    assert_eq!((terminal["in_bytes"].as_u64(), terminal["out_bytes"].as_u64()), (Some(3_000), Some(50_000)));
    let browser = row(&report, "browser");
    assert_eq!((browser["in_bytes"].as_u64(), browser["out_bytes"].as_u64()), (Some(700), Some(200_000)));
    assert_eq!(row(&report, "chat")["in_bytes"], 0);
    assert_eq!(terminal["out_per_s_10s"], 5_000);
    assert_eq!(browser["out_per_s_10s"], 20_000);
    assert_eq!(report["total"]["in_bytes"], 3_700);
    assert_eq!(report["total"]["out_per_s_10s"], 25_000);
    // A minute later with no new bytes, the 10 s rate is zero; the totals stay.
    traffic.sample(start + Duration::from_secs(60));
    let later = traffic.report(start + Duration::from_secs(65));
    assert_eq!(row(&later, "browser")["out_per_s_10s"], 0);
    assert_eq!(row(&later, "browser")["out_bytes"], 200_000);
}

#[test]
fn surface_tabs_split_simulator_from_desktop() {
    assert_eq!(Kind::of_service("surface", &json!({"tab": "s12"})), Kind::Simulator);
    assert_eq!(Kind::of_service("surface", &json!({"tab": "c~m1~t1"})), Kind::Desktop);
    assert_eq!(Kind::of_service("surface", &json!({"tab": "c~m1~t1"})).video(), Kind::DesktopVideo);
    for (index, kind) in Kind::ALL.iter().enumerate() {
        assert_eq!(kind.index(), index);
    }
    assert_eq!(Kind::of_service("daemon", &json!({})), Kind::Terminal);
    assert_eq!(Kind::Simulator.video(), Kind::SimulatorVideo);
    assert_eq!(Kind::Browser.video(), Kind::BrowserVideo);
}
