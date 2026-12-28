//! Exercise assistant operations through the hub's HTTP entry point and real
//! adaptive runtime. No observation is supplied by the spy light controller.
use crate::harness::{rooms_with_lights, TestHarness};
use axum::{
    body::{to_bytes, Body},
    http::Request,
};
use rhythm_os::axum_router::api_routes;
use serde_json::{json, Value};
use tower::ServiceExt;

pub(super) async fn operation(hub: &TestHarness, id: &str, args: Value) -> (u16, Value) {
    let response = api_routes()
        .with_state(hub.state.clone())
        .oneshot(
            Request::post(format!("/api/assistant/operations/{id}"))
                .header("content-type", "application/json")
                .body(Body::from(args.to_string()))
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status().as_u16();
    let body = to_bytes(response.into_body(), usize::MAX).await.unwrap();
    (status, serde_json::from_slice(&body).unwrap())
}

pub(super) fn installation() -> (TestHarness, String, String) {
    let (rooms, devices) = rooms_with_lights(&[("kitchen", "Kitchen"), ("hall", "Hall")]);
    let h = TestHarness::new_at(17., 170).with_discovery(rooms, devices);
    h.sync();
    let kitchen = h.resolve("kitchen");
    let hall = h.resolve("hall");
    (h, kitchen, hall)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn unknown_lighting_references_do_not_report_dispatch() {
    let (h, spy) = TestHarness::with_spy_controller();
    let (rooms, devices) = rooms_with_lights(&[("den", "Den")]);
    let h = h.with_discovery(rooms, devices);
    h.sync();
    let room = h.resolve("den");
    spy.reset();
    for (id, args) in [
        (
            "preview_room_scene",
            json!({"room_id":room,"scene_id":"no-such-scene"}),
        ),
        (
            "run_mode_transition",
            json!({"transition_id":"no-such-transition"}),
        ),
        (
            "run_schedule_transition",
            json!({"schedule_id":"no-such-schedule","transition_id":"missing"}),
        ),
        ("set_house_lighting_mode", json!({"mode":"no-such-mode"})),
    ] {
        let (status, body) = operation(&h, id, args).await;
        assert!((400..500).contains(&status), "{id}: {body}");
        assert_eq!(body["error"]["mutation_may_have_applied"], false);
    }
    assert!(spy.turn_on_calls().is_empty() && spy.turn_off_calls().is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn room_controls_survive_runtime_bootstrap() {
    use rhythm_os::storage::FileStorage;
    let (h, kitchen, _) = installation();
    let data = tempfile::tempdir().unwrap();
    h.state.lock().unwrap().storage = Some(std::sync::Arc::new(
        FileStorage::new(data.path().to_str().unwrap()).unwrap(),
    ));
    for (id, mut args) in [
        ("adjust_room_brightness", json!({"delta_percent":-5})),
        ("adjust_room_warmth", json!({"kelvin":3000})),
        ("step_room_curve", json!({"direction":"down"})),
        ("plan_room_offset", json!({"offset_minutes":-45})),
        (
            "return_room_to_schedule",
            json!({"behavior":"reset_offsets"}),
        ),
        ("control_room_power", json!({"power":"hard_off"})),
    ] {
        args["room_id"] = json!(kitchen);
        let (status, result) = operation(&h, id, args).await;
        assert_eq!(status, 200, "{id}: {result}");
        if id == "plan_room_offset" {
            assert_eq!(
                operation(
                    &h,
                    "set_room_offset",
                    json!({"room_id":kitchen,"offset_minutes":-45})
                )
                .await
                .0,
                404
            );
            assert_eq!(
                operation(
                    &h,
                    "apply_room_offset",
                    json!({"plan_id":result["plan_id"],"confirmed":true})
                )
                .await
                .0,
                200
            );
        }
        let runtime = h.state.lock().unwrap().hub_runtime().unwrap();
        let before = runtime.engine_node_snapshot(&kitchen).unwrap();
        for node in runtime.engine_all_node_snapshots() {
            runtime.remove_node(&node.id);
        }
        rhythm_os::commands::reconcile_runtime_from_state(&h.state).unwrap();
        assert_eq!(
            runtime.engine_node_snapshot(&kitchen).unwrap(),
            before,
            "{id}"
        );
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn preview_apply_and_clear_a_room_profile_document() {
    let (h, kitchen, hall) = installation();
    let profile = h.config();
    let plan_args =
        |doc: Value| json!({"room_id":kitchen,"profile_id":profile.id,"profile_override":doc});
    let plan = "plan_room_profile_override";
    let apply = "apply_room_profile_override";
    assert_eq!(
        operation(&h, plan, plan_args(json!({"min_brightness":101})))
            .await
            .0,
        400
    );
    let (status, preview) = operation(
        &h,
        plan,
        plan_args(json!({"min_color_temp":2200,"min_brightness":35})),
    )
    .await;
    assert_eq!(status, 200, "{preview}");
    assert!(preview["before_override"].is_null());
    let day = preview["day_comparison"]["samples"].as_array().unwrap();
    assert_eq!(day.len(), 48);
    assert!(day
        .iter()
        .all(|pair| pair["after"]["brightness"].as_u64().unwrap() >= 35));
    let midnight = json!({"room_id":kitchen,"hour":0});
    let read = "sample_room_curve";
    assert_eq!(
        operation(&h, read, midnight.clone()).await.1["brightness"],
        day[0]["before"]["brightness"]
    );
    let hall_before = operation(&h, read, json!({"room_id":hall,"hour":0}))
        .await
        .1;
    assert_eq!(
        operation(
            &h,
            apply,
            json!({"plan_id":preview["plan_id"],"confirmed":true})
        )
        .await
        .0,
        200
    );
    assert_eq!(
        operation(&h, read, midnight.clone()).await.1["brightness"],
        day[0]["after"]["brightness"]
    );
    assert_eq!(
        operation(&h, read, json!({"room_id":hall,"hour":0}))
            .await
            .1,
        hall_before
    );
    let (_, clear) = operation(&h, plan, plan_args(Value::Null)).await;
    assert_eq!(clear["before_override"], preview["after_override"]);
    assert_eq!(
        operation(
            &h,
            apply,
            json!({"plan_id":clear["plan_id"],"confirmed":true})
        )
        .await
        .0,
        200
    );
    assert_eq!(
        operation(&h, read, midnight).await.1["brightness"],
        day[0]["before"]["brightness"]
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn failed_room_or_profile_saves_leave_the_reviewed_configuration_in_place() {
    use rhythm_os::storage::FileStorage;
    let (h, kitchen, _) = installation();
    let previous = h.config();
    let directory = tempfile::tempdir().unwrap();
    h.state.lock().unwrap().storage = Some(std::sync::Arc::new(
        FileStorage::new(directory.path().to_str().unwrap()).unwrap(),
    ));
    // A directory at the destination makes the atomic rename fail while the journal remains writable.
    std::fs::create_dir(directory.path().join("rooms.json")).unwrap();
    let (_, plan) = operation(
        &h,
        "plan_room_tuning",
        json!({"room_id":kitchen,"setting":"minimum_brightness","value":34}),
    )
    .await;
    let (status, _) = operation(
        &h,
        "apply_room_tuning",
        json!({"plan_id":plan["plan_id"],"confirmed":true}),
    )
    .await;
    assert_ne!(status, 200);
    let (_, view) = operation(&h, "explain_room_output", json!({"room_id":kitchen})).await;
    assert_eq!(view["minimum_brightness"], previous.min_brightness);

    std::fs::create_dir(directory.path().join("light_profiles.json")).unwrap();
    let mut next = previous.clone();
    next.min_brightness = 36;
    let (_, plan) = operation(
        &h,
        "plan_profile_edit",
        json!({"profile_id":next.id,"profile":next}),
    )
    .await;
    let (status, _) = operation(
        &h,
        "apply_profile_edit",
        json!({"plan_id":plan["plan_id"],"confirmed":true}),
    )
    .await;
    assert_ne!(status, 200);
    assert_eq!(h.config(), previous);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn mode_edits_preserve_other_defaults_and_day_preview_resolves_sleep_boundaries() {
    use rhythm_core::{
        ModeConfig, ModeTransitionConfig, ModeTransitionTime, ModeTransitionTrigger, RhythmMode,
        RoomModeDefault, RoomModeState,
    };
    let (h, kitchen, _) = installation();
    let sleep = ModeConfig {
        room_defaults: vec![RoomModeDefault {
            room_id: kitchen.clone(),
            state: RoomModeState::HardOff,
        }],
        ..ModeConfig::default_for_mode(RhythmMode::Sleep)
    };
    h.set_mode_configs(vec![sleep.clone()]);
    let (status, plan) = operation(
        &h,
        "plan_mode_settings_edit",
        json!({"modes":[ModeConfig::default_for_mode(RhythmMode::Day)]}),
    )
    .await;
    assert_eq!(status, 200, "{plan}");
    assert!(plan["after"].as_array().unwrap().contains(&json!(sleep)));
    assert_eq!(
        operation(
            &h,
            "apply_mode_settings_edit",
            json!({"confirmed":true,"plan_id":plan["plan_id"]})
        )
        .await
        .0,
        200
    );

    let rule = ModeTransitionConfig::new(RhythmMode::Day, RhythmMode::Sleep, 0)
        .with_id("evening_transition")
        .with_trigger(ModeTransitionTrigger::Scheduled(
            ModeTransitionTime::from_hour_minute(22, 30).unwrap(),
        ));
    let mut document = json!(rule);
    document.as_object_mut().unwrap().remove("trigger_enabled");
    let (status, plan) = operation(
        &h,
        "plan_mode_transitions_edit",
        json!({"transitions":[document]}),
    )
    .await;
    assert_eq!(status, 200, "{plan}");
    assert_eq!(plan["after"][0]["trigger_enabled"], true);
    assert_eq!(
        operation(
            &h,
            "apply_mode_transitions_edit",
            json!({"confirmed":true,"plan_id":plan["plan_id"]})
        )
        .await
        .0,
        200
    );

    let (status, plan) = operation(
        &h,
        "plan_room_tuning",
        json!({"room_id":kitchen,"setting":"minimum_brightness","value":40}),
    )
    .await;
    assert_eq!(status, 200, "{plan}");
    let samples = plan["day_comparison"]["samples"].as_array().unwrap();
    assert_eq!(samples[44]["hour"], 22.);
    assert_eq!(samples[44]["after"]["state"], "active");
    assert_eq!(samples[45]["hour"], 22.5);
    assert_eq!(samples[45]["after"]["state"], "hard_off");
    assert_eq!(samples[45]["after"]["brightness"], 0);
    assert_eq!(h.state.lock().unwrap().active_mode, RhythmMode::Day);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn bedtime_default_and_schedule_previews_project_distinct_before_and_after_days() {
    use rhythm_core::{
        ModeConfig, ModeTransitionConfig, ModeTransitionTime, ModeTransitionTrigger, RhythmMode,
        RoomModeDefault, RoomModeState,
    };
    let (h, room, hall) = installation();
    let mut bedtime = ModeTransitionConfig::new(RhythmMode::Day, RhythmMode::Sleep, 0)
        .with_id("bedtime")
        .with_trigger(ModeTransitionTrigger::Scheduled(
            ModeTransitionTime::from_hour_minute(22, 30).unwrap(),
        ));
    bedtime.trigger_enabled = true;
    h.state
        .lock()
        .unwrap()
        .set_mode_transition_configs([bedtime.clone()]);
    h.set_mode_configs(vec![ModeConfig {
        room_defaults: vec![RoomModeDefault {
            room_id: room.clone(),
            state: RoomModeState::Active,
        }],
        ..ModeConfig::default_for_mode(RhythmMode::Sleep)
    }]);
    let (status, plan) = operation(
        &h,
        "plan_room_mode_default_edit",
        json!({"room_id":room,"mode":"sleep","state":"hard_off"}),
    )
    .await;
    assert_eq!(status, 200, "{plan}");
    assert_eq!(plan["room_id"], room);
    let chart = &plan["day_comparison"];
    assert_eq!(chart["room_id"], room);
    assert_eq!(chart["room_name"], "Kitchen");
    let samples = chart["samples"].as_array().unwrap();
    assert_eq!(samples.len(), 48);
    assert_eq!(samples[44]["before"], samples[44]["after"]);
    assert_eq!(samples[45]["hour"], 22.5);
    assert_eq!(samples[45]["before"]["mode"], "sleep");
    assert_eq!(samples[45]["before"]["state"], "active");
    assert!(samples[45]["before"]["brightness"].as_i64().unwrap() > 0);
    assert_eq!(samples[45]["after"]["state"], "hard_off");
    assert_eq!(samples[45]["after"]["brightness"], 0);
    assert_eq!(samples[45]["after"]["kelvin"], 0);
    assert_eq!(h.state.lock().unwrap().active_mode, RhythmMode::Day);
    assert!(!h.snapshot(&hall).unwrap().hard_off);
    // Moving the hub-wide boundary must instead replay different modes on
    // either side; its single example is explicitly identified as one room.
    bedtime.trigger =
        ModeTransitionTrigger::Scheduled(ModeTransitionTime::from_hour_minute(21, 0).unwrap());
    let (status, schedule) = operation(
        &h,
        "plan_mode_transitions_edit",
        json!({"transitions":[bedtime]}),
    )
    .await;
    assert_eq!(status, 200, "{schedule}");
    let chart = &schedule["day_comparison"];
    assert!(chart["room_id"] == room || chart["room_id"] == hall);
    assert_eq!(chart["samples"][43]["before"]["mode"], "day");
    assert_eq!(chart["samples"][43]["after"]["mode"], "sleep");
    assert_eq!(chart["samples"].as_array().unwrap().len(), 48);
    // A currently disabled breaker cannot produce a meaningful scheduled output preview.
    h.state.lock().unwrap().light_breaker_enabled = false;
    let (_, paused) = operation(
        &h,
        "plan_room_mode_default_edit",
        json!({"room_id":room,"mode":"sleep","state":"hard_off"}),
    )
    .await;
    assert!(paused.get("day_comparison").is_none());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn tuning_preserves_warmth_and_other_rooms_and_requires_a_fresh_review() {
    let (h, kitchen, hall) = installation();
    let (status, width) = operation(
        &h,
        "plan_room_tuning",
        json!({"room_id":kitchen,"setting":"evening_brightness_width","value":1.9}),
    )
    .await;
    assert_eq!(status, 200, "{width}");
    assert_eq!(width["detaches_from_profile_curve"], true);
    assert!(width["curve_notice"]
        .as_str()
        .unwrap()
        .contains("until the override is removed"));
    let before = h.config();
    let (status, plan) = operation(
        &h,
        "plan_room_tuning",
        json!({"room_id":kitchen,"setting":"minimum_brightness","value":40}),
    )
    .await;
    assert_eq!(status, 200, "{plan}");
    assert!(plan.get("detaches_from_profile_curve").is_none());
    assert_eq!(plan["affected_rooms"].as_array().unwrap().len(), 1);
    for pair in plan["samples"].as_array().unwrap() {
        assert_eq!(pair["before"]["kelvin"], pair["after"]["kelvin"]);
        assert!(pair["after"]["brightness"].as_u64() >= pair["before"]["brightness"].as_u64());
    }
    let request = json!({"plan_id":plan["plan_id"],"confirmed":true});
    assert_ne!(
        operation(
            &h,
            "apply_room_tuning",
            json!({"plan_id":plan["plan_id"],"confirmed":false})
        )
        .await
        .0,
        200
    );
    let (status, receipt) = operation(&h, "apply_room_tuning", request.clone()).await;
    assert_eq!(status, 200, "{receipt}");
    assert_eq!(receipt["canonical_readback_verified"], true);
    assert_eq!(operation(&h, "apply_room_tuning", request).await.0, 409);
    assert_eq!(h.config(), before);
    let rt = h.state.lock().unwrap().hub_runtime().unwrap();
    assert_eq!(
        rt.engine_node_snapshot(&kitchen)
            .unwrap()
            .profile_settings
            .profile_overrides[&before.id]
            .min_brightness,
        Some(40)
    );
    assert!(rt
        .engine_node_snapshot(&hall)
        .unwrap()
        .profile_settings
        .profile_overrides
        .is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn absorb_lists_every_cleared_offset_and_rejects_a_changed_neighbor_atomically() {
    let (h, kitchen, hall) = installation();
    h.set_room_offset(&kitchen, -60.);
    h.set_room_offset(&hall, 20.);
    let before = h.config();
    let args = json!({"room_id":kitchen,"offset_minutes":-60});
    let (status, plan) = operation(&h, "plan_absorb_offset", args.clone()).await;
    assert_eq!(status, 200, "{plan}");
    assert_eq!(plan["cleared_offsets"].as_array().unwrap().len(), 2);
    h.set_room_offset(&hall, 30.);
    let (status, _) = operation(
        &h,
        "apply_absorb_offset",
        json!({"plan_id":plan["plan_id"],"confirmed":true}),
    )
    .await;
    assert_eq!(status, 409);
    assert_eq!(h.config(), before);
    let runtime = h.state.lock().unwrap().hub_runtime().unwrap();
    assert_eq!(
        runtime
            .engine_node_snapshot(&kitchen)
            .unwrap()
            .time_offset_minutes,
        -60.
    );
    assert_eq!(
        runtime
            .engine_node_snapshot(&hall)
            .unwrap()
            .time_offset_minutes,
        30.
    );
    let (status, plan) = operation(&h, "plan_absorb_offset", args).await;
    assert_eq!(status, 200, "{plan}");
    let (status, receipt) = operation(
        &h,
        "apply_absorb_offset",
        json!({"plan_id":plan["plan_id"],"confirmed":true}),
    )
    .await;
    assert_eq!(status, 200, "{receipt}");
    assert_ne!(h.config().curve, before.curve);
    assert_eq!(
        runtime
            .engine_node_snapshot(&kitchen)
            .unwrap()
            .time_offset_minutes,
        0.
    );
    assert_eq!(
        runtime
            .engine_node_snapshot(&hall)
            .unwrap()
            .time_offset_minutes,
        0.
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn absorb_undo_restores_exact_offsets_and_profile_without_reviving_a_consumed_trial() {
    use rhythm_os::storage::{FileStorage, Storage};
    let (rooms, devices) =
        rooms_with_lights(&[("kitchen", "Kitchen"), ("hall", "Hall"), ("den", "Den")]);
    let h = TestHarness::new_at(17., 170).with_discovery(rooms, devices);
    h.sync();
    let kitchen = h.resolve("kitchen");
    let hall = h.resolve("hall");
    let den = h.resolve("den");
    let dir = tempfile::tempdir().unwrap();
    let storage = std::sync::Arc::new(FileStorage::new(dir.path().to_str().unwrap()).unwrap());
    h.state.lock().unwrap().storage = Some(storage.clone());
    let before = h.config();
    h.set_room_offset(&kitchen, -15.);
    h.set_room_offset(&hall, 25.);
    let args = json!({"room_id":kitchen,"offset_minutes":-60});
    let (status, other_trial) = operation(
        &h,
        "try_room_offset",
        json!({"room_id":hall,"offset_minutes":20}),
    )
    .await;
    assert_eq!(status, 200, "{other_trial}");
    let (status, trial) = operation(&h, "try_room_offset", args.clone()).await;
    assert_eq!(status, 200, "{trial}");
    let (status, plan) = operation(&h, "plan_absorb_offset", args).await;
    assert_eq!(status, 200, "{plan}");
    let apply = |p: &Value| json!({"plan_id":p["plan_id"],"confirmed":true});
    let (status, receipt) = operation(&h, "apply_absorb_offset", apply(&plan)).await;
    assert_eq!(status, 200, "{receipt}");
    let change = json!({"change_id":receipt["change_id"]});
    let after = h.config();
    assert_ne!(after, before);
    let assert_trial_retired = || {
        let recovered = storage.load_trial_recovery().unwrap();
        assert_eq!(recovered.len(), 1);
        assert_eq!(json!(recovered[0].id), other_trial["trial_id"]);
        assert!(!h
            .state
            .lock()
            .unwrap()
            .light_scene_previews
            .contains_key(trial["trial_id"].as_str().unwrap()));
    };
    assert_trial_retired();
    // Reload the verified inverse from disk; an unaffected room acquired an offset since Absorb.
    h.state.lock().unwrap().assistant_change_history = None;
    h.set_room_offset(&den, 42.);
    let mut other_profile = after.clone();
    other_profile.min_brightness += 1;
    h.set_config(other_profile);
    assert_eq!(
        operation(&h, "plan_revert_change", change.clone()).await.0,
        409
    );
    h.set_config(after.clone());
    let (status, undo) = operation(&h, "plan_revert_change", change.clone()).await;
    assert_eq!(status, 200, "{undo}");
    h.set_room_offset(&hall, 9.);
    assert_eq!(
        operation(&h, "apply_absorb_offset", apply(&undo)).await.0,
        409
    );
    assert_eq!(
        operation(&h, "plan_revert_change", change.clone()).await.0,
        409
    );
    assert_eq!(h.config(), after);
    h.set_room_offset(&hall, 0.);
    let (status, undo) = operation(&h, "plan_revert_change", change).await;
    assert_eq!(status, 200, "{undo}");
    let (status, restored) = operation(&h, "apply_absorb_offset", apply(&undo)).await;
    assert_eq!(status, 200, "{restored}");
    assert_eq!(h.config(), before);
    let persisted_rooms = storage.load_rooms().unwrap();
    for (id, minutes) in [(&kitchen, -15.), (&hall, 25.), (&den, 42.)] {
        assert_eq!(h.snapshot(id).unwrap().time_offset_minutes, minutes);
        assert_eq!(
            persisted_rooms.get(id).unwrap().time_offset_minutes,
            minutes
        );
    }
    assert_trial_retired();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn absorb_commit_recovers_partial_files_before_later_writes_and_restart() {
    use rhythm_os::storage::{FileStorage, Storage};
    let (h, kitchen, hall) = installation();
    let dir = tempfile::tempdir().unwrap();
    let storage = std::sync::Arc::new(FileStorage::new(dir.path().to_str().unwrap()).unwrap());
    h.state.lock().unwrap().storage = Some(storage.clone());
    h.set_room_offset(&hall, 30.);
    let before = h.config();
    let args = json!({"room_id":kitchen,"offset_minutes":-60});
    let (status, trial) = operation(&h, "try_room_offset", args.clone()).await;
    assert_eq!(status, 200, "{trial}");
    let marker = dir.path().join("absorbed-lighting.json");
    let (status, plan) = operation(&h, "plan_absorb_offset", args.clone()).await;
    assert_eq!(status, 200, "{plan}");
    let apply = |p: &Value| json!({"plan_id":p["plan_id"],"confirmed":true});
    // Failure before the commit point leaves every resource, including the trial, untouched.
    std::fs::create_dir(&marker).unwrap();
    let (status, _) = operation(&h, "apply_absorb_offset", apply(&plan)).await;
    assert_ne!(status, 200);
    std::fs::remove_dir(&marker).unwrap();
    assert_eq!(before, h.config());
    assert_eq!(storage.load_trial_recovery().unwrap().len(), 1);
    assert_eq!(h.snapshot(&hall).unwrap().time_offset_minutes, 30.);
    let (status, plan) = operation(&h, "plan_absorb_offset", args).await;
    assert_eq!(status, 200, "{plan}");
    // The profile can be mirrored, but the second rename fails and the
    // consumed trial is still present in the old third file at process exit.
    let rooms_file = dir.path().join("rooms.json");
    if rooms_file.exists() {
        std::fs::remove_file(&rooms_file).unwrap();
    }
    std::fs::create_dir(&rooms_file).unwrap();
    let (status, receipt) = operation(&h, "apply_absorb_offset", apply(&plan)).await;
    assert_eq!(status, 200, "{receipt}");
    assert!(marker.is_file());
    let after = h.config();
    assert_ne!(after, before);
    assert_eq!(
        storage
            .load_rooms()
            .unwrap()
            .get(&hall)
            .unwrap()
            .time_offset_minutes,
        0.
    );
    assert!(storage.load_trial_recovery().unwrap().is_empty());
    let trial_file: Value = serde_json::from_slice(
        &std::fs::read(dir.path().join("light-trial-recovery.json")).unwrap(),
    )
    .unwrap();
    assert_eq!(trial_file[0]["id"], trial["trial_id"]);
    assert!(storage.save_trial_recovery(&[]).is_err());
    std::fs::remove_dir(&rooms_file).unwrap();
    let reopened = FileStorage::new(dir.path().to_str().unwrap()).unwrap();
    assert!(!marker.exists());
    assert!(reopened.load_trial_recovery().unwrap().is_empty());
    assert_eq!(
        reopened
            .load_rooms()
            .unwrap()
            .get(&hall)
            .unwrap()
            .time_offset_minutes,
        0.
    );
    assert!(reopened
        .load_light_profiles()
        .unwrap()
        .profiles
        .contains(&after));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn live_trial_is_undoable_only_on_the_selected_room_and_does_not_edit_the_profile() {
    let (h, kitchen, hall) = installation();
    let config = h.config();
    let (status, trial) = operation(
        &h,
        "try_room_offset",
        json!({"room_id":kitchen,"offset_minutes":-60}),
    )
    .await;
    assert_eq!(status, 200, "{trial}");
    assert_eq!(trial["server_acknowledged"], true);
    let (_, view) = operation(&h, "explain_room_output", json!({"room_id":kitchen})).await;
    assert_eq!(view["active_trial"]["trial_id"], trial["trial_id"]);
    assert!(trial["light_readback"]
        .as_array()
        .unwrap()
        .iter()
        .all(|l| l["verification"] == "no_fresh_readback"));
    assert_eq!(
        operation(
            &h,
            "undo_room_trial",
            json!({"room_id":hall,"trial_id":trial["trial_id"]})
        )
        .await
        .0,
        409
    );
    assert_eq!(
        operation(
            &h,
            "undo_room_trial",
            json!({"room_id":kitchen,"trial_id":trial["trial_id"]})
        )
        .await
        .0,
        200
    );
    assert_eq!(h.config(), config);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn ending_a_trial_preserves_room_opt_out_and_child_power() {
    let (mut h, spy) = TestHarness::with_spy_controller();
    let (rooms, devices) = rooms_with_lights(&[("den", "Den")]);
    h = h.with_discovery(rooms, devices);
    h.sync();
    let den = h.resolve("den");
    let child = h.state.lock().unwrap().topology.get(&den).unwrap().devices[0]
        .device_id
        .clone();
    let runtime = h.state.lock().unwrap().hub_runtime().unwrap();
    runtime.lights_off_room(&child, None).unwrap();

    for opt_out in [false, true] {
        let (status, trial) = operation(
            &h,
            "set_room_color",
            json!({"room_id":den,"red":10,"green":20,"blue":200}),
        )
        .await;
        assert_eq!(status, 200, "{trial}");
        if opt_out {
            h.set_room_preferences(&den, Some(false), None, None);
        }
        spy.reset();
        let (status, receipt) = operation(
            &h,
            "undo_room_trial",
            json!({"room_id":den,"trial_id":trial["trial_id"]}),
        )
        .await;
        assert_eq!(status, 200, "{receipt}");
        assert_eq!(receipt["restored"], !opt_out);
        assert_eq!(receipt["server_acknowledged"], !opt_out);
        if opt_out {
            assert_eq!(receipt["restoration"], "skipped_paused_target");
        }
        assert_eq!(
            runtime.engine_node_snapshot(&den).unwrap().rhythm_enabled,
            !opt_out
        );
        assert!(runtime.engine_node_snapshot(&child).unwrap().hard_off);
        assert_eq!(spy.turn_on_calls().is_empty(), opt_out);
    }
    spy.reset();
    for (id, args) in [
        (
            "set_room_color",
            json!({"room_id":den,"red":10,"green":20,"blue":200}),
        ),
        (
            "try_room_offset",
            json!({"room_id":den,"offset_minutes":-30}),
        ),
        (
            "preview_room_scene",
            json!({"room_id":den,"scene_id":"test"}),
        ),
        ("apply_room_scene", json!({"room_id":den,"scene_id":"test"})),
        (
            "preview_room_scene_draft",
            json!({"room_id":den,"scene":{}}),
        ),
        (
            "audition_light",
            json!({"light_id":child,"output":{"brightness":30}}),
        ),
    ] {
        let (status, error) = operation(&h, id, args).await;
        assert_eq!(status, 400, "{id}: {error}");
        assert_eq!(error["error"]["code"], "lighting_unavailable");
    }
    assert!(spy.turn_on_calls().is_empty() && spy.turn_off_calls().is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn previewing_an_off_scene_does_not_commit_hard_off() {
    let (mut h, spy) = TestHarness::with_spy_controller();
    let (rooms, devices) = rooms_with_lights(&[("den", "Den")]);
    h = h.with_discovery(rooms, devices);
    h.sync();
    let den = h.resolve("den");
    let runtime = h.state.lock().unwrap().hub_runtime().unwrap();
    let (status, trial) = operation(&h, "preview_room_scene_draft", json!({
        "room_id": den,
        "scene": {"id":"dark-preview","name":"Dark","light":{"default_output":{"power":"off","brightness":1}}}
    })).await;
    assert_eq!(status, 200, "{trial}");
    assert!(!spy.turn_off_calls().is_empty());
    assert!(runtime
        .engine_all_node_snapshots()
        .iter()
        .all(|node| !node.hard_off));
    spy.reset();
    let (status, receipt) = operation(
        &h,
        "undo_room_trial",
        json!({"room_id":den,"trial_id":trial["trial_id"]}),
    )
    .await;
    assert_eq!(status, 200, "{receipt}");
    let calls = spy.turn_on_calls();
    let (_, restored) = calls
        .last()
        .expect("the current adaptive output was restored");
    assert_eq!(json!(restored.brightness), receipt["canonical_brightness"]);
    assert_eq!(json!(restored.kelvin), receipt["canonical_kelvin"]);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn a_failed_restore_keeps_the_trial_retryable() {
    let (mut h, spy) = TestHarness::with_spy_controller();
    let (rooms, devices) = rooms_with_lights(&[("den", "Den")]);
    h = h.with_discovery(rooms, devices);
    h.sync();
    let den = h.resolve("den");
    let runtime = h.state.lock().unwrap().hub_runtime().unwrap();
    runtime.lights_off_room(&den, None).unwrap();
    let (status, trial) = operation(
        &h,
        "set_room_color",
        json!({"room_id":den,"red":10,"green":20,"blue":200}),
    )
    .await;
    assert_eq!(status, 200, "{trial}");
    let args = json!({"room_id":den,"trial_id":trial["trial_id"]});
    spy.fail_next_turn_off();
    assert_ne!(operation(&h, "undo_room_trial", args.clone()).await.0, 200);
    let (status, receipt) = operation(&h, "undo_room_trial", args.clone()).await;
    assert_eq!(status, 200, "{receipt}");
    assert!(runtime.engine_node_snapshot(&den).unwrap().hard_off);
    assert_eq!(operation(&h, "undo_room_trial", args).await.0, 409);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn reviews_create_edit_and_delete_a_scene_and_reject_a_stale_deletion() {
    let (h, _, _) = installation();
    let id = "blue-reading";
    let scene = json!({"id":id,"name":"Blue reading","light":{"default_output":{"brightness":55,"color":{"kind":"kelvin","kelvin":3000}}}});
    let request = json!({"scene_id":id,"definition":scene});
    let (status, created) = operation(&h, "plan_scene_edit", request).await;
    assert_eq!(status, 200, "{created}");
    let apply = |p: &Value| json!({"plan_id":p["plan_id"],"confirmed":true});
    let (status, receipt) = operation(&h, "apply_scene_edit", apply(&created)).await;
    assert_eq!(status, 200, "{receipt}");
    assert_eq!(receipt["after"]["name"], "Blue reading");
    let del = json!({"scene_id":id,"definition":null});
    let (_, delete_plan) = operation(&h, "plan_scene_edit", del.clone()).await;
    let mut updated = scene.clone();
    updated["name"] = json!("Hall reading");
    let (_, edit) = operation(
        &h,
        "plan_scene_edit",
        json!({"scene_id":id,"definition":updated}),
    )
    .await;
    assert_eq!(operation(&h, "apply_scene_edit", apply(&edit)).await.0, 200);
    assert_eq!(
        operation(&h, "apply_scene_edit", apply(&delete_plan))
            .await
            .0,
        409
    );
    assert_eq!(h.state.lock().unwrap().scenes[id].name, "Hall reading");
    let (_, delete_plan) = operation(&h, "plan_scene_edit", del).await;
    assert_eq!(
        operation(&h, "apply_scene_edit", apply(&delete_plan))
            .await
            .0,
        200
    );
    assert!(!h.state.lock().unwrap().scenes.contains_key(id));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn fixed_white_uses_reviewed_light_profiles_and_keeps_siblings_adaptive() {
    use rhythm_core::RhythmMode;
    use rhythm_os::commands;
    use rhythm_os::storage::{FileStorage, Storage};
    let (h, spy, room, lamps) = individually_routed_lamps();
    let data = tempfile::tempdir().unwrap();
    let storage = std::sync::Arc::new(FileStorage::new(data.path().to_str().unwrap()).unwrap());
    let (runtime, routes) = {
        let mut app = h.state.lock().unwrap();
        app.storage = Some(storage.clone());
        let routes = app.topology.periodic_light_nodes(&app.canonical_registry);
        (app.hub_runtime().unwrap(), routes)
    };
    h.action(&room, "rhythm_on").unwrap();
    for lamp in &lamps {
        h.action(lamp, "rhythm_on").unwrap();
    }
    spy.set_any_lights_on(true);
    let target = &lamps[2];
    let read = |id: &str| commands::build_node_state(&h.state, id).unwrap();
    let (_, live) = operation(&h, "read_lighting_state", json!({})).await;
    let node = live["nodes"]
        .as_array()
        .unwrap()
        .iter()
        .find(|node| node["id"] == *target)
        .unwrap();
    assert_eq!(node["kind"], "light_device");
    assert_eq!(node["parent_id"], room);
    assert_eq!(
        node["light_capabilities"]["individual_profile_overrides"],
        true
    );
    assert!(node["profile_settings"].is_object());
    let (_, settings) = operation(&h, "read_automation_settings", json!({})).await;
    for (mode, profile) in [("day", "rhythm"), ("sleep", "sleep")] {
        assert!(settings["modes"]
            .as_array()
            .unwrap()
            .iter()
            .any(|m| m["mode"] == mode && m["active_profile_id"] == profile));
        let (status, view) = operation(
            &h,
            "read_profile_curve",
            json!({"view":"day","profile_id":profile,"samples_per_hour":1,"max_steps":1}),
        )
        .await;
        assert_eq!(status, 200, "{view}");
        assert_eq!(view["config"]["id"], profile);
        assert!(
            matches!(
                view["config"]["curve"]["type"].as_str(),
                Some("constant" | "super-gaussian")
            ),
            "{}",
            view["config"]["curve"]
        );
    }
    let render = |mode| {
        commands::do_set_active_mode(&h.state, mode).unwrap();
        h.action(&room, "on").unwrap();
        spy.reset();
        for route in routes.iter().filter(|r| r.emit_node_id == room) {
            runtime.turn_on_room(&route.source_node_id).unwrap();
        }
        let calls = spy.turn_on_calls();
        lamps.each_ref().map(|lamp| {
            let command = &calls
                .iter()
                .find(|(id, _)| id == lamp)
                .unwrap_or_else(|| panic!("Missing {lamp} from {calls:?}"))
                .1;
            (command.brightness, command.kelvin)
        })
    };
    let sleep = render(RhythmMode::Sleep);
    let day = render(RhythmMode::Day);
    let original = read(target).room_profile;
    spy.reset();
    let white = json!({"min_color_temp":4000, "max_color_temp":4000});
    let args = json!({"node_id":target, "profile_settings":{"profile_overrides":{"rhythm":white,"sleep":white}}});
    let (status, preview) = operation(&h, "plan_node_preferences_edit", args).await;
    assert_eq!(status, 200, "{preview}");
    assert_eq!(preview["before"]["current"]["node_id"], *target);
    assert_eq!(preview["before"]["current"]["parent_id"], room);
    assert!(preview["before"]["current"]["effective_profile_settings"].is_object());
    assert_eq!(preview["affected_rooms"], json!([room]));
    assert_eq!(
        preview["after"]["local_profile_settings"]["profile_overrides"]["rhythm"],
        white
    );
    let apply = "apply_node_preferences_edit";
    let confirm = |plan: &Value| json!({"plan_id":plan["plan_id"],"confirmed":true});
    assert_eq!(
        operation(
            &h,
            apply,
            json!({"plan_id":preview["plan_id"],"confirmed":false})
        )
        .await
        .0,
        400
    );
    assert_eq!(read(target).room_profile, original);
    assert!(spy.turn_on_calls().is_empty() && spy.turn_off_calls().is_empty());
    let (status, result) = operation(&h, apply, confirm(&preview)).await;
    assert_eq!(status, 200, "{result}");
    assert_eq!(result["after"]["node_id"], *target);
    assert_eq!(
        result["after"]["local_profile_settings"],
        preview["after"]["local_profile_settings"]
    );
    let saved = storage.load_rooms().unwrap();
    let persisted = &saved.get(target).unwrap().profile_settings;
    assert_eq!(*persisted, read(target).room_profile);
    assert_eq!(persisted.profile_overrides.len(), 2);
    for (mode, previous) in [(RhythmMode::Sleep, sleep), (RhythmMode::Day, day)] {
        let current = render(mode);
        assert_eq!(current[..2], previous[..2]);
        assert_ne!(previous[2].1, 4000);
        assert_eq!(current[2], (previous[2].0, 4000));
    }
    spy.reset();
    for route in routes.iter().filter(|r| r.emit_node_id == room) {
        runtime
            .periodic_tick_node(&route.id, &route.source_node_id, 1.)
            .unwrap();
    }
    let overnight = spy.turn_on_calls();
    assert_eq!(overnight.len(), 3, "{:?}", spy.calls());
    for (id, command) in overnight {
        assert_eq!(command.kelvin == 4000, id == *target);
        assert!(command.brightness < day[0].0);
    }
    let (status, undo) = operation(
        &h,
        "plan_revert_change",
        json!({"change_id":result["change_id"]}),
    )
    .await;
    assert_eq!(status, 200, "{undo}");
    assert_eq!(operation(&h, apply, confirm(&undo)).await.0, 200);
    assert_eq!(read(target).room_profile, original);
    assert_eq!(render(RhythmMode::Day), day);
    assert_eq!(render(RhythmMode::Sleep), sleep);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn changing_a_node_preference_invalidates_the_review_and_does_not_overwrite_other_settings() {
    let (h, kitchen, _) = installation();
    let args = json!({"node_id":kitchen,"profile_settings":{"motion_activation_enabled":false}});
    let (status, plan) = operation(&h, "plan_node_preferences_edit", args.clone()).await;
    assert_eq!(status, 200, "{plan}");
    h.set_room_mood_enabled(&kitchen, true);
    let apply = |p: &Value| json!({"plan_id":p["plan_id"],"confirmed":true});
    assert_eq!(
        operation(&h, "apply_node_preferences_edit", apply(&plan))
            .await
            .0,
        409
    );
    let (_, plan) = operation(&h, "plan_node_preferences_edit", args).await;
    let (status, result) = operation(&h, "apply_node_preferences_edit", apply(&plan)).await;
    assert_eq!(status, 200, "{result}");
    assert_eq!(
        result["after"]["local_profile_settings"]["motion_activation_enabled"],
        false
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn plan_tokens_are_scoped_by_operation_and_hub() {
    let (h, _, _) = installation();
    let (other, _, _) = installation();
    let before = h.state.lock().unwrap().light_breaker_enabled;
    let (_, plan) = operation(&h, "plan_light_breaker_edit", json!({"enabled":!before})).await;
    let apply = json!({"plan_id":plan["plan_id"],"confirmed":true});
    assert_eq!(
        operation(&other, "apply_light_breaker_edit", apply.clone())
            .await
            .0,
        409
    );
    assert_eq!(
        operation(&h, "apply_update_settings_edit", apply.clone())
            .await
            .0,
        409
    );
    assert_eq!(
        operation(&h, "apply_light_breaker_edit", apply).await.0,
        200
    );
    assert_ne!(h.state.lock().unwrap().light_breaker_enabled, before);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn standalone_room_with_direct_and_ha_lights_reports_each_source_independently() {
    let (mut h, spy) = TestHarness::with_spy_controller();
    let (rooms, devices) = rooms_with_lights(&[("den", "Den")]);
    h = h.with_discovery(rooms, devices);
    h.sync();
    let den = h.resolve("den");
    let ha = h.add_hub("homeassistant", "integration.test");
    let (rooms, devices) = rooms_with_lights(&[("study", "Study")]);
    h.set_hub_discovery(&ha, rooms, devices);
    h.sync_hub(&ha);
    let (direct, imported) = {
        let s = h.state.lock().unwrap();
        let registry = &s.canonical_registry;
        (
            registry
                .find_by_native_id(&h.hub_key, "light-den")
                .unwrap()
                .id
                .clone(),
            registry
                .find_by_native_id(&ha, "light-study")
                .unwrap()
                .id
                .clone(),
        )
    };
    rhythm_os::commands::do_canonical_assign_room(&h.state, &imported, Some(&den)).unwrap();
    {
        let mut s = h.state.lock().unwrap();
        s.platform_context = "rpiz";
        s.hub_connection_status.insert(ha.clone(), false);
        s.light_observations.insert(
            direct.clone(),
            rhythm_os::hub::LightObservation {
                availability: "available".into(),
                lights_on: Some(true),
                brightness: Some(63),
                kelvin: Some(3300),
                xy: None,
                rgb: None,
                context_id: None,
                source_at_epoch_ms: None,
                received_at_epoch_ms: std::time::SystemTime::now()
                    .duration_since(std::time::UNIX_EPOCH)
                    .unwrap()
                    .as_millis() as u64,
            },
        );
    }
    let (status, view) = operation(&h, "explain_room_output", json!({"room_id":den})).await;
    assert_eq!(status, 200, "{view}");
    let reports = view["light_readback"].as_array().unwrap();
    let lamp = |id: &str| reports.iter().find(|r| r["light_id"] == id).unwrap();
    assert_eq!(lamp(&direct)["verification"], "fresh_device_readback");
    assert_eq!(lamp(&direct)["observed"]["brightness"], 63);
    assert_eq!(lamp(&imported)["availability"], "unavailable");
    assert!(lamp(&imported)["observed"].is_null());
    spy.reset();
    let (status, receipt) = operation(
        &h,
        "control_room_power",
        json!({"room_id":den,"power":"hard_off"}),
    )
    .await;
    assert_eq!(status, 200, "{receipt}");
    assert!(
        !spy.turn_off_calls().is_empty(),
        "the standalone controller should receive the reviewed power command"
    );
    assert_eq!(receipt["server_acknowledged"], true);
    assert!(receipt["light_readback"]
        .as_array()
        .unwrap()
        .iter()
        .all(|r| r["verification"] == "no_fresh_readback"));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn confirmed_factory_profile_reset_returns_the_installed_configuration() {
    let (h, _, _) = installation();
    let (status, plan) = operation(&h, "plan_profile_reset", json!({"profile_id":"rhythm"})).await;
    assert_eq!(status, 200, "{plan}");
    assert_eq!(plan["review"]["after"]["id"], "rhythm");
    let (status, receipt) = operation(
        &h,
        "apply_profile_reset",
        json!({"plan_id":plan["plan_id"],"confirmed":true}),
    )
    .await;
    assert_eq!(status, 200, "{receipt}");
    assert_eq!(receipt["canonical_readback"], plan["review"]["after"]);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn bundle_reset_lists_omitted_imported_scenes_and_protects_current_room_bindings() {
    let (h, kitchen, _) = installation();
    let id = "imported_daylight";
    {
        let mut app = h.state.lock().unwrap();
        let mut fixture = app.scenes["halloween"].clone();
        fixture.id = id.into();
        fixture.source = rhythm_os::scenes::SceneSource::Imported {
            provider: "hue".into(),
            external_id: Some("scene-1".into()),
        };
        app.scenes.insert(id.into(), fixture);
    }
    let (status, plan) = operation(&h, "plan_profile_bundle_reset", json!({})).await;
    assert_eq!(status, 200, "{plan}");
    assert!(plan["review"]["removed_scene_ids"]
        .as_array()
        .unwrap()
        .contains(&json!(id)));
    let (status, binding) = operation(
        &h,
        "plan_node_preferences_edit",
        json!({"node_id":kitchen,"profile_settings":{"mood_scene_id":id}}),
    )
    .await;
    assert_eq!(status, 200, "{binding}");
    let (status, receipt) = operation(
        &h,
        "apply_node_preferences_edit",
        json!({"plan_id":binding["plan_id"],"confirmed":true}),
    )
    .await;
    assert_eq!(status, 200, "{receipt}");
    let (status, _) = operation(
        &h,
        "apply_profile_bundle_reset",
        json!({"plan_id":plan["plan_id"],"confirmed":true}),
    )
    .await;
    assert_eq!(status, 409);
    let (status, receipt) = operation(&h, "plan_profile_bundle_reset", json!({})).await;
    assert_eq!(status, 400, "{receipt}");
    assert!(h.state.lock().unwrap().scenes.contains_key(id));
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn whole_home_receipt_distinguishes_queued_output_and_partial_scene_coverage() {
    let (h, _, _) = installation();
    let (tx, _rx) = std::sync::mpsc::sync_channel(32);
    let lamp = {
        let mut s = h.state.lock().unwrap();
        s.light_breaker_enabled = true;
        s.work_tx = Some(tx);
        s.canonical_registry
            .find_by_native_id(&h.hub_key, "light-kitchen")
            .unwrap()
            .id
            .clone()
    };
    let scene = json!({"id":"single-lamp","name":"Single lamp","light":{"entries":[{
        "target":{"kind":"node","node_id":lamp},"output":{"brightness":33,"color":{"kind":"kelvin","kelvin":3000}}
    }]}});
    let (status, plan) = operation(
        &h,
        "plan_scene_edit",
        json!({"scene_id":"single-lamp","definition":scene}),
    )
    .await;
    assert_eq!(status, 200, "{plan}");
    let confirm = |plan: &Value| json!({"plan_id":plan["plan_id"],"confirmed":true});
    assert_eq!(
        operation(&h, "apply_scene_edit", confirm(&plan)).await.0,
        200
    );
    for (scene, expected, failed) in [
        ("halloween", "queued", 0),
        ("single-lamp", "partially_applied", 1),
    ] {
        let (status, plan) = operation(
            &h,
            "plan_home_scene_edit",
            json!({"scene_id":scene,"target_mode":"devices"}),
        )
        .await;
        assert_eq!(status, 200, "{plan}");
        let (status, result) = operation(&h, "apply_home_scene_edit", confirm(&plan)).await;
        assert_eq!(status, 200, "{scene}: {result}");
        assert_eq!(result["status"], expected, "{result}");
        assert_eq!(result["dispatch"]["queued"], true);
        assert_eq!(result["dispatch"]["failed_target_count"], failed);
        assert_eq!(result["physical_verification"], "not_observed");
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn curve_draft_and_profile_edit_preserve_other_settings_and_match_the_canonical_resource() {
    let (h, kitchen, _) = installation();
    h.state.lock().unwrap().timezone_name = Some("America/Los_Angeles".into());
    let before = h.config();
    let (_, view) = operation(&h, "explain_room_output", json!({"room_id":kitchen})).await;
    assert_eq!(view["minimum_brightness"], before.min_brightness);
    assert_eq!(view["maximum_brightness"], before.max_brightness);
    assert_eq!(view["has_evening_brightness_ramp"], true);
    assert_eq!(view["scheduled_default_state"], "active");
    let mut draft = serde_json::to_value(&before).unwrap();
    draft["min_brightness"] = json!(32);
    let (status, curve) = operation(
        &h,
        "read_profile_curve",
        json!({"view":"day","profile":draft,"date":"2026-03-21","samples_per_hour":2}),
    )
    .await;
    assert_eq!(status, 200, "{curve}");
    assert_eq!(curve["config"]["min_brightness"], 32);
    assert!(curve["solar"]["sunset"].is_number());
    assert!(curve["curve"]["hours"].as_array().unwrap().len() >= 48);
    let (status, room_day) = operation(
        &h,
        "read_profile_curve",
        json!({"view":"day","room_id":kitchen,"profile":draft}),
    )
    .await;
    assert_eq!(status, 200, "{room_day}");
    assert_eq!(
        room_day["day_comparison"]["samples"]
            .as_array()
            .unwrap()
            .len(),
        48
    );
    assert_eq!(h.config(), before);
    let (_, solar) = operation(
        &h,
        "read_profile_curve",
        json!({"view":"solar","date":"2026-03-21"}),
    )
    .await;
    assert_eq!(solar, curve["solar"]);
    let (_, now) = operation(
        &h,
        "read_profile_curve",
        json!({"view":"now","profile_id":before.id,"hour":17}),
    )
    .await;
    assert_eq!(now["hour"], 17.0);
    assert_eq!(
        operation(
            &h,
            "read_profile_curve",
            json!({"view":"solar","date":"2026-02-31"})
        )
        .await
        .0,
        400
    );
    let original = h.state.lock().unwrap().mode_transition_configs();
    let (_, plan) = operation(
        &h,
        "plan_profile_edit",
        json!({"profile_id":before.id,"profile":draft}),
    )
    .await;
    assert_eq!(plan["review"]["after"]["min_brightness"], 32);
    assert_eq!(h.config(), before);
    assert_eq!(
        operation(
            &h,
            "apply_profile_edit",
            json!({"plan_id":plan["plan_id"],"confirmed":false})
        )
        .await
        .0,
        400
    );
    let (status, result) = operation(
        &h,
        "apply_profile_edit",
        json!({"plan_id":plan["plan_id"],"confirmed":true}),
    )
    .await;
    assert_eq!(status, 200, "{result}");
    assert_eq!(result["canonical_readback"], plan["review"]["after"]);
    assert_eq!(h.state.lock().unwrap().mode_transition_configs(), original);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn unavailable_warmth_is_explained_before_dispatch_and_supported_warmth_preserves_brightness()
{
    let (h, room, _) = installation();
    let rt = h.state.lock().unwrap().hub_runtime().unwrap();
    let initial = rt.engine_node_snapshot(&room).unwrap();
    let (status, bad) = operation(
        &h,
        "adjust_room_warmth",
        json!({"room_id":room,"kelvin":24_000}),
    )
    .await;
    assert_eq!(status, 400, "{bad}");
    assert_eq!(bad["error"]["mutation_may_have_applied"], false);
    assert_eq!(initial, rt.engine_node_snapshot(&room).unwrap());
    let (status, ok) = operation(
        &h,
        "adjust_room_warmth",
        json!({"room_id":room,"kelvin":3000}),
    )
    .await;
    assert_eq!(status, 200, "{ok}");
    assert_eq!(ok["requested_kelvin"], 3000);
    assert_eq!(ok["brightness_preserved_by_hub"], true);
    let light = h
        .state
        .lock()
        .unwrap()
        .canonical_registry
        .find_by_native_id(&h.hub_key, "light-kitchen")
        .unwrap()
        .id
        .clone();
    h.state
        .lock()
        .unwrap()
        .canonical_registry
        .get_mut(&light)
        .unwrap()
        .endpoints[0]
        .capabilities = Some(json!({"light_capabilities":{}}));
    let (_, view) = operation(&h, "explain_room_output", json!({"room_id":room})).await;
    assert_eq!(
        view["light_readback"][0]["warmth_capability"],
        "unsupported"
    );
    let (status, bad) = operation(
        &h,
        "adjust_room_warmth",
        json!({"room_id":room,"kelvin":3000}),
    )
    .await;
    assert_eq!(status, 400, "{bad}");
    assert_eq!(bad["error"]["mutation_may_have_applied"], false);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn transfer_reviews_the_destination_preferences_transitions_and_global_settings() {
    let (h, kitchen, hall) = installation();
    let (_, mut bundle) = operation(&h, "export_lighting_settings", json!({})).await;
    let source = bundle["nodes"]
        .as_array_mut()
        .unwrap()
        .iter_mut()
        .find(|n| n["id"] == kitchen)
        .unwrap();
    source["standby_enabled"] = json!(true);
    source["room_profile"]["motion_activation_enabled"] = json!(false);
    bundle["profile"]["mode_transitions"] = json!([]);
    bundle["profile"]["power_save"] = json!(false);
    let (_, plan) = operation(
        &h,
        "plan_lighting_transfer",
        json!({"settings":bundle,"node_mappings":{&kitchen:hall}}),
    )
    .await;
    let changes = &plan["review"]["node_changes"][&hall];
    assert_eq!(changes["source_id"], kitchen, "{plan}");
    assert_eq!(changes["after"]["standby_enabled"], true);
    assert_eq!(
        changes["after"]["room_profile"]["motion_activation_enabled"],
        false
    );
    assert_eq!(plan["review"]["resulting_power_save"], false);
    assert!(plan["review"]["resulting_transitions"].is_array());
    let (status, out) = operation(
        &h,
        "apply_lighting_transfer",
        json!({"plan_id":plan["plan_id"],"confirmed":true}),
    )
    .await;
    assert_eq!(status, 200, "{out}");
    let dest = out["canonical_readback"]["settings"]["nodes"]
        .as_array()
        .unwrap()
        .iter()
        .find(|n| n["id"] == hall)
        .unwrap();
    assert_eq!(dest["standby_enabled"], changes["after"]["standby_enabled"]);
    assert_eq!(dest["room_profile"]["motion_activation_enabled"], false);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn activity_preferences_handoff_and_stale_reprovisioning_never_disclose_credentials() {
    use rhythm_os::activity_cloud::StoredActivityCloudConfig;
    use rhythm_os::storage::{FileStorage, Storage};
    let (h, _, _) = installation();
    let data = tempfile::tempdir().unwrap();
    let storage = std::sync::Arc::new(FileStorage::new(data.path().to_str().unwrap()).unwrap());
    h.state.lock().unwrap().storage = Some(storage.clone());
    let (_, handoff) = operation(&h, "plan_activity_upload", json!({"enabled":true})).await;
    assert_eq!(handoff["status"], "handoff");
    assert_eq!(handoff["actor"], "owner");
    let mut config: StoredActivityCloudConfig = serde_json::from_value(json!({"enabled":true,
        "ingest_url":"https://example.invalid/unused","upload_token":"synthetic-upload-value",
        "home_id":"synthetic-home","hub_id":"synthetic-hub","updated_at_epoch_ms":4}))
    .unwrap();
    storage.save_activity_cloud_config(&config).unwrap();
    let plan = |h| operation(h, "plan_activity_upload", json!({"enabled":false}));
    let (status, proposal) = plan(&h).await;
    assert_eq!(status, 200, "{proposal}");
    assert_eq!(proposal["before"]["enabled"], true);
    assert!(!proposal.to_string().contains("synthetic"));
    assert_eq!(
        operation(
            &h,
            "apply_activity_upload",
            json!({"plan_id":proposal["plan_id"],"confirmed":false})
        )
        .await
        .0,
        400
    );
    config.upload_token = "synthetic-rotated-value".into();
    storage.save_activity_cloud_config(&config).unwrap();
    let confirm = |plan: &Value| json!({"plan_id":plan["plan_id"],"confirmed":true});
    assert_eq!(
        operation(&h, "apply_activity_upload", confirm(&proposal))
            .await
            .0,
        409
    );
    assert!(
        storage
            .load_activity_cloud_config()
            .unwrap()
            .unwrap()
            .enabled
    );
    let (_, proposal) = plan(&h).await;
    let (status, receipt) = operation(&h, "apply_activity_upload", confirm(&proposal)).await;
    assert_eq!(status, 200, "{receipt}");
    assert_eq!(receipt["after"]["enabled"], false);
    let (_, readback) = operation(&h, "read_activity_upload", json!({})).await;
    assert_eq!(readback["enabled"], false);
    assert!(!readback.to_string().contains("synthetic"));
    h.state.lock().unwrap().platform_context = "ha_addon";
    let (status, out) = operation(
        &h,
        "plan_update_settings_edit",
        json!({"auto_update":false,"update_channel":"stable"}),
    )
    .await;
    assert_eq!(status, 200, "{out}");
    assert_eq!(out["actor"], "ha_administrator");
    assert_eq!(out["status"], "handoff");
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn schedule_assignment_cannot_apply_after_its_proposed_schedule_changes() {
    let (h, room, _) = installation();
    let mut definition = json!({"id":"night-shift","name":"Night shift","transitions":[{"id":"night","from_mode":"day","to_mode":"sleep"}]});
    let confirm = |plan: &Value| json!({"plan_id":plan["plan_id"],"confirmed":true});
    let (_, create) = operation(
        &h,
        "plan_light_schedule_edit",
        json!({"schedule_id":"night-shift","definition":definition}),
    )
    .await;
    let (status, res) = operation(&h, "apply_light_schedule_edit", confirm(&create)).await;
    assert_eq!(status, 200, "{res}");
    let (_, assignment) = operation(
        &h,
        "plan_schedule_assignment_edit",
        json!({"node_id":room,"authority":"named","schedule_id":"night-shift"}),
    )
    .await;
    assert_eq!(assignment["before"]["schedule"]["name"], "Night shift");
    definition["name"] = json!("Changed schedule");
    let (_, changed) = operation(
        &h,
        "plan_light_schedule_edit",
        json!({"schedule_id":"night-shift","definition":definition}),
    )
    .await;
    let (status, res) = operation(&h, "apply_light_schedule_edit", confirm(&changed)).await;
    assert_eq!(status, 200, "{res}");
    let (status, res) = operation(&h, "apply_schedule_assignment_edit", confirm(&assignment)).await;
    assert_eq!(status, 409, "{res}");
    assert_eq!(res["error"]["mutation_may_have_applied"], false);
    assert!(h
        .snapshot(&room)
        .unwrap()
        .profile_settings
        .light_schedule
        .is_none());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn live_offset_audition_can_be_absorbed_and_an_ended_audition_cannot_be_saved() {
    let (h, room, _) = installation();
    let before = h.config();
    let args = json!({"room_id":room,"offset_minutes":-60});
    assert_eq!(
        operation(&h, "plan_absorb_offset", args.clone()).await.0,
        400
    );
    for end_trial in [true, false] {
        let (status, trial) = operation(&h, "try_room_offset", args.clone()).await;
        assert_eq!(status, 200, "{trial}");
        let (status, plan) = operation(&h, "plan_absorb_offset", args.clone()).await;
        assert_eq!(status, 200, "{plan}");
        assert_eq!(plan["trial_id"], trial["trial_id"]);
        if end_trial {
            let (status, res) = operation(
                &h,
                "undo_room_trial",
                json!({"room_id":room,"trial_id":trial["trial_id"]}),
            )
            .await;
            assert_eq!(status, 200, "{res}");
        }
        let (status, res) = operation(
            &h,
            "apply_absorb_offset",
            json!({"plan_id":plan["plan_id"],"confirmed":true}),
        )
        .await;
        if end_trial {
            assert_eq!(status, 409, "{res}");
            assert_eq!(h.config(), before);
        } else {
            assert_eq!(status, 200, "{res}");
            assert_ne!(h.config().curve, before.curve);
            let (_, room) = operation(&h, "explain_room_output", json!({"room_id":room})).await;
            assert!(room["active_trial"].is_null());
        }
    }
}

fn individually_routed_lamps() -> (
    TestHarness,
    std::sync::Arc<rhythm_core::spy_controller::SpyLightController>,
    String,
    [String; 3],
) {
    let (h, spy) = TestHarness::with_spy_controller();
    let (rooms, devices) = rooms_with_lights(&[("one", "One"), ("two", "Two"), ("three", "Three")]);
    let h = h.with_discovery(rooms, devices);
    h.sync();
    let (room, mut lamps) = {
        let mut app = h.state.lock().unwrap();
        let room = app.topology.create_room("Reading");
        let lamps = ["light-one", "light-two", "light-three"].map(|id| {
            app.canonical_registry
                .find_by_native_id(&h.hub_key, id)
                .unwrap()
                .id
                .clone()
        });
        (room, lamps)
    };
    lamps.sort();
    for lamp in &lamps {
        rhythm_os::commands::do_canonical_assign_room(&h.state, lamp, Some(&room)).unwrap();
    }
    (h, spy, room, lamps)
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn partial_room_trials_restore_every_route_and_supersede_shared_lamps() {
    let (h, spy, room, lamps) = individually_routed_lamps();
    let rt = h.state.lock().unwrap().hub_runtime().unwrap();
    rt.lights_off_room(&room, None).unwrap();
    for lamp in &lamps {
        rt.lights_off_room(lamp, None).unwrap();
    }
    let output = json!({"brightness":33,"color":{"kind":"kelvin","kelvin":2400}});
    let entries = lamps
        .iter()
        .map(|id| json!({"target":{"kind":"node","node_id":id},"output":output}))
        .collect::<Vec<_>>();
    let draft =
        json!({"room_id":room,"scene":{"id":"lamps","name":"Lamps","light":{"entries":entries}}});
    spy.reset();
    spy.fail_next_output_for(&lamps[1]);
    let (status, failure) = operation(&h, "preview_room_scene_draft", draft.clone()).await;
    assert_eq!(status, 503, "{failure}");
    assert_eq!(spy.turn_on_calls().len(), 2);
    let trial = failure["error"]["trial_id"].as_str().unwrap();
    let args = json!({"room_id":room,"trial_id":trial});
    spy.reset();
    spy.fail_next_output_for(&lamps[1]);
    let (status, failed) = operation(&h, "undo_room_trial", args.clone()).await;
    assert_eq!(status, 503, "{failed}");
    assert!(failed["error"]["message"]
        .as_str()
        .unwrap()
        .contains(&lamps[1]));
    assert_eq!(spy.turn_off_calls(), lamps);
    spy.reset();
    let (status, sibling) = operation(
        &h,
        "audition_light",
        json!({"light_id":lamps[0],"output":output}),
    )
    .await;
    assert_eq!(status, 200, "{sibling}");
    assert!(
        spy.turn_off_calls().is_empty(),
        "starting a sibling trial must not retry the middle lamp"
    );

    assert_eq!(operation(&h, "undo_room_trial", args).await.0, 200);
    assert_eq!(spy.turn_off_calls(), [lamps[1].clone()]);
    assert_eq!(
        operation(
            &h,
            "audition_light",
            json!({"light_id":lamps[0],"trial_id":sibling["trial_id"]})
        )
        .await
        .0,
        200
    );
    let (status, first) = operation(
        &h,
        "set_room_color",
        json!({"room_id":room,"red":20,"green":40,"blue":180}),
    )
    .await;
    assert_eq!(status, 200, "{first}");
    spy.reset();
    let (status, second) = operation(
        &h,
        "audition_light",
        json!({"light_id":lamps[1],"output":output}),
    )
    .await;
    assert_eq!(status, 200, "{second}");
    assert_eq!(spy.turn_off_calls(), [lamps[0].clone(), lamps[2].clone()]);
    assert_eq!(
        operation(
            &h,
            "undo_room_trial",
            json!({"room_id":room,"trial_id":first["trial_id"]})
        )
        .await
        .0,
        409
    );
    assert_eq!(
        operation(
            &h,
            "audition_light",
            json!({"light_id":lamps[1],"trial_id":second["trial_id"]})
        )
        .await
        .0,
        200
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn interrupted_trials_recover_on_restart_even_when_old_and_topology_arrives_late() {
    use rhythm_os::storage::{FileStorage, Storage};
    let data = tempfile::tempdir().unwrap();
    let storage = std::sync::Arc::new(FileStorage::new(data.path().to_str().unwrap()).unwrap());
    let (topology, devices, room) = {
        let (h, spy) = TestHarness::with_spy_controller();
        let (rooms, devices) = rooms_with_lights(&[("den", "Den")]);
        let h = h.with_discovery(rooms, devices);
        h.sync();
        let room = h.resolve("den");
        h.state.lock().unwrap().storage = Some(storage.clone());
        assert_eq!(
            operation(
                &h,
                "control_room_power",
                json!({"room_id":room,"power":"hard_off"})
            )
            .await
            .0,
            200
        );
        spy.reset();
        let (status, trial) = operation(
            &h,
            "set_room_color",
            json!({"room_id":room,"red":255,"green":0,"blue":0}),
        )
        .await;
        assert_eq!(status, 200, "{trial}");
        assert_eq!(spy.turn_on_count(), 1);
        let recovery = storage.load_trial_recovery().unwrap();
        assert_eq!(recovery.len(), 1);
        assert_eq!(json!(recovery[0].id), trial["trial_id"]);
        assert_eq!(recovery[0].target, room);
        assert_eq!(recovery[0].lights.len(), 1);
        let s = h.state.lock().unwrap();
        (s.topology.clone(), s.canonical_registry.clone(), room)
    };
    let mut records = storage.load_trial_recovery().unwrap();
    for delayed_topology in [false, true] {
        if delayed_topology {
            records[0].expires_at_epoch_ms = 1;
            storage.save_trial_recovery(&records).unwrap();
        }
        let (restarted, spy) = TestHarness::with_spy_controller();
        {
            let mut app = restarted.state.lock().unwrap();
            app.storage = Some(storage.clone());
        }
        if delayed_topology {
            rhythm_os::commands::try_ensure_runtime(&restarted.state).unwrap();
            rhythm_os::commands::reconcile_runtime_from_state(&restarted.state).unwrap();
            assert_eq!(storage.load_trial_recovery().unwrap().len(), 1);
            assert!(spy.turn_off_calls().is_empty());
        }
        {
            let mut app = restarted.state.lock().unwrap();
            app.topology = topology.clone();
            app.canonical_registry = devices.clone();
        }
        rhythm_os::commands::reconcile_runtime_from_state(&restarted.state).unwrap();
        assert_eq!(spy.turn_off_calls(), [room.clone()]);
        assert!(restarted.snapshot(&room).unwrap().hard_off);
        assert!(restarted
            .state
            .lock()
            .unwrap()
            .light_scene_previews
            .is_empty());
        assert!(storage.load_trial_recovery().unwrap().is_empty());
        spy.reset();
        rhythm_os::commands::reconcile_runtime_from_state(&restarted.state).unwrap();
        assert!(spy.turn_off_calls().is_empty());
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn undo_reviews_the_saved_room_override_and_rejects_an_intervening_edit() {
    let (h, kitchen, _) = installation();
    let (_, plan) = operation(
        &h,
        "plan_room_tuning",
        json!({"room_id":kitchen,"setting":"minimum_brightness","value":39}),
    )
    .await;
    let apply = |p: &Value| json!({"plan_id":p["plan_id"],"confirmed":true});
    let (status, saved) = operation(&h, "apply_room_tuning", apply(&plan)).await;
    assert_eq!(status, 200, "{saved}");
    let change = json!({"change_id":saved["change_id"]});
    let (status, history) = operation(&h, "read_change_history", json!({})).await;
    assert_eq!(status, 200);
    assert_eq!(history["changes"][0]["change_id"], saved["change_id"]);
    assert_eq!(history["changes"][0]["can_revert"], true);
    let (status, undo) = operation(&h, "plan_revert_change", change.clone()).await;
    assert_eq!(status, 200, "{undo}");
    assert_eq!(undo["before_override"]["min_brightness"], 39);
    assert!(undo["after_override"].is_null());
    let (_, newer) = operation(
        &h,
        "plan_room_tuning",
        json!({"room_id":kitchen,"setting":"minimum_brightness","value":42}),
    )
    .await;
    assert_eq!(
        operation(&h, "apply_room_tuning", apply(&newer)).await.0,
        200
    );
    assert_eq!(
        operation(&h, "apply_room_profile_override", apply(&undo))
            .await
            .0,
        409
    );
    assert_eq!(operation(&h, "plan_revert_change", change).await.0, 409);
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn undo_schedule_assignment_restores_global_authority() {
    let (h, room, _) = installation();
    let confirm = |p: &Value| json!({"plan_id":p["plan_id"],"confirmed":true});
    let (status, plan) = operation(
        &h,
        "plan_schedule_assignment_edit",
        json!({"node_id":room,"authority":"unscheduled"}),
    )
    .await;
    assert_eq!(status, 200, "{plan}");
    let (status, receipt) = operation(&h, "apply_schedule_assignment_edit", confirm(&plan)).await;
    assert_eq!(status, 200, "{receipt}");
    assert_eq!(
        receipt["after"]["local_profile_settings"]["light_schedule"]["kind"],
        "unscheduled"
    );
    let (status, undo) = operation(
        &h,
        "plan_revert_change",
        json!({"change_id":receipt["change_id"]}),
    )
    .await;
    assert_eq!(status, 200, "{undo}");
    let (status, restored) = operation(&h, "apply_schedule_assignment_edit", confirm(&undo)).await;
    assert_eq!(status, 200, "{restored}");
    assert!(restored["after"]["local_profile_settings"]["light_schedule"].is_null());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn undo_after_history_reload_restores_the_previous_scene_definition() {
    let (h, _, _) = installation();
    let directory = std::env::temp_dir().join(format!("rhythm-history-{}", uuid::Uuid::new_v4()));
    let storage = rhythm_os::storage::FileStorage::new(directory.to_str().unwrap()).unwrap();
    h.state.lock().unwrap().storage = Some(std::sync::Arc::new(storage));
    let id = "reading-light";
    let scene = json!({"id":id,"name":"Reading","light":{"default_output":{"brightness":55,"color":{"kind":"kelvin","kelvin":3000}}}});
    let (_, created) = operation(
        &h,
        "plan_scene_edit",
        json!({"scene_id":id,"definition":scene}),
    )
    .await;
    let apply = |p: &Value| json!({"plan_id":p["plan_id"],"confirmed":true});
    let (status, receipt) = operation(&h, "apply_scene_edit", apply(&created)).await;
    assert_eq!(status, 200, "{receipt}");
    h.state.lock().unwrap().assistant_change_history = None;
    let (status, undo) = operation(
        &h,
        "plan_revert_change",
        json!({"change_id":receipt["change_id"]}),
    )
    .await;
    assert_eq!(status, 200, "{undo}");
    assert!(h.state.lock().unwrap().scenes.contains_key(id));
    assert_eq!(operation(&h, "apply_scene_edit", apply(&undo)).await.0, 200);
    assert!(!h.state.lock().unwrap().scenes.contains_key(id));
    std::fs::remove_dir_all(directory).unwrap();
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn approved_offset_and_room_override_move_the_lights_without_waiting_for_a_tick() {
    use rhythm_os::server_event::ServerEvent;
    use rhythm_os::state::{RoomModeTransition, WorkItem};
    use std::time::{Duration, Instant};
    let (h, kitchen, _) = installation();
    let apply = |p: &Value| json!({"plan_id":p["plan_id"],"confirmed":true});
    for (plan_id, apply_id, args) in [
        (
            "plan_room_offset",
            "apply_room_offset",
            json!({"room_id":kitchen,"offset_minutes":-45}),
        ),
        (
            "plan_room_tuning",
            "apply_room_tuning",
            json!({"room_id":kitchen,"setting":"minimum_brightness","value":39}),
        ),
    ] {
        let (status, plan) = operation(&h, plan_id, args).await;
        assert_eq!(status, 200, "{plan}");
        let (tx, rx) = std::sync::mpsc::sync_channel(8);
        let (event_tx, mut events) = tokio::sync::broadcast::channel(32);
        {
            let mut s = h.state.lock().unwrap();
            s.work_tx = Some(tx);
            s.event_tx = Some(event_tx);
            s.room_mode_transitions.insert(
                kitchen.clone(),
                RoomModeTransition {
                    ends_at: Instant::now() + Duration::from_secs(30),
                    periodic_resume_at: Instant::now() + Duration::from_secs(60),
                },
            );
        }
        let (status, receipt) = operation(&h, apply_id, apply(&plan)).await;
        assert_eq!(status, 200, "{apply_id}: {receipt}");
        match rx.try_recv() {
            Ok(WorkItem::PeriodicNodeTick { node_id, .. }) => assert_eq!(node_id, kitchen),
            _ => panic!("{apply_id} must queue an immediate tick for the room"),
        }
        assert!(
            !h.state
                .lock()
                .unwrap()
                .room_mode_transitions
                .contains_key(&kitchen),
            "{apply_id} must end the room's running mode transition"
        );
        let mut published = false;
        while let Ok(event) = events.try_recv() {
            if let ServerEvent::NodeState { nodes } = event {
                published |= nodes.iter().any(|n| n.id == kitchen);
            }
        }
        assert!(published, "{apply_id} must publish the room's node state");
        h.state.lock().unwrap().work_tx = None;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn an_unreadable_change_history_is_set_aside_without_blocking_changes() {
    use rhythm_os::storage::{FileStorage, Storage};
    let (h, kitchen, _) = installation();
    let data = tempfile::tempdir().unwrap();
    let journal = data.path().join("assistant-changes.json");
    let corrupt = data.path().join("assistant-changes.json.corrupt");
    std::fs::write(&journal, b"[{\"change_id\":").unwrap();
    let storage = std::sync::Arc::new(FileStorage::new(data.path().to_str().unwrap()).unwrap());
    h.state.lock().unwrap().storage = Some(storage.clone());
    let (status, history) = operation(&h, "read_change_history", json!({})).await;
    assert_eq!(status, 200, "{history}");
    assert_eq!(history["changes"], json!([]));
    assert_eq!(std::fs::read(&corrupt).unwrap(), b"[{\"change_id\":");
    let (_, plan) = operation(
        &h,
        "plan_room_tuning",
        json!({"room_id":kitchen,"setting":"minimum_brightness","value":39}),
    )
    .await;
    let (status, saved) = operation(
        &h,
        "apply_room_tuning",
        json!({"plan_id":plan["plan_id"],"confirmed":true}),
    )
    .await;
    assert_eq!(status, 200, "{saved}");
    h.state.lock().unwrap().assistant_change_history = None;
    let (_, history) = operation(&h, "read_change_history", json!({})).await;
    assert_eq!(history["changes"][0]["change_id"], saved["change_id"]);
    assert!(journal.exists() && corrupt.exists());
    storage.clear_factory_reset_state().unwrap();
    assert!(!journal.exists() && !corrupt.exists());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn voice_preview_survives_queued_ticks_until_replaced_or_ended() {
    use rhythm_os::{commands, event_loop, state::WorkItem};
    use std::time::Duration;
    let (h, spy) = TestHarness::with_spy_controller();
    let (rooms, devices) = rooms_with_lights(&[("den", "Den"), ("hall", "Hall")]);
    let h = h.with_discovery(rooms, devices);
    h.sync();
    let den = h.resolve("den");
    let hall = h.resolve("hall");
    let generation = h.state.lock().unwrap().light_dispatch_generation;
    let tick = |room: &str| WorkItem::PeriodicNodeTick {
        command_id: "planned-before-preview".into(),
        node_id: room.to_owned(),
        settings_node_id: room.to_owned(),
        current_hour: 14.0,
        emit_parent_node_id: None,
        dispatch_spacing: Duration::ZERO,
        dispatch_generation: generation,
    };
    let queued = tick(&den);
    let (status, trial) = operation(&h, "preview_room_scene_draft", json!({
        "room_id":den, "scene":{"id":"dinner","name":"Dinner",
            "light":{"default_output":{"brightness":43,"color":{"kind":"kelvin","kelvin":2700}}}}
    })).await;
    assert_eq!(status, 200, "{trial}");
    assert_eq!(trial["server_acknowledged"], true);
    spy.reset();
    event_loop::process_work_item(&h.state, queued);
    assert!(
        spy.turn_on_calls().is_empty(),
        "queued tick overwrote a live trial"
    );
    assert!(spy.turn_off_calls().is_empty());
    event_loop::process_work_item(&h.state, tick(&hall));
    assert!(
        !spy.turn_on_calls().is_empty(),
        "unrelated room lost its tick"
    );
    let (code, next) = operation(
        &h,
        "set_room_color",
        json!({
            "room_id":den,"red":230,"green":0,"blue":120,"duration_seconds":120
        }),
    )
    .await;
    assert_eq!(code, 200, "{next}");
    assert!(!h
        .state
        .lock()
        .unwrap()
        .light_scene_previews
        .contains_key(trial["trial_id"].as_str().unwrap()));
    spy.reset();
    event_loop::process_work_item(&h.state, tick(&den));
    assert!(spy.turn_on_calls().is_empty());
    commands::do_scene_preview_cancel(&h.state, next["trial_id"].as_str().unwrap()).unwrap();
    assert!(!spy.turn_on_calls().is_empty());
    assert!(!spy.turn_on_calls().last().unwrap().1.is_direct_color);
    assert!(h.state.lock().unwrap().light_scene_previews.is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn voice_preview_duration_is_bounded_optional_and_owned_by_the_hub() {
    let (h, spy) = TestHarness::with_spy_controller();
    let (rooms, devices) = rooms_with_lights(&[("den", "Den")]);
    let h = h.with_discovery(rooms, devices);
    h.sync();
    let den = h.resolve("den");
    let draft = json!({"room_id":den,"scene":{"id":"cook","name":"Cook",
        "light":{"default_output":{"brightness":84,"color":{"kind":"kelvin","kelvin":3700}}}}});
    spy.reset();
    for value in [
        json!(0),
        json!(-1),
        json!(2.5),
        json!("60"),
        json!(86401),
        json!(null),
    ] {
        let mut invalid = draft.clone();
        invalid["duration_seconds"] = value;
        assert_eq!(
            operation(&h, "preview_room_scene_draft", invalid).await.0,
            400
        );
    }
    assert!(spy.turn_on_calls().is_empty());
    for (op, mut args, seconds) in [
        ("preview_room_scene_draft", draft.clone(), None),
        ("preview_room_scene_draft", draft, Some(3600)),
        (
            "set_room_color",
            json!({"room_id":den,"red":10,"green":20,"blue":180}),
            Some(45),
        ),
        (
            "try_room_offset",
            json!({"room_id":den,"offset_minutes":-60}),
            Some(1800),
        ),
    ] {
        if let Some(seconds) = seconds {
            args["duration_seconds"] = json!(seconds);
        }
        let (status, receipt) = operation(&h, op, args).await;
        assert_eq!(status, 200, "{receipt}");
        let app = h.state.lock().unwrap();
        let preview = &app.light_scene_previews[receipt["trial_id"].as_str().unwrap()];
        assert_eq!(
            preview.expires_at_epoch_ms - preview.started_at_epoch_ms,
            seconds.unwrap_or(60) * 1000
        );
        assert_eq!(receipt["expires_at_epoch_ms"], preview.expires_at_epoch_ms);
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn voice_preview_reads_timed_cloud_scene_ids_from_older_phones() {
    let (h, _) = TestHarness::with_spy_controller();
    let (rooms, devices) = rooms_with_lights(&[("den", "Den")]);
    let h = h.with_discovery(rooms, devices);
    h.sync();
    let den = h.resolve("den");
    for (scene, explicit, expected) in [
        ("chat-d00e10ab-1234-8abc-9012-123456789abc", None, 3600),
        ("chat-d00001ab-1234-8abc-9012-123456789abc", None, 1),
        ("chat-d15180ab-1234-8abc-9012-123456789abc", None, 86400),
        ("chat-d00e10ab-1234-8abc-9012-123456789abc", Some(17), 17),
        // Random v4 plan IDs, unrelated v8 IDs and invalid markers retain the default.
        ("chat-d00e10ab-1234-4abc-9012-123456789abc", None, 60),
        ("chat-c00e10ab-1234-8abc-9012-123456789abc", None, 60),
        ("chat-d00000ab-1234-8abc-9012-123456789abc", None, 60),
        ("chat-d15181ab-1234-8abc-9012-123456789abc", None, 60),
        ("chat-d00e10ab-1234-8abc-0012-123456789abc", None, 60),
        ("d00e10ab-1234-8abc-9012-123456789abc", None, 60),
    ] {
        let mut args = json!({"room_id":den, "scene":{"id":scene, "name":"Scene",
            "light":{"default_output":{"brightness":55,"color":{"kind":"kelvin","kelvin":3000}}}}});
        if let Some(seconds) = explicit {
            args["duration_seconds"] = json!(seconds);
        }
        let (code, receipt) = operation(&h, "preview_room_scene_draft", args).await;
        assert_eq!(code, 200, "{receipt}");
        let app = h.state.lock().unwrap();
        let preview = &app.light_scene_previews[receipt["trial_id"].as_str().unwrap()];
        assert_eq!(
            preview.expires_at_epoch_ms - preview.started_at_epoch_ms,
            expected * 1000,
            "{scene}"
        );
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn voice_preview_resume_preserves_recovery_for_a_hard_off_room() {
    use rhythm_os::storage::{FileStorage, Storage};
    let (h, spy) = TestHarness::with_spy_controller();
    let (rooms, devices) = rooms_with_lights(&[("den", "Den")]);
    let h = h.with_discovery(rooms, devices);
    h.sync();
    let den = h.resolve("den");
    let data = tempfile::tempdir().unwrap();
    let storage = std::sync::Arc::new(FileStorage::new(data.path().to_str().unwrap()).unwrap());
    h.state.lock().unwrap().storage = Some(storage.clone());
    let (status, off) = operation(
        &h,
        "control_room_power",
        json!({"room_id":den,"power":"hard_off"}),
    )
    .await;
    assert_eq!(status, 200, "{off}");
    spy.reset();
    let (status, trial) = operation(
        &h,
        "set_room_color",
        json!({"room_id":den,"red":255,"green":0,"blue":0}),
    )
    .await;
    assert_eq!(status, 200, "{trial}");
    assert_eq!(spy.turn_on_count(), 1);
    spy.reset();
    let (status, resumed) = operation(
        &h,
        "return_room_to_schedule",
        json!({"room_id":den,"behavior":"resume"}),
    )
    .await;
    assert_eq!(status, 200, "{resumed}");
    assert!(h.snapshot(&den).unwrap().hard_off);
    assert!(spy.turn_on_calls().is_empty() && spy.turn_off_calls().is_empty());
    let recovery = storage.load_trial_recovery().unwrap();
    assert_eq!(recovery.len(), 1);
    assert_eq!(json!(recovery[0].id), trial["trial_id"]);
    let (status, undo) = operation(
        &h,
        "undo_room_trial",
        json!({"room_id":den,"trial_id":trial["trial_id"]}),
    )
    .await;
    assert_eq!(status, 200, "{undo}");
    assert_eq!(spy.turn_off_calls(), [den]);
    assert!(storage.load_trial_recovery().unwrap().is_empty());
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn voice_preview_deadline_restores_only_the_due_room_between_ticks() {
    use rhythm_os::server_event::ServerEvent;
    use std::time::Duration;
    let (h, spy) = TestHarness::with_spy_controller();
    let (rooms, devices) = rooms_with_lights(&[("den", "Den"), ("hall", "Hall")]);
    let h = h.with_discovery(rooms, devices);
    h.sync();
    let (tx, mut events) = tokio::sync::broadcast::channel(64);
    h.state.lock().unwrap().event_tx = Some(tx);
    let den = h.resolve("den");
    let hall = h.resolve("hall");
    let color = |id: &str, seconds: u64| json!({"room_id":id,"red":255,"green":15,"blue":30,"duration_seconds":seconds});
    let (code, long) = operation(&h, "set_room_color", color(&hall, 3600)).await;
    assert_eq!(code, 200, "{long}");
    let (code, short) = operation(&h, "set_room_color", color(&den, 1)).await;
    assert_eq!(code, 200, "{short}");
    spy.reset();
    // The harness runs no periodic thread. The hub timer must restore the
    // output itself, and the later trial must remain intact.
    tokio::time::timeout(Duration::from_secs(5), async {
        loop {
            if let ServerEvent::ScenePreviewExpired {
                trial_id, restored, ..
            } = events.recv().await.unwrap()
            {
                assert_eq!(trial_id, short["trial_id"]);
                assert!(restored);
                break;
            }
        }
    })
    .await
    .unwrap();
    assert_eq!(spy.turn_on_calls().len(), 1);
    assert!(!spy.turn_on_calls()[0].1.is_direct_color);
    assert!(h
        .state
        .lock()
        .unwrap()
        .light_scene_previews
        .contains_key(long["trial_id"].as_str().unwrap()));
    let (code, off) = operation(
        &h,
        "control_room_power",
        json!({"room_id":hall,"power":"off"}),
    )
    .await;
    assert_eq!(code, 200, "{off}");
    assert!(h.state.lock().unwrap().light_scene_previews.is_empty());
    assert!(rhythm_os::commands::do_scene_preview_cancel(
        &h.state,
        long["trial_id"].as_str().unwrap()
    )
    .is_err());
}
