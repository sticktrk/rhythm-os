//! Type-erased runtime handle for `RhythmRuntime<C,T,S,R>`.
//!
//! Provides a trait-object interface so the platform layer (HTTP handlers,
//! command functions, main loop) can interact with any hub's runtime
//! without knowing the concrete generic types.

use crate::controller::LightController;
use crate::light_profile::LightProfileConfig;
use crate::lighting::{LightingCommand, SceneLightDispatch};
use crate::primitives::{ManualDispatchPlan, PeriodicTickPlan};
use crate::room::{LightNodeKind, ModeConfig, RoomProfileSettings};
use crate::solar::{SolarTime, SunTimes};
use anyhow::Result;

use crate::runtime::events::InputEvent;
use crate::runtime::plan::{RhythmInputPlanOutcome, RhythmPeriodicPlanOutcome};
use crate::runtime::{DeviceRegistry, RhythmRuntime, Scheduler, TimeProvider};
use rhythm_runtime_api::{RuntimePlan, TickContext};

// ============================================================================
// RuntimeHandle — type-erased interface to RhythmRuntime<C,T,S,R>
// ============================================================================

/// Type-erased interface to a `RhythmRuntime<C,T,S,R>`.
///
/// This trait allows the platform layer to interact with any hub's runtime
/// without knowing the concrete generic types. The blanket implementation
/// on `RhythmRuntime` means any hub automatically satisfies this trait
/// with zero boilerplate.
pub trait RuntimeHandle: Send + Sync {
    /// Route a button/service event through the engine.
    /// Returns true if lights were turned on.
    fn handle_event(&self, event: &InputEvent) -> Result<bool>;

    /// Plan a button/service event without executing controller I/O.
    fn plan_input_event(
        &self,
        event: &InputEvent,
        _lights_on: Option<bool>,
    ) -> Result<RhythmInputPlanOutcome> {
        let turned_on = self.handle_event(event)?;
        Ok(RhythmInputPlanOutcome::Plan {
            plan: RuntimePlan::noop(),
            turned_on,
            dispatch_records: Vec::new(),
        })
    }

    /// Plan a periodic node tick without executing controller I/O.
    fn plan_periodic_node_tick(
        &self,
        tick: &TickContext,
        source_node_id: &str,
        _lights_on: Option<bool>,
    ) -> Result<RhythmPeriodicPlanOutcome> {
        self.periodic_tick_node(&tick.node_id, source_node_id, tick.hour as f32)?;
        Ok(RhythmPeriodicPlanOutcome::Plan {
            plan: RuntimePlan::noop(),
            dispatch_records: Vec::new(),
        })
    }

    /// Clear a routed child's local off-state flags before an active parent
    /// room action is rendered.
    ///
    /// This is deliberately separate from route availability: desired state
    /// must survive an integration disconnect so the child becomes eligible
    /// again when its route reconnects. Implementations must preserve local
    /// profile settings, offsets, and an explicit Rhythm opt-out. Missing
    /// nodes are a safe no-op because stale topology must not block healthy
    /// sibling routes.
    fn prepare_node_for_parent_activation(&self, _node_id: &str) -> Result<bool> {
        Ok(false)
    }

    /// Drain changed light states belonging to this node's activation subtree.
    /// This is in-process host bookkeeping, not a persisted or wire contract.
    fn take_recently_activated_children(&self, _node_id: &str) -> Result<Vec<String>> {
        Ok(Vec::new())
    }

    /// Plan an immediate refresh for a routed node without periodic de-dupe.
    ///
    /// Room-level manual actions use this for direct child routes so each
    /// child renders its own effective inherited profile settings.
    fn plan_forced_node_refresh(
        &self,
        tick: &TickContext,
        source_node_id: &str,
    ) -> Result<RhythmPeriodicPlanOutcome> {
        self.plan_periodic_node_tick(tick, source_node_id, Some(true))
    }

    /// Record runtime-specific turn-on bookkeeping after a neutral dispatch.
    fn record_rhythm_dispatches(
        &self,
        _records: &[crate::runtime::plan::RhythmDispatchRecord],
    ) -> Result<()> {
        Ok(())
    }

    /// Sync rooms from the light controller.
    fn sync_rooms(&self) -> Result<()>;

    /// Update the solar time parameters.
    fn set_solar(&self, solar: SolarTime) -> Result<()>;

    /// Update the local clock used by action-driven lighting calculations.
    fn set_timezone(&self, _timezone_name: Option<&str>, _utc_offset_hours: f32) -> Result<()> {
        Ok(())
    }

    /// Update the current day's sunrise/sunset times.
    fn set_sun_times(&self, _sun_times: SunTimes) -> Result<()> {
        Ok(())
    }

    /// Clear sunrise/sunset times so fallback values are used.
    fn clear_sun_times(&self) -> Result<()> {
        Ok(())
    }

    /// Update a light profile configuration.
    fn set_light_profile_config(&self, config: LightProfileConfig) -> Result<()>;

    /// Replace the mode/state profile mappings.
    fn set_mode_configs(&self, configs: Vec<ModeConfig>) -> Result<()>;

    /// Run a periodic update for a single room. Holds the engine lock only
    /// for this one room (~200-500ms) instead of all rooms at once.
    fn periodic_tick_room(&self, room_id: &str, current_hour: f32) -> Result<()>;

    /// Run a periodic update for a derived dispatch node that inherits a
    /// topology room's settings.
    ///
    /// The default implementation falls back to room-level ticking so
    /// non-composite test runtimes keep working.
    fn periodic_tick_node(
        &self,
        _node_id: &str,
        source_room_id: &str,
        current_hour: f32,
    ) -> Result<()> {
        self.periodic_tick_room(source_room_id, current_hour)
    }

    /// Get a read-only snapshot of a single room's state.
    fn engine_room_snapshot(&self, room_id: &str) -> Option<RoomSnapshot>;

    /// Get read-only snapshots of all rooms.
    fn engine_all_room_snapshots(&self) -> Vec<RoomSnapshot>;

    /// Get a read-only snapshot of any addressable runtime node.
    fn engine_node_snapshot(&self, node_id: &str) -> Option<NodeSnapshot> {
        self.engine_room_snapshot(node_id)
            .map(NodeSnapshot::from_room_snapshot)
    }

    /// Get read-only snapshots of all runtime nodes.
    fn engine_all_node_snapshots(&self) -> Vec<NodeSnapshot> {
        self.engine_all_room_snapshots()
            .into_iter()
            .map(NodeSnapshot::from_room_snapshot)
            .collect()
    }

    /// Get an effective inherited snapshot for a runtime node.
    fn engine_effective_node_snapshot(&self, node_id: &str) -> Option<NodeSnapshot> {
        self.engine_node_snapshot(node_id)
    }

    /// Get effective inherited snapshots for all runtime nodes.
    fn engine_all_effective_node_snapshots(&self) -> Vec<NodeSnapshot> {
        self.engine_all_node_snapshots()
    }

    /// Restore persisted room state into the engine.
    fn restore_room_state(&self, room_id: &str, state: RestoredRoomState);

    /// Restore persisted node state into the engine.
    fn restore_node_state(&self, node_id: &str, state: RestoredNodeState) {
        self.restore_room_state(node_id, RestoredRoomState::from(&state));
    }

    /// Compare all reviewed destinations and update the profile and offsets under
    /// one engine write lock. A stale or unsupported edit leaves the engine intact.
    fn apply_reviewed_light_edit(
        &self,
        nodes: &[NodeSnapshot],
        base: &LightProfileConfig,
        edit: &ReviewedLightEdit,
    ) -> Result<bool> {
        self.apply_reviewed_light_edit_with_room_save(nodes, base, edit, &|_| Ok(()))
    }

    /// Publish after the caller durably saves the complete projected edit,
    /// with the expected configuration still protected by the engine lock.
    fn apply_reviewed_light_edit_with_room_save(
        &self,
        _nodes: &[NodeSnapshot],
        _base: &LightProfileConfig,
        _edit: &ReviewedLightEdit,
        _save: &dyn Fn(&crate::room::RoomManager) -> Result<()>,
    ) -> Result<bool> {
        anyhow::bail!("Runtime does not support reviewed lighting edits")
    }

    /// Apply portable preferences atomically without replaying a snapshot's live
    /// mode, manual offsets, or motion state. Resolve every destination's mode
    /// before changing its ancestors, using the caller's authoritative global
    /// mode. Returns false if any newer Rhythm pause/resume superseded the
    /// reviewed snapshot's enablement.
    fn apply_light_node_preferences(
        &self,
        _updates: Vec<LightNodePreferencesUpdate>,
        _global_mode: crate::RhythmMode,
    ) -> Result<bool> {
        anyhow::bail!("Runtime does not support portable lighting preferences")
    }

    /// Pause adaptation after an external observation without restoring an old
    /// snapshot of preferences or other live state. Returns whether it changed.
    fn pause_light_node(&self, _node_id: &str) -> Result<bool> {
        anyhow::bail!("Runtime does not support atomic node pause")
    }

    /// Add a room to the engine's room manager.
    fn add_room(&self, room_id: &str, room_name: &str);

    /// Add an addressable node to the engine's room manager.
    fn add_node(
        &self,
        node_id: &str,
        node_name: &str,
        kind: LightNodeKind,
        parent_id: Option<String>,
    ) {
        let _ = (kind, parent_id);
        self.add_room(node_id, node_name);
    }

    /// Remove a room from the engine's room manager.
    fn remove_room(&self, room_id: &str);

    /// Remove any addressable node from the engine's room manager.
    fn remove_node(&self, node_id: &str) {
        self.remove_room(node_id);
    }

    /// Dim a room's lights to a fraction of current adaptive brightness.
    /// No-op if room doesn't exist in the engine.
    fn dim_room(&self, room_id: &str, factor: f32) -> Result<()>;

