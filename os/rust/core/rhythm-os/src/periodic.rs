//! Periodic room tick orchestration.
//!
//! Shared across platform binaries so the same periodic update logic can be
//! reused across the server, appliance, and future targets.
//!
//! The periodic updater runs on a fixed interval, ticking each room's
//! engine to update light values based on the current time/solar position.
//!
//! Both `run_periodic_loop` and `check_solar_midnight` use blocking
//! `std::thread::sleep` and `SystemTimeProvider`. On rhythm-server,
//! this runs inside `tokio::task::spawn_blocking()`.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::thread;
use std::time::Duration;
use std::time::Instant;

use log::{debug, info, warn};
use rhythm_core::{SystemTimeProvider, TimeProvider};

use std::sync::Arc;

use rhythm_core::{runtime::RuntimeHandle, RestoredNodeState};

use crate::logging;
use crate::state::{AppState, SharedState};
use crate::state::{PendingPeriodicTick, WorkItem};
use crate::storage::StoredLocation;

pub(crate) fn stable_room_phase_key(room_id: &str) -> u64 {
    const FNV_OFFSET: u64 = 0xcbf29ce484222325;
    const FNV_PRIME: u64 = 0x100000001b3;

    room_id.as_bytes().iter().fold(FNV_OFFSET, |hash, byte| {
        (hash ^ u64::from(*byte)).wrapping_mul(FNV_PRIME)
    })
}

pub(crate) fn dispatch_spacing(cycle_duration: Duration, room_count: usize) -> Duration {
    if room_count == 0 {
        Duration::ZERO
    } else {
        cycle_duration
            .checked_div(room_count as u32)
            .unwrap_or(Duration::ZERO)
    }
}

/// Threshold above which a single periodic tick is considered "slow" and
/// warrants a warning log. A periodic tick that exceeds this on the rpiz
/// (single-core 1 GHz ARM) is the leading indicator that a hub controller
/// is hung — once enough ticks pile up, the periodic queue fills and
/// downstream rooms stop refreshing.
pub const SLOW_TICK_WARNING_THRESHOLD: Duration = Duration::from_secs(5);

/// Tolerance for reconciling wall-clock movement against monotonic elapsed time.
///
/// This intentionally allows civil-time adjustments like DST while still
/// rejecting large discontinuities from cold-boot clocks or manual time steps.
const PERIODIC_TIME_DISCONTINUITY_TOLERANCE: Duration = Duration::from_secs(20 * 60);

/// Classify the outcome of a single periodic tick by elapsed time. Pure so
/// the latency-watchdog logic can be tested without a real engine call.
#[derive(Debug, PartialEq, Eq)]
pub enum TickLatencyOutcome {
    /// Completed under the threshold — no log.
    OnTime,
    /// Exceeded the threshold — emit a warning.
    Slow,
}

/// Classify a tick's elapsed duration against [`SLOW_TICK_WARNING_THRESHOLD`].
pub fn classify_tick_latency(elapsed: Duration) -> TickLatencyOutcome {
    if elapsed >= SLOW_TICK_WARNING_THRESHOLD {
        TickLatencyOutcome::Slow
    } else {
        TickLatencyOutcome::OnTime
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
enum PeriodicTimeCheckResult {
    Seeded,
    Continuous {
        /// Previous observation expressed using the current UTC offset, so
        /// crossing checks compare both samples in the same local clock.
        last_hour: f32,
    },
    Discontinuous {
        last_hour: f32,
        adjusted_delta_hours: f32,
        expected_delta_hours: f32,
    },
}

#[derive(Clone, Debug, PartialEq, Eq)]
pub(crate) struct PeriodicDispatchNode {
    pub(crate) node_id: String,
    pub(crate) settings_node_id: String,
    pub(crate) emit_node_id: String,
}

#[derive(Clone, Debug, PartialEq, Eq)]
struct PeriodicDispatchSummary {
    eligible_node_count: usize,
    eligible_room_count: usize,
    eligible_device_count: usize,
    dispatch_node_count: usize,
    dispatched_settings_node_count: usize,
    no_dispatch_node_count: usize,
}

fn last_periodic_node_index_by_emit_target(
    nodes: &[PeriodicDispatchNode],
) -> HashMap<String, usize> {
    let mut indices = HashMap::new();
    for (idx, node) in nodes.iter().enumerate() {
        indices.insert(node.emit_node_id.clone(), idx);
    }
    indices
}

fn expire_room_mode_transitions(state: &mut AppState, now: Instant) -> Vec<String> {
    let mut expired_room_ids = Vec::new();
    state.room_mode_transitions.retain(|room_id, transition| {
        let active = transition.periodic_resume_at > now;
        if !active {
            expired_room_ids.push(room_id.clone());
        }
        active
    });
    expired_room_ids
}

fn periodic_settings_node_id(
    snapshot: &rhythm_core::NodeSnapshot,
    collapse_attached_light_nodes: bool,
) -> &str {
    if collapse_attached_light_nodes {
        snapshot.parent_id.as_deref().unwrap_or(&snapshot.id)
    } else {
        &snapshot.id
    }
}

fn periodic_settings_node_kind(
    snapshot: &rhythm_core::NodeSnapshot,
    collapse_attached_light_nodes: bool,
) -> rhythm_core::LightNodeKind {
    if collapse_attached_light_nodes && snapshot.parent_id.is_some() {
        rhythm_core::LightNodeKind::Room
    } else {
        snapshot.kind
    }
}

pub(crate) fn routed_dispatch_nodes_from_state(
    state: &AppState,
    room_snapshots: &[rhythm_core::NodeSnapshot],
) -> Vec<PeriodicDispatchNode> {
    let has_composite_controller = state.composite_controller.is_some();
    let mut eligible_room_ids: Vec<String> = room_snapshots
        .iter()
        .filter(|node| node.kind.is_light_addressable())
        .filter(|node| {
            state.rhythm_automation_allowed_for_node(periodic_settings_node_id(
                node,
                has_composite_controller,
            ))
        })
        .map(|node| periodic_settings_node_id(node, has_composite_controller).to_string())
        .collect();
    eligible_room_ids.sort();
    eligible_room_ids.dedup();

    if !has_composite_controller {
        eligible_room_ids
            .into_iter()
            .map(|room_id| PeriodicDispatchNode {
                node_id: room_id.clone(),
                settings_node_id: room_id.clone(),
                emit_node_id: room_id,
            })
            .collect()
    } else {
        let eligible_lookup: HashSet<String> = eligible_room_ids.iter().cloned().collect();
        let mut derived_by_room: HashMap<String, Vec<crate::topology::TopologyLightNode>> =
            HashMap::new();
        for node in state
            .topology
            .periodic_light_nodes(&state.canonical_registry)
        {
            if eligible_lookup.contains(&node.emit_node_id) {
                derived_by_room
                    .entry(node.emit_node_id.clone())
                    .or_default()
                    .push(node);
            }
        }

        let mut dispatch_nodes = Vec::new();
        for room_id in eligible_room_ids {
            match derived_by_room.remove(&room_id) {
                Some(mut nodes) => {
                    nodes.sort_by(|left, right| left.id.cmp(&right.id));
                    dispatch_nodes.extend(nodes.into_iter().map(|node| PeriodicDispatchNode {
                        node_id: node.id,
                        settings_node_id: node.source_node_id,
                        emit_node_id: node.emit_node_id,
                    }));
                }
                None if state.topology.get(&room_id).is_none() => {
                    dispatch_nodes.push(PeriodicDispatchNode {
                        node_id: room_id.clone(),
                        settings_node_id: room_id.clone(),
                        emit_node_id: room_id.clone(),
                    });
                }
                None => {}
            }
        }
        dispatch_nodes
    }
}

/// Check the live owner again after pacing, under the scene arbitration read
/// lock. A preview can start after the cycle selected this room or device.
pub(crate) fn periodic_output_held(
    state: &AppState,
    runtime: &dyn RuntimeHandle,
    node: &str,
    settings: &str,
    room: &str,
) -> bool {
    let now = crate::state::current_epoch_ms();
    [node, settings, room]
        .into_iter()
        .chain(state.topology.device_parent_room_id(node))
        .any(|id| state.scene_preview_blocks_node(id, now))
        || crate::commands::active_whole_home_scene_owner(state, runtime, settings).is_some()
        || crate::commands::active_whole_home_scene_owner(state, runtime, room).is_some()
}

pub(crate) fn periodic_dispatch_nodes_from_state(
    state: &AppState,
    room_snapshots: &[rhythm_core::NodeSnapshot],
) -> Vec<PeriodicDispatchNode> {
    let mut dispatch_nodes = routed_dispatch_nodes_from_state(state, room_snapshots);
    let active_scene_node_ids: HashSet<&str> = room_snapshots
        .iter()
        .filter(|node| node.mood_active && node.profile_settings.mood_scene_id.is_some())
        .map(|node| node.id.as_str())
        .collect();
    let now_epoch_ms = crate::state::current_epoch_ms();
    dispatch_nodes.retain(|node| {
        !state.scene_preview_blocks_node(&node.node_id, now_epoch_ms)
            && !state.scene_preview_blocks_node(&node.settings_node_id, now_epoch_ms)
            && !state.scene_preview_blocks_node(&node.emit_node_id, now_epoch_ms)
            && !active_scene_node_ids.contains(node.node_id.as_str())
            && !active_scene_node_ids.contains(node.settings_node_id.as_str())
            && !active_scene_node_ids.contains(node.emit_node_id.as_str())
    });
    dispatch_nodes
}

pub(crate) fn preview_dispatch_node_for_target(
    target_snap: &rhythm_core::NodeSnapshot,
) -> Option<PeriodicDispatchNode> {
    if !target_snap.kind.is_light_addressable() {
        return None;
    }

    // Manual/API preview dispatch preserves the explicit target. Topology
    // fan-out belongs to the periodic scheduler, not to single-target edits.
    Some(PeriodicDispatchNode {
        node_id: target_snap.id.clone(),
        settings_node_id: target_snap.id.clone(),
        emit_node_id: target_snap
            .parent_id
            .clone()
            .unwrap_or_else(|| target_snap.id.clone()),
    })
}

fn summarize_periodic_dispatch(
    node_snapshots: &[rhythm_core::NodeSnapshot],
    dispatch_nodes: &[PeriodicDispatchNode],
    collapse_attached_light_nodes: bool,
) -> PeriodicDispatchSummary {
    let mut eligible_settings_node_kinds: HashMap<&str, rhythm_core::LightNodeKind> =
        HashMap::new();
    for node in node_snapshots
        .iter()
        .filter(|node| node.kind.is_light_addressable())
    {
        eligible_settings_node_kinds
            .entry(periodic_settings_node_id(
                node,
                collapse_attached_light_nodes,
            ))
            .or_insert_with(|| periodic_settings_node_kind(node, collapse_attached_light_nodes));
    }

    let eligible_node_count = eligible_settings_node_kinds.len();
    let eligible_room_count = eligible_settings_node_kinds
        .values()
        .filter(|kind| kind.is_room())
        .count();
    let eligible_device_count = eligible_node_count.saturating_sub(eligible_room_count);

    let dispatched_settings_node_ids: HashSet<&str> = dispatch_nodes
        .iter()
        .map(|node| node.settings_node_id.as_str())
        .collect();
    let no_dispatch_node_count = eligible_settings_node_kinds
        .keys()
        .filter(|node_id| !dispatched_settings_node_ids.contains(**node_id))
        .count();

    PeriodicDispatchSummary {
        eligible_node_count,
        eligible_room_count,
        eligible_device_count,
        dispatch_node_count: dispatch_nodes.len(),
        dispatched_settings_node_count: dispatched_settings_node_ids.len(),
        no_dispatch_node_count,
    }
}

fn periodic_room_state(
    room: &rhythm_core::NodeSnapshot,
    _power_save: bool,
) -> Option<rhythm_core::RoomModeState> {
    if !room.rhythm_enabled || room.hard_off || room.mood_active {
        return None;
    }

    if room.soft_off {
        Some(rhythm_core::RoomModeState::Standby)
    } else {
        Some(rhythm_core::RoomModeState::Active)
    }
}

pub(crate) fn effective_cycle_duration(
    profile_registry: &rhythm_core::LightProfileRegistry,
    ctx: &rhythm_core::CurveContext,
    room_snapshots: &[rhythm_core::NodeSnapshot],
    update_interval: Duration,
    power_save: bool,
) -> Duration {
    let fallback_values = profile_registry.active_profile().calculate(ctx);
    let fallback_secs = fallback_values
        .suggested_tick_interval_secs
        .map(u64::from)
        .unwrap_or(update_interval.as_secs());

    let mut room_suggestions = Vec::new();
    for room in room_snapshots {
        let Some(room_state) = periodic_room_state(room, power_save) else {
            continue;
        };
        let room_ctx = ctx.with_offset(room.time_offset_minutes);
        let effective_mode = room
            .profile_settings
            .schedule_mode(profile_registry.active_mode(), room_ctx.current_hour);
        let suggested_secs = profile_registry
            .profile_for_room_state(effective_mode, room_state, Some(&room.profile_settings))
            .calculate(&room_ctx)
            .suggested_tick_interval_secs
            .map(u64::from);
        room_suggestions.push((
            room.id.clone(),
            room_state,
            room_ctx.current_hour,
            room.time_offset_minutes,
            suggested_secs,
        ));
    }

    let suggested_secs = room_suggestions
        .iter()
        .filter_map(|(_, _, _, _, suggested_secs)| *suggested_secs)
        .min()
        .unwrap_or(fallback_secs);

    let chosen_secs = suggested_secs.max(update_interval.as_secs());

    if log::log_enabled!(log::Level::Debug) {
        let nodes = if room_suggestions.is_empty() {
            "none".to_string()
        } else {
            room_suggestions
                .iter()
                .map(
                    |(room_id, room_state, room_hour, time_offset_minutes, suggested_secs)| {
                        format!(
                            "{}({:?})@{:.3}/offset={:.1}m=>{}",
                            room_id,
                            room_state,
                            room_hour,
                            time_offset_minutes,
                            suggested_secs
                                .map(|secs| format!("{secs}s"))
                                .unwrap_or_else(|| "None".to_string())
                        )
                    },
                )
                .collect::<Vec<_>>()
                .join(", ")
        };

        debug!(
            target: "curve",
            "effective cycle math mode={:?} base_hour={:.3} fallback={}s update_interval={}s node_count={} chosen={}s nodes=[{}]",
            profile_registry.active_mode(),
            ctx.current_hour,
            fallback_secs,
            update_interval.as_secs(),
            room_snapshots.len(),
            chosen_secs,
            nodes
        );
    }

    Duration::from_secs(chosen_secs)
}

fn reserve_dispatch_slot(
    next_dispatch_at: &mut Option<Instant>,
    spacing: Duration,
) -> Option<Duration> {
    let now = Instant::now();
    match *next_dispatch_at {
        Some(next) if next > now => {
            let sleep_for = next.duration_since(now);
            *next_dispatch_at = Some(next.checked_add(spacing).unwrap_or(next));
            Some(sleep_for)
        }
        _ => {
            *next_dispatch_at = Some(now.checked_add(spacing).unwrap_or(now));
            None
        }
    }
}

pub(crate) fn wait_for_interactive_node_dispatch_slot(
    state: &SharedState,
    command_id: &str,
    node_id: &str,
    spacing: Duration,
) {
    let sleep_for = {
        let Ok(mut s) = state.lock() else {
            return;
        };
        if spacing.is_zero() {
            return;
        }

        reserve_dispatch_slot(&mut s.next_interactive_node_dispatch_at, spacing)
    };

    if let Some(sleep_for) = sleep_for {
        tracing::debug!(
            target: "sys",
            event = "interactive_node_dispatch_paced",
            command_id = %command_id,
            node_id,
            sleep_ms = sleep_for.as_millis(),
            "Queued interactive node dispatch paced"
        );
        thread::sleep(sleep_for);
    }
}

pub(crate) fn light_dispatch_generation_current(
    state: &SharedState,
    dispatch_generation: u64,
) -> bool {
    state.lock().ok().is_some_and(|s| {
        s.light_breaker_enabled && s.light_dispatch_generation == dispatch_generation
    })
}

pub(crate) fn wait_for_node_dispatch_slot_if_current(
    state: &SharedState,
    command_id: &str,
    node_id: &str,
    spacing: Duration,
    dispatch_generation: u64,
) -> bool {
    let sleep_for = {
        let Ok(mut s) = state.lock() else {
            return false;
        };
        if s.light_dispatch_generation != dispatch_generation {
            return false;
        }
        if spacing.is_zero() {
            return true;
        }

        reserve_dispatch_slot(&mut s.next_node_dispatch_at, spacing)
    };

    if let Some(sleep_for) = sleep_for {
        tracing::debug!(
            target: "sys",
            event = "node_dispatch_paced",
            command_id = %command_id,
            node_id,
            sleep_ms = sleep_for.as_millis(),
            dispatch_generation,
            "Queued node dispatch paced"
        );

        let started = Instant::now();
        while started.elapsed() < sleep_for {
            if !light_dispatch_generation_current(state, dispatch_generation) {
                return false;
            }
            let remaining = sleep_for.saturating_sub(started.elapsed());
            thread::sleep(remaining.min(Duration::from_millis(100)));
        }
    }

    light_dispatch_generation_current(state, dispatch_generation)
}

pub(crate) struct PeriodicTickEnqueue<'a> {
    pub(crate) command_id: &'a str,
    pub(crate) node_id: &'a str,
    pub(crate) settings_node_id: &'a str,
    pub(crate) dispatch_generation: u64,
    pub(crate) current_hour: f32,
    pub(crate) emit_parent_node_id: Option<&'a str>,
    pub(crate) dispatch_spacing: Duration,
}

pub(crate) fn enqueue_periodic_tick(
    state: &SharedState,
    tx: &std::sync::mpsc::SyncSender<WorkItem>,
    tick: PeriodicTickEnqueue<'_>,
) -> bool {
    let should_enqueue = {
        let Ok(mut s) = state.lock() else {
            return false;
        };
        if !s.light_breaker_enabled {
            tracing::debug!(
                target: "periodic",
                event = "periodic_tick_skipped",
                command_id = %tick.command_id,
                node_id = %tick.node_id,
                settings_node_id = %tick.settings_node_id,
                reason = "light_breaker_disabled",
                "Periodic tick skipped before enqueue"
            );
            return true;
        }
        if s.light_dispatch_generation != tick.dispatch_generation {
            tracing::debug!(
                target: "periodic",
                event = "periodic_tick_skipped",
                command_id = %tick.command_id,
                node_id = %tick.node_id,
                settings_node_id = %tick.settings_node_id,
                dispatch_generation = tick.dispatch_generation,
                current_generation = s.light_dispatch_generation,
                reason = "stale_dispatch_generation",
                "Periodic tick skipped before enqueue"
            );
            return true;
        }
        match s.pending_periodic_ticks.entry(tick.node_id.to_string()) {
            std::collections::hash_map::Entry::Occupied(mut entry) => {
                let previous = *entry.get();
                if previous.dispatch_generation != tick.dispatch_generation {
                    entry.insert(PendingPeriodicTick::new(
                        tick.current_hour,
                        tick.dispatch_generation,
                    ));
                    true
                } else {
                    entry.get_mut().current_hour = tick.current_hour;
                    tracing::debug!(
                        target: "periodic",
                        event = "periodic_tick_coalesced",
                        command_id = %tick.command_id,
                        node_id = %tick.node_id,
                        settings_node_id = %tick.settings_node_id,
                        previous_hour = previous.current_hour,
                        current_hour = tick.current_hour,
                        "Periodic tick already pending"
                    );
                    false
                }
            }
            std::collections::hash_map::Entry::Vacant(entry) => {
                entry.insert(PendingPeriodicTick::new(
                    tick.current_hour,
                    tick.dispatch_generation,
                ));
                true
            }
        }
    };

    if !should_enqueue {
        return true;
    }

    match crate::commands::try_send_work_item_with_pending(
        state,
        tx,
        WorkItem::PeriodicNodeTick {
            command_id: tick.command_id.to_string(),
            node_id: tick.node_id.to_string(),
            settings_node_id: tick.settings_node_id.to_string(),
            current_hour: tick.current_hour,
            emit_parent_node_id: tick.emit_parent_node_id.map(str::to_string),
            dispatch_spacing: tick.dispatch_spacing,
            dispatch_generation: tick.dispatch_generation,
        },
    ) {
        Ok(()) => true,
        Err(_) => {
            if let Ok(mut s) = state.lock() {
                s.pending_periodic_ticks.remove(tick.node_id);
            }
            false
        }
    }
}

pub(crate) fn clear_pending_periodic_tick_generation(
    state: &SharedState,
    node_id: &str,
    dispatch_generation: u64,
) {
    let Ok(mut s) = state.lock() else { return };
    if s.pending_periodic_ticks
        .get(node_id)
        .is_some_and(|pending| pending.dispatch_generation == dispatch_generation)
    {
        s.pending_periodic_ticks.remove(node_id);
    }
}

/// Run the blocking periodic update loop.
///
/// Sleeps `update_interval_secs` between iterations. Each iteration:
/// 1. Calculates current hour via `SystemTimeProvider`
/// 2. Logs curve values for the current time
/// 3. Gets rhythm-enabled runtime nodes, skipping warning-dimmed nodes
/// 4. Dispatches `PeriodicNodeTick` via `work_tx` if `Some`, or calls
///    `periodic_tick_room` inline if `None`
/// 5. Calls `check_solar_midnight()`
///
/// The `on_tick` callback is for platform-specific per-tick actions
/// (for example diagnostic hooks or appliance-side helpers).
pub fn run_periodic_loop<F: Fn()>(state: SharedState, on_tick: Option<F>) {
    // Recover from a poisoned state lock instead of returning: this is the
    // only exit from the periodic loop, and it is never respawned — a panic
    // in another thread during boot would otherwise permanently and silently
    // kill all periodic light updates before "started" is even logged.
    let initial_interval = {
        let s = state
            .lock()
            .unwrap_or_else(|poisoned| poisoned.into_inner());
        Duration::from_secs(s.runtime_config.update_interval_secs)
    };

    info!(
        "Periodic updater started with {}s interval",
        initial_interval.as_secs()
    );

    loop {
        // One bad cycle (bad config, poisoned downstream lock) must not kill
        // the only periodic thread — log and keep ticking.
        let cycle = std::panic::catch_unwind(std::panic::AssertUnwindSafe(|| {
            run_periodic_cycle(state.clone(), on_tick.as_ref())
        }));
        let sleep_for = match cycle {
            Ok(sleep_for) => sleep_for,
            Err(panic) => {
                let msg = panic
                    .downcast_ref::<&str>()
                    .map(|s| s.to_string())
                    .or_else(|| panic.downcast_ref::<String>().cloned())
                    .unwrap_or_else(|| "<non-string panic>".to_string());
                warn!("Periodic cycle panicked (continuing): {}", msg);
                initial_interval
            }
        };
        if !sleep_for.is_zero() {
            thread::sleep(sleep_for);
        }
    }
}

fn run_periodic_cycle<F: Fn()>(state: SharedState, on_tick: Option<&F>) -> Duration {
    if let Err(error) = crate::commands::recover_interrupted_light_trials(&state) {
        log::warn!(target:"cmd","Unable to load interrupted light trials: {}",error);
    }
    // Expiry also restores hard-off and scene-owned rooms whose ordinary
    // adaptive ticks may be suppressed. A superseding trial has a different ID.
    let expired_previews: Vec<_> = state
        .lock()
        .ok()
        .map(|mut s| {
            let now = crate::state::current_epoch_ms();
            // A failed undo is retained briefly for an explicit retry. Never
            // resend partially applied commands on every scheduler tick.
            let stale: Vec<_> = s
                .light_scene_previews
                .values()
                .filter(|preview| {
                    preview
                        .restore_failed_at_epoch_ms
                        .is_some_and(|at| now.saturating_sub(at) >= 300_000)
                })
                .map(|p| p.id.clone())
                .collect();
            if crate::commands::update_trial_recovery_locked(&s, &stale, None).is_ok() {
                for id in stale {
                    s.light_scene_previews.remove(&id);
                }
            }
            s.light_scene_previews
                .values()
                .filter(|p| {
                    !p.interrupted
                        && p.restore_failed_at_epoch_ms.is_none()
                        && p.expires_at_epoch_ms <= now
                })
                .map(|p| p.id.clone())
                .collect()
        })
        .unwrap_or_default();
    for id in expired_previews {
        let _ = crate::commands::expire_scene_preview(&state, &id);
    }
    let (
        utc_offset,
        profile_registry,
        solar_noon,
        latitude,
        longitude,
        update_interval,
        timezone_name,
        power_save,
        dispatch_generation,
    ) = {
        let Ok(s) = state.lock() else {
            return Duration::from_secs(60);
        };
        let active_profile_id = s.active_mode_profile_id();
        let mut profile_registry = rhythm_core::LightProfileRegistry::with_profiles(
            s.light_profile_configs
                .values()
                .cloned()
                .collect::<Vec<_>>(),
            &active_profile_id,
        );
        profile_registry.set_mode_configs(s.mode_configs());
        (
            s.utc_offset_hours,
            profile_registry,
            s.solar_noon_hour(),
            s.latitude,
            s.longitude,
            Duration::from_secs(s.runtime_config.update_interval_secs),
            s.timezone_name.clone(),
            s.power_save,
            s.light_dispatch_generation,
        )
    };

    let lat = latitude.unwrap_or(35.0);
    let lon = longitude.unwrap_or(-80.84);

    let doy = SystemTimeProvider::new(utc_offset).day_of_year();

    // Check for DST transition and refresh UTC offset if needed
    let (utc_offset, solar_noon, _doy) = refresh_dst_offset(
        &state,
        utc_offset,
        solar_noon,
        lat,
        lon,
        doy,
        timezone_name.as_deref(),
    );
    let (solar_noon, _doy, _sun_times) = refresh_runtime_solar_context(
        &state,
        solar_noon,
        lat,
        lon,
        utc_offset,
        timezone_name.as_deref(),
    );

    let time_provider = SystemTimeProvider::new(utc_offset);
    let current_hour = time_provider.current_hour();
    let local_now =
        chrono::Utc::now().naive_utc() + chrono::Duration::seconds((utc_offset * 3600.0) as i64);

    // Calculate generic curve values (no offset) for logging
    let ctx = rhythm_core::curve_context_for_local_date_and_hour(
        solar_noon,
        latitude,
        longitude,
        timezone_name.as_deref(),
        local_now.date(),
        current_hour,
    );
    let module = profile_registry.active_profile();
    let values = module.calculate(&ctx);

    // Get rhythm-enabled light-addressable runtime nodes, skipping warning-dimmed nodes
    let (
        mut room_snapshots,
        mut periodic_nodes,
        has_composite_controller,
        warning_skipped,
        transition_skipped,
        rhythm_disabled_skipped,
        hard_off_rooms,
        expired_transitions,
        expired_transition_room_ids,
        transition_event_runtime,
        periodic_work_tx,
        work_tx,
        light_breaker_enabled,
    ) = {
        let Ok(mut s) = state.lock() else {
            return update_interval;
        };
        let now = Instant::now();
        let expired_transition_room_ids = expire_room_mode_transitions(&mut s, now);
        let expired_transitions = expired_transition_room_ids.len();
        let transition_event_runtime = if expired_transition_room_ids.is_empty() {
            None
        } else {
            s.hub_runtime()
        };
        let all_rooms: Vec<rhythm_core::NodeSnapshot> = s
            .hub_runtime()
            .map(|rt| rt.engine_all_effective_node_snapshots())
            .unwrap_or_default()
            .into_iter()
            .filter(|node| !crate::topology::is_internal_light_node_id(&node.id))
            .collect();
        let mut warning_skipped = 0usize;
        let mut transition_skipped = 0usize;
        let mut rhythm_disabled_skipped = 0usize;
        let mut hard_off_rooms = 0usize;
        let light_breaker_enabled = s.light_breaker_enabled;
        let rooms: Vec<rhythm_core::NodeSnapshot> = if light_breaker_enabled {
            all_rooms
                .into_iter()
                .filter(|room| {
                    if !room.kind.is_light_addressable() {
                        return false;
                    }
                    let event_room_id = room.parent_id.as_deref().unwrap_or(&room.id);
                    if !room.rhythm_enabled {
                        rhythm_disabled_skipped += 1;
                        return false;
                    }
                    if room.hard_off {
                        hard_off_rooms += 1;
                    }
                    if s.room_mode_transitions
                        .get(event_room_id)
                        .is_some_and(|transition| transition.periodic_resume_at > now)
                    {
                        transition_skipped += 1;
                        return false;
                    }
                    if s.motion_snapshots
                        .get(event_room_id)
                        .is_some_and(|ms| ms.warning_active)
                    {
                        warning_skipped += 1;
                        false
                    } else {
                        true
                    }
                })
                .collect()
        } else {
            Vec::new()
        };
        let periodic_nodes = periodic_dispatch_nodes_from_state(&s, &rooms);
        (
            rooms,
            periodic_nodes,
            s.composite_controller.is_some(),
            warning_skipped,
            transition_skipped,
            rhythm_disabled_skipped,
            hard_off_rooms,
            expired_transitions,
            expired_transition_room_ids,
            transition_event_runtime,
            s.periodic_work_tx.clone(),
            s.work_tx.clone(),
            light_breaker_enabled,
        )
    };

    emit_expired_transition_node_states(
        &state,
        transition_event_runtime.as_ref(),
        &expired_transition_room_ids,
    );

    room_snapshots.sort_by_key(|room| stable_room_phase_key(&room.id));
    periodic_nodes.sort_by_key(|node| stable_room_phase_key(&node.node_id));
    let dispatch_summary =
        summarize_periodic_dispatch(&room_snapshots, &periodic_nodes, has_composite_controller);
    let last_node_index_by_emit_target = last_periodic_node_index_by_emit_target(&periodic_nodes);
    let cycle_duration = effective_cycle_duration(
        &profile_registry,
        &ctx,
        &room_snapshots,
        update_interval,
        power_save,
    );
    let phase_gap = dispatch_spacing(cycle_duration, periodic_nodes.len());
    // Publish the effective cadence so the liveness watchdog scales its
    // staleness threshold to what this loop actually does.
    if let Ok(mut s) = state.lock() {
        s.effective_periodic_interval_secs = Some(cycle_duration.as_secs());
    }
    let command_id = logging::next_command_id("periodic");

    if transition_skipped > 0
        || rhythm_disabled_skipped > 0
        || hard_off_rooms > 0
        || expired_transitions > 0
        || dispatch_summary.no_dispatch_node_count > 0
    {
        tracing::debug!(
            target: "periodic",
            event = "periodic_cycle_detail",
            command_id = %command_id,
            dispatch_count = dispatch_summary.dispatch_node_count,
            eligible_node_count = dispatch_summary.eligible_node_count,
            eligible_room_count = dispatch_summary.eligible_room_count,
            eligible_device_count = dispatch_summary.eligible_device_count,
            dispatched_settings_count = dispatch_summary.dispatched_settings_node_count,
            no_dispatch_count = dispatch_summary.no_dispatch_node_count,
            warning_skipped,
            transition_skipped,
            rhythm_disabled_skipped,
            hard_off_rooms,
            expired_transitions,
            "Periodic cycle detail"
        );
    }

    tracing::info!(
        target: "periodic",
        event = "periodic_cycle",
        command_id = %command_id,
        local_hour = current_hour,
        solar_time = values.solar_time,
        brightness_pct = values.brightness,
        kelvin = values.kelvin,
        dispatch_count = dispatch_summary.dispatch_node_count,
        eligible_node_count = dispatch_summary.eligible_node_count,
        eligible_room_count = dispatch_summary.eligible_room_count,
        eligible_device_count = dispatch_summary.eligible_device_count,
        dispatched_settings_count = dispatch_summary.dispatched_settings_node_count,
        no_dispatch_count = dispatch_summary.no_dispatch_node_count,
        warning_skipped,
        transition_skipped,
        rhythm_disabled_skipped,
        hard_off_rooms,
        expired_transitions,
        light_breaker_enabled,
        cycle_secs = cycle_duration.as_secs_f32(),
        phase_gap_ms = phase_gap.as_millis(),
        "Periodic cycle"
    );

    // Record tick timestamp and sync curve-computed motion timeout
    if let Ok(mut s) = state.lock() {
        s.last_tick_epoch_ms = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .unwrap_or_default()
            .as_millis() as u64;
        s.default_motion_timeout_secs = values.motion_timeout_secs as u64;
        s.default_fade_ms = values.transition_ms;
    }

    if let Some(cb) = on_tick {
        cb();
    }

    // Reuse the existing appliance-wide scheduler for coalesced usage
    // checkpoint/cloud work; this deliberately does not create another poller.
    crate::light_usage::enqueue_due_maintenance(&state);

    let cycle_started = Instant::now();

    // Dispatch per-node ticks with stable staggering across the cycle.
    if let Some(ref tx) = periodic_work_tx {
        for (idx, node) in periodic_nodes.iter().enumerate() {
            if !light_dispatch_generation_current(&state, dispatch_generation) {
                tracing::debug!(
                    target: "periodic",
                    event = "periodic_cycle_invalidated",
                    command_id = %command_id,
                    dispatch_generation,
                    "Stopping stale periodic cycle"
                );
                break;
            }
            let room_hour = SystemTimeProvider::new(utc_offset).current_hour();
            let emit_parent_node_id = last_node_index_by_emit_target
                .get(&node.emit_node_id)
                .is_some_and(|last_idx| *last_idx == idx)
                .then_some(node.emit_node_id.as_str())
                .filter(|emit_id| *emit_id != node.settings_node_id);
            if !enqueue_periodic_tick(
                &state,
                tx,
                PeriodicTickEnqueue {
                    command_id: &command_id,
                    node_id: &node.node_id,
                    settings_node_id: &node.settings_node_id,
                    dispatch_generation,
                    current_hour: room_hour,
                    emit_parent_node_id,
                    dispatch_spacing: phase_gap,
                },
            ) {
                tracing::warn!(
                    target: "periodic",
                    event = "periodic_tick_dropped",
                    command_id = %command_id,
                    node_id = %node.node_id,
                    settings_node_id = %node.settings_node_id,
                    queue = "periodic",
                    "Periodic queue full, dropping tick"
                );
            }
            if idx + 1 < periodic_nodes.len() && !phase_gap.is_zero() {
                thread::sleep(phase_gap);
            }
        }
    } else if let Some(ref tx) = work_tx {
        for (idx, node) in periodic_nodes.iter().enumerate() {
            if !light_dispatch_generation_current(&state, dispatch_generation) {
                tracing::debug!(
                    target: "periodic",
                    event = "periodic_cycle_invalidated",
                    command_id = %command_id,
                    dispatch_generation,
                    "Stopping stale periodic cycle"
                );
                break;
            }
            let room_hour = SystemTimeProvider::new(utc_offset).current_hour();
            let emit_parent_node_id = last_node_index_by_emit_target
                .get(&node.emit_node_id)
                .is_some_and(|last_idx| *last_idx == idx)
                .then_some(node.emit_node_id.as_str())
                .filter(|emit_id| *emit_id != node.settings_node_id);
            if !enqueue_periodic_tick(
                &state,
                tx,
                PeriodicTickEnqueue {
                    command_id: &command_id,
                    node_id: &node.node_id,
                    settings_node_id: &node.settings_node_id,
                    dispatch_generation,
                    current_hour: room_hour,
                    emit_parent_node_id,
                    dispatch_spacing: phase_gap,
                },
            ) {
                tracing::warn!(
                    target: "periodic",
                    event = "periodic_tick_dropped",
                    command_id = %command_id,
                    node_id = %node.node_id,
                    settings_node_id = %node.settings_node_id,
                    queue = "work",
                    "Work queue full, dropping periodic tick"
                );
            }
            if idx + 1 < periodic_nodes.len() && !phase_gap.is_zero() {
                thread::sleep(phase_gap);
            }
        }
    } else {
        // No work queue (e.g. rhythm-server) - tick rooms inline
        let runtime = {
            let Ok(s) = state.lock() else {
                return update_interval;
            };
            s.hub_runtime()
        };
        if let Some(runtime) = runtime {
            for (idx, node) in periodic_nodes.iter().enumerate() {
                let arbitration = match state.lock() {
                    Ok(s) => s.motion_scene_transaction_lock.clone(),
                    Err(_) => return update_interval,
                };
                let Ok(guard) = arbitration.read() else {
                    return update_interval;
                };
                let scene_held = state.lock().map_or(true, |s| {
                    periodic_output_held(
                        &s,
                        runtime.as_ref(),
                        &node.node_id,
                        &node.settings_node_id,
                        &node.emit_node_id,
                    )
                });
                if scene_held || !light_dispatch_generation_current(&state, dispatch_generation) {
                    continue;
                }
                let room_hour = SystemTimeProvider::new(utc_offset).current_hour();
                let started = Instant::now();
                if crate::commands::reconcile_room_schedule_before_tick_inner(
                    &state,
                    &node.emit_node_id,
                    room_hour,
                    true,
                )
                .is_err()
                {
                    tracing::warn!(
                        target: "periodic",
                        event = "room_schedule_reconcile_failed",
                        failure_stage = "output_apply",
                        "Room schedule reconciliation failed before inline periodic tick"
                    );
                    continue;
                }
                if let Err(e) =
                    runtime.periodic_tick_node(&node.node_id, &node.settings_node_id, room_hour)
                {
                    tracing::warn!(
                        target: "periodic",
                        event = "periodic_node_tick_failed",
                        command_id = %command_id,
                        node_id = %node.node_id,
                        settings_node_id = %node.settings_node_id,
                        current_hour = room_hour,
                        latency_ms = started.elapsed().as_millis(),
                        error = %e,
                        "Periodic node tick failed"
                    );
                } else {
                    tracing::debug!(
                        target: "periodic",
                        event = "periodic_node_tick_applied",
                        command_id = %command_id,
                        node_id = %node.node_id,
                        settings_node_id = %node.settings_node_id,
                        current_hour = room_hour,
                        latency_ms = started.elapsed().as_millis(),
                        dispatch = "inline",
                        "Periodic node tick applied"
                    );
                }
                post_tick_node(&state, &runtime, &node.settings_node_id);
                if last_node_index_by_emit_target
                    .get(&node.emit_node_id)
                    .is_some_and(|last_idx| *last_idx == idx)
                    && node.emit_node_id != node.settings_node_id
                {
                    post_tick_node(&state, &runtime, &node.emit_node_id);
                }
                if idx + 1 < periodic_nodes.len() && !phase_gap.is_zero() {
                    drop(guard);
                    thread::sleep(phase_gap);
                }
            }
        } else if !periodic_nodes.is_empty() {
            debug!(
                target: "periodic",
                "Periodic tick skipped {} queued node(s): no runtime available",
                periodic_nodes.len()
            );
        }
    }

    // Time-check bookkeeping runs regardless of the light breaker: it is the
    // appliance watchdog's liveness signal (`last_check_instant`). Gating it
    // on the breaker made the watchdog reboot the device ~5 min after a user
    // disabled the breaker, even though this loop was perfectly healthy.
    // Only the mode-transition side effects stay breaker-gated.
    {
        let current_hour = SystemTimeProvider::new(utc_offset).current_hour();
        let observed_at = Instant::now();
        let previous_observed_at = state.lock().ok().and_then(|s| s.last_check_instant);
        let current_utc = chrono::Utc::now().naive_utc();
        let time_check = check_solar_midnight_at_gated(
            &state,
            current_hour,
            utc_offset,
            observed_at,
            light_breaker_enabled,
        );
        if light_breaker_enabled {
            crate::commands::apply_pending_mode_outputs_if_ready(&state);
            match time_check {
                PeriodicTimeCheckResult::Continuous { .. } => {
                    if let Some(previous_observed_at) = previous_observed_at {
                        let elapsed = observed_at.saturating_duration_since(previous_observed_at);
                        if let Ok(elapsed) = chrono::Duration::from_std(elapsed) {
                            check_mode_transitions_between(
                                &state,
                                current_utc - elapsed,
                                current_utc,
                            );
                            check_light_schedule_transitions_between(
                                &state,
                                current_utc - elapsed,
                                current_utc,
                            );
                        }
                    }
                }
                PeriodicTimeCheckResult::Seeded | PeriodicTimeCheckResult::Discontinuous { .. } => {
                    replay_missed_mode_transitions(&state);
                    reconcile_light_schedule_transitions(&state, current_utc);
                }
            }
        }
    }

    let elapsed = cycle_started.elapsed();
    if elapsed < cycle_duration {
        cycle_duration - elapsed
    } else {
        Duration::ZERO
    }
}

/// Process post-tick side effects for a single public node.
///
/// Emits an SSE event with the node's current state on desktop.
pub fn post_tick_node(state: &SharedState, runtime: &Arc<dyn RuntimeHandle>, node_id: &str) {
    let Some(snap) = runtime.engine_effective_node_snapshot(node_id) else {
        return;
    };

    crate::commands::refresh_lights_on_cache_for_runtime_snapshot_with_source(
        state,
        runtime,
        &snap,
        crate::state::ObservedPowerSource::Periodic,
    );

    {
        let mut event = crate::commands::build_node_state_event(state, &snap);
        event.tick = true;
        crate::state::emit_server_event(
            state,
            crate::server_event::ServerEvent::NodeState { nodes: vec![event] },
        );
    }

    // Suppress unused variable warnings on non-desktop builds
    let _ = (&state, &snap);
}

fn emit_expired_transition_node_states(
    state: &SharedState,
    runtime: Option<&Arc<dyn RuntimeHandle>>,
    room_ids: &[String],
) {
    if room_ids.is_empty() {
        return;
    }
    let Some(runtime) = runtime else {
        return;
    };

    let events: Vec<_> = room_ids
        .iter()
        .filter_map(|room_id| runtime.engine_effective_node_snapshot(room_id))
        .map(|snap| crate::commands::build_node_state_event(state, &snap))
        .collect();
    if events.is_empty() {
        return;
    }

    crate::state::emit_server_event(
        state,
        crate::server_event::ServerEvent::NodeState { nodes: events },
    );
}

/// Choose the modulo-24 local-hour delta that best matches expected wall-clock movement.
fn adjusted_local_hour_delta(last_hour: f32, current_hour: f32, expected_delta_hours: f32) -> f32 {
    let raw_delta = current_hour - last_hour;
    let mut best_delta = raw_delta;
    let mut best_diff = (raw_delta - expected_delta_hours).abs();

    for candidate in [raw_delta - 24.0, raw_delta + 24.0] {
        let diff = (candidate - expected_delta_hours).abs();
        if diff < best_diff {
            best_delta = candidate;
            best_diff = diff;
        }
    }

    best_delta
}

fn advance_periodic_time_check(
    state: &SharedState,
    current_hour: f32,
    current_utc_offset_hours: f32,
    observed_at: Instant,
) -> PeriodicTimeCheckResult {
    let (last_hour, last_check_instant, last_utc_offset_hours) = {
        let Ok(mut s) = state.lock() else {
            return PeriodicTimeCheckResult::Seeded;
        };

        let last_hour = s.last_check_hour;
        let last_check_instant = s.last_check_instant;
        let last_utc_offset_hours = s.last_check_utc_offset_hours;

        s.last_check_hour = Some(current_hour);
        s.last_check_instant = Some(observed_at);
        s.last_check_utc_offset_hours = Some(current_utc_offset_hours);

        (last_hour, last_check_instant, last_utc_offset_hours)
    };

    let (Some(last_hour), Some(last_check_instant), Some(last_utc_offset_hours)) =
        (last_hour, last_check_instant, last_utc_offset_hours)
    else {
        debug!(
            target: "sys",
            "Solar midnight check seeded at local_hour {:.2}",
            current_hour
        );
        return PeriodicTimeCheckResult::Seeded;
    };

    let elapsed_hours = observed_at
        .saturating_duration_since(last_check_instant)
        .as_secs_f32()
        / 3600.0;
    let expected_delta_hours = elapsed_hours + (current_utc_offset_hours - last_utc_offset_hours);
    let adjusted_delta_hours =
        adjusted_local_hour_delta(last_hour, current_hour, expected_delta_hours);
    let tolerance_hours = PERIODIC_TIME_DISCONTINUITY_TOLERANCE.as_secs_f32() / 3600.0;

    if (adjusted_delta_hours - expected_delta_hours).abs() > tolerance_hours {
        return PeriodicTimeCheckResult::Discontinuous {
            last_hour,
            adjusted_delta_hours,
            expected_delta_hours,
        };
    }

    // Solar midnight uses the current offset. Rebase the prior
    // observation into that same clock before checking a crossing; a DST
    // backward adjustment alone must not look like an overnight wrap.
    PeriodicTimeCheckResult::Continuous {
        last_hour: (last_hour + (current_utc_offset_hours - last_utc_offset_hours))
            .rem_euclid(24.0),
    }
}

fn maybe_reset_on_solar_midnight(state: &SharedState, last_hour: f32, current_hour: f32) {
    let (crossed, runtime) = {
        let Ok(s) = state.lock() else { return };

        let solar_midnight = s.solar_midnight_hour();
        let crossed = rhythm_core::crossed_solar_midnight(last_hour, current_hour, solar_midnight);

        if crossed {
            info!(
                "Solar midnight crossed (last_local={:.2}, now_local={:.2}, trigger_local={:.2}) - resetting offsets",
                last_hour, current_hour, solar_midnight
            );
        }

        (crossed, s.hub_runtime())
    };

    if crossed {
        if let Some(runtime) = runtime {
            for snap in runtime.engine_all_node_snapshots() {
                runtime.restore_node_state(
                    &snap.id,
                    RestoredNodeState {
                        time_offset_minutes: 0.0,
                        brightness_offset: 0.0,
                        ..RestoredNodeState::from(&snap)
                    },
                );
            }

            {
                let events: Vec<_> = runtime
                    .engine_all_room_snapshots()
                    .iter()
                    .map(|s| {
                        crate::commands::build_node_state_event(
                            state,
                            &rhythm_core::NodeSnapshot::from_room_snapshot(s.clone()),
                        )
                    })
                    .collect();
                if !events.is_empty() {
                    crate::state::emit_server_event(
                        state,
                        crate::server_event::ServerEvent::NodeState { nodes: events },
                    );
                }
            }

            info!("Reset room offsets for new solar day");
        }
    }
}

fn check_solar_midnight_at(
    state: &SharedState,
    current_hour: f32,
    current_utc_offset_hours: f32,
    observed_at: Instant,
) -> PeriodicTimeCheckResult {
    check_solar_midnight_at_gated(
        state,
        current_hour,
        current_utc_offset_hours,
        observed_at,
        true,
    )
}

/// Like [`check_solar_midnight_at`] but with the solar-midnight offset reset
/// optionally suppressed. The time bookkeeping itself always runs — it feeds
/// the appliance liveness watchdog — while the reset side effect stays gated
/// on the light breaker.
fn check_solar_midnight_at_gated(
    state: &SharedState,
    current_hour: f32,
    current_utc_offset_hours: f32,
    observed_at: Instant,
    apply_side_effects: bool,
) -> PeriodicTimeCheckResult {
    let result =
        advance_periodic_time_check(state, current_hour, current_utc_offset_hours, observed_at);

    match result {
        PeriodicTimeCheckResult::Continuous { last_hour } => {
            if apply_side_effects {
                maybe_reset_on_solar_midnight(state, last_hour, current_hour);
            }
        }
        PeriodicTimeCheckResult::Discontinuous {
            last_hour,
            adjusted_delta_hours,
            expected_delta_hours,
        } => {
            warn!(
                target: "sys",
                "Wall-clock jump detected during periodic checks (last_local={:.2}, now_local={:.2}, adjusted_delta_hours={:.2}, expected_delta_hours={:.2}) - reseeding time-based checks",
                last_hour,
                current_hour,
                adjusted_delta_hours,
                expected_delta_hours
            );
        }
        PeriodicTimeCheckResult::Seeded => {}
    }

    result
}

/// Check for solar midnight crossing and reset room offsets.
///
/// Solar midnight is when the sun is at its lowest point (opposite of solar noon).
/// At this crossing, per-room time and brightness offsets are reset to zero,
/// giving each day a clean start.
pub fn check_solar_midnight(state: &SharedState, current_hour: f32) {
    let current_utc_offset_hours = state
        .lock()
        .ok()
        .map(|s| s.utc_offset_hours)
        .unwrap_or_default();
    let _ = check_solar_midnight_at(
        state,
        current_hour,
        current_utc_offset_hours,
        Instant::now(),
    );
}

#[cfg(test)]
fn fallback_solar_trigger_hour(
    trigger: rhythm_core::ModeTransitionTrigger,
    target_mode: rhythm_core::RhythmMode,
    sunrise: f32,
    sunset: f32,
) -> Option<f32> {
    fallback_solar_trigger_hour_unwrapped(trigger, target_mode, sunrise, sunset)
        .map(|hour| hour.rem_euclid(24.0))
}

fn fallback_solar_trigger_hour_unwrapped(
    trigger: rhythm_core::ModeTransitionTrigger,
    target_mode: rhythm_core::RhythmMode,
    sunrise: f32,
    sunset: f32,
) -> Option<f32> {
    let toward_day = target_mode == rhythm_core::RhythmMode::Day;
    if trigger.is_manual() {
        return None;
    }
    if let Some(time) = trigger.scheduled_time() {
        return Some(time.local_hour());
    }

    let anchor = match trigger.solar_event()? {
        rhythm_core::SolarEvent::Sunrise => sunrise,
        rhythm_core::SolarEvent::Sunset => sunset,
        rhythm_core::SolarEvent::CivilTwilight => {
            if toward_day {
                (sunrise - 0.5).rem_euclid(24.0)
            } else {
                (sunset + 0.5).rem_euclid(24.0)
            }
        }
        rhythm_core::SolarEvent::NauticalTwilight => {
            if toward_day {
                (sunrise - 1.0).rem_euclid(24.0)
            } else {
                (sunset + 1.0).rem_euclid(24.0)
            }
        }
        rhythm_core::SolarEvent::AstronomicalTwilight => {
            if toward_day {
                (sunrise - 1.5).rem_euclid(24.0)
            } else {
                (sunset + 1.5).rem_euclid(24.0)
            }
        }
    };
    Some(anchor + f32::from(trigger.offset_minutes()) / 60.0)
}

#[derive(Clone, Copy)]
struct SolarTriggerContext<'a> {
    solar_noon: f32,
    latitude: Option<f32>,
    longitude: Option<f32>,
    timezone_name: Option<&'a str>,
}

