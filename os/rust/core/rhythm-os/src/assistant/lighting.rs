//! Room-scoped agent lighting. All device I/O uses the ordinary Rhythm router.
use super::{
    object_schema, operation, LightAssistantError as Error, LightAssistantOperationDto,
    OperationTier,
};
use crate::api_types::NodeStateDto;
use crate::commands;
use crate::scenes::{SceneApplyResponse, SceneDraftPreviewRequest, ScenePreviewRequest};
use crate::state::{current_epoch_ms, AppState, SharedState};
use rhythm_core::runtime::handle::ReviewedLightEdit;
use rhythm_core::{
    CurveContext, LightCurveShape, LightNodeKind, LightProfile, LightProfileConfig,
    LightProfileModule, LightProfileNodeOverride, NodeSnapshot, RhythmMode, RoomModeState,
    RuntimeHandle,
};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use std::collections::BTreeMap;
use std::sync::{Arc, MutexGuard};

const PLAN_LIFETIME_MS: u64 = 5 * 60 * 1000;

#[derive(Debug)]
pub struct LightPlan {
    pub(super) id: String,
    expires_ms: u64,
    server: String,
    contract: String,
    operation: &'static str,
    room_id: String,
    trial_id: Option<String>,
    reverting_absorb: bool,
    room_mode: RhythmMode,
    global_mode: RhythmMode,
    modes: Vec<rhythm_core::ModeConfig>,
    solar_times: Option<(f32, f32)>,
    transitions: Vec<rhythm_core::ModeTransitionConfig>,
    base: LightProfileConfig,
    nodes: Vec<NodeSnapshot>,
    edit: ReviewedLightEdit,
}

#[derive(Deserialize, Serialize)]
struct AbsorbState {
    profile: LightProfileConfig,
    offsets: BTreeMap<String, f32>,
}

#[derive(Deserialize)]
struct AbsorbInverse {
    expected: AbsorbState,
    restore: AbsorbState,
}

// This entry point accepts only the inverse read back from the hub's verified
// change journal. No model-callable operation accepts arbitrary shared snapshots.
pub(super) fn plan_absorb_inverse(state: &SharedState, args: &Value) -> Result<Value> {
    let inverse: AbsorbInverse = serde_json::from_value(args.clone()).map_err(|_| stale())?;
    let room = room_state(state, &string(args, "room_id")?)?;
    plan(state, &room, "plan_absorb_offset", args, Some(&inverse))
}

type Result<T> = std::result::Result<T, Error>;
fn invalid(message: impl Into<String>) -> Error {
    Error::bad_request("invalid_lighting_request", message)
}
fn stale() -> Error {
    Error::conflict(
        "lighting_plan_changed",
        "Refresh this room and review a new proposal.",
    )
}
fn unavailable(message: impl Into<String>) -> Error {
    Error::bad_request("lighting_unavailable", message)
}
fn uncertain() -> Error {
    Error {
        status: 503,
        code: "lighting_outcome_uncertain",
        message: "Read room and device state before repeating this operation.".into(),
        retryable: false,
        mutation_may_have_applied: true,
        trial_id: None,
    }
}
fn dispatch_error(error: anyhow::Error) -> Error {
    if let Some(trial) = error.downcast_ref::<commands::TrialOutputError>() {
        Error {
            trial_id: Some(trial.trial_id.clone()),
            message: trial.message.clone(),
            ..uncertain()
        }
    } else if error.is::<commands::UnknownLightingReference>() {
        invalid(error.to_string())
    } else {
        uncertain()
    }
}

fn lock(state: &SharedState) -> Result<MutexGuard<'_, AppState>> {
    state
        .lock()
        .map_err(|_| Error::internal("state_unavailable", "Hub state unavailable."))
}
fn string(args: &Value, key: &str) -> Result<String> {
    args[key]
        .as_str()
        .filter(|s| !s.trim().is_empty() && s.len() <= 256)
        .map(str::to_owned)
        .ok_or_else(|| invalid(format!("Expected {key}.")))
}
fn num(args: &Value, key: &str, min: f64, max: f64) -> Result<f32> {
    args[key]
        .as_f64()
        .filter(|v| (min..=max).contains(v))
        .map(|v| v as f32)
        .ok_or_else(|| invalid(format!("{key} is outside the supported range.")))
}
fn int(args: &Value, key: &str, min: i64, max: i64) -> Result<i64> {
    args[key]
        .as_i64()
        .filter(|v| (min..=max).contains(v))
        .ok_or_else(|| invalid(format!("Expected integer {key} in {min}..{max}.")))
}
fn enum_arg<'a>(args: &'a Value, key: &str, values: &[&str]) -> Result<&'a str> {
    args[key]
        .as_str()
        .filter(|v| values.contains(v))
        .ok_or_else(|| invalid(format!("Unsupported {key}.")))
}
fn str_schema() -> Value {
    json!({"type":"string","minLength":1,"maxLength":256})
}
fn number_schema(min: f64, max: f64) -> Value {
    json!({"type":"number","minimum":min,"maximum":max})
}
fn int_schema(min: i32, max: i32) -> Value {
    json!({"type":"integer","minimum":min,"maximum":max})
}

fn room_override_schema() -> Value {
    let unit = number_schema(0., 1.);
    let width = number_schema(0.2, 2.);
    let byte = int_schema(0, 255);
    let hour = number_schema(0., 24.);
    let direct_color = json!({"anyOf":[{"type":"null"},object_schema(&["xy","rgb"],json!({
        "xy":object_schema(&["x","y"],json!({"x":unit,"y":unit})),
        "rgb":object_schema(&["r","g","b"],json!({"r":byte,"g":byte,"b":byte}))
    }))]});
    let curve = json!({"oneOf":[
        object_schema(&["type","width_left_bri","width_right_bri","width_left_cct","width_right_cct","shape_p"],json!({
            "type":{"const":"super-gaussian"},"width_left_bri":width,"width_right_bri":width,
            "width_left_cct":width,"width_right_cct":width,"shape_p":number_schema(2.,10.), "direct_color":direct_color
        })),
        object_schema(&["type","brightness","color_temp"],json!({"type":{"const":"constant"},
            "brightness":unit,"color_temp":unit,"direct_color":direct_color})),
        object_schema(&["type","keyframes"],json!({"type":{"const":"palette"},"keyframes":{"type":"array","minItems":1,"items":
            object_schema(&["hour","r","g","b"],json!({"hour":hour,"r":byte,"g":byte,"b":byte}))}})),
        object_schema(&["type"],json!({"type":{"const":"inherit-active"}}))
    ]});
    let unsigned = json!({"type":"integer","minimum":0,"maximum":u32::MAX});
    let timer = json!({"oneOf":[
        object_schema(&["mode"],json!({"mode":{"const":"auto"}})),
        object_schema(&["mode","value"],json!({"mode":{"const":"fixed"},"value":unsigned})),
        object_schema(&["mode","breakpoints"],json!({"mode":{"const":"scheduled"},"breakpoints":{"type":"array","minItems":1,
            "items":object_schema(&["hour","value"],json!({"hour":hour,"value":unsigned}))}}))
    ]});
    json!({"type":["object","null"],"additionalProperties":false,"properties":{
        "min_brightness":int_schema(1,100),"max_brightness":int_schema(1,100),
        "min_color_temp":int_schema(500,25000),"max_color_temp":int_schema(500,25000),
        "max_dim_steps":int_schema(1,255),"curve":curve,"fade_ms":timer,"motion_timeout_secs":timer,"rhythm_interval_secs":timer
    }})
}

/// Restrict assistant documents to fields understood by this hub while
/// keeping the persisted serde models forward-compatible with older apps.
fn supported_document_fields(input: &Value, typed: &Value) -> bool {
    match input {
        Value::Object(fields) => fields.iter().all(|(key, value)| {
            (key == "direct_color" && value.is_null())
                || typed
                    .get(key)
                    .is_some_and(|known| supported_document_fields(value, known))
        }),
        Value::Array(items) => typed.as_array().is_some_and(|known| {
            items.len() == known.len()
                && items
                    .iter()
                    .zip(known)
                    .all(|(item, known)| supported_document_fields(item, known))
        }),
        _ => true,
    }
}

fn result_schema(id: &str) -> Value {
    // Receipts are additive. Mark only fields the operation always supplies
    // as required, so clients written against an earlier hub can still parse them.
    let text = json!({"type": "string"});
    let boolean = json!({"type": "boolean"});
    let list = json!({"type": "array"});
    let (required, properties) = match id {
        "plan_room_tuning"
        | "plan_absorb_offset"
        | "plan_room_profile_override"
        | "plan_room_offset" => (
            vec![
                "plan_id",
                "operation",
                "room_id",
                "profile_id",
                "affected_rooms",
                "cleared_offsets",
                "samples",
                "day_comparison",
                "requires_confirmation",
            ],
            json!({"plan_id":text,"operation":text,"room_id":text,"profile_id":text,"affected_rooms":list,
                "cleared_offsets":list,"samples":list,"day_comparison":{"type":"object"},"requires_confirmation":boolean}),
        ),
        "apply_room_tuning"
        | "apply_absorb_offset"
        | "apply_room_profile_override"
        | "apply_room_offset" => (
            vec![
                "plan_id",
                "operation",
                "status",
                "canonical_readback_verified",
            ],
            json!({"plan_id":text,"operation":text,"status":text,"canonical_readback_verified":boolean}),
        ),
        "read_room_lighting_setup" => (
            vec!["room_id", "scenes", "schedules", "transitions", "bindings"],
            json!({"room_id":text,"scenes":list,"schedules":list,"transitions":list,"bindings":list}),
        ),
        "sample_room_curve" => (
            vec![
                "kind",
                "room_id",
                "profile_id",
                "hour",
                "brightness",
                "kelvin",
            ],
            json!({"kind":text,"room_id":text,"profile_id":text,"hour":number_schema(0.,24.),
                "brightness":int_schema(0,100),"kelvin":{"type":"integer"}}),
        ),
        _ => (
            vec![
                "room_id",
                "profile_id",
                "canonical_brightness",
                "canonical_kelvin",
                "light_readback",
            ],
            json!({"room_id":text,"profile_id":text,"canonical_brightness":int_schema(0,100),
                "canonical_kelvin":{"type":"integer"},"light_readback":{"type":"array","items":{
                    "type":"object","required":["light_id","availability","verification","observed"]}},
                "trial_id":text,"server_acknowledged":boolean,"physical_verification":text}),
        ),
    };
    json!({"type":"object","required":required,"properties":properties})
}