    /// Turn on a room with adaptive lighting. Always sends ON — never toggles.
    /// Used by motion detection to avoid the `any_lights_on` round-trip.
    fn turn_on_room(&self, room_id: &str) -> Result<()>;

    /// Apply an explicit rendered lighting command to a room.
    fn apply_room_command(&self, room_id: &str, command: LightingCommand) -> Result<()>;

    /// Render a temporary look without changing the node's operating state.
    fn render_scene_preview(&self, _node_id: &str, _output: &SceneLightDispatch) -> Result<()> {
        anyhow::bail!("Runtime does not support temporary scene output")
    }

    /// Turn a room fully off, optionally fading out first.
    fn lights_off_room(&self, room_id: &str, transition_ms: Option<u32>) -> Result<()>;

    /// Set power save mode on the engine. Returns room IDs needing refresh.
    fn set_power_save(&self, enabled: bool) -> Vec<String>;

    /// Get whether power save mode is enabled.
    fn is_power_save(&self) -> bool;

    /// Set absolute brightness for a room (1-100).
    /// Computes the offset so effective brightness equals the target.
    fn set_room_brightness(&self, room_id: &str, brightness: u8) -> Result<()>;

    /// Move a room along its active curve until it best matches the requested
    /// color temperature, then render the resulting adaptive command.
    fn set_room_curve_color_temperature(
        &self,
        room_id: &str,
        kelvin: u16,
        preserve_brightness: bool,
    ) -> Result<()> {
        let _ = (room_id, kelvin, preserve_brightness);
        Err(anyhow::anyhow!(
            "Color-temperature curve modifiers are unavailable for this runtime"
        ))
    }

    /// Set the time offset for a room directly (not additive).
    fn set_room_time_offset(&self, room_id: &str, offset_minutes: f32) -> Result<()>;

    /// Get the idle brightness from the active light profile.
    fn idle_brightness(&self) -> u8;

    /// Render and enter Standby.
    fn soft_off_tick_room(&self, room_id: &str) -> Result<()>;

    /// Render and enter Mood.
    fn mood_tick_room(&self, room_id: &str) -> Result<()> {
        self.soft_off_tick_room(room_id)
    }

    /// Query the light controller to check if any lights are on in a room.
    /// Used for initial state sync on startup.
    fn any_lights_on(&self, room_id: &str) -> Result<bool>;

    /// Query light state for periodic background work.
    ///
    /// The default keeps compatibility with runtimes whose controller does
    /// not distinguish interactive and background state queries.
    fn any_lights_on_for_periodic(&self, room_id: &str) -> Result<bool> {
        self.any_lights_on(room_id)
    }

    /// Get the current local hour from the time provider (0.0–24.0).
    fn current_hour(&self) -> f32;

    /// Solar context used by the active engine to render its current commands.
    fn current_curve_context(&self) -> Option<crate::CurveContext> {
        None
    }

    /// Set the active light profile by ID. Returns true if found.
    fn set_light_profile(&self, id: &str) -> bool;

    /// Get the ID of the currently active light profile.
    fn active_light_profile_id(&self) -> String;

    /// List all registered light profiles as `(id, name)` pairs.
    fn available_light_profiles(&self) -> Vec<(String, String)>;
}

// ============================================================================
// RoomSnapshot — read-only room state for HTTP responses
// ============================================================================

/// Read-only snapshot of a room's state from the engine.
///
/// Avoids leaking engine generics across the hub boundary.
#[derive(Debug, Clone)]
pub struct RoomSnapshot {
    pub id: String,
    pub name: String,
    pub kind: LightNodeKind,
    pub parent_id: Option<String>,
    pub rhythm_enabled: bool,
    pub disabled: bool,
    pub time_offset_minutes: f32,
    pub brightness_offset: f32,
    pub soft_off: bool,
    pub mood_active: bool,
    pub standby_enabled: bool,
    pub hard_off: bool,
    pub profile_settings: RoomProfileSettings,
}

/// Persisted room state restored into the runtime.
#[derive(Debug, Clone)]
pub struct RestoredRoomState {
    pub rhythm_enabled: bool,
    pub disabled: bool,
    pub time_offset_minutes: f32,
    pub brightness_offset: f32,
    pub soft_off: bool,
    pub mood_active: bool,
    pub standby_enabled: bool,
    pub hard_off: bool,
    pub profile_settings: RoomProfileSettings,
}

/// Read-only snapshot of any addressable runtime node.
#[derive(Debug, Clone, PartialEq)]
pub struct NodeSnapshot {
    pub id: String,
    pub name: String,
    pub kind: LightNodeKind,
    pub parent_id: Option<String>,
    pub rhythm_enabled: bool,
    pub disabled: bool,
    pub time_offset_minutes: f32,
    pub brightness_offset: f32,
    pub soft_off: bool,
    pub mood_active: bool,
    pub standby_enabled: bool,
    pub hard_off: bool,
    pub profile_settings: RoomProfileSettings,
}

/// A durable lighting preference proposed for one room, or a shared profile
/// edit that absorbs the current look and clears top-level time offsets.
#[derive(Debug, Clone)]
pub enum ReviewedLightEdit {
    RoomOverride {
        room_id: String,
        value: Option<crate::LightProfileNodeOverride>,
    },
    RoomOffset {
        room_id: String,
        minutes: f32,
    },
    Absorb {
        config: LightProfileConfig,
        offsets: std::collections::BTreeMap<String, f32>,
    },
}

impl ReviewedLightEdit {
    pub fn includes(&self, snapshot: &NodeSnapshot) -> bool {
        snapshot.kind.is_light_addressable()
            && match self {
                Self::RoomOverride { room_id, .. } | Self::RoomOffset { room_id, .. } => {
                    snapshot.id == *room_id || snapshot.parent_id.as_ref() == Some(room_id)
                }
                Self::Absorb { .. } => true,
            }
    }
}

impl From<&crate::Room> for NodeSnapshot {
    fn from(node: &crate::Room) -> Self {
        Self {
            id: node.id.clone(),
            name: node.name.clone(),
            kind: node.kind,
            parent_id: node.parent_id.clone(),
            rhythm_enabled: node.rhythm_enabled,
            disabled: node.disabled,
            time_offset_minutes: node.time_offset_minutes,
            brightness_offset: node.brightness_offset,
            soft_off: node.soft_off,
            mood_active: node.mood_active,
            standby_enabled: node.standby_enabled,
            hard_off: node.hard_off,
            profile_settings: node.profile_settings.clone(),
        }
    }
}

impl NodeSnapshot {
    pub fn from_room_snapshot(snapshot: RoomSnapshot) -> Self {
        Self {
            id: snapshot.id,
            name: snapshot.name,
            kind: snapshot.kind,
            parent_id: snapshot.parent_id,
            rhythm_enabled: snapshot.rhythm_enabled,
            disabled: snapshot.disabled,
            time_offset_minutes: snapshot.time_offset_minutes,
            brightness_offset: snapshot.brightness_offset,
            soft_off: snapshot.soft_off,
            mood_active: snapshot.mood_active,
            standby_enabled: snapshot.standby_enabled,
            hard_off: snapshot.hard_off,
            profile_settings: snapshot.profile_settings,
        }
    }
}

/// Portable lighting preferences, excluding runtime state and physical identity.
#[derive(Debug, Clone)]
pub struct LightNodePreferences {
    pub rhythm_enabled: bool,
    pub disabled: bool,
    pub standby_enabled: bool,
    pub profile_settings: RoomProfileSettings,
}

/// A reviewed portable preference update for one existing destination node.
#[derive(Debug, Clone)]
pub struct LightNodePreferencesUpdate {
    pub node_id: String,
    pub preferences: LightNodePreferences,
    pub expected_rhythm_enabled: bool,
}

/// Persisted node state restored into the runtime.
#[derive(Debug, Clone)]
pub struct RestoredNodeState {
    pub rhythm_enabled: bool,
    pub disabled: bool,
    pub time_offset_minutes: f32,
    pub brightness_offset: f32,
    pub soft_off: bool,
    pub mood_active: bool,
    pub standby_enabled: bool,
    pub hard_off: bool,
    pub profile_settings: RoomProfileSettings,
}

impl From<&RoomSnapshot> for RestoredRoomState {
    fn from(snapshot: &RoomSnapshot) -> Self {
        Self {
            rhythm_enabled: snapshot.rhythm_enabled,
            disabled: snapshot.disabled,
            time_offset_minutes: snapshot.time_offset_minutes,
            brightness_offset: snapshot.brightness_offset,
            soft_off: snapshot.soft_off,
            mood_active: snapshot.mood_active,
            standby_enabled: snapshot.standby_enabled,
            hard_off: snapshot.hard_off,
            profile_settings: snapshot.profile_settings.clone(),
        }
    }
}

impl From<&NodeSnapshot> for RestoredNodeState {
    fn from(snapshot: &NodeSnapshot) -> Self {
        Self {
            rhythm_enabled: snapshot.rhythm_enabled,
            disabled: snapshot.disabled,
            time_offset_minutes: snapshot.time_offset_minutes,
            brightness_offset: snapshot.brightness_offset,
            soft_off: snapshot.soft_off,
            mood_active: snapshot.mood_active,
            standby_enabled: snapshot.standby_enabled,
            hard_off: snapshot.hard_off,
            profile_settings: snapshot.profile_settings.clone(),
        }
    }
}

impl From<&RestoredNodeState> for RestoredRoomState {
    fn from(state: &RestoredNodeState) -> Self {
        Self {
            rhythm_enabled: state.rhythm_enabled,
            disabled: state.disabled,
            time_offset_minutes: state.time_offset_minutes,
            brightness_offset: state.brightness_offset,
            soft_off: state.soft_off,
            mood_active: state.mood_active,
            standby_enabled: state.standby_enabled,
            hard_off: state.hard_off,
            profile_settings: state.profile_settings.clone(),
        }
    }
}

