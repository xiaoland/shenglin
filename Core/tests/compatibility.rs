use base64::{engine::general_purpose::STANDARD as B64, Engine};
use shenglin_core::*;
fn key() -> Vec<u8> {
    (0..32).collect()
}
#[test]
fn old_swift_wire_vectors() {
    let fixture: serde_json::Value =
        serde_json::from_str(include_str!("fixtures/legacy-vectors.json")).unwrap();
    let key = B64.decode(fixture["key"].as_str().unwrap()).unwrap();
    for value in fixture["updates"].as_array().unwrap() {
        let old = decode_update(value.to_string()).unwrap();
        let new = sign_update(
            old.origin.clone(),
            old.revision,
            old.quiet,
            old.known,
            old.valid_until,
            old.target_milli,
            key.clone(),
        );
        assert_eq!(new.signature, old.signature);
        assert_eq!(
            serde_json::from_str::<serde_json::Value>(&encode_update(new)).unwrap(),
            *value
        );
        assert!(valid_update(
            old,
            key.clone(),
            "initiator".into(),
            fixture["now"].as_i64().unwrap()
        ));
    }
    let old = decode_ack(fixture["ack"].to_string()).unwrap();
    assert_eq!(
        sign_ack(
            old.origin.clone(),
            old.revision,
            old.quiet,
            old.result.clone(),
            old.target_milli,
            key.clone()
        )
        .signature,
        old.signature
    );
    assert!(valid_ack(old, key, "responder".into()));
}
#[test]
fn lease_continuity_is_independent_of_timer_order() {
    for overlap in [false, true] {
        for source in ["a", "b"] {
            for timer_first in [false, true] {
                let ledger = DemandLedger::new();
                let receive = |source: &str, revision, now| {
                    let update =
                        sign_update("a".into(), revision, true, true, now + 20, None, key());
                    ledger.accept(update, source.into(), "a".into(), key(), now, true)
                };
                assert!(receive("a", 1, 100).accepted);
                ledger.take_over(101);
                if overlap {
                    assert!(receive("b", 1, 110).accepted);
                }
                assert_eq!(ledger.active_count(121), u32::from(overlap));
                if timer_first {
                    ledger.expire(121);
                }
                let next = receive(source, 2, 121);
                assert!(next.accepted);
                ledger.expire(121);
                assert_eq!(ledger.snapshot().manual_takeover, overlap);
                assert_eq!(
                    next.transition,
                    if overlap {
                        QuietTransition::Updated
                    } else {
                        QuietTransition::Started
                    }
                );
            }
        }
    }
}