pub fn operations() -> Vec<LightAssistantOperationDto> {
    use OperationTier::*;
    let mut ops = Vec::new();
    let mut room_op = |id, description, tier, fields: Vec<(&str, Value)>| {
        let mut props = json!({"room_id":str_schema()});
        let mut required = vec!["room_id"];
        for (key, schema) in fields {
            required.push(key);
            props[key] = schema;
        }
        if matches!(
            id,
            "preview_room_scene_draft" | "set_room_color" | "try_room_offset"
        ) {
            props["duration_seconds"] = int_schema(1, commands::MAX_ASSISTANT_PREVIEW_SECONDS);
        }
        ops.push(operation(
            id,
            description,
            tier,
            object_schema(&required, props),
            result_schema(id),
        ));
    };
    room_op(
        "explain_room_output",
        "Read the selected room's resolved Day or Sleep mode, schedule, Low Glow/scene state, profile, manual offsets and observed lights. Start here when a room is too dim.",
        Read,
        vec![],
    );
    room_op(
        "read_room_lighting_setup",
        "List selectable scenes, schedules, transitions and bindings for this hub and room.",
        Read,
        vec![],
    );
    room_op(
        "sample_room_curve",
        "Sample the current lighting profile and its offsets at a local decimal hour. A sample predicts output; it does not change lights.",
        Read,
        vec![("hour",number_schema(0.,23.999))],
    );
    room_op(
        "control_room_power",
        "Turn the room on adaptively, use its configured off behavior (can enter Low Glow), or turn every managed light fully off.",
        TemporaryLightOutput,
        vec![("power",json!({"enum":["on","off","hard_off"]}))],
    );
    room_op(
        "adjust_room_brightness",
        "Adjust adaptive brightness by percentage points. For 'a little brighter', try +5. Power may turn on. Read the lights afterwards.",
        TemporaryLightOutput,
        vec![("delta_percent",int_schema(-100,100))],
    );
    room_op(
        "adjust_room_warmth",
        "Set an adaptive Kelvin target while preserving brightness. Lower Kelvin is warmer. Some profiles or lamps cannot render the requested temperature.",
        TemporaryLightOutput,
        vec![("kelvin",int_schema(500,25000))],
    );
    room_op(
        "set_room_color",
        "Show an RGB color at the room's current brightness for duration_seconds (default 60). The preview can turn lights on. Undo using the returned trial ID.",
        TemporaryLightOutput,
        vec![("red",int_schema(0,255)),("green",int_schema(0,255)),("blue",int_schema(0,255))],
    );
    room_op(
        "step_room_curve",
        "Move the active room up (brighter, cooler) or down (dimmer, warmer) one step on its profile.",
        TemporaryLightOutput,
        vec![("direction",json!({"enum":["up","down"]}))],
    );
    room_op(
        "try_room_offset",
        "Show a time-shifted look for duration_seconds (default 60). Use offset_minutes of -60 for one hour earlier. Undo with the trial ID, or review Absorb to change the shared profile.",
        TemporaryLightOutput,
        vec![("offset_minutes",number_schema(-720.,720.))],
    );
    room_op(
        "plan_room_offset",
        "Review keeping a room at an absolute offset from its adaptive curve. End any trial first. Zero resumes the unshifted curve.",
        Read,
        vec![("offset_minutes",number_schema(-720.,720.))],
    );
    room_op(
        "undo_room_trial",
        "End a live preview on the selected room and restore its current Rhythm behavior. Only use the trial ID returned by the preview.",
        TemporaryLightOutput,
        vec![("trial_id",str_schema())],
    );
    room_op(
        "return_room_to_schedule",
        "Resume adaptation without issuing a power command, reset manual offsets (may turn lights on), or restore the scheduled mode's default power and look.",
        TemporaryLightOutput,
        vec![("behavior",json!({"enum":["resume","reset_offsets","scheduled_default"]}))],
    );
    room_op(
        "preview_room_scene_draft",
        "Audition an unsaved Rhythm scene in one room for duration_seconds (default 60). Undo the trial or review a scene preview commit to keep it.",
        TemporaryLightOutput,
        vec![("scene",json!({"type":"object","required":["id","name","light"]}))],
    );
    room_op(
        "preview_room_scene",
        "Audition a discovered scene for a minute without replacing the room's saved Mood binding. Undo with the trial ID.",
        TemporaryLightOutput,
        vec![("scene_id",str_schema())],
    );
    room_op(
        "apply_room_scene",
        "Use a discovered scene temporarily for the room without replacing its saved Mood binding. Returns an undo ID and expiration time.",
        TemporaryLightOutput,
        vec![("scene_id",str_schema())],
    );
    room_op(
        "plan_room_tuning",
        "Preview a lasting room-only preference and samples at sunset and two hours later. Choose minimum_brightness (1–100 percent) or evening_brightness_width (0.2–2.0, smaller dims later). Both preserve warmth. Changing evening_brightness_width means this room will keep its own curve until the override is removed.",
        Read,
        vec![("setting",json!({"enum":["minimum_brightness","evening_brightness_width"]})),("value",number_schema(0.2,100.))],
    );
    room_op(
        "plan_absorb_offset",
        "Review saving a time-shifted look into the shared profile. This can change brightness AND warmth and clears top-level time offsets across the hub. Review the full affected scope.",
        Read,
        vec![("offset_minutes",number_schema(-720.,720.))],
    );
    ops.push(operation(
        "plan_room_profile_override",
        "Review a room-specific change to its current adaptive profile. Send sparse overrides for curve, brightness or Kelvin bounds, dim steps, or timers. Fields merge with existing room preferences. To restore inheritance send null. The hub simulates a full day before approval.",
        Read,
        object_schema(&["room_id", "profile_id", "profile_override"], json!({
            "room_id":str_schema(), "profile_id":str_schema(), "replace":{"type":"boolean"},
            "profile_override":room_override_schema()
        })),
        result_schema("plan_room_profile_override"),
    ));
    for (id,description) in [("apply_room_profile_override","Save the reviewed room profile override after the person confirms."),("apply_room_offset","Keep the reviewed offset after the person confirms."),("apply_room_tuning","Save the reviewed room-only tuning after the person confirms."),("apply_absorb_offset","Apply the reviewed shared profile and clear the reviewed offsets after the person confirms.")] {
        ops.push(operation(id,description,PersistentChange,object_schema(&["plan_id","confirmed"],json!({"plan_id":str_schema(),"confirmed":{"type":"boolean","const":true}})),result_schema(id)));
    }
    for (id, desc, schema) in [
        ("run_mode_transition","Run a named hub-wide Day/Sleep transition now. This can change power in multiple rooms.",object_schema(&["transition_id"], json!({"transition_id":str_schema()}))),
        ("run_schedule_transition","Run a named schedule transition for every room assigned to it. Review its power defaults first.",object_schema(&["schedule_id","transition_id"],json!({"schedule_id":str_schema(),"transition_id":str_schema()}))),
    ] {
        ops.push(operation(id,desc,TemporaryLightOutput,schema,json!({"type":"object","required":["server_acknowledged","physical_verification"]})));
    }
    ops.push(operation("audition_light",
        "Try one physical light for one minute. Supply a managed independently addressable light_id and output, for example {power:on,brightness:50,color:{kind:kelvin,kelvin:3000}} or {power:off}. To restore its current Rhythm behavior early, send the same light_id and the returned trial_id instead of output.",
        TemporaryLightOutput,object_schema(&["light_id"],json!({
            "light_id":str_schema(), "trial_id":str_schema(),
            "output":{"type":"object","description":"One Rhythm light output. A powered-on output requires a kelvin, rgb or xy color and brightness from 1 to 100."}
        })),json!({"type":"object","required":["light_id","server_acknowledged","light_readback"]})));
    ops.push(operation("read_profile_curve",
        "Read a profile at one hour (now), read sunrise and sunset for a date (solar), or sample an entire day and its curve steps (day). With room_id the day view simulates scheduled before/after targets and per-room overrides at half-hour intervals over the next day. An optional unsaved profile replaces its shared definition for the simulation.",
        Read, object_schema(&["view"],json!({
            "view":{"enum":["day","now","solar"]}, "room_id":str_schema(), "profile_id":str_schema(), "profile":{"type":"object"},
            "date":{"type":"string","minLength":10,"maxLength":10}, "hour":number_schema(0.,23.999),
            "samples_per_hour":int_schema(1,12), "max_steps":int_schema(1,24)
        })), json!({"type":"object"})));
    ops.push(operation("set_house_lighting_mode","Switch the whole hub to Day or Sleep now. Configured transitions and room power defaults can take effect. Report the global scope before use.",TemporaryLightOutput,object_schema(&["mode"],json!({"mode":{"enum":["day","sleep"]}})),json!({"type":"object"})));
    ops
}

struct LightingContext {
    runtime: Arc<dyn RuntimeHandle>,
    room: NodeSnapshot,
    mode: RhythmMode,
    config: LightProfileConfig,
    clock: CurveContext,
}

fn context(app: &AppState, id: &str, room_state: RoomModeState) -> Result<LightingContext> {
    let runtime = app
        .hub_runtime()
        .ok_or_else(|| unavailable("Lighting runtime is offline."))?;
    if app.topology.get(id).is_none() {
        return Err(invalid("Select a discovered Rhythm room."));
    }
    let room = runtime
        .engine_effective_node_snapshot(id)
        .filter(|n| n.kind == LightNodeKind::Room)
        .ok_or_else(|| unavailable("Room is unavailable in the lighting engine."))?;
    let clock = runtime.current_curve_context().unwrap_or_else(|| {
        let mut clock = rhythm_core::curve_context_for_local_datetime(
            app.solar_noon_hour(),
            app.latitude,
            app.longitude,
            app.timezone_name.as_deref(),
            commands::current_local_datetime(app.utc_offset_hours),
        );
        clock.current_hour = runtime.current_hour();
        clock
    });
    let mode = room
        .profile_settings
        .schedule_mode(app.active_mode, clock.current_hour);
    let config = commands::light_profile_registry_from_state(app).profile_config_for_room_state(
        mode,
        room_state,
        Some(&room.profile_settings),
    );
    Ok(LightingContext {
        runtime,
        room,
        mode,
        config,
        clock,
    })
}

