use super::*;

fn item(id: &str, kind: &str, value: &str) -> LayoutItem {
    LayoutItem {
        id: id.into(),
        item_ref: Ref { kind: kind.into(), value: value.into() },
        shows_label: true,
        ..Default::default()
    }
}

fn record(id: &str, section: &str, kind: &str, value: &str) -> Record {
    Record {
        id: id.into(),
        section: section.into(),
        item_ref: Ref { kind: kind.into(), value: value.into() },
        workspace: None,
        group: false,
        other: false,
        space: matches!(kind, "url" | "tab" | "app"),
        room: None,
    }
}

fn app_section(contribution: Option<&str>, items: Vec<LayoutItem>) -> LayoutSection {
    LayoutSection {
        id: "sec_weather".into(),
        title: Some("Weather".into()),
        shows_title: true,
        region: "top".into(),
        look: "list".into(),
        arrangement: default_arrangement(),
        room: None,
        max_rows: None,
        content: "app".into(),
        contribution: contribution.map(str::to_owned),
        items,
    }
}

fn band(id: &str, region: &str, items: &[&str]) -> BandSection {
    let mut band = BandSection { id: id.into(), region: region.into(), ..Default::default() };
    band.items = items.iter().map(|s| (*s).to_owned()).collect();
    band
}

/// The default bands: Top, Pinned and the workspace list.
fn defaults() -> Vec<BandSection> {
    vec![band("sec_top", "top", &[]), band(PINNED, "top", &[]), band(WORKSPACES, "middle", &[])]
}

fn request(ops: Vec<LayoutOp>, records: Records) -> Request {
    Request {
        ops,
        layout: defaults(),
        confirmed: records.clone(),
        records,
        shown: None,
        room: None,
        item_rooms: BTreeMap::new(),
    }
}

fn sections(ids: &[(&str, bool)]) -> Vec<SectionRecord> {
    ids.iter().map(|(id, machine)| SectionRecord { id: (*id).into(), machine: *machine }).collect()
}

// SidebarDocAppSectionAddTests.anAppSectionIsAddedAsAnAppSectionOfTheDocument
#[test]
fn an_app_section_is_added_as_an_app_section_of_the_document() {
    let op = LayoutOp::SectionAdd {
        section: app_section(Some("acme.weather#forecast"), vec![]),
        index: 0,
    };
    let ops = plan(&request(vec![op], Records::default())).unwrap();
    assert_eq!(ops.len(), 1, "{ops:?}");
    assert_eq!(ops[0]["op"], "section.add");
    let section = &ops[0]["section"];
    assert_eq!(section["id"], "sec_weather");
    assert_eq!(section["title"], "Weather");
    assert_eq!(section["region"], "top");
    assert_eq!(section["kind"], json!({"type": "app", "contribution": "acme.weather#forecast"}));
}

// SidebarDocAppSectionAddTests.anAppSectionWithoutAValidContributionIsRefusedAsSuch
#[test]
fn an_app_section_without_a_valid_contribution_is_refused_as_such() {
    for contribution in [None, Some(""), Some("acme.weather"), Some("#forecast")] {
        let op = LayoutOp::SectionAdd { section: app_section(contribution, vec![]), index: 0 };
        let gap = plan(&request(vec![op], Records::default())).unwrap_err();
        assert_eq!(gap, Gap::Rejected("invalid_contribution".into()), "{contribution:?}");
    }
}

// SidebarDocAppSectionAddTests.anAppSectionWithItemsIsRefusedAsSuch
#[test]
fn an_app_section_with_items_is_refused_as_such() {
    let section =
        app_section(Some("acme.weather#forecast"), vec![item("itm_x", "app", "cmux/app-store")]);
    let gap = plan(&request(vec![LayoutOp::SectionAdd { section, index: 0 }], Records::default()))
        .unwrap_err();
    assert_eq!(gap, Gap::Rejected("items_not_allowed".into()));
}