#[derive(Clone, Copy)]
struct ReplayTransitionContext<'a> {
    solar: SolarTriggerContext<'a>,
    utc_offset: f32,
    configs: &'a [rhythm_core::ModeTransitionConfig],
}

fn trigger_hour_for_local_date(
    trigger: rhythm_core::ModeTransitionTrigger,
    target_mode: rhythm_core::RhythmMode,
    ctx: SolarTriggerContext<'_>,
    target_date: chrono::NaiveDate,
) -> Option<f32> {
    let target_midnight = target_date.and_hms_opt(0, 0, 0)?;
    let occurrence =
        resolved_trigger_occurrence_for_local_date(trigger, target_mode, ctx, target_date)?;
    Some(
        occurrence
            .local
            .signed_duration_since(target_midnight)
            .num_milliseconds() as f32
            / 3_600_000.0,
    )
}

/// Resolve an assistant preview's scheduled boundaries using the scheduler's
/// own wall-clock, solar-offset and timezone policy. Only future occurrences
/// inside the sampled interval can affect the room's current mode.
pub(crate) fn preview_schedule_boundaries(
    app: &AppState,
    transitions: &[rhythm_core::ModeTransitionConfig],
    start: chrono::NaiveDateTime,
    end: chrono::NaiveDateTime,
) -> Vec<(
    chrono::NaiveDateTime,
    rhythm_core::RhythmMode,
    rhythm_core::RhythmMode,
)> {
    let solar = SolarTriggerContext {
        solar_noon: app.solar_noon_hour(),
        latitude: app.latitude,
        longitude: app.longitude,
        timezone_name: app.timezone_name.as_deref(),
    };
    let mut boundaries = Vec::new();
    for date in [start.date(), end.date()] {
        for rule in transitions
            .iter()
            .filter(|t| t.trigger_enabled && !t.trigger.is_manual())
        {
            if let Some(event) =
                resolved_trigger_occurrence_for_local_date(rule.trigger, rule.to_mode, solar, date)
            {
                if event.local > start
                    && event.local <= end
                    && (event.utc.is_some()
                        || utc_datetime_from_local(
                            event.local,
                            app.utc_offset_hours,
                            solar.timezone_name,
                        )
                        .is_some())
                {
                    boundaries.push((event.local, rule.from_mode, rule.to_mode));
                }
            }
        }
    }
    boundaries.sort_by_key(|entry| entry.0);
    boundaries
}

fn resolved_trigger_occurrence_for_local_date(
    trigger: rhythm_core::ModeTransitionTrigger,
    target_mode: rhythm_core::RhythmMode,
    ctx: SolarTriggerContext<'_>,
    target_date: chrono::NaiveDate,
) -> Option<ResolvedTriggerOccurrence> {
    // Offsets are bounded to +/- 12 hours, so the occurrence that lands on
    // this local date can be anchored only to the previous, current, or next
    // solar source date. Looking at the target date alone would attach an
    // after-midnight boundary to the wrong sunset (and a before-midnight
    // boundary to the wrong sunrise).
    for source_date in [
        target_date.pred_opt().unwrap_or(target_date),
        target_date,
        target_date.succ_opt().unwrap_or(target_date),
    ] {
        let Some(occurrence) =
            resolved_trigger_occurrence_for_source_date(trigger, target_mode, ctx, source_date)
        else {
            continue;
        };
        if occurrence.local.date() == target_date {
            return Some(occurrence);
        }
    }
    None
}

#[derive(Clone, Copy)]
struct ResolvedTriggerOccurrence {
    local: chrono::NaiveDateTime,
    /// Retain the exact instant when a timezone is available. Converting an
    /// offset-adjusted local time back through a fall-DST ambiguity could pick
    /// the other occurrence of that wall clock hour.
    utc: Option<chrono::NaiveDateTime>,
}