impl AppState {
    pub(crate) fn independently_managed_light(&self, id: &str) -> bool {
        self.canonical_registry.get(id).is_some_and(|light| {
            !light.is_removed()
                && light.device_type == rhythm_core::runtime::hub_registry::DeviceType::Light
        }) && self.assistant_lighting_target_allowed(id)
            && self
                .topology
                .light_node_uses_device_dispatch(id, &self.canonical_registry)
    }

    /// Only the delegated lights in an HA area participate in assistant edits.
    pub(crate) fn assistant_lighting_target_allowed(&self, id: &str) -> bool {
        if !self.rhythm_automation_allowed_for_node(id) {
            return false;
        }
        if self.platform_context != "ha_addon" {
            return true;
        }
        let selected = |id: &str| {
            self.canonical_registry.get(id).is_some_and(|d| {
                !d.is_removed()
                    && d.device_type == rhythm_core::runtime::hub_registry::DeviceType::Light
                    && self.ha_selection_allows_light(d)
            })
        };
        match self.topology.get(id) {
            Some(room) => room
                .devices
                .iter()
                .any(|member| selected(&member.device_id)),
            None => selected(id),
        }
    }
}

fn light_reports(app: &AppState, id: &str, since: Option<u64>) -> Vec<Value> {
    let ids = match app.topology.get(id) {
        Some(room) => room.devices.iter().map(|d| d.device_id.as_str()).collect(),
        None => vec![id],
    };
    let now = current_epoch_ms();
    let mut reports = Vec::new();
    for device_id in ids {
        let Some(light) = app.canonical_registry.get(device_id) else {
            continue;
        };
        if light.device_type != rhythm_core::runtime::hub_registry::DeviceType::Light
            || light.is_removed()
        {
            continue;
        }
        let observation = app.light_observations.get(&light.id);
        let capabilities = commands::known_light_capabilities_for_device(light);
        let node = app
            .hub_runtime()
            .and_then(|rt| rt.engine_effective_node_snapshot(&light.id));
        let offline = light
            .active_endpoints()
            .all(|ep| app.hub_connection_status.get(&ep.hub_key) == Some(&false));
        let availability = if offline {
            "unavailable"
        } else {
            observation.map_or("unknown", |o| o.availability.as_str())
        };
        // The HA area can include lights the resident kept under HA control.
        // Their independently reported state cannot verify a Rhythm command.
        let scope = if app.platform_context == "ha_addon" {
            if app.ha_selection_allows_light(light) {
                "ha_selected"
            } else {
                "outside_ha_selection"
            }
        } else {
            "room_member"
        };
        let readback = observation.filter(|o| {
            let source_ms = o
                .source_at_epoch_ms
                .and_then(|ms| u64::try_from(ms).ok())
                .unwrap_or(o.received_at_epoch_ms);
            availability == "available"
                && (o.lights_on.is_some()
                    || o.brightness.is_some()
                    || o.kelvin.is_some()
                    || o.rgb.is_some()
                    || o.xy.is_some())
                && source_ms <= now
                && now.saturating_sub(source_ms) <= 60_000
                && since.is_none_or(|t| source_ms > t && o.received_at_epoch_ms > t)
        });
        reports.push(json!({
            "light_id": light.id,
            "availability": availability,
            "control_scope": scope,
            "adaptation_enabled":node.map(|n| n.rhythm_enabled && !n.disabled && app.light_breaker_enabled && app.assistant_lighting_target_allowed(&light.id)),
            "warmth_capability": match &capabilities {
                None => "unknown",
                Some(c) if c.color_temperature.is_none() => "unsupported",
                Some(_) => "supported",
            },
            "supported_kelvin":capabilities.and_then(|c| c.color_temperature),
            "verification": if since.is_some() && scope == "outside_ha_selection" { "outside_control_scope" } else if readback.is_some() { "fresh_device_readback" } else { "no_fresh_readback" },
            "observed": readback.map(|o| json!({
                "on": o.lights_on, "brightness": o.brightness, "kelvin": o.kelvin,
                "rgb": o.rgb, "xy":o.xy, "received_at_epoch_ms": o.received_at_epoch_ms,
            })),
        }));
    }
    reports
}

fn sample(config: &LightProfileConfig, ctx: &LightingContext, hour: f32, offset: f32) -> Value {
    let clock = CurveContext::new(hour, ctx.clock.solar, ctx.clock.sun_times);
    let values = LightProfile::new(config.clone()).calculate_with_offset(&clock, offset);
    let brightness =
        (f32::from(values.brightness) + ctx.room.brightness_offset).clamp(1., 100.) as u8;
    json!({"hour":hour,"brightness":brightness,"kelvin":values.kelvin,"rgb":values.rgb})
}

fn room_transitions(
    app: &AppState,
    settings: &rhythm_core::RoomProfileSettings,
) -> Result<Vec<rhythm_core::ModeTransitionConfig>> {
    if let Some(assignment) = &settings.light_schedule {
        let Some(id) = assignment.schedule_id() else {
            return Ok(Vec::new());
        };
        let schedule = app.light_schedules.get(id).ok_or_else(stale)?;
        return schedule_transitions(settings, schedule);
    }
    if settings.room_schedule.is_some_and(|s| s.follows_time()) {
        return Ok(Vec::new());
    }
    Ok(app.mode_transition_configs())
}

fn schedule_transitions(
    settings: &rhythm_core::RoomProfileSettings,
    schedule: &rhythm_core::LightScheduleConfig,
) -> Result<Vec<rhythm_core::ModeTransitionConfig>> {
    if !schedule.enabled {
        return Ok(Vec::new());
    }
    Ok(match settings.light_schedule_overrides.get(&schedule.id) {
        Some(custom) => custom.apply_to(schedule).map_err(invalid)?.transitions,
        None => schedule.transitions.clone(),
    })
}

struct RoomDay {
    registry: rhythm_core::LightProfileRegistry,
    settings: rhythm_core::RoomProfileSettings,
    transitions: Vec<rhythm_core::ModeTransitionConfig>,
    state: RoomModeState,
    offset: f32,
}

impl RoomDay {
    fn installed(
        app: &AppState,
        ctx: &LightingContext,
        state: RoomModeState,
        transitions: &[rhythm_core::ModeTransitionConfig],
    ) -> Self {
        Self {
            registry: commands::light_profile_registry_from_state(app),
            settings: ctx.room.profile_settings.clone(),
            transitions: transitions.to_vec(),
            state,
            offset: ctx.room.time_offset_minutes,
        }
    }

    fn samples(
        &self,
        app: &AppState,
        ctx: &LightingContext,
        midnight: chrono::NaiveDateTime,
        scene_hold: bool,
    ) -> Vec<Value> {
        let clock_hour = ctx.clock.current_hour.rem_euclid(24.);
        let start = midnight + chrono::Duration::milliseconds((clock_hour * 3600000.) as i64);
        let mut events = crate::periodic::preview_schedule_boundaries(
            app,
            &self.transitions,
            start,
            start + chrono::Duration::days(1),
        )
        .into_iter()
        .peekable();
        let follow_time = self
            .settings
            .room_schedule
            .filter(|s| s.follows_time() && self.settings.light_schedule.is_none());
        let mut mode = self.settings.schedule_mode(app.active_mode, clock_hour);
        let mut state = self.state;
        let mut offset_reset = false;
        let mut previous_hour = clock_hour;
        let mut day = Vec::with_capacity(48);
        let first = (clock_hour * 2.).ceil() as usize;
        for index in first..first + 48 {
            let hour = (index % 48) as f32 / 2.;
            let instant = midnight + chrono::Duration::minutes((index * 30) as i64);
            let previous_mode = mode;
            while let Some((_, from, to)) = events.next_if(|(time, _, _)| *time <= instant) {
                if mode == from {
                    mode = to;
                }
            }
            if let Some(schedule) = follow_time {
                mode = schedule.effective_mode(hour);
            }
            if mode != previous_mode && !scene_hold {
                state = self.registry.room_default_for_mode(&ctx.room.id, mode);
            }
            offset_reset |= rhythm_core::crossed_solar_midnight(
                previous_hour,
                hour,
                ctx.clock.solar.solar_midnight_hour(),
            );
            previous_hour = hour;
            let clock = CurveContext::new(hour, ctx.clock.solar, ctx.clock.sun_times);
            let values = self.registry.calculate_room_values(
                mode,
                state,
                Some(&self.settings),
                &clock,
                if offset_reset { 0. } else { self.offset },
            );
            let brightness_offset = if offset_reset {
                0.
            } else {
                ctx.room.brightness_offset
            };
            let off = state == RoomModeState::HardOff;
            let brightness = if off {
                0
            } else {
                (f32::from(values.brightness) + brightness_offset).clamp(1., 100.) as u8
            };
            day.push(json!({"hour":hour,"mode":mode,"state":state,"brightness":brightness,"kelvin":if off {0} else {values.kelvin},
                "rgb":(!off).then_some(values.rgb),"scene_bound":state==RoomModeState::Mood && self.settings.mood_scene_id.is_some()}));
        }
        day.rotate_right(first % 48);
        day
    }
}

fn compare_days(app: &AppState, ctx: &LightingContext, before: RoomDay, after: RoomDay) -> Value {
    let midnight = commands::current_local_datetime(app.utc_offset_hours)
        .date()
        .and_hms_opt(0, 0, 0)
        .unwrap();
    let hold =
        commands::active_whole_home_scene_owner(app, ctx.runtime.as_ref(), &ctx.room.id).is_some();
    let samples: Vec<_> = before
        .samples(app, ctx, midnight, hold)
        .into_iter()
        .zip(after.samples(app, ctx, midnight, hold))
        .map(|(before, after)| json!({"hour":before["hour"],"before":before,"after":after}))
        .collect();
    json!({"room_id":ctx.room.id,"room_name":ctx.room.name,"mode":ctx.mode,"state":before.state,"basis":"next_day_scheduled_profile_targets","samples":samples,
        "prediction":"Settled profile targets at local half hours with current solar data. Physical delivery, scene palette output, future button presses and motion are not simulated."})
}

fn day_comparison(
    app: &AppState,
    room: &NodeStateDto,
    ctx: &LightingContext,
    edit: Option<&ReviewedLightEdit>,
    transitions: &[rhythm_core::ModeTransitionConfig],
    next_offset: f32,
) -> Value {
    let before = RoomDay::installed(app, ctx, room.state, transitions);
    let mut after = RoomDay::installed(app, ctx, room.state, transitions);
    after.offset = next_offset;
    match edit {
        Some(ReviewedLightEdit::RoomOverride { value, .. }) => match value {
            Some(value) => {
                after
                    .settings
                    .profile_overrides
                    .insert(ctx.config.id.clone(), value.clone());
            }
            None => {
                after.settings.profile_overrides.remove(&ctx.config.id);
            }
        },
        Some(ReviewedLightEdit::Absorb { config, .. }) => {
            after.registry.set_profile_config(config.clone());
        }
        Some(ReviewedLightEdit::RoomOffset { .. }) | None => {}
    }
    compare_days(app, ctx, before, after)
}