// ============================================================================
// Blanket impl — any RhythmRuntime<C,T,S,R> satisfies RuntimeHandle
// ============================================================================

fn dispatch_manual_plan<C, T, S, R>(
    runtime: &RhythmRuntime<C, T, S, R>,
    dispatch: ManualDispatchPlan,
) -> Result<()>
where
    C: LightController + Send + Sync + 'static,
    T: TimeProvider + Send + Sync + 'static,
    S: Scheduler + Send + Sync + 'static,
    R: DeviceRegistry + Send + Sync + 'static,
{
    match dispatch {
        ManualDispatchPlan::TurnOn {
            source_room_id,
            target_id,
            command,
        } => {
            crate::runtime::executor::block_on(
                runtime.controller().turn_on(&target_id, command.clone()),
            )
            .map_err(|e| anyhow::anyhow!("turn_on failed: {}", e))?;

            let mut engine = runtime
                .engine()
                .write()
                .map_err(|e| anyhow::anyhow!("Failed to lock engine: {}", e))?;
            engine.record_turn_on_dispatch(&source_room_id, &target_id, command);
            Ok(())
        }
        ManualDispatchPlan::TurnOff {
            target_id,
            transition_ms,
        } => crate::runtime::executor::block_on(
            runtime.controller().turn_off(&target_id, transition_ms),
        )
        .map_err(|e| anyhow::anyhow!("turn_off failed: {}", e)),
    }
}

fn room_command_log_label(runtime: &dyn RuntimeHandle, room_id: &str) -> String {
    runtime
        .engine_room_snapshot(room_id)
        .map(|room| {
            if room.name != room.id {
                format!("{} ({})", room.name, room.id)
            } else {
                room.id
            }
        })
        .unwrap_or_else(|| room_id.to_string())
}

fn adaptive_turn_on_log_message(room_label: &str, command: &LightingCommand) -> String {
    format!(
        "room_command_dispatch: room={} source=adaptive_turn_on {}",
        room_label,
        command.diagnostic_payload()
    )
}

fn log_adaptive_turn_on_dispatch(runtime: &dyn RuntimeHandle, dispatch: &ManualDispatchPlan) {
    if let ManualDispatchPlan::TurnOn {
        target_id, command, ..
    } = dispatch
    {
        log::info!(
            target: "cmd",
            "{}",
            adaptive_turn_on_log_message(&room_command_log_label(runtime, target_id), command),
        );
    }
}

