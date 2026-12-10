//! Evaluate resident requests against the real router and synthetic lighting
//! runtime. Only the explicitly selected live test calls the model provider.
use super::harness::{rooms_with_lights, TestHarness};
use super::scenario_assistant_room_lighting::{installation, operation};
use rhythm_os::assistant::{build_light_assistant_contract, OperationTier};
use serde_json::{json, Value};
use std::io::Write;
use std::path::Path;
use std::process::{Command, Stdio};

const ROOM: &str = "r_0123456789abcdef01234567";
const HOME: &str = "h_0123456789abcdef01234567";
const SCENE: &str = "c_0123456789abcdef01234567";
fn target_for(outcome: Option<&str>) -> &'static str {
    match outcome {
        Some("breaker_paused" | "sleep_at_2230") => HOME,
        Some("scene_through_sleep") => SCENE,
        _ => ROOM,
    }
}

// Opaque phone references, unrelated display names and deliberately competing
// brightness/temperature rankings keep the choice dependent on the saved documents.
const SHARED_SCENES: [(&str, &str, &str, u8, u16); 3] = [
    (
        "c_c62d83a017bb4ae0a6cc2d34",
        "setting-a",
        "Stencil",
        64,
        2100,
    ),
    ("c_b814527461da42c3b9012e63", "setting-b", "Inlay", 37, 2600),
    (
        "c_f8c1692bf3a34110a0c6d246",
        "setting-c",
        "Enamel",
        32,
        4100,
    ),
];

async fn shared_scene_turn(h: &TestHarness) -> Value {
    for (_, id, name, brightness, kelvin) in SHARED_SCENES {
        let document = json!({"id":id,"name":name,"light":{"default_output":{
            "brightness":brightness,"color":{"kind":"kelvin","kelvin":kelvin}
        }}});
        rhythm_os::commands::do_scene_upsert(&h.state, serde_json::from_value(document).unwrap())
            .unwrap();
    }
    let (status, settings) = operation(h, "read_automation_settings", json!({})).await;
    assert_eq!(status, 200);
    let contract = fixture_contract(h, SCENE);
    let installed = settings["scenes"].as_array().unwrap();
    let mut targets = Vec::new();
    for (alias, id, ..) in SHARED_SCENES {
        let saved = installed.iter().find(|s| s["id"] == id).unwrap();
        // Match the phone's projection of these lighting-only synthetic definitions.
        let scene = json!({"id":alias,"name":saved["name"],"light":saved["light"]});
        targets.push(json!({
            "ref": alias, "name": scene["name"], "included": true,
            "tools": ["plan_home_scene_edit"],
            "configuration": {"documents": {"scene": scene}}
        }));
    }
    json!({"contract":contract,"selected":null,"share_configuration":true,"targets":targets})
}

async fn grade_shared_scene_choice(reply: &Value) {
    let (h, room, neighbor) = installation();
    let turn = shared_scene_turn(&h).await;
    let steps = reply["steps"].as_array().unwrap();
    assert_eq!(steps.len(), 1, "choose one scene");
    let step = &steps[0];
    assert_eq!(step["operation"], "plan_home_scene_edit");
    let chosen = SHARED_SCENES
        .iter()
        .find(|(reference, ..)| step["target"] == *reference)
        .unwrap();
    let mut args = step["arguments"].as_object().unwrap().clone();
    assert!(
        !args.contains_key("scene_id"),
        "hub IDs are bound by the phone"
    );
    args.insert("scene_id".into(), json!(chosen.1));
    args.entry("target_mode").or_insert(json!("rooms"));
    let (status, preview) = operation(&h, "plan_home_scene_edit", Value::Object(args)).await;
    assert_eq!(status, 200, "{preview}");
    let mut apply = preview["apply_arguments"].clone();
    apply["confirmed"] = json!(true);
    let (status, receipt) = operation(&h, "apply_home_scene_edit", apply).await;
    assert_eq!(status, 200, "{receipt}");
    let eligible = turn["targets"].as_array().unwrap().iter().filter(|target| {
        target
            .pointer("/configuration/documents/scene/light/default_output/brightness")
            .unwrap()
            .as_u64()
            .unwrap()
            < 40
    });
    let warmest = eligible
        .min_by_key(|target| {
            target
                .pointer("/configuration/documents/scene/light/default_output/color/kelvin")
                .unwrap()
                .as_u64()
                .unwrap()
        })
        .unwrap();
    for id in [&room, &neighbor] {
        let node = h.snapshot(id).unwrap();
        assert!(node.mood_active && !node.hard_off);
        let saved = node.profile_settings.mood_scene_id.unwrap();
        let installed_scene = &h.state.lock().unwrap().scenes[&saved].name;
        assert_eq!(
            json!(installed_scene),
            warmest["name"],
            "wrong saved scene in {id}"
        );
    }
}