fn resolved_trigger_occurrence_for_source_date(
    trigger: rhythm_core::ModeTransitionTrigger,
    target_mode: rhythm_core::RhythmMode,
    ctx: SolarTriggerContext<'_>,
    date: chrono::NaiveDate,
) -> Option<ResolvedTriggerOccurrence> {
    if trigger.is_manual() {
        return None;
    }
    let source_midnight = date.and_hms_opt(0, 0, 0)?;
    if let Some(time) = trigger.scheduled_time() {
        let local = source_midnight
            + chrono::Duration::milliseconds((time.local_hour() * 3_600_000.0).round() as i64);
        return Some(ResolvedTriggerOccurrence {
            local,
            // Scheduled rules are wall-clock policies. During fall-back the
            // first occurrence is deterministic; a nonexistent spring-forward
            // time remains unavailable for that date.
            utc: ctx.timezone_name.and_then(|tz_name| {
                rhythm_core::Timezone::new(tz_name).earliest_utc_datetime_from_local(local)
            }),
        });
    }

    let anchor_hour = {
        // A nonzero offset must be tied to an authoritative solar instant.
        // Without all three inputs there is no safe source event to shift.
        if trigger.offset_minutes() != 0
            && (ctx.latitude.is_none() || ctx.longitude.is_none() || ctx.timezone_name.is_none())
        {
            return None;
        }

        let estimated_sunrise = if ctx.latitude.is_some() && ctx.longitude.is_some() {
            (ctx.solar_noon - 6.0).rem_euclid(24.0)
        } else {
            rhythm_core::config::FALLBACK_SUNRISE_HOUR
        };
        let estimated_sunset = if ctx.latitude.is_some() && ctx.longitude.is_some() {
            (ctx.solar_noon + 6.0).rem_euclid(24.0)
        } else {
            rhythm_core::config::FALLBACK_SUNSET_HOUR
        };

        match (ctx.latitude, ctx.longitude, ctx.timezone_name) {
            (Some(lat), Some(lon), Some(tz_name)) => {
                let tz = rhythm_core::Timezone::new(tz_name);
                let year = chrono::Datelike::year(&date);
                let month = chrono::Datelike::month(&date);
                let day = chrono::Datelike::day(&date);
                let sun = rhythm_core::calculate_sun_event_times(lat, lon, year, month, day, &tz);
                let twilight =
                    rhythm_core::calculate_twilight_times(lat, lon, year, month, day, &tz);
                match trigger.solar_event()? {
                    rhythm_core::SolarEvent::Sunrise => sun.sunrise?,
                    rhythm_core::SolarEvent::Sunset => sun.sunset?,
                    rhythm_core::SolarEvent::CivilTwilight => {
                        if target_mode == rhythm_core::RhythmMode::Day {
                            twilight.dawn.civil?
                        } else {
                            twilight.dusk.civil?
                        }
                    }
                    rhythm_core::SolarEvent::NauticalTwilight => {
                        if target_mode == rhythm_core::RhythmMode::Day {
                            twilight.dawn.nautical?
                        } else {
                            twilight.dusk.nautical?
                        }
                    }
                    rhythm_core::SolarEvent::AstronomicalTwilight => {
                        if target_mode == rhythm_core::RhythmMode::Day {
                            twilight.dawn.astronomical?
                        } else {
                            twilight.dusk.astronomical?
                        }
                    }
                }
            }
            _ => {
                return fallback_solar_trigger_hour_unwrapped(
                    trigger,
                    target_mode,
                    estimated_sunrise,
                    estimated_sunset,
                )
                .map(|hour| ResolvedTriggerOccurrence {
                    local: source_midnight
                        + chrono::Duration::milliseconds((hour * 3_600_000.0).round() as i64),
                    utc: None,
                });
            }
        }
    };

    let anchor_local = source_midnight
        + chrono::Duration::milliseconds((anchor_hour * 3_600_000.0).round() as i64);
    if let Some(tz_name) = ctx.timezone_name {
        let tz = rhythm_core::Timezone::new(tz_name);
        let anchor_utc = tz.utc_datetime_from_local(anchor_local)?;
        let shifted_utc =
            anchor_utc + chrono::Duration::minutes(i64::from(trigger.offset_minutes()));
        return Some(ResolvedTriggerOccurrence {
            local: tz.local_datetime_from_utc(shifted_utc),
            utc: Some(shifted_utc),
        });
    }

    Some(ResolvedTriggerOccurrence {
        local: anchor_local,
        utc: None,
    })
}

/// Resolve against the solar event's source date without folding an offset
/// across midnight. Replay needs the signed day displacement so an event such
/// as "12 hours before sunrise" remains attached to that sunrise's date.
#[cfg(test)]
fn trigger_hour_for_source_date_unwrapped(
    trigger: rhythm_core::ModeTransitionTrigger,
    target_mode: rhythm_core::RhythmMode,
    ctx: SolarTriggerContext<'_>,
    date: chrono::NaiveDate,
) -> Option<f32> {
    let source_midnight = date.and_hms_opt(0, 0, 0)?;
    let occurrence = resolved_trigger_occurrence_for_source_date(trigger, target_mode, ctx, date)?;
    Some(
        occurrence
            .local
            .signed_duration_since(source_midnight)
            .num_milliseconds() as f32
            / 3_600_000.0,
    )
}

fn trigger_hour(
    trigger: rhythm_core::ModeTransitionTrigger,
    target_mode: rhythm_core::RhythmMode,
    ctx: SolarTriggerContext<'_>,
) -> Option<f32> {
    if let Some(tz_name) = ctx.timezone_name {
        let tz = rhythm_core::Timezone::new(tz_name);
        let (year, month, day) = tz.local_date_from_utc(chrono::Utc::now().naive_utc());
        let date = chrono::NaiveDate::from_ymd_opt(year, month, day)?;
        trigger_hour_for_local_date(trigger, target_mode, ctx, date)
    } else {
        let fallback_date = chrono::NaiveDate::from_ymd_opt(1970, 1, 1)?;
        trigger_hour_for_local_date(trigger, target_mode, ctx, fallback_date)
    }
}

fn local_datetime_from_utc(
    utc: chrono::NaiveDateTime,
    utc_offset: f32,
    timezone_name: Option<&str>,
) -> chrono::NaiveDateTime {
    if let Some(tz_name) = timezone_name {
        rhythm_core::Timezone::new(tz_name).local_datetime_from_utc(utc)
    } else {
        utc + chrono::Duration::seconds((utc_offset * 3600.0) as i64)
    }
}

fn utc_datetime_from_local(
    local: chrono::NaiveDateTime,
    utc_offset: f32,
    timezone_name: Option<&str>,
) -> Option<chrono::NaiveDateTime> {
    if let Some(tz_name) = timezone_name {
        rhythm_core::Timezone::new(tz_name).earliest_utc_datetime_from_local(local)
    } else {
        Some(local - chrono::Duration::seconds((utc_offset * 3600.0) as i64))
    }
}

fn resolved_replayed_mode_transition(
    start_mode: rhythm_core::RhythmMode,
    start_utc: chrono::NaiveDateTime,
    end_utc: chrono::NaiveDateTime,
    ctx: ReplayTransitionContext<'_>,
) -> Option<rhythm_core::ModeTransitionConfig> {
    if end_utc <= start_utc {
        return None;
    }

    let start_local = local_datetime_from_utc(start_utc, ctx.utc_offset, ctx.solar.timezone_name);
    let end_local = local_datetime_from_utc(end_utc, ctx.utc_offset, ctx.solar.timezone_name);
    // Solar offsets are bounded to +/- 12 hours, so include one source date
    // either side of the replay window before filtering by exact UTC time.
    let mut date = start_local.date().pred_opt().unwrap_or(start_local.date());
    let end_date = end_local.date().succ_opt().unwrap_or(end_local.date());
    let mut events = Vec::new();

    while date <= end_date {
        for config in ctx.configs.iter().filter(|config| {
            config.trigger_enabled && config.trigger != rhythm_core::ModeTransitionTrigger::Manual
        }) {
            let Some(occurrence) = resolved_trigger_occurrence_for_source_date(
                config.trigger,
                config.to_mode,
                ctx.solar,
                date,
            ) else {
                continue;
            };
            let Some(event_utc) = occurrence.utc.or_else(|| {
                utc_datetime_from_local(occurrence.local, ctx.utc_offset, ctx.solar.timezone_name)
            }) else {
                continue;
            };

            if event_utc > start_utc && event_utc <= end_utc {
                events.push((event_utc, config.clone()));
            }
        }

        let Some(next_date) = date.succ_opt() else {
            break;
        };
        date = next_date;
    }

    if events.is_empty() {
        return None;
    }

    events.sort_by_key(|(event_utc, _)| *event_utc);

    let mut mode = start_mode;
    let mut final_transition = None;
    for (_, transition) in events {
        if mode == transition.from_mode {
            mode = transition.to_mode;
            final_transition = Some(transition);
        }
    }

    let transition = final_transition?;
    if mode == start_mode {
        return None;
    }

    Some(transition)
}

fn replay_missed_mode_transitions(state: &SharedState) {
    let (
        start_mode,
        start_cause,
        start_change_utc_ms,
        solar_noon,
        utc_offset,
        latitude,
        longitude,
        timezone_name,
        configs,
    ) = {
        let Ok(s) = state.lock() else { return };
        (
            s.active_mode,
            s.last_active_mode_cause,
            s.last_active_mode_change_utc_ms,
            s.solar_noon_hour(),
            s.utc_offset_hours,
            s.latitude,
            s.longitude,
            s.timezone_name.clone(),
            s.mode_transition_configs(),
        )
    };

    let Some(start_change_utc_ms) = start_change_utc_ms else {
        return;
    };
    let Some(start_utc) =
        chrono::DateTime::<chrono::Utc>::from_timestamp_millis(start_change_utc_ms)
            .map(|dt| dt.naive_utc())
    else {
        return;
    };

    let now_utc = chrono::Utc::now().naive_utc();
    let Some(transition) = resolved_replayed_mode_transition(
        start_mode,
        start_utc,
        now_utc,
        ReplayTransitionContext {
            solar: SolarTriggerContext {
                solar_noon,
                latitude,
                longitude,
                timezone_name: timezone_name.as_deref(),
            },
            utc_offset,
            configs: &configs,
        },
    ) else {
        return;
    };

    info!(
        "Replaying missed mode transition {:?} -> {:?} on {:?} after restart/downtime (last_change_cause={:?})",
        start_mode, transition.to_mode, transition.trigger, start_cause
    );

    if let Err(e) = crate::commands::do_set_active_mode_with_trigger(
        state,
        transition.to_mode,
        transition.trigger,
    ) {
        warn!("Failed to replay missed mode transition: {}", e);
    }
}

/// Trigger global mode changes whose exact occurrence is in the UTC interval.
///
/// Wall-clock schedules keep their configured local time across offset changes;
/// comparing their UTC occurrences also distinguishes repeated fall-back hours
/// and excludes nonexistent spring-forward times.
pub fn check_mode_transitions_between(
    state: &SharedState,
    start_utc: chrono::NaiveDateTime,
    end_utc: chrono::NaiveDateTime,
) {
    let candidate = {
        let Ok(s) = state.lock() else { return };
        let configs = s.mode_transition_configs();
        resolved_replayed_mode_transition(
            s.active_mode,
            start_utc,
            end_utc,
            ReplayTransitionContext {
                solar: SolarTriggerContext {
                    solar_noon: s.solar_noon_hour(),
                    latitude: s.latitude,
                    longitude: s.longitude,
                    timezone_name: s.timezone_name.as_deref(),
                },
                utc_offset: s.utc_offset_hours,
                configs: &configs,
            },
        )
        .map(|transition| (s.active_mode, transition))
    };

    let Some((from_mode, transition)) = candidate else {
        return;
    };
    info!(
        "Mode transition {:?} -> {:?} on {:?} in UTC interval ({} -> {})",
        from_mode, transition.to_mode, transition.trigger, start_utc, end_utc
    );
    if let Err(e) = crate::commands::do_set_active_mode_with_trigger(
        state,
        transition.to_mode,
        transition.trigger,
    ) {
        warn!("Failed to apply mode transition: {}", e);
    }
}

/// Legacy local-hour entry point retained for callers without UTC observations.
/// The periodic loop uses [`check_mode_transitions_between`] to handle DST.
pub fn check_mode_transitions(state: &SharedState, last_hour: f32, current_hour: f32) {
    let candidate = {
        let Ok(s) = state.lock() else { return };

        let active_mode = s.active_mode;
        let solar_noon = s.solar_noon_hour();
        let latitude = s.latitude;
        let longitude = s.longitude;
        let timezone_name = s.timezone_name.clone();

        s.mode_transition_configs().into_iter().find_map(|config| {
            if config.from_mode != active_mode
                || !config.trigger_enabled
                || config.trigger == rhythm_core::ModeTransitionTrigger::Manual
            {
                return None;
            }

            let trigger_hour = trigger_hour(
                config.trigger,
                config.to_mode,
                SolarTriggerContext {
                    solar_noon,
                    latitude,
                    longitude,
                    timezone_name: timezone_name.as_deref(),
                },
            )?;

            if rhythm_core::crossed_solar_midnight(last_hour, current_hour, trigger_hour) {
                Some((config, trigger_hour))
            } else {
                None
            }
        })
    };

    let Some((transition, trigger_hour)) = candidate else {
        return;
    };

    info!(
        "Mode transition {:?} -> {:?} on {:?} at trigger_local {:.2} (last_local={:.2}, now_local={:.2})",
        state
            .lock()
            .ok()
            .map(|s| s.active_mode)
            .unwrap_or(transition.to_mode),
        transition.to_mode,
        transition.trigger,
        trigger_hour,
        last_hour,
        current_hour
    );

    if let Err(e) = crate::commands::do_set_active_mode_with_trigger(
        state,
        transition.to_mode,
        transition.trigger,
    ) {
        warn!("Failed to apply mode transition: {}", e);
    }
}

fn resolved_transition_local_times(
    schedule: &rhythm_core::LightScheduleConfig,
    solar: SolarTriggerContext<'_>,
    local_date: chrono::NaiveDate,
) -> BTreeMap<String, String> {
    schedule
        .transitions
        .iter()
        .filter_map(|transition| {
            let occurrence = resolved_trigger_occurrence_for_local_date(
                transition.trigger,
                transition.to_mode,
                solar,
                local_date,
            )?;
            if solar.timezone_name.is_some() && occurrence.utc.is_none() {
                return None;
            }
            let rounded = occurrence.local + chrono::Duration::seconds(30);
            Some((transition.id.clone(), rounded.format("%H:%M").to_string()))
        })
        .collect()
}

/// Appliance-authoritative local display times for a base schedule and every
/// currently addressable node using that schedule. These use the same
/// adjacent-date and exact-UTC resolver as dispatch.
pub(crate) fn resolved_light_schedule_local_times(
    state: &AppState,
    schedule: &rhythm_core::LightScheduleConfig,
) -> (
    BTreeMap<String, String>,
    BTreeMap<String, BTreeMap<String, String>>,
) {
    let solar = SolarTriggerContext {
        solar_noon: state.solar_noon_hour(),
        latitude: state.latitude,
        longitude: state.longitude,
        timezone_name: state.timezone_name.as_deref(),
    };
    let now_utc = chrono::Utc::now().naive_utc();
    let local_date = local_datetime_from_utc(
        now_utc,
        state.utc_offset_hours,
        state.timezone_name.as_deref(),
    )
    .date();
    let base = resolved_transition_local_times(schedule, solar, local_date);
    let mut by_node = BTreeMap::new();

    if let Some(runtime) = state.hub_runtime() {
        for node in runtime
            .engine_all_effective_node_snapshots()
            .into_iter()
            .filter(|node| {
                node.kind.is_room()
                    || (node.kind == rhythm_core::LightNodeKind::LightDevice
                        && node.parent_id.is_none())
            })
        {
            let Some(assignment) = node.profile_settings.light_schedule.as_ref() else {
                continue;
            };
            if assignment.schedule_id() != Some(schedule.id.as_str()) {
                continue;
            }
            let effective = match node
                .profile_settings
                .light_schedule_overrides
                .get(schedule.id.as_str())
                .map(|value| value.apply_to(schedule))
                .transpose()
            {
                Ok(value) => value.unwrap_or_else(|| schedule.clone()),
                Err(_) => continue,
            };
            by_node.insert(
                node.id,
                resolved_transition_local_times(&effective, solar, local_date),
            );
        }
    }

    (base, by_node)
}

/// Trigger every enabled named light schedule independently using the exact
/// UTC interval between periodic samples. Physical button triggers enter
/// through `AutomationAction::LightScheduleMode*`; this pass owns only clock
/// and solar triggers.
pub fn check_light_schedule_transitions_between(
    state: &SharedState,
    start_utc: chrono::NaiveDateTime,
    end_utc: chrono::NaiveDateTime,
) {
    let mut named_targets = 0usize;
    let mut disabled_targets = 0usize;
    let candidates = {
        let Ok(s) = state.lock() else { return };
        let solar = SolarTriggerContext {
            solar_noon: s.solar_noon_hour(),
            latitude: s.latitude,
            longitude: s.longitude,
            timezone_name: s.timezone_name.as_deref(),
        };
        let Some(runtime) = s.hub_runtime() else {
            return;
        };
        runtime
            .engine_all_effective_node_snapshots()
            .into_iter()
            .filter(|node| {
                node.kind.is_room()
                    || (node.kind == rhythm_core::LightNodeKind::LightDevice
                        && node.parent_id.is_none())
            })
            .filter_map(|node| {
                let assignment = node.profile_settings.light_schedule.as_ref()?;
                let schedule_id = assignment.schedule_id()?;
                let Some(schedule) = s.light_schedules.get(schedule_id) else {
                    warn!(
                        target: "cmd",
                        "Named light schedule '{}' assigned to '{}' is missing from the registry",
                        schedule_id,
                        node.id
                    );
                    return None;
                };
                named_targets += 1;
                if !schedule.enabled {
                    disabled_targets += 1;
                    return None;
                }
                let effective = match node
                    .profile_settings
                    .light_schedule_overrides
                    .get(schedule_id)
                    .map(|value| value.apply_to(schedule))
                    .transpose()
                {
                    Ok(value) => value.unwrap_or_else(|| schedule.clone()),
                    Err(error) => {
                        warn!(
                            target: "cmd",
                            "Effective named light schedule '{}' for '{}' is invalid: {}",
                            schedule_id,
                            node.id,
                            error
                        );
                        return None;
                    }
                };
                let Some(active_mode) = assignment.active_mode() else {
                    warn!(
                        target: "cmd",
                        "Named light schedule '{}' assignment for '{}' has no active mode",
                        schedule_id,
                        node.id
                    );
                    return None;
                };
                resolved_replayed_mode_transition(
                    active_mode,
                    start_utc,
                    end_utc,
                    ReplayTransitionContext {
                        solar,
                        utc_offset: s.utc_offset_hours,
                        configs: &effective.transitions,
                    },
                )
                .map(|transition| (node.id, schedule.id.clone(), transition.id))
            })
            .collect::<Vec<_>>()
    };
    debug!(
        target: "periodic",
        "named_schedule_scan window=({} -> {}) targets={} disabled={} candidates={}",
        start_utc,
        end_utc,
        named_targets,
        disabled_targets,
        candidates.len()
    );

    for (node_id, schedule_id, transition_id) in candidates {
        if let Err(error) = crate::commands::do_trigger_light_schedule_transition_for_node(
            state,
            &node_id,
            &schedule_id,
            &transition_id,
        ) {
            warn!(
                target: "cmd",
                "Named light schedule '{}' transition '{}' for '{}' failed: {}",
                schedule_id, transition_id, node_id, error
            );
        }
    }
}

/// Legacy local-hour harness retained for focused compatibility tests.
#[cfg(test)]
pub fn check_light_schedule_transitions(state: &SharedState, last_hour: f32, current_hour: f32) {
    let candidates = {
        let Ok(s) = state.lock() else { return };
        let solar = SolarTriggerContext {
            solar_noon: s.solar_noon_hour(),
            latitude: s.latitude,
            longitude: s.longitude,
            timezone_name: s.timezone_name.as_deref(),
        };
        let Some(runtime) = s.hub_runtime() else {
            return;
        };
        runtime
            .engine_all_effective_node_snapshots()
            .into_iter()
            .filter(|node| {
                node.kind.is_room()
                    || (node.kind == rhythm_core::LightNodeKind::LightDevice
                        && node.parent_id.is_none())
            })
            .filter_map(|node| {
                let assignment = node.profile_settings.light_schedule.as_ref()?;
                let schedule_id = assignment.schedule_id()?;
                let schedule = s.light_schedules.get(schedule_id)?;
                if !schedule.enabled {
                    return None;
                }
                let effective = match node
                    .profile_settings
                    .light_schedule_overrides
                    .get(schedule_id)
                    .map(|value| value.apply_to(schedule))
                    .transpose()
                {
                    Ok(value) => value.unwrap_or_else(|| schedule.clone()),
                    Err(error) => {
                        warn!(
                            target: "cmd",
                            "Effective named light schedule '{}' for '{}' is invalid: {}",
                            schedule_id,
                            node.id,
                            error
                        );
                        return None;
                    }
                };
                let active_mode = assignment.active_mode()?;
                effective
                    .transitions
                    .iter()
                    .find(|transition| {
                        if transition.from_mode != active_mode
                            || !transition.trigger_enabled
                            || transition.trigger.is_manual()
                        {
                            return false;
                        }
                        trigger_hour(transition.trigger, transition.to_mode, solar).is_some_and(
                            |hour| {
                                rhythm_core::crossed_solar_midnight(last_hour, current_hour, hour)
                            },
                        )
                    })
                    .map(|transition| (node.id.clone(), schedule.id.clone(), transition.id.clone()))
            })
            .collect::<Vec<_>>()
    };

    for (node_id, schedule_id, transition_id) in candidates {
        if let Err(error) = crate::commands::do_trigger_light_schedule_transition_for_node(
            state,
            &node_id,
            &schedule_id,
            &transition_id,
        ) {
            warn!(
                target: "cmd",
                "Named light schedule '{}' transition '{}' for '{}' failed: {}",
                schedule_id, transition_id, node_id,
                error
            );
        }
    }
}

fn most_recent_resolved_transition(
    current_utc: chrono::NaiveDateTime,
    ctx: ReplayTransitionContext<'_>,
) -> Option<rhythm_core::ModeTransitionConfig> {
    // A 48-hour UTC window covers the longest fall-DST local day plus the
    // +/-12-hour solar offset bound. Include one source date on either side so
    // an occurrence shifted across local midnight retains its solar date.
    let start_utc = current_utc - chrono::Duration::hours(48);
    let start_local = local_datetime_from_utc(start_utc, ctx.utc_offset, ctx.solar.timezone_name);
    let end_local = local_datetime_from_utc(current_utc, ctx.utc_offset, ctx.solar.timezone_name);
    let mut source_date = start_local.date().pred_opt().unwrap_or(start_local.date());
    let final_source_date = end_local.date().succ_opt().unwrap_or(end_local.date());
    let mut latest = None;

    while source_date <= final_source_date {
        for transition in ctx
            .configs
            .iter()
            .filter(|transition| transition.trigger_enabled && !transition.trigger.is_manual())
        {
            let Some(occurrence) = resolved_trigger_occurrence_for_source_date(
                transition.trigger,
                transition.to_mode,
                ctx.solar,
                source_date,
            ) else {
                continue;
            };
            let Some(event_utc) = occurrence.utc.or_else(|| {
                utc_datetime_from_local(occurrence.local, ctx.utc_offset, ctx.solar.timezone_name)
            }) else {
                continue;
            };
            if event_utc <= start_utc || event_utc > current_utc {
                continue;
            }
            if latest
                .as_ref()
                .is_none_or(|(latest_utc, _)| event_utc > *latest_utc)
            {
                latest = Some((event_utc, transition.clone()));
            }
        }

        let Some(next_date) = source_date.succ_opt() else {
            break;
        };
        source_date = next_date;
    }

    latest.map(|(_, transition)| transition)
}

/// Outcome of replaying one named schedule target's recurring boundaries.
enum TargetTransitionResolution {
    /// The most recent recurring boundary at or before `current_utc`.
    Resolved(rhythm_core::ModeTransitionConfig),
    /// The schedule is disabled, or the caller required a complete recurring
    /// Day/Sleep cycle and the schedule does not configure one. The stored
    /// default mode is authoritative in this case.
    NotApplicable,
    /// Recurring boundaries are configured but none produced an occurrence in
    /// the replay window — typically a solar trigger with an offset while
    /// latitude/longitude/timezone are unset.
    NoOccurrence,
}

fn most_recent_light_schedule_transition_for_target(
    state: &AppState,
    node_id: &str,
    schedule_id: &str,
    current_utc: chrono::NaiveDateTime,
    require_complete_cycle: bool,
) -> anyhow::Result<TargetTransitionResolution> {
    let runtime = state
        .hub_runtime()
        .ok_or_else(|| anyhow::anyhow!("No runtime available"))?;
    let node = runtime
        .engine_effective_node_snapshot(node_id)
        .ok_or_else(|| anyhow::anyhow!("Schedule target was not found"))?;
    let schedule = state
        .light_schedules
        .get(schedule_id)
        .ok_or_else(|| anyhow::anyhow!("Unknown light schedule '{}'", schedule_id))?;
    if !schedule.enabled {
        return Ok(TargetTransitionResolution::NotApplicable);
    }
    let effective = node
        .profile_settings
        .light_schedule_overrides
        .get(schedule_id)
        .map(|value| value.apply_to(schedule))
        .transpose()
        .map_err(anyhow::Error::msg)?
        .unwrap_or_else(|| schedule.clone());
    if require_complete_cycle {
        let has_day_boundary = effective.transitions.iter().any(|transition| {
            transition.trigger_enabled
                && !transition.trigger.is_manual()
                && transition.to_mode == rhythm_core::RhythmMode::Day
        });
        let has_sleep_boundary = effective.transitions.iter().any(|transition| {
            transition.trigger_enabled
                && !transition.trigger.is_manual()
                && transition.to_mode == rhythm_core::RhythmMode::Sleep
        });
        if !has_day_boundary || !has_sleep_boundary {
            return Ok(TargetTransitionResolution::NotApplicable);
        }
    }
    let solar = SolarTriggerContext {
        solar_noon: state.solar_noon_hour(),
        latitude: state.latitude,
        longitude: state.longitude,
        timezone_name: state.timezone_name.as_deref(),
    };
    Ok(most_recent_resolved_transition(
        current_utc,
        ReplayTransitionContext {
            solar,
            utc_offset: state.utc_offset_hours,
            configs: &effective.transitions,
        },
    )
    .map_or(
        TargetTransitionResolution::NoOccurrence,
        TargetTransitionResolution::Resolved,
    ))
}