#[test]
fn ledger_unknown_manual_unsigned_and_restore() {
    let l = DemandLedger::new();
    let u = |r, q, k, until| sign_update("a".into(), r, q, k, until, None, key());
    assert_eq!(
        l.accept(
            u(1, true, true, 120),
            "a".into(),
            "a".into(),
            key(),
            100,
            true
        )
        .transition,
        QuietTransition::Started
    );
    l.take_over(101);
    assert!(
        !l.accept(
            u(1, false, true, 122),
            "a".into(),
            "a".into(),
            key(),
            102,
            true
        )
        .accepted
    );
    assert!(
        l.accept(
            u(2, false, false, 125),
            "a".into(),
            "a".into(),
            key(),
            105,
            true
        )
        .accepted
    );
    assert_eq!(l.snapshot().records["a"].valid_until, Some(120));
    let copy = DemandLedger::new();
    copy.load_snapshot(l.snapshot());
    let end = copy.expire(120);
    assert_eq!(end.transition, QuietTransition::Ended { manual: true });
    assert!(!copy.snapshot().manual_takeover);
    assert!(
        l.accept(
            u(u64::MAX, true, true, 130),
            "a".into(),
            "a".into(),
            key(),
            110,
            true
        )
        .accepted
    );
    assert!(
        !l.accept(
            u(3, false, true, 130),
            "a".into(),
            "a".into(),
            key(),
            110,
            true
        )
        .accepted
    );
    assert_eq!(
        l.stop_responding(Some("a".into()), 111).transition,
        QuietTransition::Ended { manual: true }
    );
    assert_eq!(l.snapshot().records["a"].revision, u64::MAX);
}
#[test]
fn pairing_v3_v4_roundtrip_wrong_code_expiry() {
    for p in [None, Some("android".to_string())] {
        let i =
            RustPairingInitiator::new("123456".into(), "手机👩‍💻".into(), p.clone(), 100.).unwrap();
        let start = decode_pairing(encode_pairing(i.start_frame())).unwrap();
        let r = RustPairingResponder::new(
            start,
            "123456".into(),
            "iPad".into(),
            "iPad".into(),
            p.clone(),
            100.,
        )
        .unwrap();
        let c = i.receive_offer(r.offer_frame(), 101.).unwrap();
        let f = r.receive_confirm(c, 102.).unwrap();
        assert_eq!(
            i.receive_finish(f, 103.).unwrap(),
            r.confirmed_key().unwrap()
        );
        assert!(matches!(
            r.receive_confirm(i.start_frame(), 104.),
            Err(CoreError::WrongStep)
        ));
    }
    let i = RustPairingInitiator::new("123456".into(), "Mac".into(), None, 0.).unwrap();
    let r = RustPairingResponder::new(
        i.start_frame(),
        "654321".into(),
        "iPad".into(),
        "iPad".into(),
        None,
        0.,
    )
    .unwrap();
    let c = i.receive_offer(r.offer_frame(), 1.).unwrap();
    assert!(matches!(
        r.receive_confirm(c, 2.),
        Err(CoreError::WrongCode)
    ));
    let i = RustPairingInitiator::new("123456".into(), "Mac".into(), None, 0.).unwrap();
    let r = RustPairingResponder::new(
        i.start_frame(),
        "123456".into(),
        "iPad".into(),
        "iPad".into(),
        None,
        0.,
    )
    .unwrap();
    assert!(matches!(
        i.receive_offer(r.offer_frame(), 90.),
        Err(CoreError::Expired)
    ));
}
#[test]
fn malformed_and_temporal_boundaries() {
    let u = sign_update("a".into(), 1, true, true, 125, Some(500), key());
    assert!(valid_update(u.clone(), key(), "a".into(), 100));
    assert!(!valid_update(u.clone(), key(), "a".into(), 99));
    assert!(!valid_update(u, key(), "a".into(), 125));
    for j in [
        r#"{"origin":"a","revision":-1,"quiet":true,"known":true,"validUntil":120,"signature":""}"#,
        r#"{"origin":"a","revision":1.5,"quiet":true,"known":true,"validUntil":120,"signature":""}"#,
    ] {
        assert!(decode_update(j.into()).is_err())
    }
    let lease = space_lease(None, space_predicate(true, true, true), 100);
    assert_eq!(lease, Some(100));
    assert_eq!(space_lease(lease, false, 119), lease);
    let expired = space_lease(lease, false, 120);
    assert_eq!(expired, None);
    assert_eq!(space_lease(expired, false, 115), None);
    let renewed = space_lease(expired, true, 200);
    assert_eq!(renewed, Some(200));
    let rolled_back = space_lease(renewed, false, 100);
    assert_eq!(rolled_back, None);
    assert_eq!(space_lease(rolled_back, false, 201), None);
}

#[test]
fn legacy_names_and_network_proofs() {
    let fixture: serde_json::Value =
        serde_json::from_str(include_str!("fixtures/legacy-vectors.json")).unwrap();
    for entry in fixture["nameClaims"].as_array().unwrap() {
        let claim = decode_name(entry["claim"].to_string()).unwrap();
        assert!(valid_name(claim.clone(), key()));
        // The fixture displays control characters escaped for review.
        let input = entry["input"]
            .as_str()
            .unwrap()
            .replace("\\n", "\n")
            .replace("\\u200d", "\u{200d}")
            .replace("\\u200b", "\u{200b}")
            .replace("\\x01", "\u{1}");
        assert_eq!(sign_name(input, key()).signature, claim.signature);
    }
    let nonce = B64.encode((0u8..16).collect::<Vec<_>>());
    // Authentication validates the original wire bytes, including optional medium evidence.
    let signature = wifi_proof_sign("initiator".into(), nonce.clone(), key());
    assert!(wifi_proof_valid(
        signature,
        "initiator".into(),
        nonce.clone(),
        key()
    ));
    let signature =
        network_medium_proof_sign("responder".into(), nonce.clone(), "ethernet".into(), key())
            .unwrap();
    assert!(network_medium_proof_valid(
        signature.clone(),
        "responder".into(),
        nonce.clone(),
        "ethernet".into(),
        key()
    ));
    assert!(!network_medium_proof_valid(
        signature,
        "responder".into(),
        nonce,
        "wifi".into(),
        key()
    ));
}