// SidebarDocAppSectionAddTests.aSecondWorkspaceListIsRefusedAsTheWorkspaceList
#[test]
fn a_second_workspace_list_is_refused_as_the_workspace_list() {
    let mut section = app_section(None, vec![]);
    section.id = "sec_more".into();
    section.region = "middle".into();
    section.content = "workspaces".into();
    let gap = plan(&request(vec![LayoutOp::SectionAdd { section, index: 0 }], Records::default()))
        .unwrap_err();
    assert_eq!(gap, Gap::Rejected("workspaces_required".into()));
}

// ChiefPendingRemoveTests.expectNoLabelEdit: an edit of an item the confirmed records lack waits for its echo.
#[test]
fn an_edit_of_a_pending_item_is_a_gap() {
    let drawn = Records {
        sections: sections(&[("sec_top", false)]),
        items: vec![record("itm_chief", "sec_top", "built_in", "chief")],
    };
    let mut req =
        request(vec![LayoutOp::ItemUpdate { id: "itm_chief".into(), shows_label: false }], drawn);
    req.confirmed = Records::default();
    assert_eq!(plan(&req).unwrap_err(), Gap::UnknownItem);
}

// ChiefPendingRemoveTests.aChiefWhoseChangeMakesItsSectionDrawsInIt: Add to Top with no top section makes one.
#[test]
fn add_to_top_with_no_top_section_adds_the_section_then_the_item() {
    let mut section = app_section(None, vec![item("itm_chief", "built_in", "chief")]);
    section.id = "sec_new".into();
    section.content = "items".into();
    section.title = None;
    let mut req = request(vec![LayoutOp::SectionAdd { section, index: 0 }], Records::default());
    req.layout = vec![];
    let ops = plan(&req).unwrap();
    assert_eq!(
        ops.iter().map(|o| o["op"].as_str().unwrap()).collect::<Vec<_>>(),
        ["section.add", "item.add"]
    );
    assert_eq!(ops[1]["to"], json!({"section": "sec_new"}));
    assert_eq!(ops[1]["item"]["body"], json!({"type": "builtin", "id": "chief"}));
}

// SidebarSpaceOwnsPinsAndGroupsTests: a link pinned in a space stores it; one added elsewhere does not.
#[test]
fn a_link_pinned_in_a_space_is_that_spaces() {
    let link = item("itm_l", "url", "https://example.com");
    let mut req = request(
        vec![LayoutOp::ItemAdd { item: link.clone(), section: PINNED.into(), index: 0 }],
        Records::default(),
    );
    req.room = Some("work".into());
    assert_eq!(plan(&req).unwrap()[0]["item"]["extra"], json!({"room": "work"}));
    req.item_rooms.insert("itm_l".into(), "home".into());
    assert_eq!(plan(&req).unwrap()[0]["item"]["extra"], json!({"room": "home"}));
    req.ops = vec![LayoutOp::ItemAdd { item: link, section: "sec_top".into(), index: 0 }];
    assert!(plan(&req).unwrap()[0]["item"].get("extra").is_none());
}

// SidebarSpaceOwnsPinsAndGroupsTests: a move into Pinned stores the acting space on a link in the same change.
#[test]
fn a_move_into_pinned_stores_the_space_in_the_same_change() {
    let records = Records {
        sections: sections(&[("sec_top", false), (PINNED, false)]),
        items: vec![record("itm_l", "sec_top", "url", "https://example.com")],
    };
    let mut req = request(
        vec![LayoutOp::ItemMove { id: "itm_l".into(), section: PINNED.into(), index: 0 }],
        records,
    );
    req.room = Some("work".into());
    let ops = plan(&req).unwrap();
    assert_eq!(ops[0], json!({"op": "move", "items": ["itm_l"], "to": {"section": PINNED}}));
    assert_eq!(ops[1], json!({"op": "item.update", "id": "itm_l", "patch": {"room": "work"}}));
    req.ops = vec![LayoutOp::ItemMove { id: "itm_l".into(), section: "sec_top".into(), index: 0 }];
    assert_eq!(plan(&req).unwrap().len(), 1);
}