pub(super) fn automation_day_comparison(
    app: &AppState,
    edit: &super::automation::Edit,
    rooms: &[String],
    projected: &Value,
) -> Option<Value> {
    use super::automation::Edit;
    if !app.light_breaker_enabled
        || !matches!(
            edit,
            Edit::RoomModeDefault { .. }
                | Edit::Transitions(_)
                | Edit::Modes(_)
                | Edit::Schedule {
                    definition: Some(_),
                    ..
                }
                | Edit::Preferences { .. }
                | Edit::Assignment { .. }
        )
    {
        return None;
    }
    let runtime = app.hub_runtime()?;
    rooms.iter().find_map(|id| {
        // A light-level preference has no single room-wide output. Likewise,
        // owner holds, opt-outs and active trials cannot predict physical output.
        if !app.assistant_lighting_target_allowed(id)
            || app.scene_preview_blocks_node(id, current_epoch_ms())
            || commands::active_whole_home_scene_owner(app, runtime.as_ref(), id).is_some()
        {
            return None;
        }
        let ctx = context(app, id, RoomModeState::Active).ok()?;
        if !ctx.room.rhythm_enabled || ctx.room.disabled {
            return None;
        }
        let state = RoomModeState::from_flags(
            ctx.room.hard_off,
            ctx.room.soft_off,
            ctx.room.mood_active,
            app.motion_snapshots
                .get(id)
                .is_some_and(|m| m.warning_active),
        );
        let transitions = room_transitions(app, &ctx.room.profile_settings).ok()?;
        let before = RoomDay::installed(app, &ctx, state, &transitions);
        let mut after = RoomDay::installed(app, &ctx, state, &transitions);
        match edit {
            Edit::RoomModeDefault {
                room_id,
                mode,
                state,
            } if id == room_id => {
                let mut modes = app.mode_configs();
                let selected = modes.iter_mut().find(|m| m.mode == *mode)?;
                super::automation::set_room_mode_default(selected, id, *state);
                after.registry.set_mode_configs(modes);
            }
            Edit::Modes(modes) => {
                let relevant = modes.iter().any(|mode| {
                    app.mode_configs()
                        .iter()
                        .find(|m| m.mode == mode.mode)
                        .is_some_and(|prior| {
                            let mut prior = prior.clone();
                            let mut next = mode.clone();
                            prior.room_defaults.retain(|d| &d.room_id == id);
                            next.room_defaults.retain(|d| &d.room_id == id);
                            prior != next
                        })
                });
                if !relevant {
                    return None;
                }
                after.registry.set_mode_configs(modes.clone());
            }
            Edit::Transitions(rules)
                if after.settings.light_schedule.is_none()
                    && !after
                        .settings
                        .room_schedule
                        .is_some_and(|s| s.follows_time()) =>
            {
                after.transitions = rules.clone();
            }
            Edit::Schedule {
                id: schedule_id,
                definition: Some(schedule),
            } if after
                .settings
                .light_schedule
                .as_ref()
                .and_then(|a| a.schedule_id())
                == Some(schedule_id) =>
            {
                after.transitions = schedule_transitions(&after.settings, schedule).ok()?;
            }
            Edit::Preferences {
                node,
                rhythm,
                disabled,
                profile,
                mode,
                ..
            } if node == id
                && *rhythm != Some(false)
                && *disabled != Some(true)
                && (profile.is_some() || mode.is_some()) =>
            {
                after.settings =
                    serde_json::from_value(projected["local_profile_settings"].clone()).ok()?;
                after.transitions = room_transitions(app, &after.settings).ok()?;
                // Named assignments and legacy schedule changes can reconcile
                // immediately through dedicated writers; only project independent preferences.
                if after.settings.room_schedule != before.settings.room_schedule
                    || after.settings.light_schedule != before.settings.light_schedule
                {
                    return None;
                }
                if let Some(state) = mode {
                    after.state = *state;
                }
            }
            Edit::Assignment {
                node,
                authority,
                schedule,
            } if node == id => {
                after.settings.room_schedule = None;
                after.settings.light_schedule = match (authority.as_str(), schedule) {
                    ("legacy", _) => None,
                    ("unscheduled", _) => Some(rhythm_core::LightScheduleAssignment::Unscheduled {
                        active_mode: ctx.mode,
                    }),
                    ("named", Some(schedule_id)) => {
                        let schedule = app.light_schedules.get(schedule_id)?;
                        let active_mode =
                            match crate::periodic::resolved_light_schedule_mode_for_target_locked(
                                app,
                                id,
                                schedule_id,
                                chrono::Utc::now().naive_utc(),
                            )
                            .ok()?
                            {
                                crate::periodic::NamedScheduleModeResolution::Replayed(mode) => {
                                    mode
                                }
                                crate::periodic::NamedScheduleModeResolution::NoCompleteCycle => {
                                    schedule.active_mode
                                }
                                crate::periodic::NamedScheduleModeResolution::Unresolvable => {
                                    return None
                                }
                            };
                        Some(rhythm_core::LightScheduleAssignment::Named {
                            schedule_id: schedule_id.clone(),
                            active_mode,
                        })
                    }
                    _ => return None,
                };
                after.transitions = room_transitions(app, &after.settings).ok()?;
                after.state = after.registry.room_default_for_mode(
                    id,
                    after
                        .settings
                        .schedule_mode(app.active_mode, ctx.clock.current_hour),
                );
            }
            _ => return None,
        }
        Some(compare_days(app, &ctx, before, after))
    })
}

fn guard_adaptive(room: &NodeStateDto) -> Result<()> {
    if room.state != RoomModeState::Active || !room.rhythm_enabled || room.disabled {
        return Err(unavailable("This room is not adapting on an active profile. Inspect its scene, Low Glow, power, and schedule before adjusting the curve."));
    }
    Ok(())
}

fn room_state(state: &SharedState, id: &str) -> Result<NodeStateDto> {
    let mut room = commands::build_node_state(state, id)
        .map_err(|_| unavailable("Room unavailable in the lighting engine."))?;
    if room.state == RoomModeState::Active {
        let app = lock(state)?;
        let ctx = context(&app, id, room.state)?;
        let values = commands::light_profile_registry_from_state(&app).calculate_room_values(
            ctx.mode,
            room.state,
            Some(&ctx.room.profile_settings),
            &ctx.clock,
            ctx.room.time_offset_minutes,
        );
        room.brightness =
            (f32::from(values.brightness) + ctx.room.brightness_offset).clamp(1., 100.) as u8;
        room.kelvin = values.kelvin;
    }
    Ok(room)
}

fn describe(state: &SharedState, room: &NodeStateDto, since: Option<u64>) -> Result<Value> {
    let app = lock(state)?;
    let ctx = context(&app, &room.id, room.state)?;
    let now = current_epoch_ms();
    let trial = app
        .light_scene_previews
        .values()
        .find(|p| p.target_node_id == room.id && p.expires_at_epoch_ms > now);
    let managed = app.assistant_lighting_target_allowed(&room.id);
    let scene_hold =
        commands::active_whole_home_scene_owner(&app, ctx.runtime.as_ref(), &room.id).is_some();
    let mut suppressed_by = Vec::new();
    for (condition, reason) in [
        (!app.light_breaker_enabled, "light_breaker_off"),
        (!managed, "integration_ownership"),
        (room.disabled, "room_disabled"),
        (!room.rhythm_enabled, "adaptation_paused"),
        (scene_hold, "whole_home_scene_hold"),
    ] {
        if condition {
            suppressed_by.push(reason);
        }
    }
    let output_rule = if trial.is_some() {
        "temporary_trial"
    } else if scene_hold {
        "whole_home_scene"
    } else {
        match room.state {
            RoomModeState::Active => "active_profile",
            RoomModeState::Mood if room.profile_settings.mood_scene_id.is_some() => "mood_scene",
            RoomModeState::Mood => "mood_profile",
            RoomModeState::Standby => "low_glow",
            RoomModeState::HardOff => "hard_off",
            RoomModeState::Warning => "warning_profile",
            RoomModeState::Wake => "wake_profile",
        }
    };
    Ok(json!({
        "room_id":room.id,
        "mode":ctx.mode,
        "state":room.state,
        "explanation":{"output_rule":output_rule,"automation_suppressed_by":suppressed_by,
            "motion_activation_enabled":room.profile_settings.motion_activation_enabled,
            "motion_owns_countdown":room.motion_owned,
            "has_time_offset":room.time_offset != 0.,"has_brightness_offset":room.brightness_offset != 0.},
        "active_trial":trial.map(|p| json!({"trial_id":p.id,"scene_id":p.scene_id,"offset_minutes":p.assistant_time_offset_minutes,"expires_at_epoch_ms":p.expires_at_epoch_ms})),
        "scheduled_default_state":commands::light_profile_registry_from_state(&app).room_default_for_mode(&room.id, ctx.mode),
        "profile_id":ctx.config.id,
        "minimum_brightness":ctx.config.brightness_range().0,
        "maximum_brightness":ctx.config.brightness_range().1,
        "has_evening_brightness_ramp":matches!(ctx.config.curve, LightCurveShape::SuperGaussian{..}),
        "schedule":room.profile_settings.light_schedule,
        "legacy_schedule":room.profile_settings.room_schedule,
        "profile_override":room.profile_settings.profile_overrides.get(&ctx.config.id),
        "mood_scene_id":room.profile_settings.mood_scene_id,
        "adaptation_enabled":room.rhythm_enabled && !room.disabled && app.light_breaker_enabled && app.assistant_lighting_target_allowed(&room.id),
        "light_breaker_enabled":app.light_breaker_enabled,
        "canonical_power":room.lights_on,
        "canonical_brightness":room.brightness,
        "canonical_kelvin":room.kelvin,
        "time_offset_minutes":room.time_offset,
        "brightness_offset":room.brightness_offset,
        "pending_dispatch":room.pending_dispatch,
        "light_readback":light_reports(&app,&room.id,since)
    }))
}

