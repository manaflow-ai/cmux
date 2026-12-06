//! Team access to a link share: attestation, kicks, invitations over teams.

use super::*;

fn team_terms(team_id: &str, role: Option<Role>) -> ShareTerms {
    ShareTerms {
        ttl_secs: 3600,
        uses: 1,
        create_id: None,
        role,
        signed_in_role: None,
        team_id: Some(team_id.to_owned()),
    }
}

#[test]
fn team_access_requires_the_room_attestation_and_rechecks_retries() {
    let directory = scratch("shares-team-access");
    let dir = Some(directory.as_path());
    let shares = LinkShares::default();
    let team = "team_0123456789abcdef0123";
    let share = shares.insert(dir, SESSION.into(), 1, team_terms(team, None), false).unwrap();
    assert_eq!(share["team_id"], team);
    assert!(share.get("secret").is_none(), "team links are secretless");

    let redeem = |account: Option<&str>, attested: Option<&str>, attempt: &str| {
        shares.redeem(
            dir,
            Redeem {
                share_id: share["share_id"].as_str().unwrap().into(),
                secret: None,
                name: "Member".into(),
                attempt_id: attempt.into(),
                account: account.map(str::to_owned),
                team_id: attested.map(str::to_owned),
                avatar_url: None,
            },
        )
    };
    assert_eq!(redeem(None, Some(team), "anonymous"), Err("share.not_invited"));
    assert_eq!(
        redeem(Some("member@example.com"), Some("team_other"), "wrong"),
        Err("share.not_invited")
    );
    let joined = redeem(Some("member@example.com"), Some(team), "retry").unwrap();
    assert_eq!(joined["role"], "view", "team access defaults to view");
    let reloaded = LinkShares::default();
    let shown = reloaded.with(dir, |all, now| Ok((all[0].shown(now), false))).unwrap();
    assert_eq!(shown["team_id"], team);
    assert_eq!(shown["guests"][0]["via"], "team");
    assert_eq!(shares.with(dir, |all, _| Ok((all[0].uses_left, false))).unwrap(), 1);
    // The same attempt cannot reuse an existing team guest after its attestation changes.
    assert_eq!(
        redeem(Some("member@example.com"), Some("team_other"), "retry"),
        Err("share.not_invited")
    );
    assert_eq!(
        redeem(Some("member@example.com"), Some(team), "retry").unwrap()["guest_id"],
        joined["guest_id"]
    );

    for index in 2..=4 {
        assert!(redeem(Some("member@example.com"), Some(team), &format!("device-{index}")).is_ok());
    }
    assert_eq!(redeem(Some("member@example.com"), Some(team), "device-5"), Err("share.used"));
    let _ = std::fs::remove_dir_all(directory);
}