#[test]
fn room_ops_skip_the_default_space_and_other_bands() {
    let mut b = record("itm_b", PINNED, "url", "b");
    b.room = Some("work".into());
    let records = Records {
        sections: vec![],
        items: vec![b, record("itm_r", PINNED, "room", "r"), record("itm_t", PINNED, "tab", "t")],
    };
    let ids = ["itm_b".to_owned(), "itm_r".to_owned(), "itm_t".to_owned()];
    assert_eq!(
        room_ops(&ids, PINNED, Some("work"), &records),
        vec![json!({"op": "item.update", "id": "itm_t", "patch": {"room": "work"}})]
    );
    assert!(room_ops(&ids, "sec_top", Some("work"), &records).is_empty());
    assert!(room_ops(&ids, PINNED, None, &records).is_empty());
    assert!(
        room_ops(
            &ids,
            PINNED,
            Some(DEFAULT_ROOM),
            &Records { sections: vec![], items: vec![record("itm_t", PINNED, "tab", "t")] }
        )
        .is_empty()
    );
}

#[test]
fn consecutive_adds_keep_their_order() {
    let mut req = request(
        vec![
            LayoutOp::ItemAdd {
                item: item("itm_a", "app", "a"),
                section: "sec_top".into(),
                index: 0,
            },
            LayoutOp::ItemAdd {
                item: item("itm_b", "app", "b"),
                section: "sec_top".into(),
                index: 1,
            },
        ],
        Records::default(),
    );
    req.layout = vec![band("sec_top", "top", &["itm_x"])];
    let ops = plan(&req).unwrap();
    assert_eq!(ops[0]["to"], json!({"section": "sec_top", "before": "itm_x"}));
    assert_eq!(ops[1]["to"], json!({"section": "sec_top", "before": "itm_x"}));
}

#[test]
fn a_workspace_is_moved_or_adopted_never_added() {
    let ws = item("itm_new", "workspace", "s1:ws_a");
    let ops = plan(&request(
        vec![LayoutOp::ItemAdd { item: ws.clone(), section: PINNED.into(), index: 0 }],
        Records::default(),
    ))
    .unwrap();
    assert_eq!(
        ops,
        vec![
            json!({"op": "adopt", "refs": [{"session_id": "s1", "workspace_id": "ws_a"}], "to": {"section": PINNED}})
        ]
    );
    let mut placed = record("itm_w", "sec_m", "workspace", "s1:ws_a");
    placed.workspace = workspace_ref("s1:ws_a");
    let records =
        Records { sections: sections(&[("sec_m", true), (PINNED, false)]), items: vec![placed] };
    let ops = plan(&request(
        vec![LayoutOp::ItemAdd { item: ws.clone(), section: PINNED.into(), index: 0 }],
        records.clone(),
    ))
    .unwrap();
    assert_eq!(ops, vec![json!({"op": "move", "items": ["itm_w"], "to": {"section": PINNED}})]);
    // Already in its machine section: back to the workspace list is nothing.
    assert!(
        plan(&request(
            vec![LayoutOp::ItemAdd { item: ws, section: WORKSPACES.into(), index: 0 }],
            records
        ))
        .unwrap()
        .is_empty()
    );
    let bad = item("itm_bad", "workspace", "s1:");
    assert_eq!(
        plan(&request(
            vec![LayoutOp::ItemAdd { item: bad, section: PINNED.into(), index: 0 }],
            Records::default()
        ))
        .unwrap_err(),
        Gap::UnknownItem
    );
}