fn setup(state: &SharedState, room: &NodeStateDto) -> Result<Value> {
    let scenes = commands::build_scenes_for_target(state, Some(&room.id))
        .map_err(|_| unavailable("Could not read scenes."))?;
    let scenes: Value =
        serde_json::from_str(&scenes).map_err(|_| unavailable("Could not read scene list."))?;
    let choices: Vec<_> = scenes["scenes"]
        .as_array()
        .into_iter()
        .flatten()
        .map(|s| json!({"id":s["id"],"name":s["name"]}))
        .collect();
    let app = lock(state)?;
    let bindings: Vec<_> = app
        .topology
        .input_bindings()
        .iter()
        .filter(|b| app.topology.device_parent_room_id(&b.source_node_id) == Some(&room.id))
        .collect();
    Ok(
        json!({"room_id":room.id,"scenes":choices,"native_scene_discovery_failed":scenes["native_discovery_failed"],"schedules":app.light_schedule_configs(),"transitions":app.mode_transition_configs(),"bindings":bindings,"mode":app.active_mode,"mode_settings":app.mode_configs()}),
    )
}

fn plan(
    state: &SharedState,
    room: &NodeStateDto,
    id: &str,
    args: &Value,
    inverse: Option<&AbsorbInverse>,
) -> Result<Value> {
    if inverse.is_none() {
        guard_adaptive(room)?;
    }
    let mut app = lock(state)?;
    if !app.assistant_lighting_target_allowed(&room.id) {
        return Err(unavailable(
            "This room's automation is managed by another integration.",
        ));
    }
    let ctx = context(&app, &room.id, room.state)?;
    let base = app
        .light_profile_config(inverse.map_or(&ctx.config.id, |i| &i.expected.profile.id))
        .cloned()
        .ok_or_else(stale)?;
    let mut next = ctx.config.clone();
    let mut next_offset = ctx.room.time_offset_minutes;
    let mut trial_id = None;
    let (mut edit, apply_id) = if let Some(inverse) = inverse {
        if base != inverse.expected.profile
            || base.id != inverse.restore.profile.id
            || inverse
                .expected
                .offsets
                .keys()
                .ne(inverse.restore.offsets.keys())
            || app.scene_preview_blocks_node(&room.id, current_epoch_ms())
        {
            return Err(stale());
        }
        let config = inverse.restore.profile.clone();
        let mut registry = commands::light_profile_registry_from_state(&app);
        registry.set_profile_config(config.clone());
        next = registry.profile_config_for_room_state(
            ctx.mode,
            room.state,
            Some(&ctx.room.profile_settings),
        );
        if let Some(offset) = inverse.restore.offsets.get(&room.id) {
            next_offset = *offset;
        }
        (
            ReviewedLightEdit::Absorb {
                config,
                offsets: inverse.restore.offsets.clone(),
            },
            "apply_absorb_offset",
        )
    } else if id == "plan_absorb_offset" {
        let offset = num(args, "offset_minutes", -720., 720.)?;
        if let Some(trial) = app
            .light_scene_previews
            .values()
            .find(|p| p.target_node_id == room.id && p.expires_at_epoch_ms > current_epoch_ms())
        {
            if trial.assistant_time_offset_minutes != Some(offset) {
                return Err(unavailable("The active trial is not a matching time shift. Audition the intended offset first."));
            }
            trial_id = Some(trial.id.clone());
        } else if (ctx.room.time_offset_minutes - offset).abs() > 0.001 {
            return Err(unavailable(
                "Audition this offset or set it on the selected room before reviewing Absorb.",
            ));
        }
        if base.curve != ctx.config.curve || offset.abs() < 0.001 {
            return Err(unavailable("Absorb needs a nonzero shift on a shared adaptive curve without a room curve override."));
        }
        let (sunrise, sunset) = ctx
            .clock
            .sun_times
            .map(|s| (s.sunrise, s.sunset))
            .unwrap_or((
                rhythm_core::config::FALLBACK_SUNRISE_HOUR,
                rhythm_core::config::FALLBACK_SUNSET_HOUR,
            ));
        let mut config = commands::absorb_light_profile_time_offset(
            &base,
            ctx.clock.current_hour,
            offset,
            sunrise,
            sunset,
        )
        .ok_or_else(|| {
            unavailable("This offset cannot be absorbed on the current side of the curve.")
        })?;
        config.normalize_float_precision();
        if config == base {
            return Err(unavailable("This shift produces no profile change."));
        }
        next.curve = config.curve.clone();
        next_offset = 0.;
        (
            ReviewedLightEdit::Absorb {
                config,
                offsets: BTreeMap::new(),
            },
            "apply_absorb_offset",
        )
    } else if id == "plan_room_offset" {
        if app.scene_preview_blocks_node(&room.id, current_epoch_ms()) {
            return Err(invalid(
                "End the current trial before keeping an adaptive offset.",
            ));
        }
        next_offset = num(args, "offset_minutes", -720., 720.)?;
        (
            ReviewedLightEdit::RoomOffset {
                room_id: room.id.clone(),
                minutes: next_offset,
            },
            "apply_room_offset",
        )
    } else {
        let previous = ctx.room.profile_settings.profile_overrides.get(&base.id);
        let mut change = LightProfileNodeOverride::default();
        let (value, apply_id) = if id == "plan_room_profile_override" {
            if string(args, "profile_id")? != base.id {
                return Err(invalid(
                    "Choose the adaptive profile currently used by this room.",
                ));
            }
            let value = args
                .get("profile_override")
                .ok_or_else(|| invalid("Supply the room profile override."))?;
            let replace = match args.get("replace") {
                Some(v) => v
                    .as_bool()
                    .ok_or_else(|| invalid("replace must be a boolean."))?,
                None => false,
            };
            let override_value = if value.is_null() {
                None
            } else {
                let patch: LightProfileNodeOverride = serde_json::from_value(value.clone())
                    .map_err(|_| invalid("Choose a valid room profile override."))?;
                if value["curve"]["type"] == "super-gaussian"
                    && [
                        "width_left_bri",
                        "width_right_bri",
                        "width_left_cct",
                        "width_right_cct",
                        "shape_p",
                    ]
                    .iter()
                    .any(|key| value["curve"].get(key).is_none())
                {
                    return Err(invalid(
                        "Supply all four widths and the flatness when replacing a room curve.",
                    ));
                }
                if patch.is_empty()
                    || !supported_document_fields(value, &json!(patch))
                    || value
                        .as_object()
                        .is_none_or(|o| o.len() != patch.field_names().len())
                {
                    return Err(invalid("Supply only supported profile override fields."));
                }
                let mut merged = if replace {
                    LightProfileNodeOverride::default()
                } else {
                    previous.cloned().unwrap_or_default()
                };
                merged.merge_from(&patch);
                Some(merged)
            };
            (override_value, "apply_room_profile_override")
        } else {
            match enum_arg(
                args,
                "setting",
                &["minimum_brightness", "evening_brightness_width"],
            )? {
                "minimum_brightness" => {
                    let value = int(args, "value", 1, i64::from(next.max_brightness))? as u8;
                    next.min_brightness = value;
                    change.min_brightness = Some(value);
                }
                _ => {
                    let width = num(args, "value", 0.2, 2.)?;
                    let LightCurveShape::SuperGaussian {
                        width_right_bri, ..
                    } = &mut next.curve
                    else {
                        return Err(unavailable("This profile has no evening brightness ramp."));
                    };
                    *width_right_bri = width;
                    next.normalize_float_precision();
                    change.curve = Some(next.curve.clone());
                }
            }
            let mut merged = previous.cloned().unwrap_or_default();
            merged.merge_from(&change);
            (Some(merged), "apply_room_tuning")
        };
        if value.as_ref() == previous {
            return Err(unavailable("The room already uses this setting."));
        }
        let mut settings = ctx.room.profile_settings.clone();
        if let Some(value) = &value {
            settings
                .profile_overrides
                .insert(base.id.clone(), value.clone());
        } else {
            settings.profile_overrides.remove(&base.id);
        }
        next = commands::light_profile_registry_from_state(&app).profile_config_for_room_state(
            ctx.mode,
            room.state,
            Some(&settings),
        );
        next.validate().map_err(invalid)?;
        (
            ReviewedLightEdit::RoomOverride {
                room_id: room.id.clone(),
                value,
            },
            apply_id,
        )
    };
    let sunset = ctx
        .clock
        .sun_times
        .map_or(rhythm_core::config::FALLBACK_SUNSET_HOUR, |s| s.sunset);
    let samples:Vec<_>=[sunset,(sunset+2.).rem_euclid(24.)].iter().map(|hour|json!({"before":sample(&ctx.config,&ctx,*hour,ctx.room.time_offset_minutes),"after":sample(&next,&ctx,*hour,next_offset)})).collect();
    let mut nodes: Vec<_> = ctx
        .runtime
        .engine_all_node_snapshots()
        .into_iter()
        .filter(|n| edit.includes(n))
        .collect();
    nodes.sort_by(|a, b| a.id.cmp(&b.id));
    // The reviewed room and its inheritance must match the same engine snapshot used to calculate the preview.
    if !nodes.iter().any(|n| n == &ctx.room) {
        return Err(stale());
    }
    let mut before_offsets = BTreeMap::new();
    if let ReviewedLightEdit::Absorb { offsets, .. } = &mut edit {
        for node in nodes
            .iter()
            .filter(|n| n.parent_id.is_none() && !crate::topology::is_internal_light_node_id(&n.id))
        {
            if inverse.is_none() && node.time_offset_minutes != 0. {
                offsets.insert(node.id.clone(), 0.);
            }
            if offsets.contains_key(&node.id) {
                before_offsets.insert(node.id.clone(), node.time_offset_minutes);
            }
        }
        if inverse.is_some_and(|i| i.expected.offsets != before_offsets) {
            return Err(stale());
        }
    }
    let mut offsets = Vec::new();
    let mut affected_rooms = Vec::new();
    let registry = commands::light_profile_registry_from_state(&app);
    for node in &nodes {
        if crate::topology::is_internal_light_node_id(&node.id) {
            continue;
        }
        if let ReviewedLightEdit::Absorb {
            offsets: target, ..
        } = &edit
        {
            if let Some(after) = target.get(&node.id) {
                offsets.push(json!({"node_id":node.id,"before_minutes":node.time_offset_minutes,"after_minutes":after}));
            }
        }
        // Include rooms that can use this profile in either mode, including
        // currently off rooms, so the person can review future scope.
        if node.kind.is_room()
            && (!matches!(edit, ReviewedLightEdit::Absorb { .. })
                || RhythmMode::ALL.iter().any(|m| {
                    [
                        RoomModeState::Active,
                        RoomModeState::Mood,
                        RoomModeState::Standby,
                        RoomModeState::Wake,
                        RoomModeState::Warning,
                    ]
                    .iter()
                    .any(|st| {
                        registry
                            .profile_config_for_room_state(*m, *st, Some(&node.profile_settings))
                            .id
                            == base.id
                    })
                }))
        {
            affected_rooms.push(json!({"room_id":node.id,"name":node.name}));
        }
    }
    let now = current_epoch_ms();
    let token = uuid::Uuid::new_v4().to_string();
    let expires = now + PLAN_LIFETIME_MS;
    let contract = super::light_assistant_contract_sha256();
    let mut preview = json!({"plan_id":token,"operation":apply_id,"contract_sha256":contract,"server_instance_id":app.server_instance_id,"expires_at_epoch_ms":expires,"requires_confirmation":true,"room_id":room.id,"profile_id":base.id,"trial_id":trial_id,"scope":if id=="plan_absorb_offset"{"shared_profile"}else{"room_profile_override"},"affected_rooms":affected_rooms,"cleared_offsets":offsets,"before_profile":ctx.config,"after_profile":next,"samples":samples});
    if let ReviewedLightEdit::Absorb { config, offsets } = &edit {
        preview["before_shared_lighting"] = json!(AbsorbState {
            profile: base.clone(),
            offsets: before_offsets
        });
        preview["after_shared_lighting"] = json!(AbsorbState {
            profile: config.clone(),
            offsets: offsets.clone()
        });
    }
    let transitions = room_transitions(&app, &ctx.room.profile_settings)?;
    preview["day_comparison"] =
        day_comparison(&app, room, &ctx, Some(&edit), &transitions, next_offset);
    preview["before_offset_minutes"] = json!(ctx.room.time_offset_minutes);
    preview["after_offset_minutes"] = json!(next_offset);
    if let ReviewedLightEdit::RoomOverride { value, .. } = &edit {
        preview["before_override"] =
            json!(ctx.room.profile_settings.profile_overrides.get(&base.id));
        preview["after_override"] = json!(value);
    }
    if id == "plan_room_offset" {
        preview["scope"] = json!("room_offset");
    }
    if args["setting"] == "evening_brightness_width"
        || args["profile_override"].get("curve").is_some()
    {
        preview["detaches_from_profile_curve"] = json!(true);
        preview["curve_notice"] =
            json!("This room will keep its own curve until the override is removed.");
    }
    let proposal = LightPlan {
        id: token,
        expires_ms: expires,
        server: app.server_instance_id.clone(),
        contract,
        operation: apply_id,
        room_id: room.id.clone(),
        trial_id,
        reverting_absorb: inverse.is_some(),
        room_mode: ctx.mode,
        global_mode: app.active_mode,
        modes: app.mode_configs(),
        solar_times: ctx.clock.sun_times.map(|s| (s.sunrise, s.sunset)),
        transitions,
        base,
        nodes,
        edit,
    };
    app.assistant_light_plans.retain(|p| p.expires_ms > now);
    if app.assistant_light_plans.len() >= 16 {
        // A room may hold several proposals at once. Never evict one that
        // awaits the owner's decision or is being applied.
        let oldest = app
            .assistant_light_plans
            .iter()
            .position(|p| !super::approvals::is_pending(&app, &p.id))
            .ok_or_else(|| {
                Error::conflict(
                    "review_capacity",
                    "Complete an existing review or wait for it to expire.",
                )
            })?;
        app.assistant_light_plans.remove(oldest);
    }
    app.assistant_light_plans.push_back(proposal);
    Ok(preview)
}

