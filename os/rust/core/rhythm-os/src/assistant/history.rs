//! Hub-local journal for reviewed changes. Undo creates another ordinary typed
//! plan and inherits its native preconditions, authorization and review path.
use super::*;
use crate::state::AppState;

const LIMIT: usize = 64;

#[derive(Debug, Clone, Serialize, Deserialize)]
struct Inverse {
    operation: String,
    arguments: Value,
    // JSON pointer into a newly computed preview of the inverse operation.
    // Missing and null are deliberately different.
    current_pointer: String,
    expected: Value,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct Change {
    change_id: String,
    installation: String,
    operation: String,
    applied_at_epoch_ms: u64,
    status: String,
    #[serde(default)]
    room_id: Option<String>,
    // Retain the reviewed baseline even for actions with physical side effects
    // that an inverse configuration edit cannot restore.
    #[serde(default)]
    before: Value,
    #[serde(default)]
    inverse: Option<Inverse>,
    // Reverting a change is never easier than making it.
    #[serde(default)]
    owner_approval: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    lighting_chat_credential: Option<String>,
}

fn storage_error() -> LightAssistantError {
    LightAssistantError::internal(
        "history_unavailable",
        "The hub could not read or save its change history.",
    )
}

fn history(app: &mut AppState) -> Result<&[Change], LightAssistantError> {
    if app.assistant_change_history.is_none() {
        let entries = app
            .storage
            .as_ref()
            .map(|s| s.load_assistant_changes())
            .transpose()
            .map_err(|_| storage_error())?
            .unwrap_or_default();
        app.assistant_change_history = Some(entries);
    }
    Ok(app.assistant_change_history.as_deref().unwrap_or_default())
}

fn save(app: &mut AppState, entries: Vec<Change>) -> Result<(), LightAssistantError> {
    if let Some(storage) = &app.storage {
        storage
            .save_assistant_changes(&entries)
            .map_err(|_| storage_error())?;
    }
    app.assistant_change_history = Some(entries);
    Ok(())
}

fn push(app: &mut AppState, entry: Change) -> Result<(), LightAssistantError> {
    let mut entries = history(app)?.to_vec();
    if entries.len() >= LIMIT {
        // Never evict an in-flight review. Interrupted entries from a previous
        // process have no matching running approval and are safe to retire.
        let oldest = entries
            .iter()
            .position(|e| !super::approvals::is_running(app, &e.change_id))
            .ok_or_else(|| {
                LightAssistantError::conflict(
                    "history_busy",
                    "Wait for an applying change to finish.",
                )
            })?;
        entries.remove(oldest);
    }
    entries.push(entry);
    save(app, entries)
}

pub(super) fn begin(
    app: &mut AppState,
    id: &str,
    origin: &str,
    preview: &Value,
    owner_approval: bool,
    lighting_chat_credential: Option<&str>,
) -> Result<(), LightAssistantError> {
    let entry = Change {
        change_id: id.into(),
        installation: app.server_instance_id.clone(),
        operation: origin.into(),
        applied_at_epoch_ms: current_epoch_ms(),
        status: "unverified".into(),
        room_id: preview
            .get("room_id")
            .or_else(|| preview.pointer("/requested/room_id"))
            .and_then(Value::as_str)
            .map(str::to_owned),
        before: preview
            .get("before")
            .or_else(|| preview.pointer("/review/before"))
            .or_else(|| preview.get("before_shared_lighting"))
            // Room override and tuning reviews also report the unchanged offset.
            .or_else(|| preview.get("before_override"))
            .or_else(|| preview.get("before_offset_minutes"))
            .or_else(|| preview.get("binding"))
            .or_else(|| preview.get("before_profile"))
            .or_else(|| preview.get("before_targets"))
            .or_else(|| preview.get("from_room"))
            .cloned()
            .unwrap_or_default(),
        inverse: None,
        owner_approval,
        lighting_chat_credential: lighting_chat_credential.map(str::to_owned),
    };
    push(app, entry)
}

pub(super) fn decline_lighting_chat(
    app: &mut AppState,
    id: &str,
    origin: &str,
    credential: &str,
) -> Result<(), LightAssistantError> {
    let entry = Change {
        change_id: id.into(),
        installation: app.server_instance_id.clone(),
        operation: origin.into(),
        applied_at_epoch_ms: current_epoch_ms(),
        status: "declined".into(),
        room_id: None,
        before: Value::Null,
        inverse: None,
        owner_approval: true,
        lighting_chat_credential: Some(credential.into()),
    };
    push(app, entry)
}

pub(super) fn lighting_chat_outcome(
    app: &mut AppState,
    id: &str,
    credential: &str,
) -> Result<Option<Value>, LightAssistantError> {
    let installation = app.server_instance_id.clone();
    Ok(history(app)?
        .iter()
        .rev()
        .find(|entry| {
            entry.change_id == id
                && entry.installation == installation
                && entry.lighting_chat_credential.as_deref() == Some(credential)
        })
        .map(|entry| json!({"plan_id":id,"status":entry.status})))
}

fn inverse(origin: &str, p: &Value, result: &Value) -> Option<Inverse> {
    let current = || p.pointer("/before/current");
    let make = |operation: &str, arguments, pointer: &str, expected: &Value| {
        Some(Inverse {
            operation: operation.into(),
            arguments,
            current_pointer: pointer.into(),
            expected: expected.clone(),
        })
    };
    let document = |id_field: &str, field: &str, variant: &str| {
        let id = p.pointer(&format!("/proposal/{variant}/id"))?;
        let before = current()?;
        // Removing a scene can also clear room bindings. Never offer a
        // definition-only inverse for a change with that additional effect.
        if origin == "plan_scene_edit"
            && result["after"].is_null()
            && !p["before"]["bound_nodes"].as_object()?.is_empty()
        {
            return None;
        }
        make(
            origin,
            json!({(id_field):id,(field):before}),
            "/before/current",
            result.get("after")?,
        )
    };
    match origin {
        "plan_absorb_offset" => make(
            origin,
            json!({"room_id":p["room_id"],"expected":p.get("after_shared_lighting")?,"restore":p.get("before_shared_lighting")?}),
            "/before_shared_lighting",
            p.get("after_shared_lighting")?,
        ),
        "plan_room_tuning" | "plan_room_profile_override" => make(
            "plan_room_profile_override",
            json!({"room_id":p["room_id"],"profile_id":p["profile_id"],"profile_override":p.get("before_override")?,"replace":true}),
            "/before_override",
            p.get("after_override")?,
        ),
        "plan_room_offset" => make(
            origin,
            json!({"room_id":p["room_id"],"offset_minutes":p.get("before_offset_minutes")?}),
            "/before_offset_minutes",
            p.get("after_offset_minutes")?,
        ),
        "plan_profile_edit" | "plan_profile_reset" => {
            let before = p.pointer("/review/before")?;
            make(
                "plan_profile_edit",
                json!({"profile_id":before["id"],"profile":before}),
                "/review/before",
                result.get("canonical_readback")?,
            )
        }
        "plan_scene_edit" => document("scene_id", "definition", "scene"),
        "plan_light_schedule_edit" => document("schedule_id", "definition", "schedule"),
        "plan_input_binding_edit" => document("binding_id", "binding", "binding"),
        "plan_mode_settings_edit"
        | "plan_mode_transitions_edit"
        | "plan_light_runtime_edit"
        | "plan_light_breaker_edit" => {
            let field = match origin {
                "plan_mode_settings_edit" => "modes",
                "plan_mode_transitions_edit" => "transitions",
                "plan_light_runtime_edit" => "runtime_id",
                _ => "enabled",
            };
            make(
                origin,
                json!({(field):current()?}),
                "/before/current",
                result.get("after")?,
            )
        }
        "plan_update_settings_edit" => make(
            origin,
            current()?.clone(),
            "/before/current",
            result.get("after")?,
        ),
        "plan_node_preferences_edit" => {
            let proposal = p.pointer("/proposal/preferences")?;
            let before = current()?;
            let mut args = json!({"node_id":proposal["node"]});
            for (key, field) in [
                ("rhythm", "rhythm_enabled"),
                ("standby", "standby_enabled"),
                ("disabled", "disabled"),
            ] {
                if !proposal[key].is_null() {
                    args[field] = before.get(field)?.clone();
                }
            }
            if !proposal["mode"].is_null() {
                args["state"] = json!(if before["hard_off"] == true {
                    "hard_off"
                } else if before["soft_off"] == true {
                    "standby"
                } else if before["mood_active"] == true {
                    "mood"
                } else {
                    "active"
                });
            }
            if let Some(profile) = proposal["profile"].as_object() {
                let local = &before["local_profile_settings"];
                let mut patch = json!({});
                for field in profile.keys() {
                    match field.as_str() {
                        // Setting a legacy schedule can displace a named assignment.
                        "room_schedule" if !local["light_schedule"].is_null() => return None,
                        "idle_profile_id" => {
                            patch["mood_profile_id"] = local["mood_profile_id"].clone()
                        }
                        "active_light_scene_id" => {
                            patch["mood_scene_id"] = local["mood_scene_id"].clone()
                        }
                        "replace_profile_overrides" => {}
                        "profile_overrides" => {
                            let mut restored = local["profile_overrides"]
                                .as_object()
                                .cloned()
                                .unwrap_or_default();
                            if let Some(edited) = profile["profile_overrides"].as_object() {
                                for id in edited.keys() {
                                    restored.entry(id.clone()).or_insert(Value::Null);
                                }
                            }
                            patch["profile_overrides"] = Value::Object(restored);
                            patch["replace_profile_overrides"] = json!(true);
                        }
                        _ => patch[field] = local[field].clone(),
                    }
                }
                args["profile_settings"] = patch;
            }
            make(origin, args, "/before/current", result.get("after")?)
        }
        "plan_room_mode_default_edit" => make(
            origin,
            current()?.clone(),
            "/before/current",
            result.get("after")?,
        ),
        "plan_schedule_assignment_edit" => {
            let proposal = p.pointer("/proposal/assignment")?;
            let local = current()?.get("local_profile_settings")?;
            let after = result.get("after")?;
            if !local["room_schedule"].is_null() {
                return make(
                    "plan_node_preferences_edit",
                    json!({"node_id":proposal["node"],"profile_settings":{"room_schedule":local["room_schedule"]}}),
                    "/before/current",
                    after,
                );
            }
            let previous = &local["light_schedule"];
            let mut args = json!({"node_id":proposal["node"],"authority":"legacy"});
            if !previous.is_null() {
                args["authority"] = previous.get("kind")?.clone();
                if args["authority"] == "named" {
                    args["schedule_id"] = previous.get("schedule_id")?.clone();
                } else if previous["active_mode"]
                    != after["local_profile_settings"]["light_schedule"]["active_mode"]
                {
                    // An unscheduled assignment would freeze a different mode.
                    return None;
                }
            }
            make(origin, args, "/before/current", after)
        }
        "plan_motion_target" => make(
            "plan_control_targets",
            json!({"device_id":p["sensor_id"],"room_ids":p.pointer("/binding/room_ids")?}),
            "/before/binding",
            result.get("binding")?,
        ),
        "plan_control_targets" => make(
            origin,
            json!({"device_id":p["requested"]["device_id"],"room_ids":p.pointer("/before/binding/room_ids")?}),
            "/before/binding",
            result.pointer("/result/binding")?,
        ),
        "plan_schedule_override_edit" => {
            let proposal = p.pointer("/proposal/schedule_override")?;
            let schedule = proposal["schedule"].as_str()?;
            make(
                origin,
                json!({"node_id":proposal["node"],"schedule_id":schedule,
                "override":current()?["local_profile_settings"]["light_schedule_overrides"][schedule]}),
                "/before/current",
                result.get("after")?,
            )
        }
        "plan_activity_upload" => make(
            origin,
            json!({"enabled":p.pointer("/before/enabled")?}),
            "/before",
            result.get("after")?,
        ),
        "plan_preferred_endpoint"
            if p.pointer("/before/device/preferred_endpoint_id")?
                .is_string() =>
        {
            make(
                origin,
                json!({"device_id":p["requested"]["device_id"],"endpoint_id":p["before"]["device"]["preferred_endpoint_id"]}),
                "/before/device/preferred_endpoint_id",
                p.pointer("/requested/endpoint_id")?,
            )
        }
        "plan_move_device_room" if p.pointer("/from_room/id")?.is_string() => make(
            origin,
            json!({"device_id":p["device"]["id"],"to_room_id":p["from_room"]["id"],"correlation_id":uuid::Uuid::new_v4().to_string()}),
            "/from_room/id",
            p.pointer("/to_room/id")?,
        ),
        "plan_rename_room" | "plan_rename_device" => {
            let mut args = p.get("requested")?.clone();
            let expected = json!(args.get("name")?.as_str()?.trim());
            args["name"] = p.pointer("/before/name")?.clone();
            make(origin, args, "/before/name", &expected)
        }
        _ => None,
    }
}

pub(super) fn finish(
    app: &mut AppState,
    id: &str,
    preview: &Value,
    result: &Result<Value, LightAssistantError>,
) -> Result<(), LightAssistantError> {
    let mut entries = history(app)?.to_vec();
    let entry = entries
        .iter_mut()
        .find(|e| e.change_id == id)
        .ok_or_else(storage_error)?;
    match result {
        Ok(receipt) => {
            entry.applied_at_epoch_ms = current_epoch_ms();
            entry.status = receipt["status"].as_str().unwrap_or("acknowledged").into();
            if matches!(entry.status.as_str(), "applied" | "verified")
                || receipt["canonical_readback_verified"] == true
                || receipt["status"] == "acknowledged"
                    && receipt["result"]["canonical_readback_verified"] == true
            {
                entry.inverse = inverse(&entry.operation, preview, receipt);
            }
        }
        Err(error) if !error.mutation_may_have_applied => {
            if entry.lighting_chat_credential.is_some() {
                entry.status = "failed".into();
            } else {
                entries.retain(|e| e.change_id != id);
            }
        }
        Err(_) => {}
    }
    save(app, entries)
}

pub(super) fn list(app: &mut AppState) -> Result<Value, LightAssistantError> {
    let installation = app.server_instance_id.clone();
    let mut entries: Vec<_> = history(app)?
        .iter()
        .rev()
        .filter(|e| {
            e.installation == installation
                && !(e.lighting_chat_credential.is_some()
                    && matches!(e.status.as_str(), "declined" | "failed"))
        })
        .collect();
    entries.sort_by_key(|e| std::cmp::Reverse(e.applied_at_epoch_ms));
    Ok(
        json!({"changes":entries.iter().map(|e|json!({"change_id":e.change_id,"operation":e.operation,
        "room_id":e.room_id,"status":e.status,"applied_at_epoch_ms":e.applied_at_epoch_ms,"can_revert":e.inverse.is_some()})).collect::<Vec<_>>()}),
    )
}

/// Returns the inverse plan operation, its preview, and whether applying it
/// needs owner approval because the original change did.
pub(super) async fn revert(
    state: SharedState,
    id: &Value,
) -> Result<(&'static LightAssistantOperationDto, Value, bool), LightAssistantError> {
    let stale = || {
        LightAssistantError::conflict(
            "change_not_reversible",
            "The change cannot be reverted from the current configuration.",
        )
    };
    let (inverse, owner_approval) = {
        let mut app = state.lock().map_err(|_| storage_error())?;
        let installation = app.server_instance_id.clone();
        history(&mut app)?
            .iter()
            .find(|e| e.installation == installation && id == e.change_id.as_str())
            .and_then(|e| {
                let owner = e.owner_approval
                    || operation_registry()
                        .iter()
                        .any(|op| op.id == e.operation && op.requires_owner_approval);
                Some((e.inverse.clone()?, owner))
            })
            .ok_or_else(stale)?
    };
    let op = operation_registry()
        .iter()
        .find(|op| op.id == inverse.operation && op.tier == OperationTier::Read)
        .ok_or_else(stale)?;
    let mut preview = if op.id == "plan_absorb_offset" {
        let state = state.clone();
        tokio::task::spawn_blocking(move || {
            lighting::plan_absorb_inverse(&state, &inverse.arguments)
        })
        .await
        .map_err(|_| storage_error())??
    } else {
        transport::dispatch(state, op, inverse.arguments).await?
    };
    if preview.pointer(&inverse.current_pointer) != Some(&inverse.expected)
        || !preview["plan_id"].is_string()
    {
        return Err(stale());
    }
    if op.id == "plan_scene_edit"
        && preview.pointer("/proposal/scene/definition") == Some(&Value::Null)
        && preview
            .pointer("/before/bound_nodes")
            .and_then(Value::as_object)
            .is_some_and(|b| !b.is_empty())
    {
        return Err(stale());
    }
    preview["reverts_change_id"] = id.clone();
    Ok((op, preview, owner_approval || op.requires_owner_approval))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn room_override_journal_records_the_override_baseline() {
        let mut app = AppState::default();
        let preview = json!({"room_id":"kitchen","before_offset_minutes":0.0,
            "before_override":{"min_brightness":12}});
        begin(&mut app, "c1", "plan_room_tuning", &preview, false, None).unwrap();
        let offset = json!({"room_id":"kitchen","before_offset_minutes":-30.0});
        begin(&mut app, "c2", "plan_room_offset", &offset, false, None).unwrap();
        let entries = history(&mut app).unwrap();
        assert_eq!(entries[0].before, json!({"min_brightness":12}));
        assert_eq!(entries[1].before, json!(-30.0));
    }

    #[test]
    fn older_journal_entries_without_optional_fields_still_load() {
        let entries: Vec<Change> = serde_json::from_value(json!([{"change_id":"c1",
            "installation":"hub","operation":"plan_room_offset",
            "applied_at_epoch_ms":1,"status":"applied"}]))
        .unwrap();
        assert!(entries[0].before.is_null() && entries[0].inverse.is_none());
        assert!(!entries[0].owner_approval);
    }
}