impl<C, T, S, R> RuntimeHandle for RhythmRuntime<C, T, S, R>
where
    C: LightController + Send + Sync + 'static,
    T: TimeProvider + Send + Sync + 'static,
    S: Scheduler + Send + Sync + 'static,
    R: DeviceRegistry + Send + Sync + 'static,
{
    fn handle_event(&self, event: &InputEvent) -> Result<bool> {
        Ok(crate::runtime::executor::block_on(
            RhythmRuntime::handle_event(self, event),
        )?)
    }

    fn plan_input_event(
        &self,
        event: &InputEvent,
        lights_on: Option<bool>,
    ) -> Result<RhythmInputPlanOutcome> {
        Ok(RhythmRuntime::plan_input_event(self, event, lights_on)?)
    }

    fn plan_periodic_node_tick(
        &self,
        tick: &TickContext,
        source_node_id: &str,
        lights_on: Option<bool>,
    ) -> Result<RhythmPeriodicPlanOutcome> {
        Ok(RhythmRuntime::plan_periodic_node_tick(
            self,
            tick,
            source_node_id,
            lights_on,
        )?)
    }

    fn plan_forced_node_refresh(
        &self,
        tick: &TickContext,
        source_node_id: &str,
    ) -> Result<RhythmPeriodicPlanOutcome> {
        Ok(RhythmRuntime::plan_forced_node_refresh(
            self,
            tick,
            source_node_id,
        )?)
    }

    fn prepare_node_for_parent_activation(&self, node_id: &str) -> Result<bool> {
        Ok(RhythmRuntime::prepare_node_for_parent_activation(
            self, node_id,
        )?)
    }

    fn take_recently_activated_children(&self, node_id: &str) -> Result<Vec<String>> {
        let mut engine = self
            .engine()
            .write()
            .map_err(|e| anyhow::anyhow!("Failed to lock engine: {}", e))?;
        Ok(engine.take_recently_activated_children(node_id))
    }

    fn record_rhythm_dispatches(
        &self,
        records: &[crate::runtime::plan::RhythmDispatchRecord],
    ) -> Result<()> {
        Ok(RhythmRuntime::record_rhythm_dispatches(self, records)?)
    }

    fn sync_rooms(&self) -> Result<()> {
        Ok(crate::runtime::executor::block_on(
            RhythmRuntime::sync_rooms(self),
        )?)
    }

    fn set_solar(&self, solar: SolarTime) -> Result<()> {
        // Inherent sync method — same name is fine, inherent takes priority.
        Ok(RhythmRuntime::set_solar(self, solar)?)
    }

    fn set_timezone(&self, timezone_name: Option<&str>, utc_offset_hours: f32) -> Result<()> {
        RhythmRuntime::set_timezone(self, timezone_name, utc_offset_hours);
        Ok(())
    }

    fn set_sun_times(&self, sun_times: SunTimes) -> Result<()> {
        Ok(RhythmRuntime::set_sun_times(self, sun_times)?)
    }

    fn clear_sun_times(&self) -> Result<()> {
        Ok(RhythmRuntime::clear_sun_times(self)?)
    }

    fn set_light_profile_config(&self, config: LightProfileConfig) -> Result<()> {
        Ok(RhythmRuntime::set_light_profile_config(self, config)?)
    }

    fn set_mode_configs(&self, configs: Vec<ModeConfig>) -> Result<()> {
        Ok(RhythmRuntime::set_mode_configs(self, configs)?)
    }

    fn periodic_tick_room(&self, room_id: &str, current_hour: f32) -> Result<()> {
        self.periodic_tick_node(room_id, room_id, current_hour)
    }

    fn periodic_tick_node(
        &self,
        node_id: &str,
        source_room_id: &str,
        current_hour: f32,
    ) -> Result<()> {
        let dispatch_lock = self.dispatch_lock(node_id);
        let _dispatch_guard = dispatch_lock
            .lock()
            .map_err(|e| anyhow::anyhow!("Failed to lock dispatch gate: {}", e))?;
        let controller = self.controller();
        let mut lights_on = None;

        loop {
            let (node_label, plan) = {
                let mut engine = self
                    .engine()
                    .write()
                    .map_err(|e| anyhow::anyhow!("Failed to lock engine: {}", e))?;

                let room_label = engine
                    .rooms()
                    .get(source_room_id)
                    .map(|room| {
                        crate::composite_controller::format_node_log_label(
                            source_room_id,
                            Some(&room.name),
                        )
                    })
                    .unwrap_or_else(|| source_room_id.to_string());
                let node_label = if node_id == source_room_id {
                    room_label.clone()
                } else if let Some(node) = engine.rooms().get(node_id) {
                    crate::composite_controller::format_node_log_label(node_id, Some(&node.name))
                } else {
                    format!(
                        "{} via {}",
                        room_label,
                        crate::composite_controller::format_node_log_label(node_id, None)
                    )
                };

                (
                    node_label,
                    engine.plan_periodic_tick_node(
                        node_id,
                        source_room_id,
                        current_hour,
                        lights_on,
                    ),
                )
            };

            match plan {
                PeriodicTickPlan::Skipped => return Ok(()),
                PeriodicTickPlan::RequiresLightCheck => {
                    lights_on =
                        match crate::runtime::executor::block_on(controller.any_lights_on(node_id))
                        {
                            Ok(is_on) => Some(is_on),
                            Err(_) => return Ok(()),
                        };
                }
                PeriodicTickPlan::Dispatch {
                    command,
                    room_state,
                    profile_id,
                } => {
                    match crate::runtime::executor::block_on(
                        controller.turn_on(node_id, command.clone()),
                    ) {
                        Ok(()) => {
                            let mut engine = self
                                .engine()
                                .write()
                                .map_err(|e| anyhow::anyhow!("Failed to lock engine: {}", e))?;
                            engine.record_turn_on_dispatch(source_room_id, node_id, command);

                            let room_state_label = room_state.as_api_str();

                            tracing::debug!(
                                target: "sys",
                                event = "periodic_room_tick",
                                room = %node_label,
                                state = %room_state_label,
                                profile_id = %profile_id,
                                "Periodic room tick"
                            );
                        }
                        Err(e) => {
                            tracing::warn!(
                                target: "sys",
                                event = "periodic_room_tick_failed",
                                room = %node_label,
                                error = %e,
                                "Periodic room tick failed"
                            );
                        }
                    }
                    return Ok(());
                }
            }
        }
    }

    fn engine_room_snapshot(&self, room_id: &str) -> Option<RoomSnapshot> {
        let engine = self.engine().read().ok()?;
        let room = engine.rooms().get(room_id)?;
        Some(RoomSnapshot {
            id: room.id.clone(),
            name: room.name.clone(),
            kind: room.kind,
            parent_id: room.parent_id.clone(),
            rhythm_enabled: room.rhythm_enabled,
            disabled: room.disabled,
            time_offset_minutes: room.time_offset_minutes,
            brightness_offset: room.brightness_offset,
            soft_off: room.soft_off,
            mood_active: room.mood_active,
            standby_enabled: room.standby_enabled,
            hard_off: room.hard_off,
            profile_settings: room.profile_settings.clone(),
        })
    }

    fn engine_all_room_snapshots(&self) -> Vec<RoomSnapshot> {
        let Ok(engine) = self.engine().read() else {
            return Vec::new();
        };
        engine
            .rooms()
            .room_iter()
            .map(|room| RoomSnapshot {
                id: room.id.clone(),
                name: room.name.clone(),
                kind: room.kind,
                parent_id: room.parent_id.clone(),
                rhythm_enabled: room.rhythm_enabled,
                disabled: room.disabled,
                time_offset_minutes: room.time_offset_minutes,
                brightness_offset: room.brightness_offset,
                soft_off: room.soft_off,
                mood_active: room.mood_active,
                standby_enabled: room.standby_enabled,
                hard_off: room.hard_off,
                profile_settings: room.profile_settings.clone(),
            })
            .collect()
    }

    fn engine_node_snapshot(&self, node_id: &str) -> Option<NodeSnapshot> {
        let engine = self.engine().read().ok()?;
        let node = engine.rooms().get(node_id)?;
        Some(NodeSnapshot::from(node))
    }

    fn engine_all_node_snapshots(&self) -> Vec<NodeSnapshot> {
        let Ok(engine) = self.engine().read() else {
            return Vec::new();
        };
        engine.rooms().iter().map(NodeSnapshot::from).collect()
    }

    fn engine_effective_node_snapshot(&self, node_id: &str) -> Option<NodeSnapshot> {
        let engine = self.engine().read().ok()?;
        let node = engine.rooms().get(node_id)?;
        let effective = engine.rooms().effective_state(node_id)?;
        Some(NodeSnapshot {
            id: node.id.clone(),
            name: node.name.clone(),
            kind: node.kind,
            parent_id: node.parent_id.clone(),
            rhythm_enabled: effective.rhythm_enabled,
            disabled: effective.disabled,
            time_offset_minutes: effective.time_offset_minutes,
            brightness_offset: effective.brightness_offset,
            soft_off: effective.soft_off,
            mood_active: effective.mood_active,
            standby_enabled: effective.standby_enabled,
            hard_off: effective.hard_off,
            profile_settings: effective.profile_settings,
        })
    }

    fn engine_all_effective_node_snapshots(&self) -> Vec<NodeSnapshot> {
        let Ok(engine) = self.engine().read() else {
            return Vec::new();
        };
        engine
            .rooms()
            .iter()
            .filter_map(|node| {
                let effective = engine.rooms().effective_state(&node.id)?;
                Some(NodeSnapshot {
                    id: node.id.clone(),
                    name: node.name.clone(),
                    kind: node.kind,
                    parent_id: node.parent_id.clone(),
                    rhythm_enabled: effective.rhythm_enabled,
                    disabled: effective.disabled,
                    time_offset_minutes: effective.time_offset_minutes,
                    brightness_offset: effective.brightness_offset,
                    soft_off: effective.soft_off,
                    mood_active: effective.mood_active,
                    standby_enabled: effective.standby_enabled,
                    hard_off: effective.hard_off,
                    profile_settings: effective.profile_settings,
                })
            })
            .collect()
    }

    fn restore_room_state(&self, room_id: &str, state: RestoredRoomState) {
        let has_room_profile = !state.profile_settings.is_empty();
        if let Ok(mut engine) = self.engine().write() {
            let mut restored = false;
            if let Some(room) = engine.rooms_mut().get_mut(room_id) {
                room.rhythm_enabled = state.rhythm_enabled;
                room.disabled = state.disabled;
                // Persisted offsets pre-date clamping (or were hand-edited);
                // route through the sanitizing setter so junk on disk can't
                // re-enter the curve math on every boot.
                room.set_time_offset(state.time_offset_minutes);
                room.brightness_offset = state.brightness_offset;
                room.soft_off = state.soft_off && !state.hard_off && !state.mood_active;
                room.mood_active = state.mood_active && !state.hard_off;
                room.standby_enabled = state.standby_enabled;
                room.hard_off = state.hard_off;
                room.profile_settings = state.profile_settings;
                restored = true;
            }
            if restored {
                engine.reset_restored_room_state(room_id);
                log::debug!(
                    target: "sys",
                    "restore_room_state: '{}' rhythm={} disabled={} time_offset={} bri_offset={} soft_off={} hard_off={} room_profile={}",
                    room_id,
                    state.rhythm_enabled,
                    state.disabled,
                    state.time_offset_minutes,
                    state.brightness_offset,
                    state.soft_off,
                    state.hard_off,
                    has_room_profile
                );
            }
        }
    }

    fn restore_node_state(&self, node_id: &str, state: RestoredNodeState) {
        self.restore_room_state(node_id, RestoredRoomState::from(&state));
    }

    fn apply_reviewed_light_edit_with_room_save(
        &self,
        expected: &[NodeSnapshot],
        base: &LightProfileConfig,
        edit: &ReviewedLightEdit,
        save: &dyn Fn(&crate::room::RoomManager) -> Result<()>,
    ) -> Result<bool> {
        let mut engine = self
            .engine()
            .write()
            .map_err(|_| anyhow::anyhow!("engine lock"))?;
        let mut live: Vec<_> = engine
            .rooms()
            .iter()
            .map(NodeSnapshot::from)
            .filter(|node| edit.includes(node))
            .collect();
        live.sort_by(|a, b| a.id.cmp(&b.id));
        if live != expected || engine.profile_registry().profile_config(&base.id) != Some(base) {
            return Ok(false);
        }
        match edit {
            ReviewedLightEdit::RoomOverride { room_id, .. }
            | ReviewedLightEdit::RoomOffset { room_id, .. } => {
                let mut projected = engine.rooms().clone();
                let room = projected
                    .get_mut(room_id)
                    .ok_or_else(|| anyhow::anyhow!("Reviewed room unavailable"))?;
                match edit {
                    ReviewedLightEdit::RoomOverride {
                        value: Some(value), ..
                    } => {
                        room.profile_settings
                            .profile_overrides
                            .insert(base.id.clone(), value.clone());
                    }
                    ReviewedLightEdit::RoomOverride { value: None, .. } => {
                        room.profile_settings.profile_overrides.remove(&base.id);
                    }
                    ReviewedLightEdit::RoomOffset { minutes, .. } => room.set_time_offset(*minutes),
                    ReviewedLightEdit::Absorb { .. } => unreachable!(),
                }
                save(&projected)?;
                *engine.rooms_mut() = projected;
                engine.invalidate_periodic_cache_for_room(room_id);
            }
            ReviewedLightEdit::Absorb { config, offsets } => {
                if config.id != base.id {
                    return Ok(false);
                }
                let mut projected = engine.rooms().clone();
                for (id, minutes) in offsets {
                    let Some(node) = projected
                        .get_mut(id)
                        .filter(|n| n.kind.is_light_addressable() && n.parent_id.is_none())
                    else {
                        return Ok(false);
                    };
                    node.set_time_offset(*minutes);
                    if node.time_offset_minutes != *minutes {
                        return Ok(false);
                    }
                }
                save(&projected)?;
                // The matching existing profile was verified under this lock.
                engine.set_light_profile_config(config.clone());
                *engine.rooms_mut() = projected;
                for node in live {
                    engine.invalidate_periodic_cache_for_room(&node.id);
                }
            }
        }
        Ok(true)
    }

    fn apply_light_node_preferences(
        &self,
        updates: Vec<LightNodePreferencesUpdate>,
        global_mode: crate::RhythmMode,
    ) -> Result<bool> {
        let current_hour = self.current_hour();
        let mut engine = self
            .engine()
            .write()
            .map_err(|_| anyhow::anyhow!("engine lock"))?;
        let current_modes = updates
            .iter()
            .map(|update| {
                let effective = engine
                    .rooms()
                    .effective_state(&update.node_id)
                    .ok_or_else(|| anyhow::anyhow!("Node '{}' not found", update.node_id))?;
                let local_hour =
                    (current_hour + effective.time_offset_minutes / 60.0).rem_euclid(24.0);
                Ok(effective
                    .profile_settings
                    .schedule_mode(global_mode, local_hour))
            })
            .collect::<Result<Vec<_>>>()?;
        let mut all_enablement_unchanged = true;
        for (update, current_mode) in updates.into_iter().zip(current_modes) {
            let node = engine
                .rooms_mut()
                .get_mut(&update.node_id)
                .expect("destination was validated under the same engine lock");
            if node.rhythm_enabled == update.expected_rhythm_enabled {
                node.rhythm_enabled = update.preferences.rhythm_enabled;
            } else {
                all_enablement_unchanged = false;
            }
            node.disabled = update.preferences.disabled;
            node.standby_enabled = update.preferences.standby_enabled;
            let mut profile_settings = update.preferences.profile_settings;
            if let Some(assignment) = &mut profile_settings.light_schedule {
                match assignment {
                    crate::LightScheduleAssignment::Named { active_mode, .. }
                    | crate::LightScheduleAssignment::Unscheduled { active_mode } => {
                        *active_mode = current_mode
                    }
                }
            }
            profile_settings.light_schedule_modes =
                node.profile_settings.light_schedule_modes.clone();
            node.profile_settings = profile_settings;
            engine.invalidate_periodic_cache_for_room(&update.node_id);
        }
        Ok(all_enablement_unchanged)
    }

    fn pause_light_node(&self, node_id: &str) -> Result<bool> {
        let mut engine = self
            .engine()
            .write()
            .map_err(|_| anyhow::anyhow!("engine lock"))?;
        let node = engine
            .rooms_mut()
            .get_mut(node_id)
            .ok_or_else(|| anyhow::anyhow!("Node '{}' not found", node_id))?;
        let changed = node.rhythm_enabled;
        node.rhythm_enabled = false;
        engine.invalidate_periodic_cache_for_room(node_id);
        Ok(changed)
    }

    fn add_room(&self, room_id: &str, room_name: &str) {
        self.add_node(room_id, room_name, LightNodeKind::Room, None);
    }

    fn add_node(
        &self,
        node_id: &str,
        node_name: &str,
        kind: LightNodeKind,
        parent_id: Option<String>,
    ) {
        if let Ok(mut engine) = self.engine().write() {
            let node =
                engine
                    .rooms_mut()
                    .get_or_create_node(node_id, node_name, kind, parent_id.clone());
            node.name = node_name.to_string();
            node.kind = kind;
            node.parent_id = parent_id;
        }
    }

    fn remove_room(&self, room_id: &str) {
        self.remove_node(room_id);
    }

    fn remove_node(&self, node_id: &str) {
        if let Ok(mut engine) = self.engine().write() {
            engine.remove_room_state(node_id);
        }
    }

    fn dim_room(&self, room_id: &str, factor: f32) -> Result<()> {
        let dispatch_lock = self.dispatch_lock(room_id);
        let _dispatch_guard = dispatch_lock
            .lock()
            .map_err(|e| anyhow::anyhow!("Failed to lock dispatch gate: {}", e))?;
        let current_hour = self.current_hour();
        let dispatch = {
            let mut engine = self
                .engine()
                .write()
                .map_err(|e| anyhow::anyhow!("Failed to lock engine: {}", e))?;
            engine.plan_dim_to_factor(room_id, current_hour, factor)
        };
        if let Some(dispatch) = dispatch {
            dispatch_manual_plan(self, dispatch)
                .map_err(|e| anyhow::anyhow!("dim_to_factor failed: {}", e))
        } else {
            Ok(())
        }
    }

    fn turn_on_room(&self, room_id: &str) -> Result<()> {
        let dispatch_lock = self.dispatch_lock(room_id);
        let _dispatch_guard = dispatch_lock
            .lock()
            .map_err(|e| anyhow::anyhow!("Failed to lock dispatch gate: {}", e))?;
        let current_hour = self.current_hour();
        let dispatch = {
            let mut engine = self
                .engine()
                .write()
                .map_err(|e| anyhow::anyhow!("Failed to lock engine: {}", e))?;
            engine.plan_turn_on(room_id, current_hour)
        };
        log_adaptive_turn_on_dispatch(self, &dispatch);
        dispatch_manual_plan(self, dispatch)
    }

    fn apply_room_command(&self, room_id: &str, command: LightingCommand) -> Result<()> {
        log::debug!(
            target: "cmd",
            "apply_room_command: room='{}' bri={} kelvin={} transition_ms={:?} direct_color={}",
            room_id,
            command.brightness,
            command.kelvin,
            command.transition_ms,
            command.is_direct_color
        );
        let dispatch_lock = self.dispatch_lock(room_id);
        let _dispatch_guard = dispatch_lock
            .lock()
            .map_err(|e| anyhow::anyhow!("Failed to lock dispatch gate: {}", e))?;
        {
            let mut engine = self
                .engine()
                .write()
                .map_err(|e| anyhow::anyhow!("Failed to lock engine: {}", e))?;
            engine.clear_motion_warning_state(room_id);
            engine.invalidate_periodic_cache_for_room(room_id);
        }

        dispatch_manual_plan(
            self,
            ManualDispatchPlan::TurnOn {
                source_room_id: room_id.to_string(),
                target_id: room_id.to_string(),
                command,
            },
        )
        .map_err(|e| anyhow::anyhow!("apply_room_command failed: {}", e))
    }

    fn render_scene_preview(&self, node_id: &str, output: &SceneLightDispatch) -> Result<()> {
        let gate = self.dispatch_lock(node_id);
        let _guard = gate.lock().map_err(|_| anyhow::anyhow!("dispatch gate"))?;
        let dispatch = {
            let mut engine = self
                .engine()
                .write()
                .map_err(|_| anyhow::anyhow!("engine lock"))?;
            match output {
                SceneLightDispatch::On(command) => {
                    engine.plan_non_periodic_turn_on(node_id, command.clone())
                }
                SceneLightDispatch::Off(transition) => {
                    engine.plan_non_periodic_turn_off(node_id, *transition)
                }
            }
        };
        dispatch_manual_plan(self, dispatch)
    }

    fn lights_off_room(&self, room_id: &str, transition_ms: Option<u32>) -> Result<()> {
        let dispatch_lock = self.dispatch_lock(room_id);
        let _dispatch_guard = dispatch_lock
            .lock()
            .map_err(|e| anyhow::anyhow!("Failed to lock dispatch gate: {}", e))?;
        let dispatch = {
            let mut engine = self
                .engine()
                .write()
                .map_err(|e| anyhow::anyhow!("Failed to lock engine: {}", e))?;
            engine.plan_lights_off(room_id, transition_ms)
        };
        dispatch_manual_plan(self, dispatch)
            .map_err(|e| anyhow::anyhow!("lights_off failed: {}", e))
    }

    fn set_power_save(&self, enabled: bool) -> Vec<String> {
        if let Ok(mut engine) = self.engine().write() {
            engine.set_power_save(enabled)
        } else {
            Vec::new()
        }
    }

    fn is_power_save(&self) -> bool {
        self.engine().read().map(|e| e.power_save()).unwrap_or(true)
    }

    fn set_room_brightness(&self, room_id: &str, brightness: u8) -> Result<()> {
        let dispatch_lock = self.dispatch_lock(room_id);
        let _dispatch_guard = dispatch_lock
            .lock()
            .map_err(|e| anyhow::anyhow!("Failed to lock dispatch gate: {}", e))?;
        let current_hour = self.current_hour();
        let dispatch = {
            let mut engine = self
                .engine()
                .write()
                .map_err(|e| anyhow::anyhow!("Failed to lock engine: {}", e))?;
            engine.plan_set_brightness(room_id, current_hour, brightness)
        };
        dispatch_manual_plan(self, dispatch)
            .map_err(|e| anyhow::anyhow!("set_brightness failed: {}", e))
    }

    fn set_room_curve_color_temperature(
        &self,
        room_id: &str,
        kelvin: u16,
        preserve_brightness: bool,
    ) -> Result<()> {
        let dispatch_lock = self.dispatch_lock(room_id);
        let _dispatch_guard = dispatch_lock
            .lock()
            .map_err(|e| anyhow::anyhow!("Failed to lock dispatch gate: {}", e))?;
        let current_hour = self.current_hour();
        let dispatch = {
            let mut engine = self
                .engine()
                .write()
                .map_err(|e| anyhow::anyhow!("Failed to lock engine: {}", e))?;
            engine
                .plan_set_curve_color_temperature(
                    room_id,
                    current_hour,
                    kelvin,
                    preserve_brightness,
                )
                .map_err(anyhow::Error::msg)?
        };
        dispatch_manual_plan(self, dispatch)
            .map_err(|e| anyhow::anyhow!("set_curve_color_temperature failed: {}", e))
    }

    fn set_room_time_offset(&self, room_id: &str, offset_minutes: f32) -> Result<()> {
        let dispatch_lock = self.dispatch_lock(room_id);
        let _dispatch_guard = dispatch_lock
            .lock()
            .map_err(|e| anyhow::anyhow!("Failed to lock dispatch gate: {}", e))?;
        let current_hour = self.current_hour();
        let dispatch = {
            let mut engine = self
                .engine()
                .write()
                .map_err(|e| anyhow::anyhow!("Failed to lock engine: {}", e))?;
            engine.plan_set_time_offset(room_id, current_hour, offset_minutes)
        };
        if let Some(dispatch) = dispatch {
            dispatch_manual_plan(self, dispatch)
                .map_err(|e| anyhow::anyhow!("set_time_offset failed: {}", e))
        } else {
            Ok(())
        }
    }

    fn idle_brightness(&self) -> u8 {
        let hour = self.current_hour();
        self.engine()
            .read()
            .map(|e| e.idle_brightness(hour))
            .unwrap_or(1)
    }

    fn soft_off_tick_room(&self, room_id: &str) -> Result<()> {
        let dispatch_lock = self.dispatch_lock(room_id);
        let _dispatch_guard = dispatch_lock
            .lock()
            .map_err(|e| anyhow::anyhow!("Failed to lock dispatch gate: {}", e))?;
        let current_hour = self.current_hour();
        let dispatch = {
            let mut engine = self
                .engine()
                .write()
                .map_err(|e| anyhow::anyhow!("Failed to lock engine: {}", e))?;
            engine.plan_soft_off_tick(room_id, current_hour)
        };
        dispatch_manual_plan(self, dispatch)
            .map_err(|e| anyhow::anyhow!("soft_off_tick failed: {}", e))
    }

    fn mood_tick_room(&self, room_id: &str) -> Result<()> {
        let dispatch_lock = self.dispatch_lock(room_id);
        let _dispatch_guard = dispatch_lock
            .lock()
            .map_err(|e| anyhow::anyhow!("Failed to lock dispatch gate: {}", e))?;
        let current_hour = self.current_hour();
        let dispatch = {
            let mut engine = self
                .engine()
                .write()
                .map_err(|e| anyhow::anyhow!("Failed to lock engine: {}", e))?;
            engine.plan_mood_tick(room_id, current_hour)
        };
        dispatch_manual_plan(self, dispatch).map_err(|e| anyhow::anyhow!("mood_tick failed: {}", e))
    }

    fn any_lights_on(&self, room_id: &str) -> Result<bool> {
        crate::runtime::executor::block_on(self.controller().any_lights_on(room_id))
            .map_err(|e| anyhow::anyhow!("any_lights_on failed: {}", e))
    }

    fn any_lights_on_for_periodic(&self, room_id: &str) -> Result<bool> {
        crate::runtime::executor::block_on(self.controller().any_lights_on_for_periodic(room_id))
            .map_err(|e| anyhow::anyhow!("periodic any_lights_on failed: {}", e))
    }

    fn current_hour(&self) -> f32 {
        RhythmRuntime::current_hour(self)
    }

    fn current_curve_context(&self) -> Option<crate::CurveContext> {
        let hour = self.current_hour();
        self.engine()
            .read()
            .ok()
            .map(|engine| engine.create_context(hour))
    }

    fn set_light_profile(&self, id: &str) -> bool {
        if let Ok(mut engine) = self.engine().write() {
            engine.set_light_profile(id)
        } else {
            false
        }
    }

    fn active_light_profile_id(&self) -> String {
        self.engine()
            .read()
            .map(|e| e.profile_registry().active_profile_id().to_string())
            .unwrap_or_default()
    }

    fn available_light_profiles(&self) -> Vec<(String, String)> {
        self.engine()
            .read()
            .map(|e| {
                e.profile_registry()
                    .available_profiles()
                    .into_iter()
                    .map(|(id, name)| (id.to_string(), name.to_string()))
                    .collect()
            })
            .unwrap_or_default()
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::BTreeMap;
    use std::sync::{Arc, Mutex};

    use crate::controller::NoOpController;
    use crate::runtime::config::RuntimeConfig;
    use crate::runtime::orchestrator::RhythmRuntime;
    use crate::runtime::registry::SimpleDeviceRegistry;
    use crate::runtime::scheduler::NoOpScheduler;
    use crate::runtime::time::MockTimeProvider;
    use crate::spy_controller::{SpyCall, SpyLightController};
    use std::time::{Duration, Instant};

    type SpyTestRuntime =
        RhythmRuntime<SpyLightController, MockTimeProvider, NoOpScheduler, SimpleDeviceRegistry>;
    type SharedSpyTestRuntime = Arc<SpyTestRuntime>;

    fn test_runtime(
    ) -> RhythmRuntime<NoOpController, MockTimeProvider, NoOpScheduler, SimpleDeviceRegistry> {
        RhythmRuntime::new(
            Arc::new(NoOpController::new()),
            MockTimeProvider::default(),
            NoOpScheduler::new(),
            SimpleDeviceRegistry::new(),
            RuntimeConfig::default(),
        )
    }

    fn as_handle(
        rt: &RhythmRuntime<NoOpController, MockTimeProvider, NoOpScheduler, SimpleDeviceRegistry>,
    ) -> &dyn RuntimeHandle {
        rt
    }

    #[derive(Default)]
    struct DefaultingHandle {
        calls: Mutex<Vec<String>>,
    }

    impl DefaultingHandle {
        fn room_snapshot(&self, room_id: &str) -> Option<RoomSnapshot> {
            (room_id == "room-a").then(|| RoomSnapshot {
                id: "room-a".into(),
                name: "Room A".into(),
                kind: LightNodeKind::Room,
                parent_id: None,
                rhythm_enabled: true,
                disabled: false,
                time_offset_minutes: 15.0,
                brightness_offset: -4.0,
                soft_off: true,
                mood_active: false,
                standby_enabled: true,
                hard_off: false,
                profile_settings: RoomProfileSettings::default(),
            })
        }

        fn record(&self, call: impl Into<String>) {
            self.calls.lock().unwrap().push(call.into());
        }
    }

    impl RuntimeHandle for DefaultingHandle {
        fn handle_event(&self, event: &InputEvent) -> Result<bool> {
            self.record(format!("event:{}", event.room_id));
            Ok(true)
        }

        fn sync_rooms(&self) -> Result<()> {
            self.record("sync_rooms");
            Ok(())
        }

        fn set_solar(&self, _solar: SolarTime) -> Result<()> {
            self.record("set_solar");
            Ok(())
        }

        fn set_light_profile_config(&self, _config: LightProfileConfig) -> Result<()> {
            self.record("set_light_profile_config");
            Ok(())
        }

        fn set_mode_configs(&self, _configs: Vec<ModeConfig>) -> Result<()> {
            self.record("set_mode_configs");
            Ok(())
        }

        fn periodic_tick_room(&self, room_id: &str, current_hour: f32) -> Result<()> {
            self.record(format!("periodic:{room_id}:{current_hour}"));
            Ok(())
        }

        fn engine_room_snapshot(&self, room_id: &str) -> Option<RoomSnapshot> {
            self.room_snapshot(room_id)
        }

        fn engine_all_room_snapshots(&self) -> Vec<RoomSnapshot> {
            vec![self.room_snapshot("room-a").unwrap()]
        }

        fn restore_room_state(&self, room_id: &str, state: RestoredRoomState) {
            self.record(format!(
                "restore:{room_id}:{}:{}:{}",
                state.rhythm_enabled, state.soft_off, state.hard_off
            ));
        }

        fn add_room(&self, room_id: &str, room_name: &str) {
            self.record(format!("add:{room_id}:{room_name}"));
        }

        fn remove_room(&self, room_id: &str) {
            self.record(format!("remove:{room_id}"));
        }

        fn dim_room(&self, room_id: &str, factor: f32) -> Result<()> {
            self.record(format!("dim:{room_id}:{factor}"));
            Ok(())
        }

        fn turn_on_room(&self, room_id: &str) -> Result<()> {
            self.record(format!("turn_on:{room_id}"));
            Ok(())
        }

        fn apply_room_command(&self, room_id: &str, _command: LightingCommand) -> Result<()> {
            self.record(format!("apply:{room_id}"));
            Ok(())
        }

        fn lights_off_room(&self, room_id: &str, transition_ms: Option<u32>) -> Result<()> {
            self.record(format!("off:{room_id}:{transition_ms:?}"));
            Ok(())
        }

        fn set_power_save(&self, enabled: bool) -> Vec<String> {
            self.record(format!("power_save:{enabled}"));
            vec!["room-a".into()]
        }

        fn is_power_save(&self) -> bool {
            false
        }

        fn set_room_brightness(&self, room_id: &str, brightness: u8) -> Result<()> {
            self.record(format!("brightness:{room_id}:{brightness}"));
            Ok(())
        }

        fn set_room_time_offset(&self, room_id: &str, offset_minutes: f32) -> Result<()> {
            self.record(format!("offset:{room_id}:{offset_minutes}"));
            Ok(())
        }

        fn idle_brightness(&self) -> u8 {
            7
        }

        fn soft_off_tick_room(&self, room_id: &str) -> Result<()> {
            self.record(format!("soft_off:{room_id}"));
            Ok(())
        }

        fn any_lights_on(&self, room_id: &str) -> Result<bool> {
            self.record(format!("any_lights_on:{room_id}"));
            Ok(false)
        }

        fn current_hour(&self) -> f32 {
            12.5
        }

        fn set_light_profile(&self, id: &str) -> bool {
            self.record(format!("profile:{id}"));
            id == crate::RHYTHM_PROFILE_ID
        }

        fn active_light_profile_id(&self) -> String {
            crate::RHYTHM_PROFILE_ID.into()
        }

        fn available_light_profiles(&self) -> Vec<(String, String)> {
            vec![(crate::RHYTHM_PROFILE_ID.into(), "Rhythm".into())]
        }
    }

    #[test]
    fn runtime_handle_default_contracts_preserve_legacy_room_runtime_behavior() {
        let handle = DefaultingHandle::default();

        let input = InputEvent::new("room-a", crate::runtime::events::ButtonAction::OnPress);
        let outcome = RuntimeHandle::plan_input_event(&handle, &input, Some(false)).unwrap();
        match outcome {
            RhythmInputPlanOutcome::Plan {
                plan,
                turned_on,
                dispatch_records,
            } => {
                assert!(plan.is_empty());
                assert!(turned_on);
                assert!(dispatch_records.is_empty());
            }
            other => panic!("unexpected input outcome: {other:?}"),
        }

        let tick = TickContext {
            node_id: "device-a".into(),
            hour: 14.25,
            epoch_ms: Some(123),
            metadata: BTreeMap::new(),
        };
        let periodic =
            RuntimeHandle::plan_periodic_node_tick(&handle, &tick, "room-a", Some(true)).unwrap();
        match periodic {
            RhythmPeriodicPlanOutcome::Plan {
                plan,
                dispatch_records,
            } => {
                assert!(plan.is_empty());
                assert!(dispatch_records.is_empty());
            }
            other => panic!("unexpected periodic outcome: {other:?}"),
        }

        RuntimeHandle::record_rhythm_dispatches(&handle, &[]).unwrap();
        RuntimeHandle::set_sun_times(
            &handle,
            SunTimes {
                sunrise: 6.25,
                sunset: 19.75,
                day_length: 13.5,
            },
        )
        .unwrap();
        RuntimeHandle::clear_sun_times(&handle).unwrap();
        assert!(
            RuntimeHandle::set_room_curve_color_temperature(&handle, "room-a", 2700, true)
                .unwrap_err()
                .to_string()
                .contains("unavailable")
        );

        let node = RuntimeHandle::engine_node_snapshot(&handle, "room-a").unwrap();
        assert_eq!(node.id, "room-a");
        assert_eq!(node.kind, LightNodeKind::Room);
        assert_eq!(RuntimeHandle::engine_all_node_snapshots(&handle).len(), 1);
        assert_eq!(
            RuntimeHandle::engine_effective_node_snapshot(&handle, "room-a")
                .unwrap()
                .brightness_offset,
            -4.0
        );
        assert_eq!(
            RuntimeHandle::engine_all_effective_node_snapshots(&handle).len(),
            1
        );

        let restored_node = RestoredNodeState::from(&node);
        let restored_room = RestoredRoomState::from(&restored_node);
        assert!(restored_room.rhythm_enabled);
        assert!(restored_room.soft_off);
        RuntimeHandle::restore_node_state(&handle, "room-a", restored_node);
        RuntimeHandle::add_node(
            &handle,
            "device-a",
            "Device A",
            LightNodeKind::LightDevice,
            Some("room-a".into()),
        );
        RuntimeHandle::remove_node(&handle, "device-a");
        RuntimeHandle::mood_tick_room(&handle, "room-a").unwrap();

        let calls = handle.calls.lock().unwrap().clone();
        assert!(calls.contains(&"event:room-a".to_string()));
        assert!(calls.contains(&"periodic:room-a:14.25".to_string()));
        assert!(calls.iter().any(|call| call.starts_with("restore:room-a")));
        assert!(calls.contains(&"add:device-a:Device A".to_string()));
        assert!(calls.contains(&"remove:device-a".to_string()));
        assert!(calls.contains(&"soft_off:room-a".to_string()));
    }

    #[test]
    fn engine_room_snapshot_missing_returns_none() {
        let rt = test_runtime();
        let handle = as_handle(&rt);
        assert!(handle.engine_room_snapshot("nonexistent").is_none());
    }

    #[test]
    fn engine_room_snapshot_returns_some_for_existing() {
        let rt = test_runtime();
        let handle = as_handle(&rt);
        handle.add_room("kitchen", "Kitchen");
        let snap = handle.engine_room_snapshot("kitchen");
        assert!(snap.is_some());
        let snap = snap.unwrap();
        assert_eq!(snap.id, "kitchen");
        assert_eq!(snap.name, "Kitchen");
    }

    #[test]
    fn engine_all_room_snapshots_empty_initially() {
        let rt = test_runtime();
        let handle = as_handle(&rt);
        assert!(handle.engine_all_room_snapshots().is_empty());
    }

    #[test]
    fn engine_all_room_snapshots_populated_after_add() {
        let rt = test_runtime();
        let handle = as_handle(&rt);
        handle.add_room("room1", "Room 1");
        handle.add_room("room2", "Room 2");
        let snaps = handle.engine_all_room_snapshots();
        assert_eq!(snaps.len(), 2);
    }

    #[test]
    fn add_and_remove_room() {
        let rt = test_runtime();
        let handle = as_handle(&rt);
        handle.add_room("temp", "Temp Room");
        assert!(handle.engine_room_snapshot("temp").is_some());
        handle.remove_room("temp");
        assert!(handle.engine_room_snapshot("temp").is_none());
    }

    #[test]
    fn restore_room_state_updates_snapshot() {
        let rt = test_runtime();
        let handle = as_handle(&rt);
        handle.add_room("living", "Living Room");

        handle.restore_room_state(
            "living",
            RestoredRoomState {
                rhythm_enabled: false,
                disabled: true,
                time_offset_minutes: 30.0,
                brightness_offset: 5.0,
                soft_off: true,
                mood_active: false,
                standby_enabled: false,
                hard_off: false,
                profile_settings: crate::RoomProfileSettings::default(),
            },
        );

        let snap = handle.engine_room_snapshot("living").unwrap();
        assert!(!snap.rhythm_enabled);
        assert!(snap.disabled);
        assert!((snap.time_offset_minutes - 30.0).abs() < f32::EPSILON);
        assert!((snap.brightness_offset - 5.0).abs() < f32::EPSILON);
        assert!(snap.soft_off);
        assert!(!snap.hard_off);
    }

    #[test]
    fn portable_preferences_preserve_newer_pause_live_state_and_unmapped_nodes() {
        let rt = test_runtime();
        let handle = as_handle(&rt);
        handle.add_room("mapped", "Mapped");
        handle.add_room("unmapped", "Unmapped");
        let reviewed = handle.engine_node_snapshot("mapped").unwrap();
        // HA observations/manual actions arrive after migration preflight.
        for id in ["mapped", "unmapped"] {
            let mut current = RestoredNodeState::from(&handle.engine_node_snapshot(id).unwrap());
            current.rhythm_enabled = !reviewed.rhythm_enabled;
            current.hard_off = true;
            current.brightness_offset = 13.0;
            current.profile_settings.light_schedule =
                Some(crate::LightScheduleAssignment::Unscheduled {
                    active_mode: crate::RhythmMode::Sleep,
                });
            current
                .profile_settings
                .light_schedule_modes
                .insert("weekday".into(), crate::RhythmMode::Sleep);
            handle.restore_node_state(id, current);
        }
        let unmapped = handle.engine_node_snapshot("unmapped").unwrap();
        let applied = handle
            .apply_light_node_preferences(
                vec![LightNodePreferencesUpdate {
                    node_id: "mapped".into(),
                    preferences: LightNodePreferences {
                        rhythm_enabled: reviewed.rhythm_enabled,
                        disabled: false,
                        standby_enabled: true,
                        profile_settings: RoomProfileSettings {
                            motion_activation_enabled: Some(false),
                            light_schedule: Some(crate::LightScheduleAssignment::Named {
                                schedule_id: "weekday".into(),
                                active_mode: crate::RhythmMode::Day,
                            }),
                            ..Default::default()
                        },
                    },
                    expected_rhythm_enabled: reviewed.rhythm_enabled,
                }],
                crate::RhythmMode::Day,
            )
            .unwrap();
        assert!(
            !applied,
            "newer observed enablement wins over migration snapshot"
        );
        let mapped = handle.engine_node_snapshot("mapped").unwrap();
        assert_eq!(mapped.rhythm_enabled, !reviewed.rhythm_enabled);
        assert!(mapped.hard_off);
        assert_eq!(mapped.brightness_offset, 13.0);
        assert!(mapped.standby_enabled);
        assert_eq!(
            mapped
                .profile_settings
                .light_schedule
                .as_ref()
                .unwrap()
                .active_mode(),
            Some(crate::RhythmMode::Sleep)
        );
        assert_eq!(
            mapped.profile_settings.light_schedule_modes["weekday"],
            crate::RhythmMode::Sleep
        );
        assert_eq!(
            mapped.profile_settings.motion_activation_enabled,
            Some(false)
        );
        let after = handle.engine_node_snapshot("unmapped").unwrap();
        assert_eq!(
            (
                after.rhythm_enabled,
                after.hard_off,
                after.brightness_offset,
                after.profile_settings
            ),
            (
                unmapped.rhythm_enabled,
                unmapped.hard_off,
                unmapped.brightness_offset,
                unmapped.profile_settings
            )
        );
    }

    #[test]
    fn portable_preferences_resolve_live_child_mode_before_replacing_parent_settings() {
        let rt = test_runtime();
        let handle = as_handle(&rt);
        handle.add_room("parent", "Parent");
        handle.add_node("child", "Child", LightNodeKind::Room, Some("parent".into()));
        let parent = handle.engine_node_snapshot("parent").unwrap();
        let child = handle.engine_node_snapshot("child").unwrap();
        // A destination mode change after review must win, even when that
        // parent's assignment is removed by the same reviewed transfer.
        let mut live_parent = RestoredNodeState::from(&parent);
        live_parent.profile_settings.light_schedule =
            Some(crate::LightScheduleAssignment::Unscheduled {
                active_mode: crate::RhythmMode::Sleep,
            });
        handle.restore_node_state("parent", live_parent);
        let update = |snapshot: &NodeSnapshot, profile_settings| LightNodePreferencesUpdate {
            node_id: snapshot.id.clone(),
            preferences: LightNodePreferences {
                rhythm_enabled: snapshot.rhythm_enabled,
                disabled: snapshot.disabled,
                standby_enabled: snapshot.standby_enabled,
                profile_settings,
            },
            expected_rhythm_enabled: snapshot.rhythm_enabled,
        };
        handle
            .apply_light_node_preferences(
                vec![
                    update(&parent, RoomProfileSettings::default()),
                    update(
                        &child,
                        RoomProfileSettings {
                            light_schedule: Some(crate::LightScheduleAssignment::Unscheduled {
                                active_mode: crate::RhythmMode::Day,
                            }),
                            ..Default::default()
                        },
                    ),
                ],
                crate::RhythmMode::Day,
            )
            .unwrap();
        assert!(handle
            .engine_node_snapshot("parent")
            .unwrap()
            .profile_settings
            .light_schedule
            .is_none());
        assert_eq!(
            handle
                .engine_effective_node_snapshot("child")
                .unwrap()
                .profile_settings
                .light_schedule
                .unwrap()
                .active_mode(),
            Some(crate::RhythmMode::Sleep)
        );
    }

    fn spy_runtime() -> (SharedSpyTestRuntime, Arc<SpyLightController>) {
        let spy = Arc::new(SpyLightController::new());
        let runtime = Arc::new(RhythmRuntime::new(
            spy.clone(),
            MockTimeProvider::default(),
            NoOpScheduler::new(),
            SimpleDeviceRegistry::new(),
            RuntimeConfig::default(),
        ));
        (runtime, spy)
    }

    fn restored_active_room_state() -> RestoredRoomState {
        RestoredRoomState {
            rhythm_enabled: true,
            disabled: false,
            time_offset_minutes: 0.0,
            brightness_offset: 0.0,
            soft_off: false,
            mood_active: false,
            standby_enabled: false,
            hard_off: false,
            profile_settings: crate::RoomProfileSettings::default(),
        }
    }

    fn restored_active_node_state() -> RestoredNodeState {
        RestoredNodeState {
            rhythm_enabled: true,
            disabled: false,
            time_offset_minutes: 0.0,
            brightness_offset: 0.0,
            soft_off: false,
            mood_active: false,
            standby_enabled: false,
            hard_off: false,
            profile_settings: crate::RoomProfileSettings::default(),
        }
    }

    fn room_warning_active(runtime: &SpyTestRuntime, room_id: &str) -> bool {
        runtime
            .engine()
            .read()
            .unwrap()
            .rooms()
            .get(room_id)
            .unwrap()
            .warning_active
    }

    #[test]
    fn restore_node_state_clears_motion_warning_dim() {
        let (runtime, spy) = spy_runtime();
        let handle = runtime.as_ref() as &dyn RuntimeHandle;

        handle.add_room("room-a", "Room A");
        handle.restore_node_state("room-a", restored_active_node_state());
        handle.dim_room("room-a", 0.5).unwrap();
        assert!(room_warning_active(runtime.as_ref(), "room-a"));

        handle.restore_node_state("room-a", restored_active_node_state());
        assert!(!room_warning_active(runtime.as_ref(), "room-a"));

        spy.set_any_lights_on(true);
        spy.reset();
        handle.periodic_tick_node("room-a", "room-a", 18.0).unwrap();
        assert_eq!(spy.turn_on_count(), 1);
    }

    #[test]
    fn set_room_time_offset_clears_motion_warning_dim() {
        let (runtime, spy) = spy_runtime();
        let handle = runtime.as_ref() as &dyn RuntimeHandle;

        handle.add_room("room-a", "Room A");
        handle.restore_room_state("room-a", restored_active_room_state());
        handle.dim_room("room-a", 0.5).unwrap();
        assert!(room_warning_active(runtime.as_ref(), "room-a"));

        spy.reset();
        handle.set_room_time_offset("room-a", 30.0).unwrap();
        assert!(!room_warning_active(runtime.as_ref(), "room-a"));
        assert_eq!(spy.turn_on_count(), 1);
    }

    #[test]
    fn apply_room_command_clears_motion_warning_dim() {
        let (runtime, spy) = spy_runtime();
        let handle = runtime.as_ref() as &dyn RuntimeHandle;

        handle.add_room("room-a", "Room A");
        handle.restore_room_state("room-a", restored_active_room_state());
        handle.dim_room("room-a", 0.5).unwrap();
        assert!(room_warning_active(runtime.as_ref(), "room-a"));

        spy.reset();
        handle
            .apply_room_command("room-a", LightingCommand::new(42, 2700))
            .unwrap();
        assert!(!room_warning_active(runtime.as_ref(), "room-a"));
        assert_eq!(
            spy.last_command_for("room-a")
                .map(|command| command.brightness),
            Some(42)
        );
    }

    #[test]
    fn adaptive_turn_on_log_message_includes_dispatch_values() {
        let command = LightingCommand::with_transition(47, 1805, 30_000);
        let line = adaptive_turn_on_log_message(
            "Staircase (49e74494-5737-4da3-98ae-8d4e32087a14)",
            &command,
        );

        assert!(line.contains("room_command_dispatch: room=Staircase"));
        assert!(line.contains("source=adaptive_turn_on"));
        assert!(line.contains("bri=47"));
        assert!(line.contains("kelvin=1805"));
        assert!(line.contains("transition_ms=Some(30000)"));
        assert!(line.contains("direct_color=false"));
    }

    fn wait_for_any_lights_on_call(spy: &SpyLightController, room_id: &str) {
        let deadline = Instant::now() + Duration::from_secs(1);
        while Instant::now() < deadline {
            if spy.calls().into_iter().any(|call| {
                matches!(call, SpyCall::AnyLightsOn { room_id: call_room_id } if call_room_id == room_id)
            }) {
                return;
            }
            std::thread::sleep(Duration::from_millis(5));
        }
        panic!("Timed out waiting for any_lights_on({})", room_id);
    }

    // Tests that call block_on() internally require a sync executor feature.
    // The workspace normally exercises these through rhythm-os/rhythm-addon.

    #[test]
    fn periodic_tick_room_succeeds() {
        let rt = test_runtime();
        let handle = as_handle(&rt);
        handle.add_room("room1", "Room 1");
        let result = handle.periodic_tick_room("room1", 14.0);
        assert!(result.is_ok());
    }

    #[test]
    fn set_room_brightness_succeeds() {
        let rt = test_runtime();
        let handle = as_handle(&rt);
        handle.add_room("room1", "Room 1");
        let result = handle.set_room_brightness("room1", 75);
        assert!(result.is_ok());
    }

    #[test]
    fn set_room_time_offset_succeeds() {
        let rt = test_runtime();
        let handle = as_handle(&rt);
        handle.add_room("room1", "Room 1");
        let result = handle.set_room_time_offset("room1", 30.0);
        assert!(result.is_ok());
    }

    #[test]
    fn set_and_query_power_save() {
        let rt = test_runtime();
        let handle = as_handle(&rt);
        // Default is true (DEFAULT_POWER_SAVE = true)
        assert!(handle.is_power_save());
        handle.set_power_save(false);
        assert!(!handle.is_power_save());
        handle.set_power_save(true);
        assert!(handle.is_power_save());
    }

    #[test]
    fn any_lights_on_returns_false_for_noop() {
        let rt = test_runtime();
        let handle = as_handle(&rt);
        // NoOpController always returns false
        let result = handle.any_lights_on("room1");
        assert!(result.is_ok());
        assert!(!result.unwrap());
    }

    #[test]
    fn slow_periodic_tick_does_not_block_turn_on_room_for_other_room() {
        let (runtime, spy) = spy_runtime();
        runtime.add_room("room-a", "Room A");
        runtime.add_room("room-b", "Room B");
        runtime.restore_room_state("room-a", restored_active_room_state());
        spy.set_any_lights_on(true);
        spy.set_turn_on_delay_for_room("room-a", Duration::from_millis(250));

        let runtime_for_thread = runtime.clone();
        let background = std::thread::spawn(move || {
            RuntimeHandle::periodic_tick_node(runtime_for_thread.as_ref(), "room-a", "room-a", 14.0)
        });

        wait_for_any_lights_on_call(&spy, "room-a");

        let start = Instant::now();
        RuntimeHandle::turn_on_room(runtime.as_ref(), "room-b").unwrap();
        let elapsed = start.elapsed();

        background.join().unwrap().unwrap();

        assert!(
            elapsed < Duration::from_millis(150),
            "turn_on_room on room-b took {:?} while room-a periodic dispatch was slow",
            elapsed
        );
        let turn_on_rooms: Vec<_> = spy
            .turn_on_calls()
            .into_iter()
            .map(|(room_id, _)| room_id)
            .collect();
        assert!(turn_on_rooms.contains(&"room-a".to_string()));
        assert!(turn_on_rooms.contains(&"room-b".to_string()));
    }

    #[test]
    fn slow_periodic_tick_does_not_block_button_press_for_other_room() {
        let (runtime, spy) = spy_runtime();
        runtime.add_room("room-a", "Room A");
        runtime.add_room("room-b", "Room B");
        runtime.restore_room_state("room-a", restored_active_room_state());
        spy.set_any_lights_on(true);
        spy.set_turn_on_delay_for_room("room-a", Duration::from_millis(250));

        let runtime_for_thread = runtime.clone();
        let background = std::thread::spawn(move || {
            RuntimeHandle::periodic_tick_node(runtime_for_thread.as_ref(), "room-a", "room-a", 14.0)
        });

        wait_for_any_lights_on_call(&spy, "room-a");

        let start = Instant::now();
        RuntimeHandle::handle_event(
            runtime.as_ref(),
            &InputEvent::new("room-b", crate::runtime::events::ButtonAction::OnPress),
        )
        .unwrap();
        let elapsed = start.elapsed();

        background.join().unwrap().unwrap();

        assert!(
            elapsed < Duration::from_millis(150),
            "handle_event on room-b took {:?} while room-a periodic dispatch was slow",
            elapsed
        );
        let turn_on_rooms: Vec<_> = spy
            .turn_on_calls()
            .into_iter()
            .map(|(room_id, _)| room_id)
            .collect();
        assert!(turn_on_rooms.contains(&"room-a".to_string()));
        assert!(turn_on_rooms.contains(&"room-b".to_string()));
    }

    #[test]
    fn apply_room_command_preserves_periodic_dedupe_cache() {
        let (runtime, spy) = spy_runtime();
        runtime.add_room("room-a", "Room A");
        runtime.restore_room_state("room-a", restored_active_room_state());
        spy.set_any_lights_on(true);

        RuntimeHandle::periodic_tick_node(runtime.as_ref(), "room-a", "room-a", 14.0).unwrap();
        let command = spy
            .last_command_for("room-a")
            .expect("periodic tick should dispatch command");

        spy.reset();
        RuntimeHandle::apply_room_command(runtime.as_ref(), "room-a", command).unwrap();
        assert_eq!(spy.turn_on_count(), 1);

        spy.reset();
        RuntimeHandle::periodic_tick_node(runtime.as_ref(), "room-a", "room-a", 14.0).unwrap();
        assert_eq!(
            spy.turn_on_count(),
            0,
            "matching apply_room_command should keep periodic dedupe cache hot"
        );
    }

    #[test]
    fn same_room_dispatches_remain_serialized() {
        let (runtime, spy) = spy_runtime();
        runtime.add_room("room-a", "Room A");
        runtime.restore_room_state("room-a", restored_active_room_state());
        spy.set_any_lights_on(true);
        spy.set_turn_on_delay_for_room("room-a", Duration::from_millis(250));

        let runtime_for_thread = runtime.clone();
        let background = std::thread::spawn(move || {
            RuntimeHandle::periodic_tick_node(runtime_for_thread.as_ref(), "room-a", "room-a", 14.0)
        });

        wait_for_any_lights_on_call(&spy, "room-a");

        let start = Instant::now();
        RuntimeHandle::turn_on_room(runtime.as_ref(), "room-a").unwrap();
        let elapsed = start.elapsed();

        background.join().unwrap().unwrap();

        assert!(
            elapsed >= Duration::from_millis(200),
            "same-room turn_on_room should wait behind in-flight periodic dispatch, elapsed {:?}",
            elapsed
        );
        assert_eq!(spy.turn_on_count(), 2);
    }
}