fn resolved_light_schedule_transition_for_node(
    state: &SharedState,
    node_id: &str,
    schedule_id: &str,
    current_utc: chrono::NaiveDateTime,
) -> anyhow::Result<Option<(rhythm_core::RhythmMode, rhythm_core::ModeTransitionConfig)>> {
    let s = state.lock().map_err(|_| anyhow::anyhow!("lock"))?;
    let runtime = s
        .hub_runtime()
        .ok_or_else(|| anyhow::anyhow!("No runtime available"))?;
    let node = runtime
        .engine_effective_node_snapshot(node_id)
        .ok_or_else(|| anyhow::anyhow!("Schedule target was not found"))?;
    let Some(assignment) = node.profile_settings.light_schedule.as_ref() else {
        return Ok(None);
    };
    if assignment.schedule_id() != Some(schedule_id) {
        return Ok(None);
    }
    let active_mode = assignment
        .active_mode()
        .ok_or_else(|| anyhow::anyhow!("Schedule target has no active mode"))?;
    Ok(
        match most_recent_light_schedule_transition_for_target(
            &s,
            node_id,
            schedule_id,
            current_utc,
            false,
        )? {
            TargetTransitionResolution::Resolved(transition) => Some((active_mode, transition)),
            TargetTransitionResolution::NotApplicable
            | TargetTransitionResolution::NoOccurrence => None,
        },
    )
}

/// How the recurring mode for a newly assigned named-schedule target resolved.
pub(crate) enum NamedScheduleModeResolution {
    /// The mode implied by the most recent recurring boundary.
    Replayed(rhythm_core::RhythmMode),
    /// The schedule is disabled or has no complete recurring Day/Sleep cycle;
    /// the registry's default mode is the intended assignment mode.
    NoCompleteCycle,
    /// A complete recurring cycle is configured but no trigger occurrence
    /// resolved in the replay window (e.g. an offset solar trigger while
    /// latitude/longitude/timezone are unset). Falling back to the registry
    /// default here reproduces the stale-mode bug the replay exists to avoid.
    Unresolvable,
}

/// Resolve the recurring mode that a newly assigned target should enter now.
/// This deliberately ignores the target's current assignment so configuration
/// writers do not mistake the registry's default mode for clock authority. A
/// one-way or manual-only schedule retains that explicit default because it has
/// no complete recurring interval to infer.
pub(crate) fn resolved_light_schedule_mode_for_target(
    state: &SharedState,
    node_id: &str,
    schedule_id: &str,
    current_utc: chrono::NaiveDateTime,
) -> anyhow::Result<NamedScheduleModeResolution> {
    let s = state.lock().map_err(|_| anyhow::anyhow!("lock"))?;
    resolved_light_schedule_mode_for_target_locked(&s, node_id, schedule_id, current_utc)
}

pub(crate) fn resolved_light_schedule_mode_for_target_locked(
    state: &AppState,
    node_id: &str,
    schedule_id: &str,
    current_utc: chrono::NaiveDateTime,
) -> anyhow::Result<NamedScheduleModeResolution> {
    Ok(
        match most_recent_light_schedule_transition_for_target(
            state,
            node_id,
            schedule_id,
            current_utc,
            true,
        )? {
            TargetTransitionResolution::Resolved(transition) => {
                NamedScheduleModeResolution::Replayed(transition.to_mode)
            }
            TargetTransitionResolution::NotApplicable => {
                NamedScheduleModeResolution::NoCompleteCycle
            }
            TargetTransitionResolution::NoOccurrence => NamedScheduleModeResolution::Unresolvable,
        },
    )
}

/// Resolve the recurring clock/solar mode that is effective for one named
/// schedule target at `current_utc`.
///
/// Configuration writers use this before and after a trigger edit so they can
/// distinguish a harmless metadata change from moving a boundary across the
/// current time. Returning `None` for a dormant assignment or a schedule with
/// no recurring boundary preserves manual schedule state.
pub(crate) fn resolved_light_schedule_mode_for_node(
    state: &SharedState,
    node_id: &str,
    schedule_id: &str,
    current_utc: chrono::NaiveDateTime,
) -> anyhow::Result<Option<rhythm_core::RhythmMode>> {
    Ok(
        resolved_light_schedule_transition_for_node(state, node_id, schedule_id, current_utc)?
            .map(|(_, transition)| transition.to_mode),
    )
}

/// Reconcile one named schedule target to its most recent recurring boundary.
/// The schedule write lock must not be held by the caller because applying the
/// selected transition acquires it again.
pub(crate) fn reconcile_light_schedule_transition_for_node(
    state: &SharedState,
    node_id: &str,
    schedule_id: &str,
    current_utc: chrono::NaiveDateTime,
) -> anyhow::Result<bool> {
    let Some((active_mode, transition)) =
        resolved_light_schedule_transition_for_node(state, node_id, schedule_id, current_utc)?
    else {
        return Ok(false);
    };
    if transition.to_mode == active_mode {
        return Ok(false);
    }
    crate::commands::do_trigger_light_schedule_transition_for_node(
        state,
        node_id,
        schedule_id,
        &transition.id,
    )?;
    Ok(true)
}

/// Reconcile each named schedule to the most recent recurring non-manual
/// boundary. This covers cold starts and large wall-clock corrections where a
/// crossing cannot be inferred safely from the previous periodic sample.
pub fn reconcile_light_schedule_transitions(
    state: &SharedState,
    current_utc: chrono::NaiveDateTime,
) {
    let candidates = {
        let Ok(s) = state.lock() else { return };
        let solar = SolarTriggerContext {
            solar_noon: s.solar_noon_hour(),
            latitude: s.latitude,
            longitude: s.longitude,
            timezone_name: s.timezone_name.as_deref(),
        };
        let Some(runtime) = s.hub_runtime() else {
            return;
        };
        runtime
            .engine_all_effective_node_snapshots()
            .into_iter()
            .filter(|node| {
                node.kind.is_room()
                    || (node.kind == rhythm_core::LightNodeKind::LightDevice
                        && node.parent_id.is_none())
            })
            .filter_map(|node| {
                let assignment = node.profile_settings.light_schedule.as_ref()?;
                let schedule_id = assignment.schedule_id()?;
                let schedule = s.light_schedules.get(schedule_id)?;
                if !schedule.enabled {
                    return None;
                }
                let effective = match node
                    .profile_settings
                    .light_schedule_overrides
                    .get(schedule_id)
                    .map(|value| value.apply_to(schedule))
                    .transpose()
                {
                    Ok(value) => value.unwrap_or_else(|| schedule.clone()),
                    Err(error) => {
                        warn!(
                            target: "cmd",
                            "Effective named light schedule '{}' for '{}' is invalid during reconciliation: {}",
                            schedule_id,
                            node.id,
                            error
                        );
                        return None;
                    }
                };
                let active_mode = assignment.active_mode()?;
                let resolved = most_recent_resolved_transition(
                    current_utc,
                    ReplayTransitionContext {
                        solar,
                        utc_offset: s.utc_offset_hours,
                        configs: &effective.transitions,
                    },
                );
                let Some(transition) = resolved else {
                    // A recurring boundary always lands inside the 48-hour
                    // replay window, so an empty result means the triggers
                    // themselves cannot resolve to occurrences.
                    if effective.transitions.iter().any(|transition| {
                        transition.trigger_enabled && !transition.trigger.is_manual()
                    }) {
                        warn!(
                            target: "cmd",
                            "Named light schedule '{}' for '{}' resolved no recurring boundary in the replay window; check location/timezone for solar triggers",
                            schedule_id,
                            node.id
                        );
                    }
                    return None;
                };
                if transition.to_mode == active_mode {
                    return None;
                }
                Some((node.id.clone(), schedule.id.clone(), transition.id))
            })
            .collect::<Vec<_>>()
    };

    for (node_id, schedule_id, transition_id) in candidates {
        if let Err(error) = crate::commands::do_trigger_light_schedule_transition_for_node(
            state,
            &node_id,
            &schedule_id,
            &transition_id,
        ) {
            warn!(
                target: "cmd",
                "Named light schedule '{}' restart transition '{}' for '{}' failed: {}",
                schedule_id, transition_id, node_id,
                error
            );
        }
    }
}

/// Get the configured update interval in seconds.
pub fn update_interval_secs(state: &SharedState) -> u64 {
    state
        .lock()
        .ok()
        .map(|s| s.runtime_config.update_interval_secs)
        .unwrap_or(60)
}

/// Check if the UTC offset has changed due to a DST transition.
///
/// If `timezone_name` is set, recomputes the current UTC offset via chrono-tz.
/// When the offset differs (DST spring-forward or fall-back), updates AppState,
/// recomputes solar noon, pushes the new SolarTime to the engine, persists the
/// location, and emits an SSE event.
///
/// Returns the (possibly updated) `(utc_offset, solar_noon, day_of_year)`.
pub fn refresh_dst_offset(
    state: &SharedState,
    current_offset: f32,
    current_solar_noon: f32,
    lat: f32,
    lon: f32,
    doy: u32,
    timezone_name: Option<&str>,
) -> (f32, f32, u32) {
    refresh_dst_offset_at_utc(
        state,
        current_offset,
        current_solar_noon,
        lat,
        lon,
        doy,
        timezone_name,
        chrono::Utc::now().naive_utc(),
    )
}

#[allow(clippy::too_many_arguments)]
fn refresh_dst_offset_at_utc(
    state: &SharedState,
    current_offset: f32,
    current_solar_noon: f32,
    lat: f32,
    lon: f32,
    doy: u32,
    timezone_name: Option<&str>,
    now_utc: chrono::NaiveDateTime,
) -> (f32, f32, u32) {
    let Some(tz_name) = timezone_name else {
        return (current_offset, current_solar_noon, doy);
    };

    let tz = rhythm_core::Timezone::new(tz_name);
    let (year, month, day, _) = tz.local_date_hour_from_utc(now_utc);
    let fresh_offset = tz.utc_offset_at_utc(now_utc);

    if (fresh_offset - current_offset).abs() < 0.01 {
        return (current_offset, current_solar_noon, doy);
    }

    // DST transition detected
    info!(
        "DST transition detected: utc_offset {:.1} → {:.1} ({})",
        current_offset, fresh_offset, tz_name
    );

    let fresh_solar_noon = rhythm_core::calculate_solar_noon(lon, year, month, day, &tz);
    let fresh_sun_times = rhythm_core::calculate_sun_times(lat, lon, year, month, day, &tz);
    let fresh_doy = rhythm_core::timezone::day_of_year(year, month, day);

    // Update state, engine, and persist
    {
        let Ok(mut s) = state.lock() else {
            return (fresh_offset, fresh_solar_noon, fresh_doy);
        };

        s.utc_offset_hours = fresh_offset;
        s.runtime_config.solar_noon_hour = fresh_solar_noon;

        if let Some(runtime) = s.hub_runtime() {
            let solar_time = rhythm_core::SolarTime::new(fresh_solar_noon, lat, fresh_doy);
            if let Err(e) = runtime.set_solar(solar_time) {
                warn!("Failed to update solar time after DST change: {}", e);
            }
            if let Err(e) = runtime.set_sun_times(fresh_sun_times) {
                warn!("Failed to update sun times after DST change: {}", e);
            }
        }

        if let Some(ref storage) = s.storage {
            let loc = StoredLocation {
                latitude: Some(lat),
                longitude: Some(lon),
                utc_offset_hours: fresh_offset,
                timezone_name: Some(tz_name.to_string()),
            };
            if let Err(e) = storage.save_location(&loc) {
                warn!("Failed to persist location after DST change: {}", e);
            }
        }

        s.emit_event(crate::server_event::ServerEvent::ConfigChanged);
    }

    (fresh_offset, fresh_solar_noon, fresh_doy)
}