#[test]
fn a_team_kick_revokes_every_device_and_survives_a_restart() {
    let directory = scratch("shares-team-kick-devices");
    let dir = Some(directory.as_path());
    let shares = LinkShares::default();
    let team = "team_0123456789abcdef0123";
    let share =
        shares.insert(dir, SESSION.into(), 1, team_terms(team, Some(Role::Talk)), false).unwrap();
    let share_id = share["share_id"].as_str().unwrap().to_owned();
    shares
        .with(dir, |all, _| {
            find(all, &share_id)?.room = Some(json!({"url": "https://room.invalid"}));
            Ok(((), true))
        })
        .unwrap();
    let join = |registry: &LinkShares, account: &str, attempt: &str| {
        registry.redeem(
            dir,
            Redeem {
                share_id: share_id.clone(),
                secret: None,
                name: "Member".into(),
                attempt_id: attempt.into(),
                account: Some(account.into()),
                team_id: Some(team.into()),
                avatar_url: None,
            },
        )
    };
    let account = "member@example.com";
    let devices: Vec<String> = ["first-device", "second-device"]
        .into_iter()
        .map(|attempt| {
            join(&shares, account, attempt).unwrap()["guest_id"].as_str().unwrap().into()
        })
        .collect();
    let other = join(&shares, "other@example.com", "other-device").unwrap();
    let other_id = other["guest_id"].as_str().unwrap();
    let authors: Vec<Value> =
        devices.iter().map(|guest_id| shares.guest(dir, &share_id, guest_id).unwrap().2).collect();
    assert!(authors.iter().all(|author| shares.guest_live(author)));

    shares
        .end(dir, &Named { share_id: share_id.clone(), guest_id: Some(devices[0].clone()) })
        .unwrap();
    let saved = shares.with(dir, |all, _| Ok((all.clone(), false))).unwrap();
    for guest_id in &devices {
        assert!(
            saved[0].pending_room_ops.iter().any(|op| {
                op["op"] == "kick" && op["guest_id"].as_str() == Some(guest_id.as_str())
            }),
            "the room must hear each device's kick"
        );
    }
    assert_eq!(saved[0].invitees.len(), 1, "one removal per account, not per device");
    assert_eq!(saved[0].invitees[0].state, InviteState::Removed);
    let reloaded = LinkShares::default();
    assert_eq!(reloaded.with(dir, |all, _| Ok((all.clone(), false))).unwrap(), saved);
    for registry in [&shares, &reloaded] {
        for (guest_id, author) in devices.iter().zip(&authors) {
            assert_eq!(registry.guest(dir, &share_id, guest_id), Err("share.kicked"));
            assert!(!registry.guest_live(author), "an existing stream loses read access");
        }
        for attempt in ["first-device", "second-device", "new-device"] {
            assert_eq!(join(registry, account, attempt), Err("share.kicked"));
        }
        assert!(registry.guest(dir, &share_id, other_id).is_ok(), "another member stays admitted");
    }
    let _ = std::fs::remove_dir_all(directory);
}

#[test]
fn a_full_team_registry_reserves_removals_and_reloads_after_every_kick() {
    let directory = scratch("shares-team-kick-capacity");
    let dir = Some(directory.as_path());
    let shares = LinkShares::default();
    let team = "team_0123456789abcdef0123";
    let share = shares.insert(dir, SESSION.into(), 1, team_terms(team, None), false).unwrap();
    let share_id = share["share_id"].as_str().unwrap().to_owned();
    // The room stays offline: none of the pending kicks can drain and hide a capacity error.
    shares
        .with(dir, |all, _| {
            find(all, &share_id)?.room = Some(json!({"url": "https://room.invalid"}));
            Ok(((), true))
        })
        .unwrap();
    let mut admitted = Vec::new();
    let mut refused = false;
    for index in 0..512 {
        let account = format!("{index}-{}@example.com", "x".repeat(280));
        let joined = shares.redeem(
            dir,
            Redeem {
                share_id: share_id.clone(),
                secret: None,
                name: "n".repeat(64),
                attempt_id: format!("member-{index}"),
                account: Some(account.clone()),
                team_id: Some(team.into()),
                avatar_url: None,
            },
        );
        match joined {
            Ok(guest) => admitted.push((account, guest["guest_id"].as_str().unwrap().to_owned())),
            Err(code) => {
                assert_eq!(code, "share.limit");
                refused = true;
                break;
            }
        }
    }
    assert!(refused, "admission must stop before the registry loses room for removals");
    assert!(admitted.len() > MAX_INVITEES, "team membership is not limited to named invitations");
    assert!(shares.with(dir, |all, _| Ok((all[0].invitees.is_empty(), false))).unwrap());

    for (_, guest_id) in &admitted {
        shares
            .end(dir, &Named { share_id: share_id.clone(), guest_id: Some(guest_id.clone()) })
            .unwrap();
        let size = std::fs::metadata(directory.join(FILE)).unwrap().len();
        assert!(size <= 64 * 1024, "kicks must preserve the 64 KiB reload bound: {size}");
    }
    let saved = shares.with(dir, |all, _| Ok((all.clone(), false))).unwrap();
    assert_eq!(saved[0].invitees.len(), admitted.len());
    assert!(saved[0].invitees.iter().all(|invitee| invitee.state == InviteState::Removed));
    assert_eq!(saved[0].pending_room_ops.len(), admitted.len());
    let reloaded = LinkShares::default();
    assert_eq!(reloaded.with(dir, |all, _| Ok((all.clone(), false))).unwrap(), saved);
    for (account, guest_id) in admitted {
        assert_eq!(reloaded.guest(dir, &share_id, &guest_id), Err("share.kicked"));
        assert_eq!(
            reloaded.redeem(
                dir,
                Redeem {
                    share_id: share_id.clone(),
                    secret: None,
                    name: "Member".into(),
                    attempt_id: format!("retry-{guest_id}"),
                    account: Some(account),
                    team_id: Some(team.into()),
                    avatar_url: None,
                },
            ),
            Err("share.kicked")
        );
    }
    let _ = std::fs::remove_dir_all(directory);
}