fn apply(state: &SharedState, id: &str, args: &Value) -> Result<Value> {
    if args["confirmed"] != true {
        return Err(invalid("Review this plan and explicitly confirm it first."));
    }
    let token = string(args, "plan_id")?;
    let mut app = lock(state)?;
    let index = app
        .assistant_light_plans
        .iter()
        .position(|p| p.id == token && p.operation == id)
        .ok_or_else(stale)?;
    let plan = app.assistant_light_plans.remove(index).ok_or_else(stale)?;
    if plan.expires_ms <= current_epoch_ms()
        || plan.server != app.server_instance_id
        || plan.contract != super::light_assistant_contract_sha256()
        || app.mode_configs() != plan.modes
        || app.active_mode != plan.global_mode
        || app.light_profile_config(&plan.base.id) != Some(&plan.base)
    {
        return Err(stale());
    }
    if !app.assistant_lighting_target_allowed(&plan.room_id) {
        return Err(stale());
    }
    let ctx = context(&app, &plan.room_id, RoomModeState::Active)?;
    if room_transitions(&app, &ctx.room.profile_settings)? != plan.transitions
        || ctx.mode != plan.room_mode
        || (!plan.reverting_absorb && ctx.config.id != plan.base.id)
        || ctx.clock.sun_times.map(|s| (s.sunrise, s.sunset)) != plan.solar_times
    {
        return Err(stale());
    }
    if matches!(&plan.edit, ReviewedLightEdit::RoomOffset { .. })
        && app.scene_preview_blocks_node(&plan.room_id, current_epoch_ms())
    {
        return Err(stale());
    }
    if matches!(&plan.edit, ReviewedLightEdit::Absorb { .. }) {
        let live_trial = app.light_scene_previews.values().find(|p| {
            p.target_node_id == plan.room_id && p.expires_at_epoch_ms > current_epoch_ms()
        });
        if live_trial.map(|p| &p.id) != plan.trial_id.as_ref() {
            return Err(stale());
        }
    }
    // Runtime sources (buttons, integrations and ticks) can mutate offsets
    // without acquiring AppState. Compare and commit under the engine lock too.
    let persistence = std::cell::Cell::new(crate::storage::AbsorbPersistence::Durable);
    let changed = ctx
        .runtime
        .apply_reviewed_light_edit_with_room_save(&plan.nodes, &plan.base, &plan.edit, &|rooms| {
            if let Some(storage) = &app.storage {
                let rooms =
                    crate::state::rooms_from_snapshots(rooms.iter().map(NodeSnapshot::from));
                if let ReviewedLightEdit::Absorb { config, .. } = &plan.edit {
                    let mut profiles = app.light_profile_configs.clone();
                    profiles.insert(config.id.clone(), config.clone());
                    persistence.set(storage.save_absorbed_lighting(
                        &crate::storage::StoredLightProfiles::from_state(
                            &profiles,
                            &app.runtime_config,
                        ),
                        &rooms,
                        plan.trial_id.as_deref(),
                    )?);
                } else {
                    storage.save_rooms(&rooms)?;
                }
            }
            Ok(())
        })
        .map_err(|_| unavailable("The runtime cannot apply this reviewed edit."))?;
    if !changed {
        return Err(stale());
    }
    if let ReviewedLightEdit::Absorb { config, .. } = &plan.edit {
        app.set_light_profile_config(config.clone());
    }
    if let Some(trial) = &plan.trial_id {
        app.light_scene_previews.remove(trial);
    }
    app.invalidate_queued_light_dispatches();
    let readback_verified = match &plan.edit {
        ReviewedLightEdit::RoomOverride { room_id, value } => ctx
            .runtime
            .engine_node_snapshot(room_id)
            .is_some_and(|node| {
                node.profile_settings.profile_overrides.get(&plan.base.id) == value.as_ref()
            }),
        ReviewedLightEdit::RoomOffset { room_id, minutes } => ctx
            .runtime
            .engine_node_snapshot(room_id)
            .is_some_and(|node| node.time_offset_minutes == *minutes),
        ReviewedLightEdit::Absorb { config, offsets } => {
            app.light_profile_config(&plan.base.id) == Some(config)
                && offsets.iter().all(|(id, minutes)| {
                    ctx.runtime
                        .engine_node_snapshot(id)
                        .is_some_and(|node| node.time_offset_minutes == *minutes)
                })
        }
    };
    app.emit_event(crate::server_event::ServerEvent::ConfigChanged);
    app.emit_event(crate::server_event::ServerEvent::NodesChanged);
    drop(app);
    if !readback_verified
        || persistence.get() == crate::storage::AbsorbPersistence::DurabilityUnknown
    {
        return Err(uncertain());
    }
    if !matches!(&plan.edit, ReviewedLightEdit::Absorb { .. }) {
        // A kept offset or room override moves the lights now, as the app's
        // own editors do, instead of waiting for the next periodic tick.
        if let Err(error) =
            commands::dispatch_reviewed_room_adaptive_edit(state, &ctx.runtime, &plan.room_id)
        {
            log::warn!(target: "assistant", "reviewed room edit dispatch for '{}' deferred to the next tick: {error}", plan.room_id);
        }
    }
    let mut record = crate::activity::LightActivityRecord::app(&plan.room_id, id);
    record.correlation_id = Some(plan.id.clone());
    crate::activity::record_light_activity(state, record);
    Ok(
        json!({"status":"applied","operation":id,"plan_id":token,"server_instance_id":plan.server,"contract_sha256":plan.contract,"server_acknowledged":true,"canonical_readback_verified":true,"physical_verification":"not_observed","profile_id":plan.base.id}),
    )
}

// Older phones forward only the palette and "chat-<plan UUID>". The Worker
// uses a custom UUIDv8 for timed drafts. Its first six hex digits are dSSSSS
// (S = duration in seconds). This is a bounded hint, never authorization.
fn cloud_draft_seconds(scene_id: &str) -> Option<u64> {
    let raw = scene_id.strip_prefix("chat-")?;
    if raw.len() != 36 || !raw.starts_with('d') {
        return None;
    }
    let uuid = uuid::Uuid::try_parse(raw).ok()?;
    if uuid.get_version_num() != 8 || uuid.get_variant() != uuid::Variant::RFC4122 {
        return None;
    }
    let seconds = u64::from_str_radix(raw.get(1..6)?, 16).ok()?;
    (1..=commands::MAX_ASSISTANT_PREVIEW_SECONDS as u64)
        .contains(&seconds)
        .then_some(seconds)
}