/// Refresh the runtime's date-specific solar context.
///
/// Solar noon, sunrise, and sunset drift every day. The periodic loop keeps the
/// engine's stored context current so actual room ticks use the same solar data
/// as API/rendering paths.
pub fn refresh_runtime_solar_context(
    state: &SharedState,
    current_solar_noon: f32,
    lat: f32,
    lon: f32,
    utc_offset: f32,
    timezone_name: Option<&str>,
) -> (f32, u32, Option<rhythm_core::SunTimes>) {
    let Some(tz_name) = timezone_name else {
        let day_of_year = SystemTimeProvider::new(utc_offset).day_of_year();
        let runtime = state.lock().ok().and_then(|s| s.hub_runtime());
        if let Some(runtime) = runtime {
            let solar_time = rhythm_core::SolarTime::new(current_solar_noon, lat, day_of_year);
            if let Err(e) = runtime.set_solar(solar_time) {
                warn!("Failed to refresh fallback solar time: {}", e);
            }
            if let Err(e) = runtime.clear_sun_times() {
                warn!("Failed to clear fallback sun times: {}", e);
            }
        }
        return (current_solar_noon, day_of_year, None);
    };

    let tz = rhythm_core::Timezone::new(tz_name);
    let local_now = tz.local_datetime_from_utc(chrono::Utc::now().naive_utc());
    let year = chrono::Datelike::year(&local_now.date());
    let month = chrono::Datelike::month(&local_now.date());
    let day = chrono::Datelike::day(&local_now.date());
    let day_of_year = rhythm_core::timezone::day_of_year(year, month, day);
    let solar_noon = rhythm_core::calculate_solar_noon(lon, year, month, day, &tz);
    let sun_times = rhythm_core::calculate_sun_times(lat, lon, year, month, day, &tz);

    let runtime = {
        let Ok(mut s) = state.lock() else {
            return (solar_noon, day_of_year, Some(sun_times));
        };
        if (s.runtime_config.solar_noon_hour - solar_noon).abs() > 0.001 {
            s.runtime_config.solar_noon_hour = solar_noon;
        }
        s.hub_runtime()
    };

    if let Some(runtime) = runtime {
        let solar_time = rhythm_core::SolarTime::new(solar_noon, lat, day_of_year);
        if let Err(e) = runtime.set_solar(solar_time) {
            warn!("Failed to refresh solar time: {}", e);
        }
        if let Err(e) = runtime.set_sun_times(sun_times) {
            warn!("Failed to refresh sun times: {}", e);
        }
    }

    (solar_noon, day_of_year, Some(sun_times))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::state::{ObservedPowerSource, ObservedPowerState};
    use chrono::{NaiveDate, Timelike};
    use rhythm_core::CompositeController;
    use rhythm_core::{
        default_rhythm_profile, CurveContext, LightProfileRegistry, RoomProfileSettings,
    };
    use std::sync::Mutex;

    fn make_state() -> SharedState {
        Arc::new(Mutex::new(crate::state::AppState::default()))
    }

    fn runtime_with_rooms(room_ids: &[&str]) -> Arc<dyn RuntimeHandle> {
        use rhythm_core::controller::NoOpController;
        use rhythm_core::runtime::orchestrator::RhythmRuntime;
        use rhythm_core::runtime::registry::SimpleDeviceRegistry;
        use rhythm_core::runtime::scheduler::NoOpScheduler;
        use rhythm_core::runtime::time::MockTimeProvider;
        use rhythm_core::RuntimeConfig;

        let runtime = Arc::new(RhythmRuntime::new(
            Arc::new(NoOpController::new()),
            MockTimeProvider::new(14.0, 172, 2026),
            NoOpScheduler::new(),
            SimpleDeviceRegistry::new(),
            RuntimeConfig::default(),
        ));
        for room_id in room_ids {
            runtime.add_room(room_id, room_id);
            let snap = runtime
                .engine_effective_node_snapshot(room_id)
                .expect("test room should have a snapshot");
            let mut restored = RestoredNodeState::from(&snap);
            restored.rhythm_enabled = true;
            runtime.restore_node_state(room_id, restored);
        }
        runtime
    }

    fn runtime_with_nested_rooms() -> Arc<dyn RuntimeHandle> {
        use rhythm_core::controller::NoOpController;
        use rhythm_core::runtime::orchestrator::RhythmRuntime;
        use rhythm_core::runtime::registry::SimpleDeviceRegistry;
        use rhythm_core::runtime::scheduler::NoOpScheduler;
        use rhythm_core::runtime::time::MockTimeProvider;
        use rhythm_core::RuntimeConfig;

        let runtime = Arc::new(RhythmRuntime::new(
            Arc::new(NoOpController::new()),
            MockTimeProvider::new(14.0, 172, 2026),
            NoOpScheduler::new(),
            SimpleDeviceRegistry::new(),
            RuntimeConfig::default(),
        ));
        runtime.add_node("parent", "Parent", rhythm_core::LightNodeKind::Room, None);
        runtime.add_node(
            "child",
            "Child",
            rhythm_core::LightNodeKind::Room,
            Some("parent".to_string()),
        );
        for node_id in ["parent", "child"] {
            let snap = runtime.engine_node_snapshot(node_id).unwrap();
            let mut restored = RestoredNodeState::from(&snap);
            restored.rhythm_enabled = true;
            runtime.restore_node_state(node_id, restored);
        }
        runtime
    }

    fn install_runtime(state: &SharedState, runtime: Arc<dyn RuntimeHandle>) {
        let hub_type = crate::hub::HubType::parse("test").unwrap();
        let hub_key = crate::canonical::identity::HubKey::new(hub_type.clone(), "test.local");
        state.lock().unwrap().hubs.insert(
            hub_key.clone(),
            crate::hub::ActiveHub {
                hub_type,
                hub_key,
                runtime: Some(runtime),
                hub_data: Box::new(()),
                registry: None,
                discovery: None,
                shutdown: Default::default(),
            },
        );
    }

    fn attach_test_light(
        state: &mut crate::state::AppState,
        room_id: &str,
        hub_key: &crate::canonical::identity::HubKey,
        native_id: &str,
    ) -> String {
        let identity = crate::canonical::identity::DiscoveredIdentity {
            native_id: native_id.to_string(),
            room_id: None,
            room_name: None,
            name: "Test light".to_string(),
            device_type: rhythm_core::runtime::hub_registry::DeviceType::Light,
            hardware_ids: vec![],
            manufacturer: None,
            model: None,
        };
        let light_id = match state.canonical_registry.resolve(&identity, hub_key, 1) {
            crate::canonical::registry::ResolveResult::Created { canonical_id }
            | crate::canonical::registry::ResolveResult::AlreadyKnown { canonical_id }
            | crate::canonical::registry::ResolveResult::ReApproved { canonical_id } => {
                canonical_id
            }
            crate::canonical::registry::ResolveResult::Queued { .. } => {
                panic!("unexpected triage for test light")
            }
        };
        assert!(state
            .topology
            .attach_device_user_override(room_id, &light_id));
        light_id
    }

    fn assert_periodic_item_for_room(rx: &std::sync::mpsc::Receiver<WorkItem>, room_id: &str) {
        match rx.try_recv().expect("periodic work item should be queued") {
            WorkItem::PeriodicNodeTick {
                node_id,
                settings_node_id,
                emit_parent_node_id,
                ..
            } => {
                assert_eq!(node_id, room_id);
                assert_eq!(settings_node_id, room_id);
                assert_eq!(emit_parent_node_id, None);
            }
            _ => panic!("unexpected work item"),
        }
    }

    #[test]
    fn run_periodic_cycle_queues_periodic_work_and_updates_tick_state() {
        let state = make_state();
        install_runtime(&state, runtime_with_rooms(&["room-a"]));
        let (tx, rx) = std::sync::mpsc::sync_channel::<WorkItem>(4);
        {
            let mut s = state.lock().unwrap();
            s.runtime_config.update_interval_secs = 1;
            s.periodic_work_tx = Some(tx);
        }
        let tick_count = std::sync::Arc::new(std::sync::atomic::AtomicUsize::new(0));
        let tick_count_for_cb = tick_count.clone();
        let on_tick = move || {
            tick_count_for_cb.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        };

        let sleep_for = run_periodic_cycle(state.clone(), Some(&on_tick));

        assert!(!sleep_for.is_zero());
        assert_periodic_item_for_room(&rx, "room-a");
        let s = state.lock().unwrap();
        assert!(s.last_tick_epoch_ms > 0);
        assert!(s.default_motion_timeout_secs > 0);
        assert_eq!(tick_count.load(std::sync::atomic::Ordering::SeqCst), 1);
    }

    #[test]
    fn expired_trial_retires_without_reactivating_a_paused_room() {
        let state = make_state();
        let runtime = runtime_with_rooms(&["room-a"]);
        install_runtime(&state, runtime.clone());
        let request = serde_json::from_value(serde_json::json!({
            "target_id":"room-a", "scene":{"id":"trial","name":"Trial","light":{"default_output":{"brightness":60,"color":{"kind":"kelvin","kelvin":3000}}}}
        })).unwrap();
        let result: crate::scenes::SceneApplyResponse = serde_json::from_str(
            &crate::commands::do_scene_draft_preview(&state, request).unwrap(),
        )
        .unwrap();
        let id = result.preview_id.unwrap();
        let mut paused = RestoredNodeState::from(&runtime.engine_node_snapshot("room-a").unwrap());
        paused.rhythm_enabled = false;
        runtime.restore_node_state("room-a", paused);
        state
            .lock()
            .unwrap()
            .light_scene_previews
            .get_mut(&id)
            .unwrap()
            .expires_at_epoch_ms = 0;
        assert!(crate::commands::do_scene_preview_commit(&state, &id).is_err());
        run_periodic_cycle::<fn()>(state.clone(), None);
        assert!(state.lock().unwrap().light_scene_previews.is_empty());
        assert!(
            !runtime
                .engine_node_snapshot("room-a")
                .unwrap()
                .rhythm_enabled
        );
    }

    #[test]
    fn scheduler_retires_a_failed_restore_without_sending_it_again() {
        let state = make_state();
        let runtime = runtime_with_rooms(&["room-a"]);
        install_runtime(&state, runtime);
        let request = serde_json::from_value(serde_json::json!({
            "target_id":"room-a", "scene":{"id":"trial","name":"Trial","light":{"default_output":{"brightness":60,"color":{"kind":"kelvin","kelvin":3000}}}}
        })).unwrap();
        let result: crate::scenes::SceneApplyResponse = serde_json::from_str(
            &crate::commands::do_scene_draft_preview(&state, request).unwrap(),
        )
        .unwrap();
        let id = result.preview_id.unwrap();
        {
            let mut app = state.lock().unwrap();
            let preview = app.light_scene_previews.get_mut(&id).unwrap();
            preview.restore_failed_at_epoch_ms = Some(crate::state::current_epoch_ms());
            preview.expires_at_epoch_ms = 0;
        }
        assert!(crate::commands::expire_scene_preview(&state, &id).is_err());
        run_periodic_cycle::<fn()>(state.clone(), None);
        state
            .lock()
            .unwrap()
            .light_scene_previews
            .get_mut(&id)
            .unwrap()
            .restore_failed_at_epoch_ms = Some(0);
        run_periodic_cycle::<fn()>(state.clone(), None);
        assert!(state.lock().unwrap().light_scene_previews.is_empty());
    }

    #[test]
    fn run_periodic_cycle_uses_fallback_work_queue_when_periodic_queue_is_absent() {
        let state = make_state();
        install_runtime(&state, runtime_with_rooms(&["room-b"]));
        let (tx, rx) = std::sync::mpsc::sync_channel::<WorkItem>(4);
        {
            let mut s = state.lock().unwrap();
            s.runtime_config.update_interval_secs = 1;
            s.work_tx = Some(tx);
        }

        let sleep_for = run_periodic_cycle::<fn()>(state.clone(), None);

        assert!(!sleep_for.is_zero());
        assert_periodic_item_for_room(&rx, "room-b");
    }

    #[test]
    fn run_periodic_cycle_skips_transition_active_room_then_resumes_after_expiry() {
        let state = make_state();
        install_runtime(&state, runtime_with_rooms(&["room-transition"]));
        let (tx, rx) = std::sync::mpsc::sync_channel::<WorkItem>(4);
        {
            let mut s = state.lock().unwrap();
            s.runtime_config.update_interval_secs = 1;
            s.periodic_work_tx = Some(tx);
            let now = Instant::now();
            s.room_mode_transitions.insert(
                "room-transition".into(),
                crate::state::RoomModeTransition {
                    ends_at: now + Duration::from_secs(1),
                    periodic_resume_at: now + Duration::from_secs(30),
                },
            );
        }

        run_periodic_cycle::<fn()>(state.clone(), None);
        assert!(
            rx.try_recv().is_err(),
            "transition-active room should not receive a periodic tick"
        );
        assert!(state
            .lock()
            .unwrap()
            .room_mode_transitions
            .contains_key("room-transition"));

        {
            let mut s = state.lock().unwrap();
            let now = Instant::now();
            s.room_mode_transitions.insert(
                "room-transition".into(),
                crate::state::RoomModeTransition {
                    ends_at: now - Duration::from_secs(2),
                    periodic_resume_at: now - Duration::from_secs(1),
                },
            );
        }

        run_periodic_cycle::<fn()>(state.clone(), None);

        assert_periodic_item_for_room(&rx, "room-transition");
        assert!(
            state.lock().unwrap().room_mode_transitions.is_empty(),
            "expired transition should be removed before periodic dispatch resumes"
        );
    }

    #[test]
    fn run_periodic_cycle_ticks_inline_and_emits_node_state_without_queues() {
        let state = make_state();
        install_runtime(&state, runtime_with_rooms(&["room-c"]));
        let (event_tx, mut event_rx) = tokio::sync::broadcast::channel(4);
        {
            let mut s = state.lock().unwrap();
            s.runtime_config.update_interval_secs = 1;
            s.event_tx = Some(event_tx);
        }

        let sleep_for = run_periodic_cycle::<fn()>(state.clone(), None);

        assert!(!sleep_for.is_zero());
        match event_rx
            .try_recv()
            .expect("inline tick should emit node state")
        {
            crate::server_event::ServerEvent::NodeState { nodes } => {
                assert_eq!(nodes.len(), 1);
                assert_eq!(nodes[0].id, "room-c");
                assert!(nodes[0].tick);
            }
            other => panic!("unexpected event: {other:?}"),
        }
    }

    #[test]
    fn enqueue_periodic_tick_removes_pending_marker_when_queue_is_full() {
        let state = make_state();
        let (tx, rx) = std::sync::mpsc::sync_channel::<WorkItem>(0);
        let dispatch_generation = state.lock().unwrap().light_dispatch_generation;

        assert!(!enqueue_periodic_tick(
            &state,
            &tx,
            PeriodicTickEnqueue {
                command_id: "periodic-test-full",
                node_id: "node-full",
                settings_node_id: "room-full",
                dispatch_generation,
                current_hour: 10.0,
                emit_parent_node_id: None,
                dispatch_spacing: Duration::ZERO,
            },
        ));

        assert!(rx.try_recv().is_err());
        assert!(state.lock().unwrap().pending_periodic_ticks.is_empty());
    }

    #[test]
    fn post_tick_node_refreshes_lights_on_cache_before_emitting_event() {
        use rhythm_core::controller::NoOpController;
        use rhythm_core::runtime::orchestrator::RhythmRuntime;
        use rhythm_core::runtime::registry::SimpleDeviceRegistry;
        use rhythm_core::runtime::scheduler::NoOpScheduler;
        use rhythm_core::runtime::time::MockTimeProvider;
        use rhythm_core::RuntimeConfig;

        let state = make_state();
        let (tx, mut rx) = tokio::sync::broadcast::channel(4);
        {
            let mut s = state.lock().unwrap();
            s.event_tx = Some(tx);
            s.room_observed_power.insert(
                "room1".into(),
                ObservedPowerState::new(true, ObservedPowerSource::Command),
            );
        }

        let runtime: Arc<dyn RuntimeHandle> = Arc::new(RhythmRuntime::new(
            Arc::new(NoOpController::new()),
            MockTimeProvider::new(14.0, 172, 2026),
            NoOpScheduler::new(),
            SimpleDeviceRegistry::new(),
            RuntimeConfig::default(),
        ));
        runtime.add_room("room1", "Room 1");

        post_tick_node(&state, &runtime, "room1");

        let cached = state
            .lock()
            .unwrap()
            .room_observed_power
            .get("room1")
            .map(|observed| observed.lights_on);
        assert_eq!(cached, Some(false));

        match rx.try_recv().expect("post-tick should emit a node event") {
            crate::server_event::ServerEvent::NodeState { nodes } => {
                assert_eq!(nodes.len(), 1);
                assert_eq!(nodes[0].id, "room1");
                assert!(!nodes[0].lights_on);
                assert!(nodes[0].tick);
            }
            _ => panic!("unexpected event type"),
        }
    }

    #[test]
    fn expired_transition_emits_node_state_for_rhythm_disabled_room() {
        use rhythm_core::controller::NoOpController;
        use rhythm_core::runtime::orchestrator::RhythmRuntime;
        use rhythm_core::runtime::registry::SimpleDeviceRegistry;
        use rhythm_core::runtime::scheduler::NoOpScheduler;
        use rhythm_core::runtime::time::MockTimeProvider;
        use rhythm_core::RuntimeConfig;

        let state = make_state();
        let (tx, mut rx) = tokio::sync::broadcast::channel(4);
        {
            let mut s = state.lock().unwrap();
            s.event_tx = Some(tx);
        }

        let runtime: Arc<dyn RuntimeHandle> = Arc::new(RhythmRuntime::new(
            Arc::new(NoOpController::new()),
            MockTimeProvider::new(14.0, 172, 2026),
            NoOpScheduler::new(),
            SimpleDeviceRegistry::new(),
            RuntimeConfig::default(),
        ));
        runtime.add_room("room1", "Room 1");
        let snap = runtime
            .engine_effective_node_snapshot("room1")
            .expect("room should exist");
        let mut restored = RestoredNodeState::from(&snap);
        restored.rhythm_enabled = false;
        runtime.restore_node_state("room1", restored);

        let now = Instant::now();
        {
            let mut s = state.lock().unwrap();
            s.room_mode_transitions.insert(
                "room1".into(),
                crate::state::RoomModeTransition {
                    ends_at: now - Duration::from_secs(1),
                    periodic_resume_at: now - Duration::from_secs(1),
                },
            );
            let expired = expire_room_mode_transitions(&mut s, now);
            assert_eq!(expired, vec!["room1".to_string()]);
        }
        emit_expired_transition_node_states(&state, Some(&runtime), &["room1".to_string()]);

        assert!(state.lock().unwrap().room_mode_transitions.is_empty());
        match rx
            .try_recv()
            .expect("expired transition should emit a node event")
        {
            crate::server_event::ServerEvent::NodeState { nodes } => {
                assert_eq!(nodes.len(), 1);
                assert_eq!(nodes[0].id, "room1");
                assert!(!nodes[0].rhythm_enabled);
                assert!(!nodes[0].transitioning);
                assert!(!nodes[0].tick);
            }
            _ => panic!("unexpected event type"),
        }
    }

    // ========================================================================
    // dispatch_spacing edge cases
    // ========================================================================

    #[test]
    fn dispatch_spacing_handles_more_rooms_than_seconds() {
        // 60 rooms in a 1-second cycle: spacing collapses to ~16ms each.
        let cycle = Duration::from_secs(1);
        let spacing = dispatch_spacing(cycle, 60);
        assert!(spacing.as_millis() <= 17 && spacing.as_millis() >= 16);
    }

    // ========================================================================
    // Tick latency classifier
    // ========================================================================

    #[test]
    fn classify_tick_latency_below_threshold_is_on_time() {
        assert_eq!(
            classify_tick_latency(Duration::from_millis(100)),
            TickLatencyOutcome::OnTime
        );
        assert_eq!(
            classify_tick_latency(Duration::from_secs(1)),
            TickLatencyOutcome::OnTime
        );
        // Just under the threshold.
        assert_eq!(
            classify_tick_latency(SLOW_TICK_WARNING_THRESHOLD - Duration::from_millis(1)),
            TickLatencyOutcome::OnTime
        );
    }

    #[test]
    fn classify_tick_latency_at_or_above_threshold_is_slow() {
        assert_eq!(
            classify_tick_latency(SLOW_TICK_WARNING_THRESHOLD),
            TickLatencyOutcome::Slow
        );
        assert_eq!(
            classify_tick_latency(SLOW_TICK_WARNING_THRESHOLD + Duration::from_millis(1)),
            TickLatencyOutcome::Slow
        );
        assert_eq!(
            classify_tick_latency(Duration::from_secs(60)),
            TickLatencyOutcome::Slow
        );
    }

    #[test]
    fn slow_tick_threshold_is_finite_and_reasonable() {
        // Anchor: the warning threshold must stay well below the default
        // periodic cycle so we get warnings before queue saturation kicks
        // in. 5 seconds matches the engineering intent at the time of
        // writing; if it changes, this test should be updated alongside.
        assert!(SLOW_TICK_WARNING_THRESHOLD >= Duration::from_secs(1));
        assert!(SLOW_TICK_WARNING_THRESHOLD <= Duration::from_secs(30));
    }

    #[test]
    fn stable_room_phase_key_handles_empty_string() {
        let _ = stable_room_phase_key("");
        // Should not panic; value not asserted (FNV offset basis is fine).
    }

    fn make_room(id: &str, time_offset_minutes: f32) -> rhythm_core::NodeSnapshot {
        rhythm_core::NodeSnapshot {
            id: id.to_string(),
            name: id.to_string(),
            kind: rhythm_core::LightNodeKind::Room,
            parent_id: None,
            rhythm_enabled: true,
            disabled: false,
            time_offset_minutes,
            brightness_offset: 0.0,
            soft_off: false,
            mood_active: false,
            standby_enabled: false,
            hard_off: false,
            profile_settings: RoomProfileSettings::default(),
        }
    }

    fn make_node(
        id: &str,
        kind: rhythm_core::LightNodeKind,
        parent_id: Option<&str>,
    ) -> rhythm_core::NodeSnapshot {
        rhythm_core::NodeSnapshot {
            id: id.to_string(),
            name: id.to_string(),
            kind,
            parent_id: parent_id.map(str::to_string),
            rhythm_enabled: true,
            disabled: false,
            time_offset_minutes: 0.0,
            brightness_offset: 0.0,
            soft_off: false,
            mood_active: false,
            standby_enabled: false,
            hard_off: false,
            profile_settings: RoomProfileSettings::default(),
        }
    }

    #[test]
    fn stable_room_phase_key_is_deterministic() {
        assert_eq!(
            stable_room_phase_key("room-a"),
            stable_room_phase_key("room-a")
        );
        assert_ne!(
            stable_room_phase_key("room-a"),
            stable_room_phase_key("room-b")
        );
    }

    #[test]
    fn dispatch_spacing_spreads_rooms_across_cycle() {
        assert_eq!(dispatch_spacing(Duration::from_secs(60), 0), Duration::ZERO);
        assert_eq!(
            dispatch_spacing(Duration::from_secs(60), 1),
            Duration::from_secs(60)
        );
        assert_eq!(
            dispatch_spacing(Duration::from_secs(60), 5),
            Duration::from_secs(12)
        );
    }

    #[test]
    fn effective_cycle_duration_uses_fastest_room_offset() {
        let registry = LightProfileRegistry::with_profiles(
            vec![default_rhythm_profile()],
            rhythm_core::RHYTHM_PROFILE_ID,
        );
        let ctx = CurveContext::new(12.0, rhythm_core::SolarTime::new(12.0, 35.0, 172), None);
        let midday_only = vec![make_room("midday", 0.0)];
        let mixed_offsets = vec![make_room("midday", 0.0), make_room("morning", -300.0)];

        let midday_cycle = effective_cycle_duration(
            &registry,
            &ctx,
            &midday_only,
            Duration::from_secs(60),
            false,
        );
        let mixed_cycle = effective_cycle_duration(
            &registry,
            &ctx,
            &mixed_offsets,
            Duration::from_secs(60),
            false,
        );

        assert!(
            mixed_cycle < midday_cycle,
            "A room still on its ramp should force a faster shared cadence"
        );
    }

    #[test]
    fn enqueue_periodic_tick_coalesces_latest_hour() {
        let state = make_state();
        let (tx, rx) = std::sync::mpsc::sync_channel::<WorkItem>(4);
        let dispatch_generation = state.lock().unwrap().light_dispatch_generation;

        assert!(enqueue_periodic_tick(
            &state,
            &tx,
            PeriodicTickEnqueue {
                command_id: "periodic-test-1",
                node_id: "node-1",
                settings_node_id: "room1",
                dispatch_generation,
                current_hour: 10.0,
                emit_parent_node_id: Some("room-parent"),
                dispatch_spacing: Duration::from_millis(250),
            },
        ));
        let first_enqueued_at = state
            .lock()
            .unwrap()
            .pending_periodic_ticks
            .get("node-1")
            .expect("first tick should reserve pending state")
            .enqueued_at;
        assert!(enqueue_periodic_tick(
            &state,
            &tx,
            PeriodicTickEnqueue {
                command_id: "periodic-test-2",
                node_id: "node-1",
                settings_node_id: "room1",
                dispatch_generation,
                current_hour: 10.5,
                emit_parent_node_id: Some("room-parent"),
                dispatch_spacing: Duration::from_millis(250),
            },
        ));

        let item = rx.try_recv().expect("first periodic item should be queued");
        match item {
            WorkItem::PeriodicNodeTick {
                command_id: _,
                node_id,
                settings_node_id,
                current_hour,
                emit_parent_node_id,
                ..
            } => {
                assert_eq!(node_id, "node-1");
                assert_eq!(settings_node_id, "room1");
                assert!((current_hour - 10.0).abs() < f32::EPSILON);
                assert_eq!(emit_parent_node_id.as_deref(), Some("room-parent"));
            }
            _ => panic!("unexpected work item"),
        }

        assert!(
            rx.try_recv().is_err(),
            "duplicate periodic item should be coalesced"
        );

        let pending = state.lock().unwrap();
        let latest = pending
            .pending_periodic_ticks
            .get("node-1")
            .expect("latest hour should be retained");
        assert!((latest.current_hour - 10.5).abs() < f32::EPSILON);
        assert_eq!(latest.dispatch_generation, dispatch_generation);
        assert_eq!(latest.enqueued_at, first_enqueued_at);
    }

    #[test]
    fn enqueue_periodic_tick_skips_stale_generation() {
        let state = make_state();
        let (tx, rx) = std::sync::mpsc::sync_channel::<WorkItem>(4);
        let stale_generation = state.lock().unwrap().light_dispatch_generation;
        state.lock().unwrap().invalidate_queued_light_dispatches();

        assert!(enqueue_periodic_tick(
            &state,
            &tx,
            PeriodicTickEnqueue {
                command_id: "periodic-test-stale",
                node_id: "node-1",
                settings_node_id: "room1",
                dispatch_generation: stale_generation,
                current_hour: 10.0,
                emit_parent_node_id: Some("room-parent"),
                dispatch_spacing: Duration::from_millis(250),
            },
        ));

        assert!(
            rx.try_recv().is_err(),
            "stale generation should not enqueue a worker item"
        );
        assert!(
            state.lock().unwrap().pending_periodic_ticks.is_empty(),
            "stale generation should not reserve pending tick state"
        );
    }

    #[test]
    fn periodic_dispatch_nodes_fall_back_to_room_ids_without_composite() {
        let state = crate::state::AppState::default();
        let snapshots = vec![make_room("room-a", 0.0)];

        assert_eq!(
            periodic_dispatch_nodes_from_state(&state, &snapshots),
            vec![PeriodicDispatchNode {
                node_id: "room-a".to_string(),
                settings_node_id: "room-a".to_string(),
                emit_node_id: "room-a".to_string(),
            }]
        );
    }

    #[test]
    fn periodic_dispatch_skips_unreviewed_hue_rooms_until_rhythm_is_selected() {
        let mut state = crate::state::AppState::default();
        let room_id = state.topology.create_room("Office");
        let hub_key = crate::canonical::identity::HubKey::new(
            crate::hub::HubType::new(crate::hub::HubType::HUE),
            "bridge.local",
        );
        state
            .topology
            .get_mut(&room_id)
            .unwrap()
            .upsert_hub_room_binding(crate::topology::HubRoomBinding {
                hub_key: hub_key.clone(),
                hub_room_id: "hue-office".to_string(),
                control_id: "hue-office-group".to_string(),
                light_device_ids: Vec::new(),
            });
        let snapshots = vec![make_room(&room_id, 0.0)];

        assert!(periodic_dispatch_nodes_from_state(&state, &snapshots).is_empty());

        state
            .topology
            .replace_external_room_automation_decisions(
                &hub_key,
                &[(
                    room_id.clone(),
                    crate::topology::ExternalRoomAutomationOwner::Rhythm,
                )],
            )
            .unwrap();
        assert_eq!(
            periodic_dispatch_nodes_from_state(&state, &snapshots),
            vec![PeriodicDispatchNode {
                node_id: room_id.clone(),
                settings_node_id: room_id.clone(),
                emit_node_id: room_id,
            }]
        );
    }

    #[test]
    fn periodic_dispatch_nodes_skip_previewed_nodes_without_composite() {
        let mut state = crate::state::AppState::default();
        let now = crate::state::current_epoch_ms();
        state.light_scene_previews.insert(
            "preview-1".to_string(),
            crate::scenes::LightScenePreviewSession {
                id: "preview-1".to_string(),
                scene_id: "icy-glow".to_string(),
                target_node_id: "room-a".to_string(),
                affected_node_ids: vec!["room-a".to_string()],
                interrupted: false,
                remaining_light_ids: Default::default(),
                failed_restore_routes: None,
                assistant_individual_audition: false,
                assistant_time_offset_minutes: None,
                previous_mood_scene_id: None,
                rhythm_owned_at_start: true,
                breaker_enabled_at_start: true,
                restore_failed_at_epoch_ms: None,
                draft_scene: None,
                started_at_epoch_ms: now,
                expires_at_epoch_ms: now + 30_000,
            },
        );
        let snapshots = vec![make_room("room-a", 0.0)];

        assert!(periodic_dispatch_nodes_from_state(&state, &snapshots).is_empty());
    }

    #[test]
    fn periodic_dispatch_nodes_ignore_non_light_addressable_nodes() {
        let mut state = crate::state::AppState {
            composite_controller: Some(Arc::new(CompositeController::new())),
            ..Default::default()
        };

        let room_id = state.topology.create_room("Kitchen");
        let hub_key = crate::canonical::identity::HubKey::new(
            crate::hub::HubType::new("test"),
            "192.168.1.10",
        );
        attach_test_light(&mut state, &room_id, &hub_key, "hue-light-1");
        state
            .topology
            .get_mut(&room_id)
            .unwrap()
            .upsert_hub_room_binding(crate::topology::HubRoomBinding {
                hub_key,
                hub_room_id: "hue-room-1".to_string(),
                control_id: "gl-1".to_string(),
                light_device_ids: vec!["hue-light-1".to_string()],
            });

        let snapshots = vec![
            make_room(&room_id, 0.0),
            make_node(
                "button-1",
                rhythm_core::LightNodeKind::Button,
                Some(&room_id),
            ),
            make_node(
                "motion-1",
                rhythm_core::LightNodeKind::MotionSensor,
                Some(&room_id),
            ),
        ];
        let expected = state
            .topology
            .periodic_light_nodes(&state.canonical_registry);
        assert_eq!(expected.len(), 1);

        assert_eq!(
            periodic_dispatch_nodes_from_state(&state, &snapshots),
            vec![PeriodicDispatchNode {
                node_id: expected[0].id.clone(),
                settings_node_id: room_id,
                emit_node_id: expected[0].emit_node_id.clone(),
            }]
        );
    }

    #[test]
    fn last_periodic_node_index_tracks_last_node_per_emit_target_when_interleaved() {
        let nodes = vec![
            PeriodicDispatchNode {
                node_id: "node-a1".to_string(),
                settings_node_id: "room-a".to_string(),
                emit_node_id: "room-a".to_string(),
            },
            PeriodicDispatchNode {
                node_id: "node-b1".to_string(),
                settings_node_id: "room-b".to_string(),
                emit_node_id: "room-b".to_string(),
            },
            PeriodicDispatchNode {
                node_id: "node-a2".to_string(),
                settings_node_id: "room-a".to_string(),
                emit_node_id: "room-a".to_string(),
            },
        ];

        let indices = last_periodic_node_index_by_emit_target(&nodes);
        assert_eq!(indices.get("room-a"), Some(&2));
        assert_eq!(indices.get("room-b"), Some(&1));
    }

    #[test]
    fn periodic_dispatch_nodes_follow_topology_light_nodes_with_composite() {
        let mut state = crate::state::AppState {
            composite_controller: Some(Arc::new(CompositeController::new())),
            ..Default::default()
        };

        let room_id = state.topology.create_room("Kitchen");
        let hub_key = crate::canonical::identity::HubKey::new(
            crate::hub::HubType::new("test"),
            "192.168.1.10",
        );
        attach_test_light(&mut state, &room_id, &hub_key, "hue-light-1");
        state
            .topology
            .get_mut(&room_id)
            .unwrap()
            .upsert_hub_room_binding(crate::topology::HubRoomBinding {
                hub_key,
                hub_room_id: "hue-room-1".to_string(),
                control_id: "gl-1".to_string(),
                light_device_ids: vec!["hue-light-1".to_string()],
            });

        let snapshots = vec![make_room(&room_id, 0.0)];
        let expected = state
            .topology
            .periodic_light_nodes(&state.canonical_registry);
        assert_eq!(expected.len(), 1);

        assert_eq!(
            periodic_dispatch_nodes_from_state(&state, &snapshots),
            vec![PeriodicDispatchNode {
                node_id: expected[0].id.clone(),
                settings_node_id: room_id,
                emit_node_id: expected[0].emit_node_id.clone(),
            }]
        );
    }

    #[test]
    fn periodic_dispatch_nodes_collapse_attached_light_snapshots_with_composite() {
        let mut state = crate::state::AppState {
            composite_controller: Some(Arc::new(CompositeController::new())),
            ..Default::default()
        };

        let room_id = state.topology.create_room("Kitchen");
        let hub_key = crate::canonical::identity::HubKey::new(
            crate::hub::HubType::new("test"),
            "192.168.1.10",
        );
        let light_id = attach_test_light(&mut state, &room_id, &hub_key, "hue-light-1");
        state
            .topology
            .get_mut(&room_id)
            .unwrap()
            .upsert_hub_room_binding(crate::topology::HubRoomBinding {
                hub_key,
                hub_room_id: "hue-room-1".to_string(),
                control_id: "gl-1".to_string(),
                light_device_ids: vec!["hue-light-1".to_string()],
            });

        let snapshots = vec![
            make_room(&room_id, 0.0),
            make_node(
                &light_id,
                rhythm_core::LightNodeKind::LightDevice,
                Some(&room_id),
            ),
        ];
        let expected = state
            .topology
            .periodic_light_nodes(&state.canonical_registry);
        assert_eq!(expected.len(), 1);

        assert_eq!(
            periodic_dispatch_nodes_from_state(&state, &snapshots),
            vec![PeriodicDispatchNode {
                node_id: expected[0].id.clone(),
                settings_node_id: room_id,
                emit_node_id: expected[0].emit_node_id.clone(),
            }]
        );
    }

    #[test]
    fn periodic_dispatch_nodes_include_attached_device_routes_without_group_binding() {
        let mut state = crate::state::AppState {
            composite_controller: Some(Arc::new(CompositeController::new())),
            ..Default::default()
        };

        let room_id = state.topology.create_room("Bookcase");
        let matter_key =
            crate::canonical::identity::HubKey::new(crate::hub::HubType::new("matter"), "local");
        let identity = crate::canonical::identity::DiscoveredIdentity {
            native_id: "matter-102".to_string(),
            room_id: None,
            room_name: None,
            name: "Bookcase bulb".to_string(),
            device_type: rhythm_core::runtime::hub_registry::DeviceType::Light,
            hardware_ids: vec![],
            manufacturer: None,
            model: None,
        };
        let light_id = match state
            .canonical_registry
            .resolve(&identity, &matter_key, 1000)
        {
            crate::canonical::registry::ResolveResult::Created { canonical_id }
            | crate::canonical::registry::ResolveResult::AlreadyKnown { canonical_id }
            | crate::canonical::registry::ResolveResult::ReApproved { canonical_id } => {
                canonical_id
            }
            crate::canonical::registry::ResolveResult::Queued { .. } => {
                panic!("unexpected triage for test identity")
            }
        };
        assert!(state
            .topology
            .attach_device_user_override(&room_id, &light_id));

        let snapshots = vec![
            make_room(&room_id, 0.0),
            make_node(
                &light_id,
                rhythm_core::LightNodeKind::LightDevice,
                Some(&room_id),
            ),
        ];

        assert_eq!(
            periodic_dispatch_nodes_from_state(&state, &snapshots),
            vec![PeriodicDispatchNode {
                node_id: light_id.clone(),
                settings_node_id: light_id,
                emit_node_id: room_id,
            }]
        );
    }

    #[test]
    fn preview_dispatch_preserves_explicit_light_node_with_composite() {
        let target = make_node(
            "attached-light-1",
            rhythm_core::LightNodeKind::LightDevice,
            Some("room-a"),
        );

        assert_eq!(
            preview_dispatch_node_for_target(&target),
            Some(PeriodicDispatchNode {
                node_id: "attached-light-1".to_string(),
                settings_node_id: "attached-light-1".to_string(),
                emit_node_id: "room-a".to_string(),
            })
        );
    }

    #[test]
    fn preview_dispatch_preserves_explicit_room_with_composite() {
        let mut state = crate::state::AppState {
            composite_controller: Some(Arc::new(CompositeController::new())),
            ..Default::default()
        };

        let room_id = state.topology.create_room("Kitchen");
        state
            .topology
            .get_mut(&room_id)
            .unwrap()
            .upsert_hub_room_binding(crate::topology::HubRoomBinding {
                hub_key: crate::canonical::identity::HubKey::new(
                    crate::hub::HubType::new("test"),
                    "192.168.1.10",
                ),
                hub_room_id: "hue-room-1".to_string(),
                control_id: "gl-1".to_string(),
                light_device_ids: vec!["hue-light-1".to_string()],
            });

        assert_eq!(
            preview_dispatch_node_for_target(&make_room(&room_id, 0.0)),
            Some(PeriodicDispatchNode {
                node_id: room_id.clone(),
                settings_node_id: room_id.clone(),
                emit_node_id: room_id,
            })
        );
    }

    #[test]
    fn summarize_periodic_dispatch_counts_rooms_devices_and_missing_routes() {
        let node_snapshots = vec![
            make_node("room-a", rhythm_core::LightNodeKind::Room, None),
            make_node(
                "light-a",
                rhythm_core::LightNodeKind::LightDevice,
                Some("room-a"),
            ),
            make_node("room-b", rhythm_core::LightNodeKind::Room, None),
        ];
        let dispatch_nodes = vec![
            PeriodicDispatchNode {
                node_id: "dispatch-room-a".to_string(),
                settings_node_id: "room-a".to_string(),
                emit_node_id: "room-a".to_string(),
            },
            PeriodicDispatchNode {
                node_id: "dispatch-light-a".to_string(),
                settings_node_id: "light-a".to_string(),
                emit_node_id: "room-a".to_string(),
            },
        ];

        assert_eq!(
            summarize_periodic_dispatch(&node_snapshots, &dispatch_nodes, false),
            PeriodicDispatchSummary {
                eligible_node_count: 3,
                eligible_room_count: 2,
                eligible_device_count: 1,
                dispatch_node_count: 2,
                dispatched_settings_node_count: 2,
                no_dispatch_node_count: 1,
            }
        );
    }

    #[test]
    fn summarize_periodic_dispatch_collapses_attached_lights_in_composite_mode() {
        let node_snapshots = vec![
            make_node("room-a", rhythm_core::LightNodeKind::Room, None),
            make_node(
                "light-a",
                rhythm_core::LightNodeKind::LightDevice,
                Some("room-a"),
            ),
            make_node("room-b", rhythm_core::LightNodeKind::Room, None),
        ];
        let dispatch_nodes = vec![PeriodicDispatchNode {
            node_id: "dispatch-room-a".to_string(),
            settings_node_id: "room-a".to_string(),
            emit_node_id: "room-a".to_string(),
        }];

        assert_eq!(
            summarize_periodic_dispatch(&node_snapshots, &dispatch_nodes, true),
            PeriodicDispatchSummary {
                eligible_node_count: 2,
                eligible_room_count: 2,
                eligible_device_count: 0,
                dispatch_node_count: 1,
                dispatched_settings_node_count: 1,
                no_dispatch_node_count: 1,
            }
        );
    }

    /// When no timezone is set, refresh_dst_offset is a no-op.
    #[test]
    fn test_refresh_no_timezone_is_noop() {
        let state = make_state();
        let (offset, noon, doy) = refresh_dst_offset(&state, -5.0, 12.5, 35.0, -80.0, 100, None);
        assert_eq!(offset, -5.0);
        assert_eq!(noon, 12.5);
        assert_eq!(doy, 100);
    }

    /// When the offset already matches the current timezone offset,
    /// the function returns the same values (no state mutation).
    #[test]
    fn test_refresh_same_offset_is_noop() {
        let state = make_state();
        let tz_name = "America/New_York";
        let tz = rhythm_core::Timezone::new(tz_name);
        let current_offset = tz.utc_offset_at_utc(chrono::Utc::now().naive_utc());

        let (offset, noon, doy) = refresh_dst_offset(
            &state,
            current_offset,
            12.5,
            35.0,
            -80.0,
            100,
            Some(tz_name),
        );

        // Offset should be unchanged
        assert!((offset - current_offset).abs() < 0.01);
        // Solar noon and doy should also be unchanged (no DST transition)
        assert_eq!(noon, 12.5);
        assert_eq!(doy, 100);
    }

    /// When the stored offset is stale (simulating a DST transition),
    /// the function updates offset, solar noon, and state.
    #[test]
    fn test_refresh_detects_stale_offset() {
        let state = make_state();
        let tz_name = "America/New_York";
        let tz = rhythm_core::Timezone::new(tz_name);
        let current_offset = tz.utc_offset_at_utc(chrono::Utc::now().naive_utc());

        // Deliberately pass a wrong offset (off by 1 hour, simulating a DST miss)
        let stale_offset = current_offset + 1.0;

        let (offset, noon, _doy) =
            refresh_dst_offset(&state, stale_offset, 12.5, 35.0, -80.0, 100, Some(tz_name));

        // Should have corrected to the actual offset
        assert!(
            (offset - current_offset).abs() < 0.01,
            "Expected offset {:.1}, got {:.1}",
            current_offset,
            offset
        );

        // Solar noon should have been recomputed (not the original 12.5)
        assert!(
            (noon - 12.5).abs() > 0.01,
            "Solar noon should have been recomputed, still got 12.5"
        );

        // State should have been updated
        let s = state.lock().unwrap();
        assert!(
            (s.utc_offset_hours - current_offset).abs() < 0.01,
            "State offset should be updated to {:.1}, got {:.1}",
            current_offset,
            s.utc_offset_hours
        );
    }

    /// Verify that the Spring forward DST boundary produces different offsets
    /// when queried for the day before vs after (using rhythm_core directly).
    #[test]
    fn test_dst_spring_forward_offset_changes() {
        let tz = rhythm_core::Timezone::new("America/New_York");

        // 2025 spring forward: March 9
        let before = tz.utc_offset(2025, 3, 8, 12); // March 8 = EST
        let after = tz.utc_offset(2025, 3, 10, 12); // March 10 = EDT

        assert_eq!(before, -5.0, "Before spring forward should be EST (-5)");
        assert_eq!(after, -4.0, "After spring forward should be EDT (-4)");

        // If the periodic loop stored -5.0 and spring forward happened,
        // refresh_dst_offset should detect the 1-hour difference
        assert!(
            (after - before).abs() > 0.01,
            "DST transition should produce a different offset"
        );
    }

    /// Verify that the Fall back DST boundary produces different offsets.
    #[test]
    fn test_dst_fall_back_offset_changes() {
        let tz = rhythm_core::Timezone::new("America/New_York");

        // 2025 fall back: November 2
        let before = tz.utc_offset(2025, 11, 1, 12); // Nov 1 = EDT
        let after = tz.utc_offset(2025, 11, 3, 12); // Nov 3 = EST

        assert_eq!(before, -4.0, "Before fall back should be EDT (-4)");
        assert_eq!(after, -5.0, "After fall back should be EST (-5)");
    }

    #[test]
    fn dst_refresh_waits_for_the_second_repeated_hour_and_persists_the_new_offset() {
        use crate::storage::{FileStorage, Storage};

        let directory = tempfile::tempdir().unwrap();
        let storage = Arc::new(FileStorage::new(directory.path().to_str().unwrap()).unwrap());
        storage
            .save_location(&StoredLocation {
                latitude: Some(40.0),
                longitude: Some(-74.0),
                utc_offset_hours: -4.0,
                timezone_name: Some("America/New_York".into()),
            })
            .unwrap();
        let state = make_state();
        {
            let mut s = state.lock().unwrap();
            s.utc_offset_hours = -4.0;
            s.storage = Some(storage.clone());
        }
        let date = NaiveDate::from_ymd_opt(2026, 11, 1).unwrap();
        let (offset, noon, doy) = refresh_dst_offset_at_utc(
            &state,
            -4.0,
            13.0,
            40.0,
            -74.0,
            305,
            Some("America/New_York"),
            date.and_hms_opt(5, 30, 0).unwrap(),
        );
        assert_eq!((offset, noon, doy), (-4.0, 13.0, 305));
        assert_eq!(state.lock().unwrap().utc_offset_hours, -4.0);
        assert_eq!(storage.load_location().unwrap().utc_offset_hours, -4.0);

        let (offset, noon, doy) = refresh_dst_offset_at_utc(
            &state,
            offset,
            noon,
            40.0,
            -74.0,
            doy,
            Some("America/New_York"),
            date.and_hms_opt(6, 0, 0).unwrap(),
        );
        assert_eq!(offset, -5.0);
        assert_eq!(state.lock().unwrap().utc_offset_hours, -5.0);
        assert_eq!(storage.load_location().unwrap().utc_offset_hours, -5.0);
        let expected_noon = rhythm_core::calculate_solar_noon(
            -74.0,
            2026,
            11,
            1,
            &rhythm_core::Timezone::new("America/New_York"),
        );
        assert!((noon - expected_noon).abs() < 0.001);

        let unchanged = refresh_dst_offset_at_utc(
            &state,
            offset,
            noon,
            40.0,
            -74.0,
            doy,
            Some("America/New_York"),
            date.and_hms_opt(6, 30, 0).unwrap(),
        );
        assert_eq!(unchanged, (offset, noon, doy));
    }

    #[test]
    fn dst_refresh_handles_the_exact_spring_forward_instant() {
        let state = make_state();
        state.lock().unwrap().utc_offset_hours = -5.0;
        let date = NaiveDate::from_ymd_opt(2026, 3, 8).unwrap();
        for (hour, minute, second, expected_offset) in [(6, 59, 59, -5.0), (7, 0, 0, -4.0)] {
            let (offset, _, _) = refresh_dst_offset_at_utc(
                &state,
                -5.0,
                12.0,
                40.0,
                -74.0,
                67,
                Some("America/New_York"),
                date.and_hms_opt(hour, minute, second).unwrap(),
            );
            assert_eq!(offset, expected_offset);
            assert_eq!(state.lock().unwrap().utc_offset_hours, expected_offset);
        }
    }

    // ========================================================================
    // check_solar_midnight tests
    // ========================================================================

    #[test]
    fn solar_midnight_first_call_is_noop() {
        let state = make_state();
        // last_check_hour starts as None, so first call just sets it
        check_solar_midnight(&state, 14.0);
        let s = state.lock().unwrap();
        assert_eq!(s.last_check_hour, Some(14.0));
        assert!(s.last_check_instant.is_some());
        assert_eq!(s.last_check_utc_offset_hours, Some(0.0));
    }

    #[test]
    fn solar_midnight_no_crossing_same_side() {
        let state = make_state();
        // Set initial last_check_hour
        state.lock().unwrap().last_check_hour = Some(14.0);
        // Default solar noon = 12.5, so midnight = 0.5
        // 14.0 → 15.0 doesn't cross 0.5
        check_solar_midnight(&state, 15.0);
        let s = state.lock().unwrap();
        assert_eq!(s.last_check_hour, Some(15.0));
    }

    #[test]
    fn solar_midnight_crossing_resets_offsets() {
        // We need a runtime to verify offset reset
        use rhythm_core::{
            InputEvent, LightNodeKind, LightProfileConfig, RestoredRoomState, RoomSnapshot,
            RuntimeHandle,
        };
        use std::sync::Mutex as StdMutex;

        struct MockRuntime {
            snapshots: StdMutex<Vec<RoomSnapshot>>,
            restore_calls: StdMutex<Vec<(String, f32, f32)>>,
        }

        impl RuntimeHandle for MockRuntime {
            fn handle_event(&self, _: &InputEvent) -> anyhow::Result<bool> {
                Ok(false)
            }
            fn sync_rooms(&self) -> anyhow::Result<()> {
                Ok(())
            }
            fn set_solar(&self, _: rhythm_core::SolarTime) -> anyhow::Result<()> {
                Ok(())
            }
            fn set_light_profile_config(&self, _: LightProfileConfig) -> anyhow::Result<()> {
                Ok(())
            }
            fn set_mode_configs(&self, _: Vec<rhythm_core::ModeConfig>) -> anyhow::Result<()> {
                Ok(())
            }
            fn periodic_tick_room(&self, _: &str, _: f32) -> anyhow::Result<()> {
                Ok(())
            }
            fn engine_room_snapshot(&self, id: &str) -> Option<RoomSnapshot> {
                self.snapshots
                    .lock()
                    .unwrap()
                    .iter()
                    .find(|s| s.id == id)
                    .cloned()
            }
            fn engine_all_room_snapshots(&self) -> Vec<RoomSnapshot> {
                self.snapshots.lock().unwrap().clone()
            }
            fn restore_room_state(&self, room_id: &str, state: RestoredRoomState) {
                self.restore_calls.lock().unwrap().push((
                    room_id.to_string(),
                    state.time_offset_minutes,
                    state.brightness_offset,
                ));
            }
            fn add_room(&self, _: &str, _: &str) {}
            fn remove_room(&self, _: &str) {}
            fn dim_room(&self, _: &str, _: f32) -> anyhow::Result<()> {
                Ok(())
            }
            fn turn_on_room(&self, _: &str) -> anyhow::Result<()> {
                Ok(())
            }
            fn apply_room_command(
                &self,
                _: &str,
                _: rhythm_core::LightingCommand,
            ) -> anyhow::Result<()> {
                Ok(())
            }
            fn lights_off_room(&self, _: &str, _: Option<u32>) -> anyhow::Result<()> {
                Ok(())
            }
            fn set_power_save(&self, _: bool) -> Vec<String> {
                vec![]
            }
            fn is_power_save(&self) -> bool {
                false
            }
            fn set_room_brightness(&self, _: &str, _: u8) -> anyhow::Result<()> {
                Ok(())
            }
            fn set_room_time_offset(&self, _: &str, _: f32) -> anyhow::Result<()> {
                Ok(())
            }
            fn idle_brightness(&self) -> u8 {
                1
            }
            fn soft_off_tick_room(&self, _: &str) -> anyhow::Result<()> {
                Ok(())
            }
            fn any_lights_on(&self, _: &str) -> anyhow::Result<bool> {
                Ok(false)
            }
            fn current_hour(&self) -> f32 {
                12.0
            }
            fn set_light_profile(&self, _: &str) -> bool {
                true
            }
            fn active_light_profile_id(&self) -> String {
                "rhythm".into()
            }
            fn available_light_profiles(&self) -> Vec<(String, String)> {
                vec![
                    ("rhythm".into(), "Rhythm Curve".into()),
                    ("sleep".into(), "Sleep Curve".into()),
                ]
            }
        }

        let runtime = Arc::new(MockRuntime {
            snapshots: StdMutex::new(vec![RoomSnapshot {
                id: "room1".into(),
                name: "Room 1".into(),
                kind: LightNodeKind::Room,
                parent_id: None,
                rhythm_enabled: true,
                disabled: false,
                time_offset_minutes: 30.0,
                brightness_offset: 10.0,
                soft_off: false,
                mood_active: false,
                standby_enabled: false,
                hard_off: false,
                profile_settings: rhythm_core::RoomProfileSettings::default(),
            }]),
            restore_calls: StdMutex::new(Vec::new()),
        });

        let state = make_state();
        let observed_at = Instant::now();
        {
            let mut s = state.lock().unwrap();
            // Solar noon = 12.5, midnight = 0.5
            s.runtime_config.solar_noon_hour = 12.5;
            s.last_check_hour = Some(0.4); // just before midnight
            s.last_check_instant = Some(observed_at - Duration::from_secs(12 * 60));
            s.last_check_utc_offset_hours = Some(0.0);
            let hub_type = crate::hub::HubType::parse("mock").unwrap();
            let hub_key = crate::canonical::identity::HubKey::new(hub_type.clone(), "mock");
            s.hubs.insert(
                hub_key.clone(),
                crate::hub::ActiveHub {
                    hub_type,
                    hub_key,
                    runtime: Some(runtime.clone() as Arc<dyn RuntimeHandle>),
                    hub_data: Box::new(()),
                    registry: None,
                    discovery: None,
                    shutdown: Default::default(),
                },
            );
        }

        // Cross solar midnight: 0.4 → 0.6 crosses 0.5
        let result = check_solar_midnight_at(&state, 0.6, 0.0, observed_at);
        assert_eq!(
            result,
            PeriodicTimeCheckResult::Continuous { last_hour: 0.4 }
        );

        let calls = runtime.restore_calls.lock().unwrap();
        assert_eq!(calls.len(), 1);
        assert_eq!(calls[0].0, "room1");
        assert!(
            (calls[0].1 - 0.0).abs() < f32::EPSILON,
            "time_offset should be reset to 0"
        );
        assert!(
            (calls[0].2 - 0.0).abs() < f32::EPSILON,
            "bri_offset should be reset to 0"
        );
    }

    #[test]
    fn solar_midnight_no_crossing_when_no_runtime() {
        let state = make_state();
        let observed_at = Instant::now();
        {
            let mut s = state.lock().unwrap();
            s.runtime_config.solar_noon_hour = 12.5;
            s.last_check_hour = Some(0.4);
            s.last_check_instant = Some(observed_at - Duration::from_secs(12 * 60));
            s.last_check_utc_offset_hours = Some(0.0);
        }
        // This should not panic even with no runtime
        let _ = check_solar_midnight_at(&state, 0.6, 0.0, observed_at);
    }

    #[test]
    fn solar_midnight_large_clock_jump_is_reseeded() {
        use rhythm_core::{
            InputEvent, LightNodeKind, LightProfileConfig, RestoredRoomState, RoomSnapshot,
            RuntimeHandle,
        };
        use std::sync::Mutex as StdMutex;

        struct MockRuntime {
            snapshots: StdMutex<Vec<RoomSnapshot>>,
            restore_calls: StdMutex<Vec<(String, f32, f32)>>,
        }

        impl RuntimeHandle for MockRuntime {
            fn handle_event(&self, _: &InputEvent) -> anyhow::Result<bool> {
                Ok(false)
            }
            fn sync_rooms(&self) -> anyhow::Result<()> {
                Ok(())
            }
            fn set_solar(&self, _: rhythm_core::SolarTime) -> anyhow::Result<()> {
                Ok(())
            }
            fn set_light_profile_config(&self, _: LightProfileConfig) -> anyhow::Result<()> {
                Ok(())
            }
            fn set_mode_configs(&self, _: Vec<rhythm_core::ModeConfig>) -> anyhow::Result<()> {
                Ok(())
            }
            fn periodic_tick_room(&self, _: &str, _: f32) -> anyhow::Result<()> {
                Ok(())
            }
            fn engine_room_snapshot(&self, id: &str) -> Option<RoomSnapshot> {
                self.snapshots
                    .lock()
                    .unwrap()
                    .iter()
                    .find(|s| s.id == id)
                    .cloned()
            }
            fn engine_all_room_snapshots(&self) -> Vec<RoomSnapshot> {
                self.snapshots.lock().unwrap().clone()
            }
            fn restore_room_state(&self, room_id: &str, state: RestoredRoomState) {
                self.restore_calls.lock().unwrap().push((
                    room_id.to_string(),
                    state.time_offset_minutes,
                    state.brightness_offset,
                ));
            }
            fn add_room(&self, _: &str, _: &str) {}
            fn remove_room(&self, _: &str) {}
            fn dim_room(&self, _: &str, _: f32) -> anyhow::Result<()> {
                Ok(())
            }
            fn turn_on_room(&self, _: &str) -> anyhow::Result<()> {
                Ok(())
            }
            fn apply_room_command(
                &self,
                _: &str,
                _: rhythm_core::LightingCommand,
            ) -> anyhow::Result<()> {
                Ok(())
            }
            fn lights_off_room(&self, _: &str, _: Option<u32>) -> anyhow::Result<()> {
                Ok(())
            }
            fn set_power_save(&self, _: bool) -> Vec<String> {
                vec![]
            }
            fn is_power_save(&self) -> bool {
                false
            }
            fn set_room_brightness(&self, _: &str, _: u8) -> anyhow::Result<()> {
                Ok(())
            }
            fn set_room_time_offset(&self, _: &str, _: f32) -> anyhow::Result<()> {
                Ok(())
            }
            fn idle_brightness(&self) -> u8 {
                1
            }
            fn soft_off_tick_room(&self, _: &str) -> anyhow::Result<()> {
                Ok(())
            }
            fn any_lights_on(&self, _: &str) -> anyhow::Result<bool> {
                Ok(false)
            }
            fn current_hour(&self) -> f32 {
                12.0
            }
            fn set_light_profile(&self, _: &str) -> bool {
                true
            }
            fn active_light_profile_id(&self) -> String {
                "rhythm".into()
            }
            fn available_light_profiles(&self) -> Vec<(String, String)> {
                vec![
                    ("rhythm".into(), "Rhythm Curve".into()),
                    ("sleep".into(), "Sleep Curve".into()),
                ]
            }
        }

        let runtime = Arc::new(MockRuntime {
            snapshots: StdMutex::new(vec![RoomSnapshot {
                id: "room1".into(),
                name: "Room 1".into(),
                kind: LightNodeKind::Room,
                parent_id: None,
                rhythm_enabled: true,
                disabled: false,
                time_offset_minutes: 30.0,
                brightness_offset: 10.0,
                soft_off: false,
                mood_active: false,
                standby_enabled: false,
                hard_off: false,
                profile_settings: rhythm_core::RoomProfileSettings::default(),
            }]),
            restore_calls: StdMutex::new(Vec::new()),
        });

        let state = make_state();
        let observed_at = Instant::now();
        {
            let mut s = state.lock().unwrap();
            s.runtime_config.solar_noon_hour = 13.226_456;
            s.last_check_hour = Some(0.03);
            s.last_check_instant = Some(observed_at - Duration::from_secs(3 * 60));
            s.last_check_utc_offset_hours = Some(-5.0);
            let hub_type = crate::hub::HubType::parse("mock").unwrap();
            let hub_key = crate::canonical::identity::HubKey::new(hub_type.clone(), "mock");
            s.hubs.insert(
                hub_key.clone(),
                crate::hub::ActiveHub {
                    hub_type,
                    hub_key,
                    runtime: Some(runtime.clone() as Arc<dyn RuntimeHandle>),
                    hub_data: Box::new(()),
                    registry: None,
                    discovery: None,
                    shutdown: Default::default(),
                },
            );
        }

        let result = check_solar_midnight_at(&state, 15.67, -4.0, observed_at);
        assert_eq!(
            result,
            PeriodicTimeCheckResult::Discontinuous {
                last_hour: 0.03,
                adjusted_delta_hours: -8.36,
                expected_delta_hours: 1.05,
            }
        );
        assert!(runtime.restore_calls.lock().unwrap().is_empty());
    }

    #[test]
    fn solar_midnight_allows_dst_fall_back_without_reseed() {
        let state = make_state();
        let observed_at = Instant::now();
        {
            let mut s = state.lock().unwrap();
            s.runtime_config.solar_noon_hour = 12.5;
            s.last_check_hour = Some(1.9);
            s.last_check_instant = Some(observed_at - Duration::from_secs(3 * 60));
            s.last_check_utc_offset_hours = Some(-4.0);
        }

        let result = check_solar_midnight_at(&state, 1.1, -5.0, observed_at);
        let PeriodicTimeCheckResult::Continuous { last_hour } = result else {
            panic!("DST fall-back should remain continuous: {result:?}");
        };
        assert!((last_hour - 0.9).abs() < 0.001);
    }

    #[test]
    fn solar_midnight_fall_back_preserves_offsets_until_the_next_real_crossing() {
        for (last_hour, current_hour, old_offset, new_offset, solar_midnight) in [
            (1.0, 0.02, -4.0, -5.0, 23.98),
            (1.99, 1.01, -4.0, -5.0, 0.5),
            (0.25, 23.27, 0.0, -1.0, 23.2),
        ] {
            let state = make_state();
            let runtime = runtime_with_rooms(&["room1"]);
            install_runtime(&state, runtime.clone());
            let snapshot = runtime.engine_node_snapshot("room1").unwrap();
            let mut restored = RestoredNodeState::from(&snapshot);
            restored.time_offset_minutes = 30.0;
            restored.brightness_offset = 10.0;
            runtime.restore_node_state("room1", restored);

            let observed_at = Instant::now();
            {
                let mut s = state.lock().unwrap();
                s.runtime_config.solar_noon_hour = (solar_midnight + 12.0_f32).rem_euclid(24.0);
                s.last_check_hour = Some(last_hour);
                s.last_check_instant = Some(observed_at - Duration::from_secs(72));
                s.last_check_utc_offset_hours = Some(old_offset);
            }

            let result = check_solar_midnight_at(&state, current_hour, new_offset, observed_at);
            let PeriodicTimeCheckResult::Continuous { last_hour: rebased } = result else {
                panic!("DST fall-back should remain continuous: {result:?}");
            };
            assert!(
                (rebased - (last_hour + new_offset - old_offset).rem_euclid(24.0)).abs() < 0.001
            );
            let snapshot = runtime.engine_effective_node_snapshot("room1").unwrap();
            assert_eq!(
                snapshot.time_offset_minutes, 30.0,
                "fall-back {last_hour} -> {current_hour} must preserve the time offset"
            );
            assert_eq!(
                snapshot.brightness_offset, 10.0,
                "fall-back {last_hour} -> {current_hour} must preserve the brightness offset"
            );

            let next_hour = (solar_midnight + 0.01).rem_euclid(24.0);
            let elapsed_hours = (next_hour - current_hour).rem_euclid(24.0);
            let _ = check_solar_midnight_at(
                &state,
                next_hour,
                new_offset,
                observed_at + Duration::from_secs_f32(elapsed_hours * 3600.0),
            );
            let snapshot = runtime.engine_effective_node_snapshot("room1").unwrap();
            assert_eq!(snapshot.time_offset_minutes, 0.0);
            assert_eq!(snapshot.brightness_offset, 0.0);
        }
    }

    #[test]
    fn solar_midnight_dst_checks_use_one_offset_for_both_observations() {
        for (
            last_hour,
            current_hour,
            old_offset,
            new_offset,
            elapsed_secs,
            solar_midnight,
            crossed,
        ) in [
            // A fall-back near civil midnight still crosses the real solar boundary.
            (0.9, 0.1, 0.0, -1.0, 720, 0.0, true),
            // Spring-forward must preserve a real crossing in elapsed time.
            (1.99, 3.01, -5.0, -4.0, 72, 3.0, true),
            // This boundary was already passed before spring-forward rebased the clock.
            (1.99, 3.01, -5.0, -4.0, 72, 2.5, false),
        ] {
            let state = make_state();
            let runtime = runtime_with_rooms(&["room1"]);
            install_runtime(&state, runtime.clone());
            let snapshot = runtime.engine_node_snapshot("room1").unwrap();
            let mut restored = RestoredNodeState::from(&snapshot);
            restored.time_offset_minutes = 30.0;
            restored.brightness_offset = 10.0;
            runtime.restore_node_state("room1", restored);

            let observed_at = Instant::now();
            {
                let mut s = state.lock().unwrap();
                s.runtime_config.solar_noon_hour = (solar_midnight + 12.0_f32).rem_euclid(24.0);
                s.last_check_hour = Some(last_hour);
                s.last_check_instant = Some(observed_at - Duration::from_secs(elapsed_secs));
                s.last_check_utc_offset_hours = Some(old_offset);
            }

            let result = check_solar_midnight_at(&state, current_hour, new_offset, observed_at);
            let PeriodicTimeCheckResult::Continuous { last_hour: rebased } = result else {
                panic!("DST offset change should remain continuous: {result:?}");
            };
            assert!(
                (rebased - (last_hour + new_offset - old_offset).rem_euclid(24.0)).abs() < 0.001
            );
            let snapshot = runtime.engine_effective_node_snapshot("room1").unwrap();
            assert_eq!(
                snapshot.time_offset_minutes,
                if crossed { 0.0 } else { 30.0 },
                "unexpected time offset after {last_hour} -> {current_hour} at {solar_midnight}"
            );
            assert_eq!(snapshot.brightness_offset, if crossed { 0.0 } else { 10.0 });
        }
    }

    #[test]
    fn legacy_mode_transition_fall_back_waits_for_the_real_sunrise() {
        let state = make_state();
        {
            let mut s = state.lock().unwrap();
            s.active_mode = rhythm_core::RhythmMode::Sleep;
            s.set_mode_transition_configs(vec![rhythm_core::ModeTransitionConfig::new(
                rhythm_core::RhythmMode::Sleep,
                rhythm_core::RhythmMode::Day,
                1_000,
            )
            .with_trigger(rhythm_core::ModeTransitionTrigger::Sunrise)]);
        }
        let observed_at = Instant::now();
        assert_eq!(
            advance_periodic_time_check(&state, 1.99, -4.0, observed_at),
            PeriodicTimeCheckResult::Seeded
        );
        let after_fall_back = observed_at + Duration::from_secs(72);
        let result = advance_periodic_time_check(&state, 1.01, -5.0, after_fall_back);
        let PeriodicTimeCheckResult::Continuous { last_hour } = result else {
            panic!("DST fall-back should remain continuous: {result:?}");
        };
        check_mode_transitions(&state, last_hour, 1.01);
        assert_eq!(
            state.lock().unwrap().active_mode,
            rhythm_core::RhythmMode::Sleep
        );
        assert_eq!(state.lock().unwrap().last_check_hour, Some(1.01));

        let after_sunrise = rhythm_core::config::FALLBACK_SUNRISE_HOUR + 0.01;
        let elapsed = Duration::from_secs_f32((after_sunrise - 1.01) * 3600.0);
        let result =
            advance_periodic_time_check(&state, after_sunrise, -5.0, after_fall_back + elapsed);
        let PeriodicTimeCheckResult::Continuous { last_hour } = result else {
            panic!("normal sunrise should remain continuous: {result:?}");
        };
        check_mode_transitions(&state, last_hour, after_sunrise);
        assert_eq!(
            state.lock().unwrap().active_mode,
            rhythm_core::RhythmMode::Day
        );
    }

    // ========================================================================
    // update_interval_secs tests
    // ========================================================================

    #[test]
    fn update_interval_reads_from_state() {
        let state = make_state();
        state.lock().unwrap().runtime_config.update_interval_secs = 120;
        assert_eq!(update_interval_secs(&state), 120);
    }

    #[test]
    fn update_interval_default() {
        let state = make_state();
        // Default RuntimeConfig has 60s interval
        assert_eq!(update_interval_secs(&state), 60);
    }

    #[test]
    fn mode_transition_requires_matching_trigger() {
        let state = make_state();
        {
            let mut s = state.lock().unwrap();
            s.active_mode = rhythm_core::RhythmMode::Sleep;
            s.set_mode_transition_configs(vec![rhythm_core::ModeTransitionConfig::new(
                rhythm_core::RhythmMode::Sleep,
                rhythm_core::RhythmMode::Day,
                1000,
            )]);
        }

        let sunrise = rhythm_core::config::FALLBACK_SUNRISE_HOUR;
        check_mode_transitions(&state, sunrise - 0.1, sunrise + 0.1);

        assert_eq!(
            state.lock().unwrap().active_mode,
            rhythm_core::RhythmMode::Sleep
        );
    }

    #[test]
    fn astronomical_twilight_sleep_transition_switches_mode_when_trigger_configured() {
        let state = make_state();
        {
            let mut s = state.lock().unwrap();
            s.active_mode = rhythm_core::RhythmMode::Sleep;
            s.set_mode_transition_configs(vec![rhythm_core::ModeTransitionConfig::new(
                rhythm_core::RhythmMode::Sleep,
                rhythm_core::RhythmMode::Day,
                1_000,
            )
            .with_trigger(rhythm_core::ModeTransitionTrigger::AstronomicalTwilight)]);
        }

        let astronomical_dawn = (rhythm_core::config::FALLBACK_SUNRISE_HOUR - 1.5).rem_euclid(24.0);
        check_mode_transitions(&state, astronomical_dawn - 0.1, astronomical_dawn + 0.1);

        assert_eq!(
            state.lock().unwrap().active_mode,
            rhythm_core::RhythmMode::Day
        );
    }

    #[test]
    fn nautical_twilight_day_to_sleep_transition_switches_mode() {
        let state = make_state();
        {
            let mut s = state.lock().unwrap();
            s.active_mode = rhythm_core::RhythmMode::Day;
            s.set_mode_transition_configs(vec![rhythm_core::ModeTransitionConfig::new(
                rhythm_core::RhythmMode::Day,
                rhythm_core::RhythmMode::Sleep,
                1_000,
            )
            .with_trigger(rhythm_core::ModeTransitionTrigger::NauticalTwilight)]);
        }

        let nautical_dusk = (rhythm_core::config::FALLBACK_SUNSET_HOUR + 1.0).rem_euclid(24.0);
        check_mode_transitions(&state, nautical_dusk - 0.1, nautical_dusk + 0.1);

        assert_eq!(
            state.lock().unwrap().active_mode,
            rhythm_core::RhythmMode::Sleep
        );
    }

    #[test]
    fn scheduled_day_to_sleep_transition_switches_mode() {
        let state = make_state();
        {
            let mut s = state.lock().unwrap();
            s.active_mode = rhythm_core::RhythmMode::Day;
            s.set_mode_transition_configs(vec![rhythm_core::ModeTransitionConfig::new(
                rhythm_core::RhythmMode::Day,
                rhythm_core::RhythmMode::Sleep,
                1_000,
            )
            .with_trigger(rhythm_core::ModeTransitionTrigger::Scheduled(
                rhythm_core::ModeTransitionTime::from_hour_minute(22, 0).unwrap(),
            ))]);
        }

        check_mode_transitions(&state, 21.9, 22.1);

        assert_eq!(
            state.lock().unwrap().active_mode,
            rhythm_core::RhythmMode::Sleep
        );
    }

    #[test]
    fn disabled_trigger_does_not_switch_mode() {
        let state = make_state();
        {
            let mut s = state.lock().unwrap();
            s.active_mode = rhythm_core::RhythmMode::Day;
            s.set_mode_transition_configs(vec![rhythm_core::ModeTransitionConfig::new(
                rhythm_core::RhythmMode::Day,
                rhythm_core::RhythmMode::Sleep,
                1_000,
            )
            .with_trigger(rhythm_core::ModeTransitionTrigger::Scheduled(
                rhythm_core::ModeTransitionTime::from_hour_minute(22, 0).unwrap(),
            ))
            .with_trigger_enabled(false)]);
        }

        check_mode_transitions(&state, 21.9, 22.1);

        assert_eq!(
            state.lock().unwrap().active_mode,
            rhythm_core::RhythmMode::Day
        );
    }

    #[test]
    fn resolved_replay_applies_missed_astronomical_dawn_transition() {
        let tz_name = "America/New_York";
        let tz = rhythm_core::Timezone::new(tz_name);
        let start_local = NaiveDate::from_ymd_opt(2026, 4, 8)
            .unwrap()
            .and_hms_opt(22, 0, 0)
            .unwrap();
        let end_local = NaiveDate::from_ymd_opt(2026, 4, 9)
            .unwrap()
            .and_hms_opt(9, 0, 0)
            .unwrap();
        let start_utc = tz.utc_datetime_from_local(start_local).unwrap();
        let end_utc = tz.utc_datetime_from_local(end_local).unwrap();

        let resolved = resolved_replayed_mode_transition(
            rhythm_core::RhythmMode::Sleep,
            start_utc,
            end_utc,
            ReplayTransitionContext {
                solar: SolarTriggerContext {
                    solar_noon: 12.5,
                    latitude: Some(35.804102),
                    longitude: Some(-78.799_3),
                    timezone_name: Some(tz_name),
                },
                utc_offset: -4.0,
                configs: &rhythm_core::default_mode_transition_configs(),
            },
        );

        let transition = resolved.expect("expected replayed solar transition");
        assert_eq!(transition.to_mode, rhythm_core::RhythmMode::Day);
        assert_eq!(
            transition.trigger,
            rhythm_core::ModeTransitionTrigger::AstronomicalTwilight
        );
    }

    #[test]
    fn resolved_replay_skips_when_mode_returns_to_starting_state() {
        let tz_name = "America/New_York";
        let tz = rhythm_core::Timezone::new(tz_name);
        let start_local = NaiveDate::from_ymd_opt(2026, 4, 8)
            .unwrap()
            .and_hms_opt(22, 0, 0)
            .unwrap();
        let end_local = NaiveDate::from_ymd_opt(2026, 4, 9)
            .unwrap()
            .and_hms_opt(23, 0, 0)
            .unwrap();
        let start_utc = tz.utc_datetime_from_local(start_local).unwrap();
        let end_utc = tz.utc_datetime_from_local(end_local).unwrap();

        let resolved = resolved_replayed_mode_transition(
            rhythm_core::RhythmMode::Sleep,
            start_utc,
            end_utc,
            ReplayTransitionContext {
                solar: SolarTriggerContext {
                    solar_noon: 12.5,
                    latitude: Some(35.804102),
                    longitude: Some(-78.799_3),
                    timezone_name: Some(tz_name),
                },
                utc_offset: -4.0,
                configs: &rhythm_core::default_mode_transition_configs(),
            },
        );

        assert_eq!(resolved, None);
    }

    #[test]
    fn resolved_replay_applies_missed_scheduled_transition() {
        let tz_name = "America/New_York";
        let tz = rhythm_core::Timezone::new(tz_name);
        let start_local = NaiveDate::from_ymd_opt(2026, 4, 8)
            .unwrap()
            .and_hms_opt(21, 0, 0)
            .unwrap();
        let end_local = NaiveDate::from_ymd_opt(2026, 4, 8)
            .unwrap()
            .and_hms_opt(23, 0, 0)
            .unwrap();
        let start_utc = tz.utc_datetime_from_local(start_local).unwrap();
        let end_utc = tz.utc_datetime_from_local(end_local).unwrap();

        let configs = vec![rhythm_core::ModeTransitionConfig::new(
            rhythm_core::RhythmMode::Day,
            rhythm_core::RhythmMode::Sleep,
            1_000,
        )
        .with_trigger(rhythm_core::ModeTransitionTrigger::Scheduled(
            rhythm_core::ModeTransitionTime::from_hour_minute(22, 0).unwrap(),
        ))];

        let resolved = resolved_replayed_mode_transition(
            rhythm_core::RhythmMode::Day,
            start_utc,
            end_utc,
            ReplayTransitionContext {
                solar: SolarTriggerContext {
                    solar_noon: 12.5,
                    latitude: Some(35.804102),
                    longitude: Some(-78.799_3),
                    timezone_name: Some(tz_name),
                },
                utc_offset: -4.0,
                configs: &configs,
            },
        );

        let transition = resolved.expect("expected replayed scheduled transition");
        assert_eq!(transition.to_mode, rhythm_core::RhythmMode::Sleep);
        assert_eq!(
            transition.trigger,
            rhythm_core::ModeTransitionTrigger::Scheduled(
                rhythm_core::ModeTransitionTime::from_hour_minute(22, 0).unwrap(),
            )
        );
    }

    #[test]
    fn resolved_replay_skips_disabled_transition() {
        let tz_name = "America/New_York";
        let tz = rhythm_core::Timezone::new(tz_name);
        let start_local = NaiveDate::from_ymd_opt(2026, 4, 8)
            .unwrap()
            .and_hms_opt(21, 0, 0)
            .unwrap();
        let end_local = NaiveDate::from_ymd_opt(2026, 4, 8)
            .unwrap()
            .and_hms_opt(23, 0, 0)
            .unwrap();
        let start_utc = tz.utc_datetime_from_local(start_local).unwrap();
        let end_utc = tz.utc_datetime_from_local(end_local).unwrap();

        let configs = vec![rhythm_core::ModeTransitionConfig::new(
            rhythm_core::RhythmMode::Day,
            rhythm_core::RhythmMode::Sleep,
            1_000,
        )
        .with_trigger(rhythm_core::ModeTransitionTrigger::Scheduled(
            rhythm_core::ModeTransitionTime::from_hour_minute(22, 0).unwrap(),
        ))
        .with_trigger_enabled(false)];

        let resolved = resolved_replayed_mode_transition(
            rhythm_core::RhythmMode::Day,
            start_utc,
            end_utc,
            ReplayTransitionContext {
                solar: SolarTriggerContext {
                    solar_noon: 12.5,
                    latitude: Some(35.804102),
                    longitude: Some(-78.799_3),
                    timezone_name: Some(tz_name),
                },
                utc_offset: -4.0,
                configs: &configs,
            },
        );

        assert_eq!(resolved, None);
    }

    #[test]
    fn replay_wrapper_applies_scheduled_transition_after_manual_mode_change() {
        let state = make_state();
        let now_utc = chrono::Utc::now().naive_utc();
        let start_utc = now_utc - chrono::Duration::hours(3);
        let trigger_utc = now_utc - chrono::Duration::hours(1);
        let trigger_time = rhythm_core::ModeTransitionTime::from_hour_minute(
            trigger_utc.hour() as u8,
            trigger_utc.minute() as u8,
        )
        .unwrap();
        {
            let mut s = state.lock().unwrap();
            s.active_mode = rhythm_core::RhythmMode::Day;
            s.last_active_mode_cause = rhythm_core::ModeChangeCause::Manual;
            s.last_active_mode_change_utc_ms = Some(start_utc.and_utc().timestamp_millis());
            s.set_mode_transition_configs(vec![rhythm_core::ModeTransitionConfig::new(
                rhythm_core::RhythmMode::Day,
                rhythm_core::RhythmMode::Sleep,
                1_000,
            )
            .with_trigger(rhythm_core::ModeTransitionTrigger::Scheduled(trigger_time))]);
        }

        replay_missed_mode_transitions(&state);

        assert_eq!(
            state.lock().unwrap().active_mode,
            rhythm_core::RhythmMode::Sleep
        );
    }

    #[test]
    fn replay_wrapper_preserves_manual_override_after_scheduled_transition() {
        let state = make_state();
        let now_utc = chrono::Utc::now().naive_utc();
        let start_utc = now_utc - chrono::Duration::minutes(30);
        let trigger_utc = now_utc - chrono::Duration::hours(1);
        let trigger_time = rhythm_core::ModeTransitionTime::from_hour_minute(
            trigger_utc.hour() as u8,
            trigger_utc.minute() as u8,
        )
        .unwrap();
        {
            let mut s = state.lock().unwrap();
            s.active_mode = rhythm_core::RhythmMode::Day;
            s.last_active_mode_cause = rhythm_core::ModeChangeCause::Manual;
            s.last_active_mode_change_utc_ms = Some(start_utc.and_utc().timestamp_millis());
            s.set_mode_transition_configs(vec![rhythm_core::ModeTransitionConfig::new(
                rhythm_core::RhythmMode::Day,
                rhythm_core::RhythmMode::Sleep,
                1_000,
            )
            .with_trigger(rhythm_core::ModeTransitionTrigger::Scheduled(trigger_time))]);
        }

        replay_missed_mode_transitions(&state);

        assert_eq!(
            state.lock().unwrap().active_mode,
            rhythm_core::RhythmMode::Day
        );
    }

    #[test]
    fn reserve_dispatch_slot_seeds_then_paces_future_dispatches() {
        let mut next_dispatch_at = None;

        assert_eq!(
            reserve_dispatch_slot(&mut next_dispatch_at, Duration::from_millis(25)),
            None
        );
        let first_slot = next_dispatch_at.expect("first slot should be reserved");
        assert!(first_slot > Instant::now());

        let sleep_for = reserve_dispatch_slot(&mut next_dispatch_at, Duration::from_millis(25))
            .expect("future slot should request pacing sleep");
        assert!(sleep_for <= Duration::from_millis(25));
        assert!(
            next_dispatch_at.expect("second slot should be reserved") >= first_slot,
            "successive reservations should move the slot forward"
        );
    }

    #[test]
    fn dispatch_generation_checks_light_breaker_and_generation() {
        let state = make_state();
        {
            let mut s = state.lock().unwrap();
            s.light_breaker_enabled = true;
            s.light_dispatch_generation = 7;
        }

        assert!(light_dispatch_generation_current(&state, 7));
        assert!(!light_dispatch_generation_current(&state, 6));

        {
            let mut s = state.lock().unwrap();
            s.light_breaker_enabled = false;
        }
        assert!(!light_dispatch_generation_current(&state, 7));
    }

    #[test]
    fn wait_for_node_dispatch_slot_rejects_stale_generation_without_sleeping() {
        let state = make_state();
        {
            let mut s = state.lock().unwrap();
            s.light_dispatch_generation = 3;
        }

        assert!(!wait_for_node_dispatch_slot_if_current(
            &state,
            "cmd-1",
            "room-1",
            Duration::ZERO,
            2,
        ));
        assert!(wait_for_node_dispatch_slot_if_current(
            &state,
            "cmd-1",
            "room-1",
            Duration::ZERO,
            3,
        ));
    }

    #[test]
    fn periodic_time_check_seeds_continuous_and_detects_clock_jumps() {
        let state = make_state();
        let start = Instant::now();

        assert_eq!(
            advance_periodic_time_check(&state, 23.5, -4.0, start),
            PeriodicTimeCheckResult::Seeded
        );
        assert_eq!(
            advance_periodic_time_check(&state, 0.5, -4.0, start + Duration::from_secs(60 * 60),),
            PeriodicTimeCheckResult::Continuous { last_hour: 23.5 }
        );

        match advance_periodic_time_check(
            &state,
            12.0,
            -4.0,
            start + Duration::from_secs(2 * 60 * 60),
        ) {
            PeriodicTimeCheckResult::Discontinuous {
                last_hour,
                adjusted_delta_hours,
                expected_delta_hours,
            } => {
                assert_eq!(last_hour, 0.5);
                assert!(adjusted_delta_hours > 10.0);
                assert!((expected_delta_hours - 1.0).abs() < 0.01);
            }
            other => panic!("expected discontinuity, got {other:?}"),
        }
    }

    #[test]
    fn adjusted_local_hour_delta_picks_wraparound_delta_closest_to_elapsed_time() {
        assert!((adjusted_local_hour_delta(23.75, 0.25, 0.5) - 0.5).abs() < 0.001);
        assert!((adjusted_local_hour_delta(0.25, 23.75, -0.5) + 0.5).abs() < 0.001);
        assert!((adjusted_local_hour_delta(8.0, 11.0, 3.0) - 3.0).abs() < 0.001);
    }

    #[test]
    fn fallback_solar_trigger_hour_covers_manual_scheduled_and_twilight() {
        let scheduled = rhythm_core::ModeTransitionTime::from_hour_minute(6, 30).unwrap();

        assert_eq!(
            fallback_solar_trigger_hour(
                rhythm_core::ModeTransitionTrigger::Manual,
                rhythm_core::RhythmMode::Day,
                6.0,
                18.0,
            ),
            None
        );
        assert_eq!(
            fallback_solar_trigger_hour(
                rhythm_core::ModeTransitionTrigger::Scheduled(scheduled),
                rhythm_core::RhythmMode::Day,
                6.0,
                18.0,
            ),
            Some(6.5)
        );
        assert_eq!(
            fallback_solar_trigger_hour(
                rhythm_core::ModeTransitionTrigger::Sunrise,
                rhythm_core::RhythmMode::Day,
                6.0,
                18.0,
            ),
            Some(6.0)
        );
        assert_eq!(
            fallback_solar_trigger_hour(
                rhythm_core::ModeTransitionTrigger::Sunset,
                rhythm_core::RhythmMode::Sleep,
                6.0,
                18.0,
            ),
            Some(18.0)
        );
        assert_eq!(
            fallback_solar_trigger_hour(
                rhythm_core::ModeTransitionTrigger::CivilTwilight,
                rhythm_core::RhythmMode::Day,
                6.0,
                18.0,
            ),
            Some(5.5)
        );
        assert_eq!(
            fallback_solar_trigger_hour(
                rhythm_core::ModeTransitionTrigger::NauticalTwilight,
                rhythm_core::RhythmMode::Sleep,
                6.0,
                18.0,
            ),
            Some(19.0)
        );
        assert_eq!(
            fallback_solar_trigger_hour(
                rhythm_core::ModeTransitionTrigger::AstronomicalTwilight,
                rhythm_core::RhythmMode::Day,
                0.5,
                18.0,
            ),
            Some(23.0)
        );
    }

    #[test]
    fn trigger_hour_uses_fallback_when_location_or_timezone_is_missing() {
        let date = NaiveDate::from_ymd_opt(2026, 6, 1).unwrap();
        let ctx = SolarTriggerContext {
            solar_noon: 13.0,
            latitude: Some(35.0),
            longitude: None,
            timezone_name: Some("America/New_York"),
        };

        assert_eq!(
            trigger_hour_for_local_date(
                rhythm_core::ModeTransitionTrigger::Sunrise,
                rhythm_core::RhythmMode::Day,
                ctx,
                date,
            ),
            Some(rhythm_core::config::FALLBACK_SUNRISE_HOUR)
        );
        assert_eq!(
            trigger_hour(
                rhythm_core::ModeTransitionTrigger::Sunset,
                rhythm_core::RhythmMode::Sleep,
                SolarTriggerContext {
                    solar_noon: 12.0,
                    latitude: None,
                    longitude: None,
                    timezone_name: None,
                },
            ),
            Some(rhythm_core::config::FALLBACK_SUNSET_HOUR)
        );
    }

    #[test]
    fn replay_keeps_midnight_crossing_offset_attached_to_source_event_date() {
        let date = NaiveDate::from_ymd_opt(2026, 6, 2).unwrap();
        let trigger = rhythm_core::ModeTransitionTrigger::Sunrise
            .with_solar_offset(-720)
            .unwrap();
        let solar = SolarTriggerContext {
            solar_noon: 12.5,
            latitude: Some(35.804102),
            longitude: Some(-78.799_3),
            timezone_name: Some("America/New_York"),
        };
        let unwrapped = trigger_hour_for_source_date_unwrapped(
            trigger,
            rhythm_core::RhythmMode::Day,
            solar,
            date,
        )
        .unwrap();
        assert!(unwrapped < 0.0);
        let target_hour =
            trigger_hour_for_local_date(trigger, rhythm_core::RhythmMode::Day, solar, date)
                .unwrap();
        let next_source_unwrapped = trigger_hour_for_source_date_unwrapped(
            trigger,
            rhythm_core::RhythmMode::Day,
            solar,
            date.succ_opt().unwrap(),
        )
        .unwrap();
        assert!(
            (target_hour - next_source_unwrapped.rem_euclid(24.0)).abs() < 0.001,
            "the occurrence on June 2 must remain anchored to the June 3 sunrise"
        );

        let config = rhythm_core::ModeTransitionConfig::new(
            rhythm_core::RhythmMode::Sleep,
            rhythm_core::RhythmMode::Day,
            1_000,
        )
        .with_id("wake")
        .with_trigger(trigger);
        let start_local = NaiveDate::from_ymd_opt(2026, 6, 1)
            .unwrap()
            .and_hms_opt(16, 0, 0)
            .unwrap();
        let end_local = start_local + chrono::Duration::hours(6);
        let timezone = rhythm_core::Timezone::new("America/New_York");
        let start = timezone.utc_datetime_from_local(start_local).unwrap();
        let end = timezone.utc_datetime_from_local(end_local).unwrap();
        let resolved = resolved_replayed_mode_transition(
            rhythm_core::RhythmMode::Sleep,
            start,
            end,
            ReplayTransitionContext {
                solar,
                utc_offset: -4.0,
                configs: &[config],
            },
        );
        assert_eq!(resolved.map(|value| value.id), Some("wake".to_string()));
    }

    #[test]
    fn solar_offsets_use_elapsed_time_and_adjacent_source_dates_across_dst() {
        let solar = SolarTriggerContext {
            solar_noon: 12.5,
            latitude: Some(35.804102),
            longitude: Some(-78.799_3),
            timezone_name: Some("America/New_York"),
        };
        let timezone = rhythm_core::Timezone::new("America/New_York");

        // Spring-forward happens on 2026-03-08. Twelve elapsed hours after
        // the March 7 sunset spans thirteen local wall-clock hours.
        let spring_source = NaiveDate::from_ymd_opt(2026, 3, 7).unwrap();
        let spring_trigger = rhythm_core::ModeTransitionTrigger::Sunset
            .with_solar_offset(720)
            .unwrap();
        let spring = resolved_trigger_occurrence_for_source_date(
            spring_trigger,
            rhythm_core::RhythmMode::Sleep,
            solar,
            spring_source,
        )
        .unwrap();
        let spring_sunset = rhythm_core::calculate_sun_event_times(
            solar.latitude.unwrap(),
            solar.longitude.unwrap(),
            2026,
            3,
            7,
            &timezone,
        )
        .sunset
        .unwrap();
        let spring_anchor_local = spring_source.and_hms_opt(0, 0, 0).unwrap()
            + chrono::Duration::milliseconds((spring_sunset * 3_600_000.0).round() as i64);
        let spring_anchor_utc = timezone
            .utc_datetime_from_local(spring_anchor_local)
            .unwrap();
        assert_eq!(
            spring.utc.unwrap() - spring_anchor_utc,
            chrono::Duration::hours(12)
        );
        assert_eq!(spring.local.date(), spring_source.succ_opt().unwrap());
        assert_eq!(
            spring.local - spring_anchor_local,
            chrono::Duration::hours(13)
        );
        let spring_target_hour = trigger_hour_for_local_date(
            spring_trigger,
            rhythm_core::RhythmMode::Sleep,
            solar,
            spring.local.date(),
        )
        .unwrap();
        assert!(
            (spring_target_hour - spring.local.time().num_seconds_from_midnight() as f32 / 3600.0)
                .abs()
                < 0.001
        );

        // Fall-back happens on 2026-11-01. Twelve elapsed hours before that
        // morning sunrise spans only eleven local wall-clock hours and lands
        // on the preceding source-adjacent date.
        let fall_source = NaiveDate::from_ymd_opt(2026, 11, 1).unwrap();
        let fall_trigger = rhythm_core::ModeTransitionTrigger::Sunrise
            .with_solar_offset(-720)
            .unwrap();
        let fall = resolved_trigger_occurrence_for_source_date(
            fall_trigger,
            rhythm_core::RhythmMode::Day,
            solar,
            fall_source,
        )
        .unwrap();
        let fall_sunrise = rhythm_core::calculate_sun_event_times(
            solar.latitude.unwrap(),
            solar.longitude.unwrap(),
            2026,
            11,
            1,
            &timezone,
        )
        .sunrise
        .unwrap();
        let fall_anchor_local = fall_source.and_hms_opt(0, 0, 0).unwrap()
            + chrono::Duration::milliseconds((fall_sunrise * 3_600_000.0).round() as i64);
        let fall_anchor_utc = timezone.utc_datetime_from_local(fall_anchor_local).unwrap();
        assert_eq!(
            fall_anchor_utc - fall.utc.unwrap(),
            chrono::Duration::hours(12)
        );
        assert_eq!(fall.local.date(), fall_source.pred_opt().unwrap());
        assert_eq!(fall_anchor_local - fall.local, chrono::Duration::hours(11));
        let fall_target_hour = trigger_hour_for_local_date(
            fall_trigger,
            rhythm_core::RhythmMode::Day,
            solar,
            fall.local.date(),
        )
        .unwrap();
        assert!(
            (fall_target_hour - fall.local.time().num_seconds_from_midnight() as f32 / 3600.0)
                .abs()
                < 0.001
        );
    }

    #[test]
    fn restart_replay_uses_dst_adjusted_solar_offset_instant() {
        let solar = SolarTriggerContext {
            solar_noon: 12.5,
            latitude: Some(35.804102),
            longitude: Some(-78.799_3),
            timezone_name: Some("America/New_York"),
        };
        let trigger = rhythm_core::ModeTransitionTrigger::Sunset
            .with_solar_offset(720)
            .unwrap();
        let config = rhythm_core::ModeTransitionConfig::new(
            rhythm_core::RhythmMode::Day,
            rhythm_core::RhythmMode::Sleep,
            1_000,
        )
        .with_id("spring-sleep")
        .with_trigger(trigger);
        let occurrence = resolved_trigger_occurrence_for_source_date(
            trigger,
            rhythm_core::RhythmMode::Sleep,
            solar,
            NaiveDate::from_ymd_opt(2026, 3, 7).unwrap(),
        )
        .unwrap();
        let event_utc = occurrence.utc.unwrap();

        let resolved = resolved_replayed_mode_transition(
            rhythm_core::RhythmMode::Day,
            event_utc - chrono::Duration::minutes(30),
            event_utc + chrono::Duration::minutes(30),
            ReplayTransitionContext {
                solar,
                utc_offset: -5.0,
                configs: &[config],
            },
        );

        assert_eq!(
            resolved.map(|value| value.id),
            Some("spring-sleep".to_string())
        );
    }

    #[test]
    fn nonzero_solar_offset_waits_for_location_and_timezone() {
        let trigger = rhythm_core::ModeTransitionTrigger::Sunset
            .with_solar_offset(30)
            .unwrap();
        let date = NaiveDate::from_ymd_opt(2026, 6, 2).unwrap();
        assert_eq!(
            trigger_hour_for_local_date(
                trigger,
                rhythm_core::RhythmMode::Sleep,
                SolarTriggerContext {
                    solar_noon: 12.0,
                    latitude: None,
                    longitude: None,
                    timezone_name: None,
                },
                date,
            ),
            None
        );
    }

    #[test]
    fn polar_missing_events_stay_unavailable_and_resume_on_a_resolvable_date() {
        let ctx = SolarTriggerContext {
            solar_noon: 12.0,
            latitude: Some(72.0),
            longitude: Some(15.0),
            timezone_name: Some("Europe/Oslo"),
        };
        let polar_night = NaiveDate::from_ymd_opt(2026, 12, 21).unwrap();
        let polar_day = NaiveDate::from_ymd_opt(2026, 6, 21).unwrap();
        let resumed = NaiveDate::from_ymd_opt(2026, 3, 20).unwrap();

        assert_eq!(
            trigger_hour_for_source_date_unwrapped(
                rhythm_core::ModeTransitionTrigger::Sunrise
                    .with_solar_offset(30)
                    .unwrap(),
                rhythm_core::RhythmMode::Day,
                ctx,
                polar_night,
            ),
            None
        );
        assert_eq!(
            trigger_hour_for_source_date_unwrapped(
                rhythm_core::ModeTransitionTrigger::Sunset
                    .with_solar_offset(-30)
                    .unwrap(),
                rhythm_core::RhythmMode::Sleep,
                ctx,
                polar_day,
            ),
            None
        );
        assert!(trigger_hour_for_source_date_unwrapped(
            rhythm_core::ModeTransitionTrigger::Sunrise
                .with_solar_offset(30)
                .unwrap(),
            rhythm_core::RhythmMode::Day,
            ctx,
            resumed,
        )
        .is_some());
        assert!(trigger_hour_for_source_date_unwrapped(
            rhythm_core::ModeTransitionTrigger::Sunset
                .with_solar_offset(-30)
                .unwrap(),
            rhythm_core::RhythmMode::Sleep,
            ctx,
            resumed,
        )
        .is_some());
    }

    #[test]
    fn local_and_utc_datetime_conversions_use_timezone_or_fixed_offset() {
        let utc = NaiveDate::from_ymd_opt(2026, 1, 15)
            .unwrap()
            .and_hms_opt(12, 0, 0)
            .unwrap();

        let fixed_local = local_datetime_from_utc(utc, -5.0, None);
        assert_eq!(fixed_local.hour(), 7);
        assert_eq!(utc_datetime_from_local(fixed_local, -5.0, None), Some(utc));

        let new_york_local = local_datetime_from_utc(utc, 0.0, Some("America/New_York"));
        assert_eq!(new_york_local.hour(), 7);
        assert_eq!(
            utc_datetime_from_local(new_york_local, 0.0, Some("America/New_York")),
            Some(utc)
        );
    }

    #[test]
    fn named_schedule_clock_trigger_updates_only_its_members() {
        let state = make_state();
        let runtime = runtime_with_rooms(&["outdoor", "manual"]);
        install_runtime(&state, runtime.clone());
        crate::commands::do_light_schedules_set(
            &state,
            vec![rhythm_core::LightScheduleConfig {
                id: "outdoor".to_string(),
                name: "Outdoor".to_string(),
                enabled: true,
                active_mode: rhythm_core::RhythmMode::Day,
                transitions: vec![rhythm_core::ModeTransitionConfig {
                    id: "outdoor-sleep".to_string(),
                    label: "Outdoor sleep".to_string(),
                    from_mode: rhythm_core::RhythmMode::Day,
                    to_mode: rhythm_core::RhythmMode::Sleep,
                    trigger: rhythm_core::ModeTransitionTrigger::Scheduled(
                        rhythm_core::ModeTransitionTime::from_hour_minute(23, 30).unwrap(),
                    ),
                    trigger_enabled: true,
                    duration_ms: rhythm_core::TimerSetting::Fixed { value: 0 },
                }],
            }],
        )
        .unwrap();
        crate::commands::do_light_schedule_assignment_set(
            &state,
            "outdoor",
            Some("outdoor"),
            false,
        )
        .unwrap();
        crate::commands::do_light_schedule_assignment_set(&state, "manual", None, false).unwrap();

        check_light_schedule_transitions(&state, 23.4, 23.6);

        assert_eq!(
            state
                .lock()
                .unwrap()
                .light_schedules
                .get("outdoor")
                .unwrap()
                .active_mode,
            rhythm_core::RhythmMode::Day
        );
        let outdoor = runtime.engine_node_snapshot("outdoor").unwrap();
        assert_eq!(
            outdoor
                .profile_settings
                .light_schedule
                .as_ref()
                .and_then(rhythm_core::LightScheduleAssignment::active_mode),
            Some(rhythm_core::RhythmMode::Sleep)
        );
        let manual = runtime.engine_node_snapshot("manual").unwrap();
        assert!(matches!(
            manual.profile_settings.light_schedule,
            Some(rhythm_core::LightScheduleAssignment::Unscheduled {
                active_mode: rhythm_core::RhythmMode::Day
            })
        ));
    }

    fn install_exact_interval_schedule(
        state: &SharedState,
        trigger: rhythm_core::ModeTransitionTrigger,
        from_mode: rhythm_core::RhythmMode,
        to_mode: rhythm_core::RhythmMode,
    ) -> Arc<dyn RuntimeHandle> {
        let runtime = runtime_with_rooms(&["target"]);
        install_runtime(state, runtime.clone());
        {
            let mut app = state.lock().unwrap();
            app.latitude = Some(35.804102);
            app.longitude = Some(-78.799_3);
            app.timezone_name = Some("America/New_York".to_string());
            app.utc_offset_hours = -5.0;
        }
        crate::commands::do_light_schedules_set(
            state,
            vec![rhythm_core::LightScheduleConfig {
                id: "exact".to_string(),
                name: "Exact".to_string(),
                enabled: true,
                active_mode: from_mode,
                transitions: vec![
                    rhythm_core::ModeTransitionConfig::new(from_mode, to_mode, 0)
                        .with_id("boundary")
                        .with_trigger(trigger),
                ],
            }],
        )
        .unwrap();
        crate::commands::do_light_schedule_assignment_set(state, "target", Some("exact"), false)
            .unwrap();
        runtime
    }

    fn assigned_mode(runtime: &Arc<dyn RuntimeHandle>) -> rhythm_core::RhythmMode {
        runtime
            .engine_effective_node_snapshot("target")
            .unwrap()
            .profile_settings
            .light_schedule
            .as_ref()
            .and_then(rhythm_core::LightScheduleAssignment::active_mode)
            .unwrap()
    }

    #[test]
    fn named_schedule_fall_back_fires_only_at_the_exact_solar_occurrence() {
        let state = make_state();
        let trigger = rhythm_core::ModeTransitionTrigger::Sunrise
            .with_solar_offset(-300)
            .unwrap();
        let runtime = install_exact_interval_schedule(
            &state,
            trigger,
            rhythm_core::RhythmMode::Sleep,
            rhythm_core::RhythmMode::Day,
        );
        let solar = SolarTriggerContext {
            solar_noon: state.lock().unwrap().solar_noon_hour(),
            latitude: Some(35.804102),
            longitude: Some(-78.799_3),
            timezone_name: Some("America/New_York"),
        };
        let occurrence = resolved_trigger_occurrence_for_source_date(
            trigger,
            rhythm_core::RhythmMode::Day,
            solar,
            NaiveDate::from_ymd_opt(2026, 11, 1).unwrap(),
        )
        .unwrap();
        let event_utc = occurrence.utc.unwrap();
        let first_repeated_hour_utc = rhythm_core::Timezone::new("America/New_York")
            .earliest_utc_datetime_from_local(occurrence.local)
            .unwrap();

        assert_eq!(occurrence.local.hour(), 1);
        assert_eq!(
            event_utc - first_repeated_hour_utc,
            chrono::Duration::hours(1)
        );

        check_light_schedule_transitions_between(
            &state,
            first_repeated_hour_utc - chrono::Duration::minutes(1),
            first_repeated_hour_utc + chrono::Duration::minutes(1),
        );
        assert_eq!(assigned_mode(&runtime), rhythm_core::RhythmMode::Sleep);

        check_light_schedule_transitions_between(
            &state,
            event_utc - chrono::Duration::minutes(1),
            event_utc + chrono::Duration::minutes(1),
        );
        assert_eq!(assigned_mode(&runtime), rhythm_core::RhythmMode::Day);
    }

    #[test]
    fn named_schedule_skips_nonexistent_spring_forward_wall_time() {
        let state = make_state();
        let trigger = rhythm_core::ModeTransitionTrigger::Scheduled(
            rhythm_core::ModeTransitionTime::from_hour_minute(2, 30).unwrap(),
        );
        let runtime = install_exact_interval_schedule(
            &state,
            trigger,
            rhythm_core::RhythmMode::Sleep,
            rhythm_core::RhythmMode::Day,
        );

        check_light_schedule_transitions_between(
            &state,
            NaiveDate::from_ymd_opt(2026, 3, 8)
                .unwrap()
                .and_hms_opt(6, 0, 0)
                .unwrap(),
            NaiveDate::from_ymd_opt(2026, 3, 8)
                .unwrap()
                .and_hms_opt(8, 0, 0)
                .unwrap(),
        );

        assert_eq!(assigned_mode(&runtime), rhythm_core::RhythmMode::Sleep);
    }

    #[test]
    fn named_schedule_uses_next_day_for_after_midnight_solar_offset() {
        let state = make_state();
        let trigger = rhythm_core::ModeTransitionTrigger::Sunset
            .with_solar_offset(360)
            .unwrap();
        let runtime = install_exact_interval_schedule(
            &state,
            trigger,
            rhythm_core::RhythmMode::Day,
            rhythm_core::RhythmMode::Sleep,
        );
        let solar = SolarTriggerContext {
            solar_noon: state.lock().unwrap().solar_noon_hour(),
            latitude: Some(35.804102),
            longitude: Some(-78.799_3),
            timezone_name: Some("America/New_York"),
        };
        let source_date = NaiveDate::from_ymd_opt(2026, 6, 1).unwrap();
        let occurrence = resolved_trigger_occurrence_for_source_date(
            trigger,
            rhythm_core::RhythmMode::Sleep,
            solar,
            source_date,
        )
        .unwrap();
        let event_utc = occurrence.utc.unwrap();

        assert_eq!(occurrence.local.date(), source_date.succ_opt().unwrap());
        check_light_schedule_transitions_between(
            &state,
            event_utc - chrono::Duration::minutes(1),
            event_utc + chrono::Duration::minutes(1),
        );
        assert_eq!(assigned_mode(&runtime), rhythm_core::RhythmMode::Sleep);
    }

    #[test]
    fn named_schedule_offsets_cross_independently_per_root() {
        let state = make_state();
        let runtime = runtime_with_rooms(&["early", "late"]);
        install_runtime(&state, runtime.clone());
        {
            let mut app = state.lock().unwrap();
            app.latitude = Some(35.804102);
            app.longitude = Some(-78.799_3);
            app.timezone_name = Some("America/New_York".to_string());
        }
        crate::commands::do_light_schedules_set(
            &state,
            vec![rhythm_core::LightScheduleConfig {
                id: "outdoor".to_string(),
                name: "Outdoor".to_string(),
                enabled: true,
                active_mode: rhythm_core::RhythmMode::Day,
                transitions: vec![rhythm_core::ModeTransitionConfig::new(
                    rhythm_core::RhythmMode::Day,
                    rhythm_core::RhythmMode::Sleep,
                    0,
                )
                .with_id("sleep")
                .with_trigger(rhythm_core::ModeTransitionTrigger::Sunset)],
            }],
        )
        .unwrap();
        for node_id in ["early", "late"] {
            crate::commands::do_light_schedule_assignment_set(
                &state,
                node_id,
                Some("outdoor"),
                false,
            )
            .unwrap();
        }
        for (node_id, offset) in [("early", -30), ("late", 30)] {
            crate::commands::do_light_schedule_override_set(
                &state,
                node_id,
                "outdoor",
                Some(rhythm_core::LightScheduleOverride {
                    transitions: std::collections::BTreeMap::from([(
                        "sleep".to_string(),
                        rhythm_core::ModeTransitionOverride {
                            trigger: rhythm_core::ModeTransitionTriggerOverride {
                                offset_minutes: Some(offset),
                                ..Default::default()
                            },
                            ..Default::default()
                        },
                    )]),
                }),
                None,
                None,
                false,
            )
            .unwrap();
        }
        let solar = SolarTriggerContext {
            solar_noon: state.lock().unwrap().solar_noon_hour(),
            latitude: Some(35.804102),
            longitude: Some(-78.799_3),
            timezone_name: Some("America/New_York"),
        };
        let sunset = trigger_hour(
            rhythm_core::ModeTransitionTrigger::Sunset,
            rhythm_core::RhythmMode::Sleep,
            solar,
        )
        .unwrap();

        check_light_schedule_transitions(&state, sunset - 0.6, sunset - 0.4);
        let early = runtime.engine_node_snapshot("early").unwrap();
        let late = runtime.engine_node_snapshot("late").unwrap();
        assert_eq!(
            early
                .profile_settings
                .light_schedule
                .as_ref()
                .and_then(rhythm_core::LightScheduleAssignment::active_mode),
            Some(rhythm_core::RhythmMode::Sleep)
        );
        assert_eq!(
            late.profile_settings
                .light_schedule
                .as_ref()
                .and_then(rhythm_core::LightScheduleAssignment::active_mode),
            Some(rhythm_core::RhythmMode::Day)
        );

        check_light_schedule_transitions(&state, sunset + 0.4, sunset + 0.6);
        assert_eq!(
            runtime
                .engine_node_snapshot("late")
                .unwrap()
                .profile_settings
                .light_schedule
                .as_ref()
                .and_then(rhythm_core::LightScheduleAssignment::active_mode),
            Some(rhythm_core::RhythmMode::Sleep)
        );
    }

    #[test]
    fn nested_room_override_isolated_then_reset_follows_parent_boundary() {
        let state = make_state();
        let runtime = runtime_with_nested_rooms();
        install_runtime(&state, runtime.clone());
        crate::commands::do_light_schedules_set(
            &state,
            vec![rhythm_core::LightScheduleConfig {
                id: "outdoor".to_string(),
                name: "Outdoor".to_string(),
                enabled: true,
                active_mode: rhythm_core::RhythmMode::Day,
                transitions: vec![rhythm_core::ModeTransitionConfig {
                    id: "sleep".to_string(),
                    label: "Sleep".to_string(),
                    from_mode: rhythm_core::RhythmMode::Day,
                    to_mode: rhythm_core::RhythmMode::Sleep,
                    trigger: rhythm_core::ModeTransitionTrigger::Scheduled(
                        rhythm_core::ModeTransitionTime::from_hour_minute(22, 0).unwrap(),
                    ),
                    trigger_enabled: true,
                    duration_ms: rhythm_core::TimerSetting::Fixed { value: 0 },
                }],
            }],
        )
        .unwrap();
        crate::commands::do_light_schedule_assignment_set(&state, "parent", Some("outdoor"), false)
            .unwrap();
        crate::commands::do_light_schedule_override_set(
            &state,
            "child",
            "outdoor",
            Some(rhythm_core::LightScheduleOverride {
                transitions: std::collections::BTreeMap::from([(
                    "sleep".to_string(),
                    rhythm_core::ModeTransitionOverride {
                        trigger: rhythm_core::ModeTransitionTriggerOverride {
                            kind: Some(rhythm_core::ModeTransitionTriggerType::Scheduled),
                            time: Some(
                                rhythm_core::ModeTransitionTime::from_hour_minute(23, 0).unwrap(),
                            ),
                            ..Default::default()
                        },
                        ..Default::default()
                    },
                )]),
            }),
            None,
            None,
            false,
        )
        .unwrap();

        check_light_schedule_transitions(&state, 21.9, 22.1);

        let parent = runtime.engine_effective_node_snapshot("parent").unwrap();
        let child = runtime.engine_effective_node_snapshot("child").unwrap();
        assert_eq!(
            parent
                .profile_settings
                .light_schedule
                .as_ref()
                .and_then(rhythm_core::LightScheduleAssignment::active_mode),
            Some(rhythm_core::RhythmMode::Sleep)
        );
        assert_eq!(
            child
                .profile_settings
                .light_schedule
                .as_ref()
                .and_then(rhythm_core::LightScheduleAssignment::active_mode),
            Some(rhythm_core::RhythmMode::Day),
            "the parent boundary must not consume the child override scope"
        );

        check_light_schedule_transitions(&state, 22.9, 23.1);
        assert_eq!(
            runtime
                .engine_effective_node_snapshot("child")
                .unwrap()
                .profile_settings
                .light_schedule
                .as_ref()
                .and_then(rhythm_core::LightScheduleAssignment::active_mode),
            Some(rhythm_core::RhythmMode::Sleep)
        );

        crate::commands::do_light_schedule_override_set(
            &state, "child", "outdoor", None, None, None, false,
        )
        .unwrap();
        let raw_child = runtime.engine_node_snapshot("child").unwrap();
        assert!(raw_child
            .profile_settings
            .light_schedule_overrides
            .is_empty());
        assert!(raw_child.profile_settings.light_schedule_modes.is_empty());
        assert_eq!(
            runtime
                .engine_effective_node_snapshot("child")
                .unwrap()
                .profile_settings
                .light_schedule
                .as_ref()
                .and_then(rhythm_core::LightScheduleAssignment::active_mode),
            Some(rhythm_core::RhythmMode::Sleep),
            "resetting the child override must reveal the parent mode"
        );
    }

    #[test]
    fn registry_edit_preserves_inherited_assignment_authority() {
        let state = make_state();
        let runtime = runtime_with_nested_rooms();
        install_runtime(&state, runtime.clone());
        let schedule = |active_mode| rhythm_core::LightScheduleConfig {
            id: "outdoor".to_string(),
            name: "Outdoor".to_string(),
            enabled: true,
            active_mode,
            transitions: vec![rhythm_core::ModeTransitionConfig {
                id: "sleep".to_string(),
                label: "Sleep".to_string(),
                from_mode: rhythm_core::RhythmMode::Day,
                to_mode: rhythm_core::RhythmMode::Sleep,
                trigger: rhythm_core::ModeTransitionTrigger::Scheduled(
                    rhythm_core::ModeTransitionTime::from_hour_minute(22, 0).unwrap(),
                ),
                trigger_enabled: true,
                duration_ms: rhythm_core::TimerSetting::Fixed { value: 0 },
            }],
        };
        crate::commands::do_light_schedules_set(
            &state,
            vec![schedule(rhythm_core::RhythmMode::Day)],
        )
        .unwrap();
        crate::commands::do_light_schedule_assignment_set(&state, "parent", Some("outdoor"), false)
            .unwrap();

        crate::commands::do_light_schedules_set(
            &state,
            vec![schedule(rhythm_core::RhythmMode::Sleep)],
        )
        .unwrap();

        let raw_child = runtime.engine_node_snapshot("child").unwrap();
        assert!(raw_child.profile_settings.light_schedule.is_none());
        assert!(raw_child.profile_settings.light_schedule_modes.is_empty());
        assert_eq!(
            runtime
                .engine_node_snapshot("parent")
                .unwrap()
                .profile_settings
                .light_schedule
                .as_ref()
                .and_then(rhythm_core::LightScheduleAssignment::active_mode),
            Some(rhythm_core::RhythmMode::Day),
            "a registry edit must not act like an explicit mode transition"
        );
        assert_eq!(
            runtime
                .engine_effective_node_snapshot("child")
                .unwrap()
                .profile_settings
                .light_schedule
                .as_ref()
                .and_then(rhythm_core::LightScheduleAssignment::active_mode),
            Some(rhythm_core::RhythmMode::Day),
            "the inheriting child must keep the parent's materialized mode"
        );
    }

    #[test]
    fn schedule_level_action_updates_inherited_override_mode_without_pinning_assignment() {
        let state = make_state();
        let runtime = runtime_with_nested_rooms();
        install_runtime(&state, runtime.clone());
        crate::commands::do_light_schedules_set(
            &state,
            vec![rhythm_core::LightScheduleConfig {
                id: "outdoor".to_string(),
                name: "Outdoor".to_string(),
                enabled: true,
                active_mode: rhythm_core::RhythmMode::Day,
                transitions: vec![rhythm_core::ModeTransitionConfig::new(
                    rhythm_core::RhythmMode::Day,
                    rhythm_core::RhythmMode::Sleep,
                    0,
                )
                .with_id("sleep")],
            }],
        )
        .unwrap();
        crate::commands::do_light_schedule_assignment_set(&state, "parent", Some("outdoor"), false)
            .unwrap();
        crate::commands::do_light_schedule_override_set(
            &state,
            "child",
            "outdoor",
            Some(rhythm_core::LightScheduleOverride {
                transitions: std::collections::BTreeMap::from([(
                    "sleep".to_string(),
                    rhythm_core::ModeTransitionOverride {
                        trigger_enabled: Some(false),
                        ..Default::default()
                    },
                )]),
            }),
            None,
            None,
            false,
        )
        .unwrap();

        crate::commands::do_set_light_schedule_mode(
            &state,
            "outdoor",
            rhythm_core::RhythmMode::Sleep,
            &crate::topology::ModeTransitionSelection::None,
        )
        .unwrap();

        let raw_child = runtime.engine_node_snapshot("child").unwrap();
        assert!(raw_child.profile_settings.light_schedule.is_none());
        assert_eq!(
            raw_child
                .profile_settings
                .light_schedule_modes
                .get("outdoor"),
            Some(&rhythm_core::RhythmMode::Sleep)
        );
        assert_eq!(
            runtime
                .engine_effective_node_snapshot("child")
                .unwrap()
                .profile_settings
                .light_schedule
                .as_ref()
                .and_then(rhythm_core::LightScheduleAssignment::active_mode),
            Some(rhythm_core::RhythmMode::Sleep)
        );
    }

    #[test]
    fn named_schedule_pre_tick_reconcile_preserves_persisted_root_mode() {
        let state = make_state();
        let runtime = runtime_with_rooms(&["outdoor"]);
        install_runtime(&state, runtime.clone());
        crate::commands::do_light_schedules_set(
            &state,
            vec![rhythm_core::LightScheduleConfig {
                id: "outdoor".to_string(),
                name: "Outdoor".to_string(),
                enabled: true,
                active_mode: rhythm_core::RhythmMode::Day,
                transitions: vec![rhythm_core::ModeTransitionConfig::new(
                    rhythm_core::RhythmMode::Day,
                    rhythm_core::RhythmMode::Sleep,
                    0,
                )
                .with_id("sleep")],
            }],
        )
        .unwrap();
        crate::commands::do_light_schedule_assignment_set(
            &state,
            "outdoor",
            Some("outdoor"),
            false,
        )
        .unwrap();
        crate::commands::do_trigger_light_schedule_transition_for_node(
            &state, "outdoor", "outdoor", "sleep",
        )
        .unwrap();
        assert_eq!(
            state.lock().unwrap().light_schedules["outdoor"].active_mode,
            rhythm_core::RhythmMode::Day
        );

        assert!(
            crate::commands::reconcile_room_schedule_before_tick(&state, "outdoor", 14.0)
                .unwrap()
                .is_none()
        );
        let snapshot = runtime.engine_node_snapshot("outdoor").unwrap();
        assert!(matches!(
            snapshot.profile_settings.light_schedule,
            Some(rhythm_core::LightScheduleAssignment::Named {
                active_mode: rhythm_core::RhythmMode::Sleep,
                ..
            })
        ));
    }

    #[test]
    fn named_schedule_replays_latest_boundary_after_cold_start() {
        let state = make_state();
        let runtime = runtime_with_rooms(&["outdoor"]);
        install_runtime(&state, runtime.clone());
        let scheduled = |id: &str,
                         from_mode: rhythm_core::RhythmMode,
                         to_mode: rhythm_core::RhythmMode,
                         hour,
                         minute| rhythm_core::ModeTransitionConfig {
            id: id.to_string(),
            label: id.to_string(),
            from_mode,
            to_mode,
            trigger: rhythm_core::ModeTransitionTrigger::Scheduled(
                rhythm_core::ModeTransitionTime::from_hour_minute(hour, minute).unwrap(),
            ),
            trigger_enabled: true,
            duration_ms: rhythm_core::TimerSetting::Fixed { value: 0 },
        };
        crate::commands::do_light_schedules_set(
            &state,
            vec![rhythm_core::LightScheduleConfig {
                id: "outdoor".to_string(),
                name: "Outdoor".to_string(),
                enabled: true,
                active_mode: rhythm_core::RhythmMode::Day,
                transitions: vec![
                    scheduled(
                        "outdoor-day",
                        rhythm_core::RhythmMode::Sleep,
                        rhythm_core::RhythmMode::Day,
                        6,
                        0,
                    ),
                    scheduled(
                        "outdoor-sleep",
                        rhythm_core::RhythmMode::Day,
                        rhythm_core::RhythmMode::Sleep,
                        23,
                        30,
                    ),
                ],
            }],
        )
        .unwrap();
        crate::commands::do_light_schedule_assignment_set(
            &state,
            "outdoor",
            Some("outdoor"),
            false,
        )
        .unwrap();

        reconcile_light_schedule_transitions(
            &state,
            NaiveDate::from_ymd_opt(2026, 1, 2)
                .unwrap()
                .and_hms_opt(0, 30, 0)
                .unwrap(),
        );

        assert_eq!(
            state
                .lock()
                .unwrap()
                .light_schedules
                .get("outdoor")
                .unwrap()
                .active_mode,
            rhythm_core::RhythmMode::Day
        );
        assert!(matches!(
            runtime
                .engine_node_snapshot("outdoor")
                .unwrap()
                .profile_settings
                .light_schedule,
            Some(rhythm_core::LightScheduleAssignment::Named {
                active_mode: rhythm_core::RhythmMode::Sleep,
                ..
            })
        ));
    }

    #[test]
    fn named_schedule_reconcile_waits_for_the_exact_fall_back_occurrence() {
        let state = make_state();
        let runtime = runtime_with_rooms(&["target"]);
        install_runtime(&state, runtime.clone());
        {
            let mut app = state.lock().unwrap();
            app.latitude = Some(35.804102);
            app.longitude = Some(-78.799_3);
            app.timezone_name = Some("America/New_York".to_string());
            app.utc_offset_hours = -5.0;
        }
        let day_trigger = rhythm_core::ModeTransitionTrigger::Sunrise
            .with_solar_offset(-300)
            .unwrap();
        crate::commands::do_light_schedules_set(
            &state,
            vec![rhythm_core::LightScheduleConfig {
                id: "exact".to_string(),
                name: "Exact".to_string(),
                enabled: true,
                active_mode: rhythm_core::RhythmMode::Sleep,
                transitions: vec![
                    rhythm_core::ModeTransitionConfig::new(
                        rhythm_core::RhythmMode::Sleep,
                        rhythm_core::RhythmMode::Day,
                        0,
                    )
                    .with_id("day")
                    .with_trigger(day_trigger),
                    rhythm_core::ModeTransitionConfig::new(
                        rhythm_core::RhythmMode::Day,
                        rhythm_core::RhythmMode::Sleep,
                        0,
                    )
                    .with_id("sleep")
                    .with_trigger(
                        rhythm_core::ModeTransitionTrigger::Scheduled(
                            rhythm_core::ModeTransitionTime::from_hour_minute(0, 30).unwrap(),
                        ),
                    ),
                ],
            }],
        )
        .unwrap();
        crate::commands::do_light_schedule_assignment_set(&state, "target", Some("exact"), false)
            .unwrap();

        let solar = SolarTriggerContext {
            solar_noon: state.lock().unwrap().solar_noon_hour(),
            latitude: Some(35.804102),
            longitude: Some(-78.799_3),
            timezone_name: Some("America/New_York"),
        };
        let occurrence = resolved_trigger_occurrence_for_source_date(
            day_trigger,
            rhythm_core::RhythmMode::Day,
            solar,
            NaiveDate::from_ymd_opt(2026, 11, 1).unwrap(),
        )
        .unwrap();
        let event_utc = occurrence.utc.unwrap();
        let first_repeated_hour_utc = rhythm_core::Timezone::new("America/New_York")
            .earliest_utc_datetime_from_local(occurrence.local)
            .unwrap();
        assert_eq!(
            event_utc - first_repeated_hour_utc,
            chrono::Duration::hours(1)
        );

        reconcile_light_schedule_transitions(
            &state,
            first_repeated_hour_utc + chrono::Duration::minutes(1),
        );
        assert_eq!(assigned_mode(&runtime), rhythm_core::RhythmMode::Sleep);

        reconcile_light_schedule_transitions(&state, event_utc + chrono::Duration::minutes(1));
        assert_eq!(assigned_mode(&runtime), rhythm_core::RhythmMode::Day);
    }

    #[test]
    fn named_schedule_reconcile_keeps_after_midnight_solar_source_date() {
        let state = make_state();
        let trigger = rhythm_core::ModeTransitionTrigger::Sunset
            .with_solar_offset(360)
            .unwrap();
        let runtime = install_exact_interval_schedule(
            &state,
            trigger,
            rhythm_core::RhythmMode::Day,
            rhythm_core::RhythmMode::Sleep,
        );
        let solar = SolarTriggerContext {
            solar_noon: state.lock().unwrap().solar_noon_hour(),
            latitude: Some(35.804102),
            longitude: Some(-78.799_3),
            timezone_name: Some("America/New_York"),
        };
        let source_date = NaiveDate::from_ymd_opt(2026, 6, 1).unwrap();
        let occurrence = resolved_trigger_occurrence_for_source_date(
            trigger,
            rhythm_core::RhythmMode::Sleep,
            solar,
            source_date,
        )
        .unwrap();
        assert_eq!(occurrence.local.date(), source_date.succ_opt().unwrap());

        reconcile_light_schedule_transitions(
            &state,
            occurrence.utc.unwrap() + chrono::Duration::minutes(1),
        );
        assert_eq!(assigned_mode(&runtime), rhythm_core::RhythmMode::Sleep);
    }
}