#[test]
fn a_drive_invite_does_not_promote_an_earlier_team_attempt() {
    let directory = scratch("shares-team-drive");
    let dir = Some(directory.as_path());
    let shares = LinkShares::default();
    let team = "team_0123456789abcdef0123";
    let share = shares.insert(dir, SESSION.into(), 1, team_terms(team, None), false).unwrap();
    let share_id = share["share_id"].as_str().unwrap().to_owned();
    let account = "member@example.com";
    let redeem = |attempt: &str| {
        shares.redeem(
            dir,
            Redeem {
                share_id: share_id.clone(),
                secret: None,
                name: "Member".into(),
                attempt_id: attempt.into(),
                account: Some(account.into()),
                team_id: Some(team.into()),
                avatar_url: None,
            },
        )
    };
    let member = redeem("team-attempt").unwrap();
    assert_eq!(member["role"], "view");
    shares
        .invite(
            dir,
            &Invite {
                share_id: share_id.clone(),
                account: account.into(),
                role: Some(Role::Drive),
            },
        )
        .unwrap();
    assert_eq!(redeem("team-attempt"), Err("share.not_invited"));
    let invited = redeem("invite-attempt").unwrap();
    assert_eq!(invited["role"], "drive");
    assert_ne!(invited["guest_id"], member["guest_id"]);
    let _ = std::fs::remove_dir_all(directory);
}

#[test]
fn an_invitation_overrides_team_access_and_removed_members_stay_removed() {
    let directory = scratch("shares-team-invite");
    let dir = Some(directory.as_path());
    let shares = LinkShares::default();
    let team = "team_0123456789abcdef0123";
    let share =
        shares.insert(dir, SESSION.into(), 1, team_terms(team, Some(Role::View)), false).unwrap();
    let share_id = share["share_id"].as_str().unwrap().to_owned();
    let account = "member@example.com";
    shares
        .invite(
            dir,
            &Invite { share_id: share_id.clone(), account: account.into(), role: Some(Role::Talk) },
        )
        .unwrap();
    let invited = shares
        .redeem(
            dir,
            Redeem {
                share_id: share_id.clone(),
                secret: None,
                name: "Member".into(),
                attempt_id: "invited".into(),
                account: Some(account.into()),
                team_id: Some("team_wrong".into()),
                avatar_url: None,
            },
        )
        .unwrap();
    assert_eq!(invited["role"], "talk");
    shares
        .uninvite(dir, &Uninvite { share_id: share_id.clone(), account: account.into() })
        .unwrap();
    let removed = shares.redeem(
        dir,
        Redeem {
            share_id,
            secret: None,
            name: "Member".into(),
            attempt_id: "after-remove".into(),
            account: Some(account.into()),
            team_id: Some(team.into()),
            avatar_url: None,
        },
    );
    assert_eq!(removed, Err("share.kicked"));
    let _ = std::fs::remove_dir_all(directory);
}