#[test]
fn link_proof_needs_matching_fresh_signed_ack() {
    let p = LinkProof::new(None);
    p.sent(sign_update(
        "initiator".into(),
        u64::MAX,
        true,
        true,
        120,
        None,
        key(),
    ));
    let wrong = sign_ack(
        "responder".into(),
        u64::MAX,
        false,
        "applied".into(),
        None,
        key(),
    );
    assert!(!p.accept(wrong, key(), "responder".into(), 101, 1000));
    let good = sign_ack(
        "responder".into(),
        u64::MAX,
        true,
        "applied".into(),
        None,
        key(),
    );
    assert!(p.accept(good.clone(), key(), "responder".into(), 101, 1000));
    assert!(!p.accept(good, key(), "responder".into(), 101, 1001));
    assert_eq!(p.phase(999), LinkPhase::Expired);
    assert_eq!(p.phase(20999), LinkPhase::Verified { remaining_ms: 1 });
    assert_eq!(p.phase(21000), LinkPhase::Expired);
    p.clear();
    assert_eq!(p.phase(2000), LinkPhase::Waiting);
}

#[test]
fn old_swift_ledger_trace() {
    let fixture: serde_json::Value =
        serde_json::from_str(include_str!("fixtures/legacy-vectors.json")).unwrap();
    let now = fixture["now"].as_i64().unwrap();
    let ledger = DemandLedger::new();
    for step in fixture["ledgerTrace"].as_array().unwrap() {
        let event = step["event"].as_str().unwrap();
        let update = |revision, known, until| {
            sign_update(
                "initiator".into(),
                revision,
                true,
                known,
                until,
                None,
                key(),
            )
        };
        let change = match event {
            "start" => ledger.accept(
                update(1, true, now + 20),
                "a".into(),
                "initiator".into(),
                key(),
                now,
                true,
            ),
            "duplicate" => ledger.accept(
                update(1, true, now + 20),
                "a".into(),
                "initiator".into(),
                key(),
                now + 1,
                true,
            ),
            "unknown" => ledger.accept(
                update(2, false, now + 25),
                "a".into(),
                "initiator".into(),
                key(),
                now + 5,
                true,
            ),
            "expire" => {
                ledger.take_over(now + 6);
                ledger.expire(now + 20)
            }
            "highRevision" => ledger.accept(
                update(u64::MAX, true, now + 41),
                "a".into(),
                "initiator".into(),
                key(),
                now + 21,
                true,
            ),
            "oldRevision" => ledger.accept(
                update(3, true, now + 42),
                "a".into(),
                "initiator".into(),
                key(),
                now + 22,
                true,
            ),
            "removePeer" => ledger.stop_responding(Some("a".into()), now + 23),
            _ => panic!("unknown fixture event"),
        };
        let accepted = step["accepted"].as_bool().unwrap();
        let expected = if step["started"].as_bool().unwrap() {
            QuietTransition::Started
        } else if step["ended"].as_bool().unwrap() {
            QuietTransition::Ended {
                manual: step["manualAtEnd"].as_bool().unwrap(),
            }
        } else if accepted {
            QuietTransition::Updated
        } else {
            QuietTransition::Unchanged
        };
        assert_eq!(change.transition, expected, "{event}");
        assert_eq!(change.accepted, accepted, "{event}");
        assert_eq!(
            change.active_count as u64,
            step["activeCount"].as_u64().unwrap(),
            "{event}"
        );
        let expected: LedgerSnapshot = serde_json::from_value(step["snapshot"].clone()).unwrap();
        let actual = ledger.snapshot();
        assert_eq!(actual.manual_takeover, expected.manual_takeover);
        assert_eq!(actual.records.len(), expected.records.len());
        for (source, record) in expected.records {
            assert_eq!(actual.records[&source].revision, record.revision);
            assert_eq!(actual.records[&source].valid_until, record.valid_until);
        }
    }
}