fn preview_light_output(
    state: &SharedState,
    id: &str,
    room: &NodeStateDto,
    args: &Value,
) -> Result<String> {
    if room.disabled || !room.rhythm_enabled {
        return Err(unavailable(
            "Enable Rhythm adaptation for this target before starting a reversible trial.",
        ));
    }
    {
        let app = lock(state)?;
        if !app.light_breaker_enabled {
            return Err(unavailable(
                "Enable the light breaker before starting a trial.",
            ));
        }
        if !app.rhythm_automation_allowed_for_node(&room.id) {
            return Err(unavailable(
                "Select Rhythm as the automation owner before starting a trial.",
            ));
        }
    }
    let duration_ms = match args.get("duration_seconds") {
        Some(_) => {
            int(
                args,
                "duration_seconds",
                1,
                i64::from(commands::MAX_ASSISTANT_PREVIEW_SECONDS),
            )? as u64
                * 1000
        }
        None if id == "preview_room_scene_draft" => {
            args["scene"]["id"]
                .as_str()
                .and_then(cloud_draft_seconds)
                .unwrap_or(60)
                * 1000
        }
        None => 60_000,
    };
    if matches!(id, "preview_room_scene_draft" | "audition_light") {
        let scene: crate::scenes::SceneDefinition =
            serde_json::from_value(args["scene"].clone())
                .map_err(|_| invalid("Expected a Rhythm scene definition."))?;
        if scene.light.is_none() || crate::scenes::is_native_scene_id(&scene.id) {
            return Err(invalid("Select an editable light scene."));
        }
        return commands::do_assistant_draft_preview(
            state,
            SceneDraftPreviewRequest {
                target_id: room.id.clone(),
                scene,
                transition_ms: None,
                duration_ms: Some(duration_ms),
            },
            id == "audition_light",
        )
        .map_err(dispatch_error);
    }
    if matches!(id, "apply_room_scene" | "preview_room_scene") {
        let scene_id = string(args, "scene_id")?;
        return commands::do_scene_preview(
            state,
            &scene_id,
            ScenePreviewRequest {
                target_id: room.id.clone(),
                transition_ms: None,
                duration_ms: Some(if id == "apply_room_scene" {
                    300_000
                } else {
                    60_000
                }),
            },
        )
        .map_err(dispatch_error);
    }

    let (color, brightness) = if id == "set_room_color" {
        let color = crate::scenes::LightSceneColor::Rgb {
            rgb: rhythm_core::Rgb::new(
                int(args, "red", 0, 255)? as u8,
                int(args, "green", 0, 255)? as u8,
                int(args, "blue", 0, 255)? as u8,
            ),
        };
        (color, room.brightness)
    } else {
        guard_adaptive(room)?;
        let offset = num(args, "offset_minutes", -720., 720.)?;
        let app = lock(state)?;
        let ctx = context(&app, &room.id, room.state)?;
        let direct = matches!(
            &ctx.config.curve,
            LightCurveShape::Palette { .. }
                | LightCurveShape::SuperGaussian {
                    direct_color: Some(_),
                    ..
                }
                | LightCurveShape::Constant {
                    direct_color: Some(_),
                    ..
                }
        );
        let values = LightProfile::new(ctx.config).calculate_with_offset(&ctx.clock, offset);
        let color = if direct {
            crate::scenes::LightSceneColor::Rgb { rgb: values.rgb }
        } else {
            crate::scenes::LightSceneColor::Kelvin {
                kelvin: values.kelvin,
            }
        };
        (
            color,
            (f32::from(values.brightness) + ctx.room.brightness_offset).clamp(1., 100.) as u8,
        )
    };

    let request = SceneDraftPreviewRequest {
        target_id: room.id.clone(),
        transition_ms: None,
        duration_ms: Some(duration_ms),
        scene: crate::scenes::SceneDefinition {
            id: format!("trial-{}", uuid::Uuid::new_v4()),
            name: "Room light trial".into(),
            description: None,
            source: crate::scenes::SceneSource::User,
            extensions: Default::default(),
            light: Some(crate::scenes::LightSceneLayer {
                default_transition_ms: None,
                default_output: Some(crate::scenes::LightSceneOutput {
                    power: crate::scenes::LightScenePower::On,
                    color: Some(color),
                    brightness,
                    transition_ms: None,
                }),
                palette: Vec::new(),
                palette_mode: Default::default(),
                palette_seed: 0,
                entries: Vec::new(),
            }),
        },
    };
    commands::do_assistant_draft_preview(state, request, false).map_err(dispatch_error)
}

