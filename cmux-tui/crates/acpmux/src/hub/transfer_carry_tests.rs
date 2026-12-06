use super::*;
use crate::hub::transfer_pull::PageSource;
use futures::future::BoxFuture;

const BASE: &str = "0123456789abcdef0123456789abcdef01234567";

/// A move folder's changes served page by page as the source's `carry` method serves them.
struct Pages(std::path::PathBuf, u64, usize);

impl PageSource for Pages {
    fn call<'a>(
        &'a mut self,
        method: &'a str,
        mut params: Value,
    ) -> BoxFuture<'a, Result<Value, RpcError>> {
        assert_eq!(method, "carry");
        params["limit"] = json!(self.1);
        self.2 += 1;
        Box::pin(async move { page(&self.0, &params) })
    }
}

fn carry_value(data: &[u8], base: &str) -> Value {
    use base64::Engine as _;
    json!({"base": base, "data": base64::engine::general_purpose::STANDARD.encode(data),
           "bytes": data.len(), "sha256": crate::sha256::sha256_hex(data)})
}

#[tokio::test]
async fn changes_go_by_reference_and_are_pulled_in_pages_checked_against_their_hash() {
    let dir = tempfile::tempdir().unwrap();
    let data: Vec<u8> = (0..5000u32).map(|i| (i % 251) as u8).collect();
    let reference = write(dir.path(), "t-1", &carry_value(&data, BASE), BASE).unwrap();
    assert_eq!(
        reference,
        json!({"transferId": "t-1", "bytes": data.len(),
                                 "sha256": crate::sha256::sha256_hex(&data), "base": BASE})
    );
    let mut pages = Pages(dir.path().to_owned(), 999, 0);
    let (base, pulled) = pull(&mut pages, &reference, "t-1", BASE).await.unwrap();
    assert_eq!((base.as_str(), pulled), (BASE, data.clone()));
    assert_eq!(pages.2, 6, "pages smaller than the whole: read across many");

    let mut wrong = reference.clone();
    wrong["sha256"] = json!("0".repeat(64));
    assert!(pull(&mut pages, &wrong, "t-1", BASE).await.unwrap_err().message.contains("sha256"));
    let mut short = reference.clone();
    short["bytes"] = json!(data.len() - 1);
    assert!(pull(&mut pages, &short, "t-1", BASE).await.is_err(), "a size that does not match");
    let other = "f".repeat(40);
    assert!(pull(&mut pages, &reference, "t-1", &other).await.is_err(), "another commit");
    assert!(pull(&mut pages, &reference, "t-2", BASE).await.is_err(), "another move");
    let mut huge = reference;
    huge["bytes"] = json!(MAX_CARRY + 1);
    assert!(pull(&mut pages, &huge, "t-1", BASE).await.is_err(), "past the bound");
}

#[test]
fn the_source_refuses_changes_read_against_another_commit_or_that_do_not_match() {
    let dir = tempfile::tempdir().unwrap();
    let data = b"archive".to_vec();
    let other = "f".repeat(40);
    let refused = write(dir.path(), "t-1", &carry_value(&data, BASE), &other).unwrap_err();
    assert!(refused.message.contains("not the pushed commit"), "{}", refused.message);
    assert_eq!(refused.data.unwrap()["refused"], true);
    let mut bad = carry_value(&data, BASE);
    bad["sha256"] = json!("0".repeat(64));
    assert!(write(dir.path(), "t-1", &bad, BASE).is_err());
    let mut bad = carry_value(&data, BASE);
    bad["bytes"] = json!(1);
    assert!(write(dir.path(), "t-1", &bad, BASE).is_err());
    assert!(write(dir.path(), "t-1", &carry_value(b"", BASE), BASE).is_err(), "nothing");
    assert!(!dir.path().join(CARRY_FILE).exists(), "nothing written for a refusal");
    assert!(page(dir.path(), &json!({})).is_err(), "a move with no changes serves none");
}

#[test]
fn an_old_targets_refusal_names_the_uncommitted_changes() {
    let refused = too_old(OLD_VERSION_REFUSAL, "machine-b").unwrap();
    let data = refused.data.unwrap();
    assert_eq!(
        (data["refused"].clone(), data["reason"].clone()),
        (json!(true), json!("transfer.target_too_old"))
    );
    assert!(refused.message.contains("too old to take uncommitted changes"), "{}", refused.message);
    assert!(refused.message.contains("`acpmux machine update machine-b`"));
    assert!(refused.message.contains("--leave-dirty"));
    assert!(too_old("some other refusal", "machine-b").is_none());
}