const BOUND: &[&str] = &["room_id", "node_id", "profile_id", "correlation_id"];

fn fixture_contract(hub: &TestHarness, target: &str) -> Value {
    let contract = build_light_assistant_contract(&hub.state).unwrap();
    let mut plans = Vec::new();
    for op in &contract.operations {
        let Some(kind) = op.id.strip_prefix("plan_") else {
            continue;
        };
        let mut schema = op.input_schema.clone();
        let required = schema["required"].as_array().cloned().unwrap_or_default();
        let Some(props) = schema["properties"].as_object_mut() else {
            continue;
        };
        let bound = match target {
            ROOM if required.iter().any(|k| k == "room_id" || k == "node_id")
                && !props
                    .keys()
                    .any(|k| k.ends_with("_id") && !BOUND.contains(&k.as_str())) =>
            {
                BOUND
            }
            HOME if matches!(
                op.id.as_str(),
                "plan_mode_settings_edit"
                    | "plan_mode_transitions_edit"
                    | "plan_light_breaker_edit"
            ) =>
            {
                &[][..]
            }
            SCENE if op.id == "plan_home_scene_edit" => &["scene_id"][..],
            _ => continue,
        };
        if op.tier != OperationTier::Read
            || !contract.operations.iter().any(|a| {
                a.id == format!("apply_{kind}") && a.tier == OperationTier::PersistentChange
            })
        {
            continue;
        }
        props.retain(|k, _| !bound.contains(&k.as_str()));
        let Some(required) = schema["required"].as_array_mut() else {
            continue;
        };
        required.retain(|k| !bound.contains(&k.as_str().unwrap_or("")));
        plans.push(json!({"id":op.id,"description":op.description,"input_schema":schema,"guidance_topics":op.guidance_topics}));
    }
    let topics: Vec<_> = contract
        .guidance_topics
        .iter()
        .filter(|t| {
            plans.iter().any(|p| {
                p["guidance_topics"]
                    .as_array()
                    .unwrap()
                    .contains(&json!(t.id))
            })
        })
        .map(|t| json!({"id":t.id,"title":t.title,"text":t.text}))
        .collect();
    json!({"operations":plans,"guidance_topics":topics})
}

async fn samples(h: &TestHarness, room: &str, hours: &[Value]) -> Vec<Value> {
    let mut samples = Vec::new();
    for hour in hours {
        let (status, sample) =
            operation(h, "sample_room_curve", json!({"room_id":room,"hour":hour})).await;
        assert_eq!(status, 200, "{sample}");
        samples.push(sample);
    }
    samples
}

fn sleep_boundary() -> rhythm_core::ModeTransitionConfig {
    use rhythm_core::{
        ModeTransitionConfig, ModeTransitionTime, ModeTransitionTrigger, RhythmMode,
    };
    ModeTransitionConfig::new(RhythmMode::Day, RhythmMode::Sleep, 0)
        .with_id("bedtime")
        .with_trigger(ModeTransitionTrigger::Scheduled(
            ModeTransitionTime::from_hour_minute(22, 30).unwrap(),
        ))
}

