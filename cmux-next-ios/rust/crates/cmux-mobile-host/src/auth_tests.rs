use super::*;

#[test]
fn reads_sub_and_exp() {
    let payload = base64::engine::general_purpose::URL_SAFE_NO_PAD.encode(br#"{"sub":"user-1","exp":99}"#);
    let claims = claims(&format!("h.{payload}.s"));
    assert_eq!(claims.sub.as_deref(), Some("user-1"));
    assert_eq!(claims.exp, Some(99));
    assert!(super::claims("not-a-jwt").sub.is_none());
}

fn token(exp: u64) -> String {
    let payload = base64::engine::general_purpose::URL_SAFE_NO_PAD
        .encode(format!(r#"{{"sub":"user-1","exp":{exp}}}"#).as_bytes());
    format!("h.{payload}.s")
}

#[tokio::test]
async fn supplied_tokens_wait_for_a_fresh_one() {
    let (sender, receiver) = watch::channel(Some(token(now() + 10)));
    let tokens = Tokens::new(TokenSource::Supplied(receiver));
    let fresh = token(now() + 3600);
    let send = fresh.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(50)).await;
        sender.send_replace(Some(send));
        // Keep the channel open past the read.
        tokio::time::sleep(Duration::from_secs(1)).await;
    });
    assert_eq!(tokens.access_token().await.unwrap(), fresh);
}

#[tokio::test]
async fn a_refused_supplied_token_is_not_reused() {
    let first = token(now() + 3600);
    let (sender, receiver) = watch::channel(Some(first.clone()));
    let tokens = Tokens::new(TokenSource::Supplied(receiver));
    assert_eq!(tokens.access_token().await.unwrap(), first);
    tokens.invalidate().await;
    let second = token(now() + 7200);
    let send = second.clone();
    tokio::spawn(async move {
        tokio::time::sleep(Duration::from_millis(50)).await;
        sender.send_replace(Some(send));
        tokio::time::sleep(Duration::from_secs(1)).await;
    });
    assert_eq!(tokens.access_token().await.unwrap(), second);
}