#[test]
fn the_workspace_list_stands_for_every_machine_section() {
    let patch = SectionPatch { look: Some("built_in".into()), ..SectionPatch::default() };
    let mut req =
        request(vec![LayoutOp::SectionUpdate { id: WORKSPACES.into(), patch }], Records::default());
    req.shown =
        Some(Shown { items: vec![], machine_order: vec!["sec_m1".into(), "sec_m2".into()] });
    let ops = plan(&req).unwrap();
    assert_eq!(
        ops.iter().map(|o| o["id"].as_str().unwrap()).collect::<Vec<_>>(),
        ["sec_m1", "sec_m2"]
    );
    let renamed = SectionPatch { title: Some(Some("x".into())), ..SectionPatch::default() };
    req.ops = vec![LayoutOp::SectionUpdate { id: WORKSPACES.into(), patch: renamed }];
    assert_eq!(plan(&req).unwrap_err(), Gap::WorkspaceList);
    req.ops = vec![LayoutOp::SectionRemove { id: WORKSPACES.into() }];
    assert_eq!(plan(&req).unwrap_err(), Gap::WorkspaceList);
    req.ops =
        vec![LayoutOp::SectionMove { id: "sec_top".into(), region: "middle".into(), index: 0 }];
    assert_eq!(plan(&req).unwrap()[0]["place"], json!({"region": "middle", "before": "sec_m1"}));
}

#[test]
fn a_cleared_patch_field_is_null_and_an_empty_patch_is_nothing() {
    let patch = SectionPatch { max_rows: Some(None), ..SectionPatch::default() };
    let ops = plan(&request(
        vec![LayoutOp::SectionUpdate { id: "sec_top".into(), patch }],
        Records::default(),
    ))
    .unwrap();
    assert_eq!(
        ops,
        vec![json!({"op": "section.update", "id": "sec_top", "patch": {"max_rows": null}})]
    );
    let empty = LayoutOp::SectionUpdate { id: "sec_top".into(), patch: SectionPatch::default() };
    assert!(plan(&request(vec![empty], Records::default())).unwrap().is_empty());
}

#[test]
fn remove_ref_unpins_a_workspace_and_removes_a_group_by_id() {
    let mut ws = record("itm_w", PINNED, "workspace", "s1:ws_a");
    ws.workspace = workspace_ref("s1:ws_a");
    let records =
        Records { sections: sections(&[("sec_m", true), (PINNED, false)]), items: vec![ws] };
    let op = LayoutOp::ItemRemoveRef {
        item_ref: Ref { kind: "workspace".into(), value: "s1:ws_a".into() },
    };
    assert_eq!(
        plan(&request(vec![op], records)).unwrap(),
        vec![json!({"op": "unpin", "items": ["itm_w"]})]
    );
    let mut g2 = record("itm_g2", PINNED, "group", "g");
    g2.group = true;
    let mut g1 = record("itm_g1", PINNED, "group", "g");
    g1.group = true;
    let op = LayoutOp::ItemRemoveRef { item_ref: Ref { kind: "group".into(), value: "g".into() } };
    let ops = plan(&request(
        vec![op],
        Records { sections: sections(&[(PINNED, false)]), items: vec![g2, g1] },
    ))
    .unwrap();
    assert_eq!(
        ops,
        vec![
            json!({"op": "item.remove", "id": "itm_g1"}),
            json!({"op": "item.remove", "id": "itm_g2"})
        ]
    );
    let link = LayoutOp::ItemRemoveRef { item_ref: Ref { kind: "url".into(), value: "u".into() } };
    let records = Records {
        sections: sections(&[(PINNED, false)]),
        items: vec![record("itm_u", PINNED, "url", "u")],
    };
    assert_eq!(
        plan(&request(vec![link], records)).unwrap(),
        vec![json!({"op": "item.remove_ref", "ref": {"kind": "url", "value": "u"}})]
    );
}

#[test]
fn a_request_round_trips_its_wire() {
    let wire = json!({"ops": [{"kind": "layout.reset"}, {"kind": "section.update", "id": "sec_top", "patch": {"gap": null}}],
                      "layout": [], "records": {}, "confirmed": {}});
    let req: Request = serde_json::from_value(wire).unwrap();
    assert_eq!(
        req.ops[1],
        LayoutOp::SectionUpdate {
            id: "sec_top".into(),
            patch: SectionPatch { gap: Some(None), ..SectionPatch::default() }
        }
    );
    let resp = respond(req);
    assert_eq!(resp.ops.unwrap()[0], json!({"op": "reset"}));
}