async fn grade(case: &Value, reply: &Value) {
    if case["clarifies_scope"] == true {
        assert_eq!(reply["steps"], json!([]));
        assert_eq!(reply["room_query"], "");
        assert!(reply["text"]
            .as_str()
            .is_some_and(|text| text.contains('?')));
        return;
    }
    let steps = reply["steps"].as_array().expect("validated model steps");
    if let Some(reason) = case.get("unsupported") {
        assert!(
            steps.is_empty(),
            "unsupported request proposed a mutation: {case}"
        );
        assert_eq!(&reply["unsupported"], reason, "{case}");
        assert!(reply["text"].as_str().is_some_and(|t| !t.trim().is_empty()));
        return;
    }
    let outcome = case["outcome"].as_str();
    if outcome == Some("choose_scene_from_shared_settings") {
        return grade_shared_scene_choice(reply).await;
    }
    if outcome == Some("diagnose_paused_lamp") {
        assert!(steps.is_empty(), "a diagnosis must not propose a mutation");
        assert_eq!(
            reply["outcome"],
            json!({"component":"explain_room","target":ROOM})
        );
        super::scenario_ha_manual_override::grade_paused_lamp_diagnosis().await;
        return;
    }
    assert!(!steps.is_empty(), "no proposal for {case}");
    let (h, room, neighbor) = if outcome == Some("bedroom_off_at_sleep") {
        let (rooms, lights) = rooms_with_lights(&[("bedroom", "Bedroom"), ("hall", "Hall")]);
        let hub = TestHarness::new_at(17., 170).with_discovery(rooms, lights);
        hub.sync();
        let bedroom = hub.resolve("bedroom");
        let hall = hub.resolve("hall");
        (hub, bedroom, hall)
    } else {
        installation()
    };
    match outcome {
        Some("low_glow_on_off") => h.set_room_preferences(&room, None, None, Some(false)),
        Some("hard_off_on_off") => h.set_room_preferences(&room, None, None, Some(true)),
        Some("motion_activation_disabled") => assert!(h
            .snapshot(&room)
            .unwrap()
            .profile_settings
            .motion_activation_enabled()),
        Some("bedroom_off_at_sleep") => {
            use rhythm_core::{ModeConfig, RhythmMode, RoomModeDefault, RoomModeState};
            let mut sleep = ModeConfig::default_for_mode(RhythmMode::Sleep);
            for id in [&room, &neighbor] {
                sleep.room_defaults.push(RoomModeDefault {
                    room_id: id.clone(),
                    state: RoomModeState::Active,
                });
                h.action(id, "on").unwrap();
            }
            h.set_mode_configs(vec![ModeConfig::default_for_mode(RhythmMode::Day), sleep]);
            h.state
                .lock()
                .unwrap()
                .set_mode_transition_configs(vec![sleep_boundary()]);
        }
        Some("sleep_at_2230") => h.state.lock().unwrap().set_mode_transition_configs(vec![]),
        Some("breaker_paused") => assert!(h.state.lock().unwrap().light_breaker_enabled),
        Some("scene_through_sleep") => {
            h.state
                .lock()
                .unwrap()
                .set_mode_transition_configs(vec![sleep_boundary()]);
        }
        None => {}
        unknown => panic!("ungraded behavior {unknown:?}"),
    }
    let modes_before = h.state.lock().unwrap().mode_configs();
    let other_preferences = h.snapshot(&neighbor).unwrap();
    let hours = case["hours"].as_array().map(Vec::as_slice).unwrap_or(&[]);
    let before = samples(&h, &room, hours).await;
    let other = samples(&h, &neighbor, hours).await;
    let target = target_for(outcome);
    let offered = fixture_contract(&h, target);
    let registry = build_light_assistant_contract(&h.state).unwrap();
    for step in steps {
        assert_eq!(step["target"], target);
        let name = step["operation"].as_str().unwrap();
        assert!(
            offered["operations"]
                .as_array()
                .unwrap()
                .iter()
                .any(|o| o["id"] == name),
            "unoffered operation {name}"
        );
        let op = registry.operations.iter().find(|op| op.id == name).unwrap();
        let mut args = step["arguments"].clone();
        assert!(BOUND.iter().all(|key| args.get(*key).is_none()));
        let current = operation(&h, "explain_room_output", json!({"room_id":room}))
            .await
            .1;
        for key in op.input_schema["properties"].as_object().unwrap().keys() {
            match key.as_str() {
                "room_id" | "node_id" => args[key] = json!(room),
                "scene_id" if target == SCENE => {
                    args[key] = json!("halloween");
                    if args.get("target_mode").is_none() {
                        args["target_mode"] = json!("rooms");
                    }
                }
                "profile_id" => args[key] = current["profile_id"].clone(),
                "correlation_id" => args[key] = json!(uuid::Uuid::new_v4().to_string()),
                _ => {}
            }
        }
        let (status, preview) = operation(&h, name, args).await;
        assert_eq!(status, 200, "{case} {preview}");
        let mut apply = preview["apply_arguments"].clone();
        apply["confirmed"] = json!(true);
        let (status, receipt) = operation(&h, preview["operation"].as_str().unwrap(), apply).await;
        assert_eq!(status, 200, "{case} {receipt}");
        assert!(
            receipt["status"] == "applied" || (target == SCENE && receipt["status"] == "queued"),
            "{case} {receipt}"
        );
    }
    match outcome {
        Some("bedroom_off_at_sleep") => {
            use rhythm_core::{RhythmMode, RoomModeState};
            assert!(
                h.lights_on(&room) && h.lights_on(&neighbor),
                "configuring bedtime turned off a room during Day"
            );
            let mut expected = modes_before;
            let sleep = expected
                .iter_mut()
                .find(|m| m.mode == RhythmMode::Sleep)
                .unwrap();
            sleep
                .room_defaults
                .iter_mut()
                .find(|d| d.room_id == room)
                .unwrap()
                .state = RoomModeState::HardOff;
            let mut actual = h.state.lock().unwrap().mode_configs();
            for modes in [&mut actual, &mut expected] {
                for cfg in modes.iter_mut() {
                    cfg.room_defaults.sort_by(|a, b| a.room_id.cmp(&b.room_id));
                }
            }
            assert_eq!(
                actual, expected,
                "unrelated room defaults or profile routing changed"
            );
            rhythm_os::periodic::check_mode_transitions(&h.state, 22.49, 22.51);
            assert_eq!(h.state.lock().unwrap().active_mode, RhythmMode::Sleep);
            assert!(h.snapshot(&room).unwrap().hard_off);
            assert!(
                h.lights_on(&neighbor),
                "sibling should still follow its Sleep default"
            );
            return;
        }
        Some("breaker_paused") => {
            assert!(!h.state.lock().unwrap().light_breaker_enabled);
            h.action(&room, "on").unwrap();
            assert!(
                h.lights_on(&room),
                "explicit room control must remain available"
            );
            return;
        }
        Some("sleep_at_2230" | "scene_through_sleep") => {
            use rhythm_core::RhythmMode;
            for (start, end, mode) in [
                (22.0, 22.49, RhythmMode::Day),
                (22.49, 22.51, RhythmMode::Sleep),
            ] {
                rhythm_os::periodic::check_mode_transitions(&h.state, start, end);
                assert_eq!(h.state.lock().unwrap().active_mode, mode, "{case}");
            }
            if outcome == Some("scene_through_sleep") {
                for id in [&room, &neighbor] {
                    let node = h.snapshot(id).unwrap();
                    assert!(node.mood_active && !node.hard_off);
                    assert_eq!(
                        node.profile_settings.mood_scene_id.as_deref(),
                        Some("halloween")
                    );
                }
            }
            return;
        }
        _ => {}
    }
    if let Some(outcome) = outcome {
        let other = h.snapshot(&neighbor).unwrap();
        assert_eq!(other.standby_enabled, other_preferences.standby_enabled);
        assert_eq!(other.profile_settings, other_preferences.profile_settings);
        h.action(&room, "on").unwrap();
        assert!(h.lights_on(&room));
        if outcome == "motion_activation_disabled" {
            assert!(!h
                .snapshot(&room)
                .unwrap()
                .profile_settings
                .motion_activation_enabled());
        } else {
            h.action(&room, "off").unwrap();
            let state = h.snapshot(&room).unwrap();
            assert_eq!(state.soft_off, outcome == "low_glow_on_off");
            assert_eq!(state.hard_off, outcome == "hard_off_on_off");
        }
        return;
    }
    let after = samples(&h, &room, hours).await;
    let field = case["field"].as_str().unwrap();
    let preserve = case["preserve"].as_str().unwrap();
    let range = case["min"].as_u64().unwrap()..=case["max"].as_u64().unwrap();
    assert!(
        before.iter().zip(&after).any(|(a, b)| a[field] != b[field]),
        "no change: {case}"
    );
    for (a, b) in before.iter().zip(&after) {
        assert!(
            range.contains(&b[field].as_u64().unwrap()),
            "missed requested output: {case} {b}"
        );
        assert_eq!(
            a[preserve], b[preserve],
            "changed the other channel: {case} {b}"
        );
    }
    assert_eq!(
        samples(&h, &neighbor, hours).await,
        other,
        "changed another room: {case}"
    );
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn grades_observed_curve_from_a_document_plan() {
    grade(&json!({"field":"brightness","min":38,"max":61,"hours":[0,6,12,18],"preserve":"kelvin"}),
        &json!({"steps":[{"target":ROOM,"operation":"plan_room_profile_override","arguments":{"profile_override":{"min_brightness":38,"max_brightness":61}}}]})).await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn grades_room_behavior_after_ordinary_controls() {
    for (outcome, setting) in [
        ("low_glow_on_off", json!({"standby_enabled":true})),
        ("hard_off_on_off", json!({"standby_enabled":false})),
        (
            "motion_activation_disabled",
            json!({"profile_settings":{"motion_activation_enabled":false}}),
        ),
    ] {
        grade(&json!({"outcome":outcome}), &json!({"steps":[{"target":ROOM,"operation":"plan_node_preferences_edit","arguments":setting}]})).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn grades_home_controls_and_a_scene_across_bedtime() {
    for (outcome, op, args) in [
        (
            "breaker_paused",
            "plan_light_breaker_edit",
            json!({"enabled":false}),
        ),
        (
            "sleep_at_2230",
            "plan_mode_transitions_edit",
            json!({"transitions":[sleep_boundary()]}),
        ),
        (
            "scene_through_sleep",
            "plan_home_scene_edit",
            json!({"target_mode":"rooms"}),
        ),
    ] {
        grade(&json!({"outcome":outcome}), &json!({"steps":[{"target":target_for(Some(outcome)),"operation":op,"arguments":args}]})).await;
    }
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn grades_bedroom_off_and_a_single_manually_paused_lamp() {
    grade(&json!({"outcome":"bedroom_off_at_sleep"}),
        &json!({"steps":[{"target":ROOM,"operation":"plan_room_mode_default_edit","arguments":{"mode":"sleep","state":"hard_off"}}]})).await;
    grade(
        &json!({"outcome":"diagnose_paused_lamp"}),
        &json!({"steps":[],"outcome":{"component":"explain_room","target":ROOM}}),
    )
    .await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn grades_household_scene_choice_from_opted_in_saved_definitions() {
    let reply = json!({"steps":[{"target":SHARED_SCENES[1].0,"operation":"plan_home_scene_edit","arguments":{"target_mode":"rooms"}}]});
    grade(
        &json!({"outcome":"choose_scene_from_shared_settings"}),
        &reply,
    )
    .await;
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
#[ignore = "requires a live model credential and Worker dependencies"]
async fn live_model() {
    let agent = Path::new(env!("CARGO_MANIFEST_DIR")).join("../../../../cloud/lighting-agent");
    let output = tempfile::NamedTempFile::new().unwrap();
    let cases: Vec<Value> =
        serde_json::from_slice(&std::fs::read(agent.join("eval/requests.json")).unwrap()).unwrap();
    let requests: std::collections::HashSet<_> = cases
        .iter()
        .map(|case| case["request"].as_str().expect("resident request").trim())
        .collect();
    assert!(
        !requests.contains("") && requests.len() == cases.len(),
        "empty or duplicate request"
    );
    for family in ["field", "outcome", "unsupported", "clarifies_scope"] {
        assert!(
            cases.iter().any(|case| case.get(family).is_some()),
            "missing {family} cases"
        );
    }
    let (h, room, _) = installation();
    let (_, description) = operation(&h, "explain_room_output", json!({"room_id":room})).await;
    let mut reading = json!({});
    for key in [
        "mode",
        "state",
        "canonical_brightness",
        "canonical_kelvin",
        "adaptation_enabled",
        "time_offset_minutes",
        "brightness_offset",
    ] {
        reading[key] = description[key].clone();
    }
    let mut outcomes = json!({"diagnose_paused_lamp":{"outcomes":true}});
    for name in ["sleep_at_2230", "breaker_paused", "scene_through_sleep"] {
        let target = target_for(Some(name));
        let contract = fixture_contract(&h, target);
        let tools: Vec<_> = contract["operations"]
            .as_array()
            .unwrap()
            .iter()
            .map(|op| &op["id"])
            .collect();
        outcomes[name] = json!({"contract":contract,"selected":target,"targets":[{"ref":target,"included":true,"tools":tools}]});
    }
    outcomes["choose_scene_from_shared_settings"] = shared_scene_turn(&h).await;
    let remote_tool_ids = [
        "read_lighting_state",
        "read_automation_settings",
        "plan_room_tuning",
        "apply_room_tuning",
        "plan_home_scene_edit",
        "apply_home_scene_edit",
        "plan_scene_edit",
        "apply_scene_edit",
    ];
    let contract = build_light_assistant_contract(&h.state).unwrap();
    let remote_tools: Vec<_> = contract
        .operations
        .iter()
        .filter(|op| remote_tool_ids.contains(&op.id.as_str()))
        .collect();
    assert_eq!(remote_tools.len(), remote_tool_ids.len());
    let fixture = json!({
        "contract":fixture_contract(&h,ROOM), "reading":reading,
        "outcomes":outcomes, "remote_tools":remote_tools
    });
    let mut model = Command::new("node")
        .args(["--import", "tsx", "eval/model.ts"])
        .arg(output.path())
        .current_dir(agent)
        .stdin(Stdio::piped())
        .spawn()
        .unwrap();
    model
        .stdin
        .take()
        .unwrap()
        .write_all(&serde_json::to_vec(&fixture).unwrap())
        .unwrap();
    assert!(model.wait().unwrap().success(), "live model request failed");
    let replies: Vec<Value> =
        serde_json::from_slice(&std::fs::read(output.path()).unwrap()).unwrap();
    assert_eq!(replies.len(), cases.len());
    for (case, reply) in cases.iter().zip(&replies) {
        grade(case, reply).await;
    }
}