#[test]
fn blocked_updates_consume_only_authenticated_revisions_and_end_the_round() {
    let ledger = DemandLedger::new();
    let receive =
        |u, responding| ledger.accept(u, "a".into(), "initiator".into(), key(), 100, responding);
    let update = |revision| sign_update("initiator".into(), revision, true, true, 120, None, key());
    assert_eq!(receive(update(1), true).active_count, 1);
    ledger.take_over(100);
    let mut invalid = update(2);
    invalid.quiet = false;
    assert!(!receive(invalid, false).accepted);
    assert_eq!(ledger.active_count(100), 1);
    let blocked = receive(update(2), false);
    assert_eq!(blocked.transition, QuietTransition::Ended { manual: true });
    assert!(blocked.accepted);
    assert!(!receive(update(2), true).accepted);
    assert_eq!(ledger.active_count(100), 0);
    assert_eq!(
        receive(update(3), true).transition,
        QuietTransition::Started
    );
}

#[test]
fn only_monitoring_can_publish_unknown_activity() {
    for (activity, expected_known, expected_quiet) in [
        (LocalActivity::Released, true, false),
        (LocalActivity::Monitoring { recording: None }, false, false),
        (
            LocalActivity::Monitoring {
                recording: Some(true),
            },
            true,
            true,
        ),
        (
            LocalActivity::Monitoring {
                recording: Some(false),
            },
            true,
            false,
        ),
    ] {
        let update = local_update("initiator".into(), 1, activity, 100, None, key());
        assert_eq!(update.known, expected_known);
        assert_eq!(update.quiet, expected_quiet);
        assert_eq!(update.valid_until, 120);
        assert!(valid_update(update, key(), "initiator".into(), 100));
    }
}

#[test]
fn state_session_accepts_legacy_frames_only_after_mutual_proof() {
    use serde_json::{json, Value};
    let session = StateSession::new(
        key(),
        "initiator".into(),
        "responder".into(),
        Some("wifi".into()),
    )
    .unwrap();
    let read = |frame: Value| session.receive(frame.to_string(), 100, 0);
    let nonce = serde_json::from_str::<Value>(&session.challenge()).unwrap()["nonce"]
        .as_str()
        .unwrap()
        .to_owned();
    let ready = json!({"kind":"ready"});
    let claim = sign_name("iPad".into(), key());
    let name = json!({"kind":"name", "name":claim});
    assert!(read(ready.clone()).is_err());
    assert!(read(name.clone()).is_err());
    assert!(read(json!({"kind":"challenge","nonce":"AA=="})).is_err());
    let other = B64.encode([1; 16]);
    let challenge = json!({"kind":"challenge","nonce":other});
    let StateEvent::Reply { line } = read(challenge.clone()).unwrap() else {
        panic!()
    };
    let reply: Value = serde_json::from_str(&line).unwrap();
    assert_eq!(
        reply["signature"],
        wifi_proof_sign("initiator".into(), other.clone(), key())
    );
    assert!(read(challenge).is_err());
    let proof = |nonce: &str, key| {
        json!({"kind":"proof","nonce":nonce,
        "signature":wifi_proof_sign("responder".into(), nonce.into(), key)})
    };
    assert!(read(proof(&other, key())).is_err());
    assert!(read(proof(&nonce, vec![0; 32])).is_err());
    let StateEvent::Reply { line } = read(proof(&nonce, key())).unwrap() else {
        panic!()
    };
    assert_eq!(serde_json::from_str::<Value>(&line).unwrap(), ready);
    assert!(read(name.clone()).is_err());
    assert!(matches!(
        read(ready.clone()),
        Ok(StateEvent::Connected { wifi: false })
    ));
    assert!(read(ready).is_err());
    assert!(matches!(read(name), Ok(StateEvent::Name { name }) if name == "iPad"));
    assert!(read(json!({"kind":"name","name":sign_name("Mac".into(), vec![0;32])})).is_err());
    let publish = |update, at| session.publish("Mac".into(), update, at);
    assert_eq!(publish(None, 0).unwrap().len(), 1);
    assert!(publish(None, 0).unwrap().is_empty());
    assert!(session.publish(" Mac ".into(), None, 0).unwrap().is_empty());
    assert_eq!(
        session.next_action(19_999),
        StateAction::Renew { millis: 1 }
    );
    assert_eq!(session.next_action(20_000), StateAction::Disconnect);
    let update = sign_update("responder".into(), u64::MAX, true, true, 120, None, key());
    let frame = publish(Some(update.clone()), 0).unwrap().pop().unwrap();
    assert_eq!(session.next_action(4_999), StateAction::Wait { millis: 1 });
    assert_eq!(
        session.next_action(5_000),
        StateAction::Renew { millis: 5_000 }
    );
    assert_eq!(
        serde_json::from_str::<Value>(&frame).unwrap(),
        json!({"kind":"update","update": update})
    );
    assert!(
        matches!(session.receive(frame.clone(), 100, 0), Ok(StateEvent::Update { update }) if update.revision == u64::MAX)
    );
    assert!(session.receive(frame, 120, 0).is_err());
    let ack = |role: &str| sign_ack(role.into(), 5, true, "applied".into(), Some(100), key());
    let reply = |role, now| session.receive(state_ack(ack(role)), now, 1_000);
    assert!(reply("responder", 100).is_err());
    let outgoing = sign_update("initiator".into(), 5, true, true, 120, None, key());
    let frames = session
        .publish("Renamed".into(), Some(outgoing), 500)
        .unwrap();
    assert_eq!(frames.len(), 2);
    assert_eq!(
        serde_json::from_str::<Value>(&frames[0]).unwrap()["kind"],
        "name"
    );
    assert_eq!(
        serde_json::from_str::<Value>(&frames[1]).unwrap()["kind"],
        "update"
    );
    assert_eq!(
        session.next_action(5_000),
        StateAction::Wait { millis: 500 }
    );
    assert!(reply("initiator", 100).is_err());
    assert!(reply("responder", 120).is_err());
    assert!(
        matches!(reply("responder", 100), Ok(StateEvent::Ack { ack }) if ack.target_milli == Some(100))
    );
    assert!(reply("responder", 100).is_err());
    assert_eq!(
        session.next_action(20_000),
        StateAction::Renew { millis: 1_000 }
    );
    // Renewal is due at 25s, but the last receipt at 1s only proves the peer until 21s.
    assert!(session
        .publish("Renamed".into(), None, 19_999)
        .unwrap()
        .is_empty());
    publish(Some(update.clone()), 20_000).unwrap();
    assert_eq!(session.next_action(20_999), StateAction::Wait { millis: 1 });
    assert_eq!(session.next_action(21_000), StateAction::Disconnect);
    // A delayed timer must not let a still-valid receipt revive an expired connection.
    let late = sign_ack(
        "responder".into(),
        u64::MAX,
        true,
        "applied".into(),
        None,
        key(),
    );
    assert!(session.receive(state_ack(late), 101, 21_000).is_err());
    assert!(publish(Some(update), 21_000).is_err());
    assert!(publish(None, 21_000).is_err());
    assert_eq!(session.next_action(21_000), StateAction::Disconnect);
    assert!(read(json!({"kind":"unknown"})).is_err());
}

