//! SFU_PACER_FLOOR throttled-tick counter fidelity while video is suspended.
//!
//! This file is deliberately a single-test binary: it pins the process-global
//! `pacer_floor::ENABLED_OVERRIDE` for the whole test, so it must not share a
//! test process with neighbours that read the flag. See `pacer_floor_test.rs`
//! for the same isolation pattern.

#![cfg(feature = "test-utils")]

use std::sync::Arc;
use std::time::{Duration, Instant};

use oxpulse_sfu::client::test_seed::{new_client, seed_track_in};
use oxpulse_sfu::metrics::SfuMetrics;
use oxpulse_sfu::pacer_floor::{reset_pacer_floor_for_tests, set_pacer_floor_for_tests};
use oxpulse_sfu::propagate::SuspendTier;
use oxpulse_sfu::{ClientId, Registry};
use str0m::media::MediaKind;

fn registry_with_subscriber(
    publisher_id: ClientId,
    subscriber_id: ClientId,
) -> (Registry, Arc<SfuMetrics>) {
    let metrics = Arc::new(SfuMetrics::default());
    let mut registry = Registry::new(metrics.clone());
    let mut publisher = new_client(publisher_id);
    let _arc = seed_track_in(&mut publisher, 1, MediaKind::Video);
    registry.insert(publisher);
    registry.insert(new_client(subscriber_id));
    (registry, metrics)
}

fn pacer_counts(metrics: &SfuMetrics, peer_id: u64, rid: &str) -> (u64, u64) {
    let peer = peer_id.to_string();
    (
        metrics
            .pacer_layer_total
            .with_label_values(&[&peer, rid])
            .get(),
        metrics
            .pacer_tick_throttled_total
            .with_label_values(&[&peer])
            .get(),
    )
}

// Mutation: returning Some(client.desired_layer) on a throttled tick while suspended makes this fail by assertion.
#[test]
fn throttled_tick_while_suspended_does_not_count_pacer_layer() {
    set_pacer_floor_for_tests(true);
    let tick = oxpulse_sfu_kit::bwe::PACER_MIN_TICK_INTERVAL;
    let subscriber = ClientId(941);

    // Drive the subscriber into SuspendVideo through the real pacer path.
    // Native-estimate ceiling only, as in pacer_floor_test.rs: the Kalman/loss
    // test seam floors at 30_000 bps and cannot reach the 10_000 bps suspend
    // region. With SOFTENED_SUSPEND_STREAK=3, the third floor-spaced low-BWE
    // tick emits AudioNormal.
    let (mut registry, metrics) = registry_with_subscriber(ClientId(940), subscriber);
    registry.cap_subscriber_bandwidth_for_tests(subscriber, 5_000);
    let t0 = Instant::now();
    registry.force_pacer_refresh_at_for_tests(ClientId(940), t0);
    registry.force_pacer_refresh_at_for_tests(ClientId(940), t0 + tick);
    registry.force_pacer_refresh_at_for_tests(ClientId(940), t0 + tick * 2);
    assert_eq!(
        registry.last_emitted_tier_for_tests(1),
        Some(SuspendTier::AudioNormal),
        "test setup must reach the suspended tier through the real pacer path"
    );

    let before = pacer_counts(&metrics, 941, "q");
    registry
        .force_pacer_refresh_at_for_tests(ClientId(940), t0 + tick * 2 + Duration::from_millis(20));
    let after = pacer_counts(&metrics, 941, "q");
    assert_eq!(
        after.1,
        before.1 + 1,
        "sfu_pacer_tick_throttled_total must count the throttled pass"
    );
    assert_eq!(
        after.0, before.0,
        "sfu_pacer_layer_total must not count a throttled pass while video is suspended"
    );

    // Resume edge: once RestoreVideo emits VideoMax on a real tick, the next
    // throttled tick is non-suspended and counts again.
    registry.cap_subscriber_bandwidth_for_tests(subscriber, 2_000_000);
    registry.drive_subscriber_bandwidth_for_tests(subscriber, 2_000_000);
    registry.force_pacer_refresh_at_for_tests(ClientId(940), t0 + tick * 3);
    registry.force_pacer_refresh_at_for_tests(ClientId(940), t0 + tick * 4);
    assert_eq!(
        registry.last_emitted_tier_for_tests(1),
        Some(SuspendTier::VideoMax),
        "test setup must resume video through the real pacer path"
    );
    let before_resume = pacer_counts(&metrics, 941, "q");
    registry
        .force_pacer_refresh_at_for_tests(ClientId(940), t0 + tick * 4 + Duration::from_millis(20));
    let after_resume = pacer_counts(&metrics, 941, "q");
    assert_eq!(
        after_resume.0,
        before_resume.0 + 1,
        "sfu_pacer_layer_total must count again on a throttled pass after resume"
    );

    // Mirror: a subscriber that was never suspended still counts on a
    // throttled pass (no over-fix). No BWE sample is needed here: the first
    // real tick takes the budgetless `Some(desired_layer)` path, and the
    // second tick is inside the floor.
    let (mut mirror_registry, mirror_metrics) =
        registry_with_subscriber(ClientId(950), ClientId(951));
    mirror_registry.force_pacer_refresh_at_for_tests(ClientId(950), t0);
    let mirror_before = pacer_counts(&mirror_metrics, 951, "q");
    mirror_registry.force_pacer_refresh_at_for_tests(ClientId(950), t0 + Duration::from_millis(20));
    let mirror_after = pacer_counts(&mirror_metrics, 951, "q");
    assert_eq!(
        mirror_after.1,
        mirror_before.1 + 1,
        "mirror sfu_pacer_tick_throttled_total must count the throttled pass"
    );
    assert_eq!(
        mirror_after.0,
        mirror_before.0 + 1,
        "mirror sfu_pacer_layer_total must still count for a non-suspended subscriber"
    );

    reset_pacer_floor_for_tests();
}