fn run(state: &SharedState, id: &str, args: &Value) -> Result<Value> {
    // Use the advertised schema for the field allowlist even when called over
    // HTTP directly. Values are checked again before passing to core commands.
    let descriptor = super::operation_registry()
        .iter()
        .find(|op| op.id == id)
        .ok_or_else(|| invalid("Unknown lighting operation."))?;
    let fields = args
        .as_object()
        .ok_or_else(|| invalid("Expected an arguments object."))?;
    if fields
        .keys()
        .any(|k| descriptor.input_schema["properties"].get(k).is_none())
    {
        return Err(invalid("Unrecognized lighting argument."));
    }
    if id == "audition_light" {
        let light_id = string(args, "light_id")?;
        let started = current_epoch_ms();
        let mut receipt = json!({"light_id":light_id,"server_acknowledged":true,"physical_verification":"see_per_light_readback"});
        match (args.get("output"), args.get("trial_id")) {
            (Some(raw), None) => {
                if !lock(state)?.independently_managed_light(&light_id) {
                    return Err(unavailable("This light has no independently managed output route. Review its ownership or select its room for a room-wide test."));
                }
                let light = commands::build_node_state(state, &light_id)
                    .map_err(|_| unavailable("The selected light is unavailable."))?;
                let output: crate::scenes::LightSceneOutput =
                    serde_json::from_value(raw.clone())
                        .map_err(|_| invalid("Supply a valid light output."))?;
                if !(1..=100).contains(&output.brightness) {
                    return Err(invalid("Brightness must be from 1 to 100."));
                }
                output.to_command(None).map_err(invalid)?;
                let scene = json!({"id":format!("trial-{}",uuid::Uuid::new_v4()),"name":"Single light trial","light":{"default_output":output}});
                let raw =
                    preview_light_output(state, "audition_light", &light, &json!({"scene":scene}))?;
                let result: SceneApplyResponse =
                    serde_json::from_str(&raw).map_err(|_| uncertain())?;
                let trial = result.preview_id.ok_or_else(uncertain)?;
                let app = lock(state)?;
                let live = app.light_scene_previews.get(&trial).ok_or_else(uncertain)?;
                receipt["trial_id"] = json!(trial);
                receipt["expires_at_epoch_ms"] = json!(live.expires_at_epoch_ms);
                receipt["status"] = json!("trial");
            }
            (None, Some(_)) => {
                let trial = string(args, "trial_id")?;
                if !lock(state)?
                    .light_scene_previews
                    .get(&trial)
                    .is_some_and(|p| {
                        p.target_node_id == light_id && p.assistant_individual_audition
                    })
                {
                    return Err(stale());
                }
                let raw =
                    commands::do_scene_preview_cancel(state, &trial).map_err(dispatch_error)?;
                let result: Value = serde_json::from_str(&raw).map_err(|_| uncertain())?;
                receipt["status"] = result["restoration"].clone();
                receipt["restoration"] = result["restoration"].clone();
                receipt["restored"] = result["restored"].clone();
                receipt["server_acknowledged"] = result["restored"].clone();
            }
            _ => {
                return Err(invalid(
                    "Choose either one output to audition or a trial ID to undo.",
                ))
            }
        }
        receipt["light_readback"] = json!(light_reports(&*lock(state)?, &light_id, Some(started)));
        return Ok(receipt);
    }
    if id == "read_profile_curve" {
        let view = enum_arg(args, "view", &["day", "now", "solar"])?;
        if args.get("room_id").is_some() {
            if view != "day"
                || fields
                    .keys()
                    .any(|k| !matches!(k.as_str(), "view" | "room_id" | "profile" | "profile_id"))
            {
                return Err(invalid(
                    "A room day preview accepts room_id and an optional shared profile document.",
                ));
            }
            let room = room_state(state, &string(args, "room_id")?)?;
            let app = lock(state)?;
            let ctx = context(&app, &room.id, room.state)?;
            let draft = args
                .get("profile")
                .map(|value| {
                    let mut config: LightProfileConfig = serde_json::from_value(value.clone())
                        .map_err(|_| invalid("Invalid shared profile."))?;
                    rhythm_core::normalize_builtin_state_profile_config(&mut config);
                    config.normalize_float_precision();
                    config.validate().map_err(invalid)?;
                    if app.light_profile_config(&config.id).is_none()
                        || args["profile_id"]
                            .as_str()
                            .is_some_and(|id| id != config.id)
                    {
                        return Err(invalid("Choose an existing matching profile."));
                    }
                    Ok(ReviewedLightEdit::Absorb {
                        config,
                        offsets: BTreeMap::new(),
                    })
                })
                .transpose()?;
            if draft.is_none()
                && args["profile_id"]
                    .as_str()
                    .is_some_and(|id| id != ctx.config.id)
            {
                return Err(invalid(
                    "Choose this room's current profile or provide a draft.",
                ));
            }
            let transitions = room_transitions(&app, &ctx.room.profile_settings)?;
            return Ok(
                json!({"room_id":room.id,"day_comparison":day_comparison(&app,&room,&ctx,draft.as_ref(),&transitions,ctx.room.time_offset_minutes)}),
            );
        }
        let allowed: &[&str] = match view {
            "day" => &[
                "view",
                "profile_id",
                "profile",
                "date",
                "samples_per_hour",
                "hour",
                "max_steps",
            ],
            "now" => &["view", "profile_id", "hour"],
            _ => &["view", "date"],
        };
        if fields.keys().any(|key| !allowed.contains(&key.as_str())) {
            return Err(invalid(
                "Choose parameters supported by the selected curve view.",
            ));
        }
        let date = args["date"].as_str();
        if date.is_some_and(|d| chrono::NaiveDate::parse_from_str(d, "%Y-%m-%d").is_err()) {
            return Err(invalid("Choose a valid local date in YYYY-MM-DD format."));
        }
        let hour = args
            .get("hour")
            .map(|_| num(args, "hour", 0., 23.999))
            .transpose()?;
        let id = args["profile_id"].as_str();
        let raw = match view {
            "solar" => commands::build_curve_solar(state, date),
            "now" => commands::build_curve_now(state, id, hour),
            _ => {
                let profile = args
                    .get("profile")
                    .map(|value| serde_json::from_value::<LightProfileConfig>(value.clone()))
                    .transpose()
                    .map_err(|_| invalid("Choose a complete Rhythm lighting profile."))?;
                if let Some(draft) = &profile {
                    draft.validate().map_err(invalid)?;
                }
                if profile
                    .as_ref()
                    .is_some_and(|profile| id.is_some_and(|id| id != profile.id))
                {
                    return Err(invalid(
                        "The draft profile must match the selected profile ID.",
                    ));
                }
                commands::build_curve(
                    state,
                    profile,
                    id,
                    date,
                    args.get("samples_per_hour")
                        .map(|_| int(args, "samples_per_hour", 1, 12).map(|v| v as u32))
                        .transpose()?,
                    hour,
                    args.get("max_steps")
                        .map(|_| int(args, "max_steps", 1, 24).map(|v| v as u8))
                        .transpose()?,
                )
            }
        }
        .map_err(|_| unavailable("The selected profile or solar calculation is unavailable."))?;
        return serde_json::from_str(&raw)
            .map_err(|_| unavailable("Could not read the calculated curve."));
    }
    if matches!(
        id,
        "apply_room_tuning"
            | "apply_absorb_offset"
            | "apply_room_profile_override"
            | "apply_room_offset"
    ) {
        return apply(state, id, args);
    }
    if matches!(id, "run_mode_transition" | "run_schedule_transition") {
        let transition = string(args, "transition_id")?;
        let result = if id == "run_mode_transition" {
            commands::do_trigger_transition(state, &transition).map_err(dispatch_error)?;
            json!({"scope":"hub","mode":lock(state)?.active_mode})
        } else {
            let schedule = string(args, "schedule_id")?;
            let outcome =
                commands::do_trigger_light_schedule_transition(state, &schedule, &transition)
                    .map_err(dispatch_error)?;
            json!({"scope":"schedule","schedule_id":schedule,"mode":outcome.target_mode})
        };
        return Ok(
            json!({"result":result,"transition_id":transition,"server_acknowledged":true,"physical_verification":"not_observed"}),
        );
    }
    if id == "set_house_lighting_mode" {
        let mode = match enum_arg(args, "mode", &["day", "sleep"])? {
            "day" => RhythmMode::Day,
            _ => RhythmMode::Sleep,
        };
        commands::do_set_active_mode(state, mode).map_err(|_| uncertain())?;
        let app = lock(state)?;
        return Ok(
            json!({"scope":"hub","mode":app.active_mode,"canonical_readback_verified":app.active_mode==mode,"physical_verification":"not_observed"}),
        );
    }
    let room_id = string(args, "room_id")?;
    if id == "undo_room_trial" {
        let token = string(args, "trial_id")?;
        if !lock(state)?
            .light_scene_previews
            .get(&token)
            .is_some_and(|p| p.target_node_id == room_id)
        {
            return Err(stale());
        }
        let since = current_epoch_ms();
        let raw = commands::do_scene_preview_cancel(state, &token).map_err(dispatch_error)?;
        let result: Value = serde_json::from_str(&raw).map_err(|_| uncertain())?;
        let mut receipt = if result["restoration"] == "skipped_missing_target" {
            json!({"room_id":room_id})
        } else {
            let room = room_state(state, &room_id)?;
            describe(state, &room, Some(since))?
        };
        receipt["restoration"] = result["restoration"].clone();
        receipt["restored"] = result["restored"].clone();
        receipt["server_acknowledged"] = result["restored"].clone();
        receipt["physical_verification"] = json!("see_per_light_readback");
        return Ok(receipt);
    }
    if lock(state)?.topology.get(&room_id).is_none() {
        return Err(invalid("Select a discovered Rhythm room."));
    }
    if descriptor.tier != OperationTier::Read
        && !lock(state)?.assistant_lighting_target_allowed(&room_id)
    {
        return Err(unavailable(
            "Review ownership in the controlling integration before operating this room.",
        ));
    }
    let room = room_state(state, &room_id)?;
    if id == "explain_room_output" {
        return describe(state, &room, None);
    }
    if id == "read_room_lighting_setup" {
        return setup(state, &room);
    }
    if matches!(
        id,
        "plan_room_tuning"
            | "plan_absorb_offset"
            | "plan_room_offset"
            | "plan_room_profile_override"
    ) {
        return plan(state, &room, id, args, None);
    }
    if id == "sample_room_curve" {
        let hour = num(args, "hour", 0., 23.999)?;
        let app = lock(state)?;
        let ctx = context(&app, &room_id, room.state)?;
        let registry = commands::light_profile_registry_from_state(&app);
        let clock = CurveContext::new(hour, ctx.clock.solar, ctx.clock.sun_times);
        let values = registry.calculate_room_values(
            ctx.mode,
            room.state,
            Some(&ctx.room.profile_settings),
            &clock,
            ctx.room.time_offset_minutes,
        );
        return Ok(
            json!({"kind":"profile_sample","room_id":room_id,"profile_id":ctx.config.id,"hour":hour,"brightness":(f32::from(values.brightness)+ctx.room.brightness_offset).clamp(1.,100.) as u8,"kelvin":values.kelvin,"rgb":values.rgb,"current_room_state":room.state}),
        );
    }
    let since = current_epoch_ms();
    let mut trial = None;
    let mut unresolved = Vec::new();
    // Remember only the room trial this command could supersede. Never
    // discard a replacement that started while the hub was doing I/O.
    let mut previous = lock(state)?
        .light_scene_previews
        .values()
        .find(|p| {
            p.target_node_id == room_id && !p.interrupted && p.restore_failed_at_epoch_ms.is_none()
        })
        .map(|p| p.id.clone());
    match id {
        "control_room_power" | "step_room_curve" | "return_room_to_schedule" => {
            let action = match id {
                "control_room_power" => {
                    match enum_arg(args, "power", &["on", "off", "hard_off"])? {
                        "hard_off" => "lights_off",
                        s => s,
                    }
                }
                "step_room_curve" => {
                    guard_adaptive(&room)?;
                    match enum_arg(args, "direction", &["up", "down"])? {
                        "up" => "step_up",
                        _ => "step_down",
                    }
                }
                _ => match enum_arg(
                    args,
                    "behavior",
                    &["resume", "reset_offsets", "scheduled_default"],
                )? {
                    "resume" => {
                        // Enabling adaptation sends no output. Keep the trial so
                        // Undo or expiry can still restore a hard-off or held room.
                        previous = None;
                        "rhythm_on"
                    }
                    "reset_offsets" => "reset",
                    _ => "reset_to_mode_default",
                },
            };
            commands::do_node_action(state, &room_id, action, true).map_err(|_| uncertain())?;
        }
        "adjust_room_brightness" | "adjust_room_warmth" => {
            guard_adaptive(&room)?;
            let modifier = if id == "adjust_room_brightness" {
                let delta = int(args, "delta_percent", -100, 100)?;
                if delta == 0 {
                    return Err(invalid("Choose a nonzero brightness change."));
                }
                commands::NodeCurveModifier::Brightness(
                    (i64::from(room.brightness) + delta).clamp(1, 100) as u8,
                )
            } else {
                let kelvin = int(args, "kelvin", 500, 25000)? as u16;
                let app = lock(state)?;
                let ctx = context(&app, &room_id, room.state)?;
                if ctx.config.curve.is_direct_color() {
                    return Err(unavailable("This profile uses direct color. Select a white-temperature profile before adjusting warmth."));
                }
                let reports = light_reports(&app, &room_id, None);
                let mut managed = reports
                    .iter()
                    .filter(|r| r["control_scope"] != "outside_ha_selection")
                    .peekable();
                if managed.peek().is_some()
                    && managed.all(|r| r["warmth_capability"] == "unsupported")
                {
                    return Err(unavailable(
                        "The managed lights in this room do not support adjustable warmth.",
                    ));
                }
                let (minimum, maximum) = ctx.config.color_temp_range();
                if !(minimum..=maximum).contains(&kelvin) {
                    return Err(unavailable(format!(
                        "This profile supports {} to {} K. Choose a temperature in that range.",
                        minimum, maximum
                    )));
                }
                commands::NodeCurveModifier::ColorTemperature {
                    kelvin,
                    preserve_brightness: true,
                }
            };
            commands::do_set_node_curve_modifier(state, &room_id, modifier, true)
                .map_err(|_| uncertain())?;
        }
        "try_room_offset"
        | "set_room_color"
        | "preview_room_scene_draft"
        | "preview_room_scene"
        | "apply_room_scene" => {
            let response = preview_light_output(state, id, &room, args)?;
            let response: SceneApplyResponse =
                serde_json::from_str(&response).map_err(|_| uncertain())?;
            trial = response.preview_id;
            unresolved = response.unresolved_node_ids;
        }
        _ => return Err(invalid("Unknown lighting operation.")),
    }
    if trial.is_none() {
        if let Some(token) = previous {
            let mut app = lock(state)?;
            if app.light_scene_previews.contains_key(&token) {
                commands::update_trial_recovery_locked(&app, std::slice::from_ref(&token), None)
                    .map_err(|_| uncertain())?;
                app.light_scene_previews.remove(&token);
            }
        }
    }
    let updated = room_state(state, &room_id).map_err(|_| uncertain())?;
    let mut response = describe(state, &updated, Some(since))?;
    if id == "adjust_room_warmth" {
        response["requested_kelvin"] = args["kelvin"].clone();
        response["brightness_preserved_by_hub"] = json!(updated.brightness == room.brightness);
        response["temperature_difference_kelvin"] =
            json!(i64::from(updated.kelvin) - args["kelvin"].as_i64().unwrap_or_default());
    }
    response["server_acknowledged"] = json!(true);
    response["physical_verification"] = json!("see_per_light_readback");
    response["unresolved_node_ids"] = json!(unresolved);
    if let Some(token) = trial {
        let mut app = lock(state)?;
        let preview = app
            .light_scene_previews
            .get_mut(&token)
            .ok_or_else(uncertain)?;
        if id == "try_room_offset" {
            preview.assistant_time_offset_minutes = Some(num(args, "offset_minutes", -720., 720.)?);
            response["active_trial"]["offset_minutes"] =
                json!(preview.assistant_time_offset_minutes);
        }
        response["expires_at_epoch_ms"] = json!(preview.expires_at_epoch_ms);
        response["trial_id"] = json!(token);
    }
    Ok(response)
}

pub async fn call(state: &SharedState, id: &str, arguments: Value) -> Result<Value> {
    run(state, id, &arguments)
}