#[test]
fn repeated_ble_updates_do_not_extend_proximity() {
    let p = LinkProof::new(None);
    let accept = |revision, wall, elapsed| {
        let update = sign_update("initiator".into(), revision, false, true, 125, None, key());
        p.accept_update(update, key(), "initiator".into(), wall, elapsed)
    };
    assert!(accept(2, 100, 1000));
    assert!(accept(2, 109, 10000));
    assert!(accept(1, 119, 20000));
    assert_eq!(p.phase(20999), LinkPhase::Verified { remaining_ms: 1 });
    assert_eq!(p.phase(21000), LinkPhase::Expired);
    assert!(accept(3, 121, 22000));
    assert_eq!(
        p.phase(22000),
        LinkPhase::Verified {
            remaining_ms: 20_000
        }
    );
}

#[test]
fn first_ble_deadline_only_applies_before_authentication() {
    for wait in [12_000, 15_000] {
        let p = LinkProof::new(Some(1000 + wait));
        assert_eq!(p.phase(999 + wait), LinkPhase::Waiting);
        assert_eq!(p.phase(1000 + wait), LinkPhase::Expired);
        let update = sign_update("initiator".into(), 1, false, true, 120, None, key());
        p.sent(update);
        assert_eq!(p.phase(1000 + wait), LinkPhase::Expired);
        let ack = sign_ack("responder".into(), 1, false, "applied".into(), None, key());
        assert!(p.accept(ack, key(), "responder".into(), 102, wait));
        assert_eq!(
            p.phase(1000 + wait),
            LinkPhase::Verified {
                remaining_ms: 19_000
            }
        );
        assert_eq!(p.phase(20_000 + wait), LinkPhase::Expired);
    }
}
