//! Shared Axum router for rhythm-server and rhythm-addon.
//!
//! Provides `api_routes()` for standard REST endpoints.

use std::collections::{BTreeMap, HashMap};
use std::convert::Infallible;

use axum::body::Bytes;
use axum::extract::{DefaultBodyLimit, Extension, Path, Query, State};
use axum::http::header::CACHE_CONTROL;
use axum::http::{HeaderMap, HeaderValue, StatusCode};
use axum::response::sse::{Event, KeepAlive, Sse};
use axum::response::{IntoResponse, Response};
use axum::routing::{delete, get, post, put};
use axum::{Json, Router};
use futures::stream::Stream;
use serde_json::Value;

use crate::assistant::{
    LIGHT_ASSISTANT_CONTRACT_PATH, LIGHT_ASSISTANT_MOVE_APPLY_PATH, LIGHT_ASSISTANT_MOVE_PLAN_PATH,
    LIGHT_ASSISTANT_TOPOLOGY_PATH,
};
use crate::handlers::{self, ApiResponse};
use crate::server_event::ServerEvent;
use crate::state::SharedState;

// ---------------------------------------------------------------------------
// IntoResponse for ApiResponse
// ---------------------------------------------------------------------------

#[derive(Clone, Debug)]
pub struct ApiErrorContext(pub String);

impl IntoResponse for ApiResponse {
    fn into_response(self) -> Response {
        let status = StatusCode::from_u16(self.status).unwrap_or(StatusCode::INTERNAL_SERVER_ERROR);
        let error_context = status
            .is_server_error()
            .then(|| ApiErrorContext(self.body.clone()));
        let mut response =
            (status, [("content-type", self.content_type)], self.body).into_response();
        if let Some(error_context) = error_context {
            response.extensions_mut().insert(error_context);
        }
        response
    }
}

// ---------------------------------------------------------------------------
// Router constructors
// ---------------------------------------------------------------------------

/// Standard API routes (PUT-only for mutation endpoints).
pub fn api_routes() -> Router<SharedState> {
    shared_routes()
        .route("/api/nodes/action", put(node_action))
        .route("/api/nodes/brightness", put(set_node_brightness))
        .route("/api/nodes/curve", put(set_node_curve))
        .route("/api/nodes/color", put(set_node_color))
        .route("/api/nodes/offset", put(set_node_time_offset))
        .route("/api/sync", post(post_sync))
}

/// Routes common to all variants.
fn shared_routes() -> Router<SharedState> {
    Router::new()
        .route("/health", get(health))
        .route("/api/auth/status", get(get_auth_status))
        .route("/api/auth/claim", post(post_auth_claim))
        .route(
            "/.well-known/oauth-authorization-server/api/assistant/mcp",
            get(crate::auth::assistant_oauth::metadata),
        )
        .route(
            "/.well-known/oauth-authorization-server",
            get(crate::auth::assistant_oauth::metadata),
        )
        .route(
            "/api/assistant/oauth/authorize",
            get(crate::auth::assistant_oauth::consent).post(crate::auth::assistant_oauth::approve),
        )
        .route(
            "/api/assistant/oauth/authorize/wait",
            get(crate::auth::assistant_oauth::wait),
        )
        .route(
            "/api/assistant/oauth/register",
            post(crate::auth::assistant_oauth::dynamic_register),
        )
        .route(
            "/api/assistant/connections",
            get(crate::auth::assistant_oauth::list_connections),
        )
        .route(
            "/api/assistant/connections/:id",
            post(crate::auth::assistant_oauth::decide_connection),
        )
        .route(
            "/api/assistant/oauth/token",
            post(crate::auth::assistant_oauth::exchange),
        )
        .route(
            "/api/auth/assistant-clients",
            post(crate::auth::assistant_oauth::register),
        )
        .route(
            "/api/auth/agent-tokens",
            get(list_agent_tokens).post(issue_agent_token),
        )
        .route("/api/auth/agent-tokens/:id", delete(revoke_agent_token))
        .route(
            crate::auth::LIGHTING_CHAT_TOKEN_PATH,
            post(issue_lighting_chat_token).delete(revoke_lighting_chat_token),
        )
        .route(
            crate::assistant::MCP_PATH,
            post(crate::assistant::transport::mcp),
        )
        .route(
            crate::assistant::OPERATION_PATH,
            post(crate::assistant::transport::rest),
        )
        .route("/api/auth/support-token", post(post_auth_support_token))
        .route(
            "/api/auth/support-session-token",
            post(post_auth_support_session_token),
        )
        .route(
            "/api/auth/support-session-token/revoke",
            post(post_auth_support_session_token_revoke),
        )
        .route("/api/auth/settings", put(put_auth_settings))
        .route(
            "/api/assistant/approvals",
            get(crate::assistant::approvals::list),
        )
        .route(
            "/api/assistant/approvals/:plan_id",
            post(crate::assistant::approvals::decide),
        )
        .route(LIGHT_ASSISTANT_CONTRACT_PATH, get(get_assistant_contract))
        .route(LIGHT_ASSISTANT_TOPOLOGY_PATH, get(get_assistant_topology))
        .route(
            LIGHT_ASSISTANT_MOVE_PLAN_PATH,
            post(post_assistant_move_plan),
        )
        .route(
            LIGHT_ASSISTANT_MOVE_APPLY_PATH,
            post(post_assistant_move_apply),
        )
        .route(
            "/api/pro/settings",
            get(crate::pro_settings::get).put(crate::pro_settings::put),
        )
        .route(
            "/api/remote-access/status",
            get(crate::remote_access::get_status),
        )
        .route(
            "/api/remote-access/config",
            put(crate::remote_access::put_config).delete(crate::remote_access::delete_config),
        )
        .route(
            "/api/activity-cloud/config",
            get(crate::activity_cloud::get_config)
                .put(crate::activity_cloud::put_config)
                .delete(crate::activity_cloud::delete_config),
        )
        .route(
            "/api/cloud/join-proof",
            post(crate::activity_cloud::post_join_proof),
        )
        .route("/api/state", get(get_state))
        .route(
            "/api/lighting-settings",
            get(get_lighting_settings)
                .put(put_lighting_settings)
                .layer(DefaultBodyLimit::max(32 * 1024 * 1024)),
        )
        .route(
            "/api/lighting-settings/preview",
            post(preview_lighting_settings).layer(DefaultBodyLimit::max(32 * 1024 * 1024)),
        )
        .route(
            "/api/profile-bundle",
            get(get_profile_bundle).put(put_profile_bundle),
        )
        .route(
            "/api/profile-bundle/factory-default",
            get(get_factory_default_profile_bundle),
        )
        .route("/api/profile-bundle/reset", post(post_profile_bundle_reset))
        .route(
            "/api/share-bundle",
            get(get_profile_bundle).put(put_profile_bundle),
        )
        .route(
            "/api/share-bundle/factory-default",
            get(get_factory_default_profile_bundle),
        )
        .route("/api/share-bundle/reset", post(post_profile_bundle_reset))
        .route("/api/factory-reset", post(post_factory_reset))
        .route("/api/backup", get(get_backup).put(put_backup))
        .route("/api/nodes/state", get(get_nodes_state))
        .route("/api/history", get(get_history))
        .route("/api/events", get(sse_events))
        .route("/api/devices", delete(delete_device))
        .route("/api/config", get(get_config).put(put_config))
        .route("/api/config/absorb-offset", post(absorb_time_offset))
        .route("/api/config/reset", post(reset_config))
        .route("/api/location", put(put_location))
        .route("/api/settings", get(get_settings).put(put_settings))
        .route(
            "/api/light-runtime",
            get(get_light_runtime).put(put_light_runtime),
        )
        .route("/api/light-runtimes", get(get_light_runtime_manifests))
        .route(
            "/api/light-runtimes/:runtime_id/manifest",
            get(get_light_runtime_manifest),
        )
        .route(
            "/api/light-runtimes/:runtime_id/*path",
            get(light_runtime_extension_get)
                .post(light_runtime_extension_post)
                .put(light_runtime_extension_put)
                .patch(light_runtime_extension_patch)
                .delete(light_runtime_extension_delete),
        )
        .route(
            "/api/light-breaker",
            get(get_light_breaker).put(put_light_breaker),
        )
        .route("/api/mode", get(get_mode).put(put_mode))
        .route(
            "/api/transitions",
            get(get_transitions).put(put_transitions),
        )
        .route(
            "/api/transitions/:id/trigger",
            post(post_transition_trigger),
        )
        .route(
            "/api/light-schedules",
            get(get_light_schedules).put(put_light_schedules),
        )
        .route(
            "/api/light-schedules/assignment",
            put(put_light_schedule_assignment),
        )
        .route(
            "/api/light-schedules/override",
            put(put_light_schedule_override),
        )
        .route(
            "/api/light-schedules/:schedule_id/transitions/:transition_id/trigger",
            post(post_light_schedule_transition_trigger),
        )
        .route(
            "/api/input-bindings",
            get(get_input_bindings).post(post_input_binding),
        )
        .route(
            "/api/input-bindings/:id",
            put(put_input_binding).delete(delete_input_binding),
        )
        .route("/api/profiles", get(get_profiles))
        .route("/api/scenes", get(get_scenes).post(post_scene))
        .route("/api/scenes/preview", post(post_scene_draft_preview))
        .route("/api/scenes/:id", put(put_scene).delete(delete_scene))
        .route("/api/scenes/:id/apply", post(post_scene_apply))
        .route("/api/scenes/:id/apply-home", post(post_home_scene_apply))
        .route("/api/scenes/:id/preview", post(post_scene_preview))
        .route(
            "/api/scene-previews/:id/commit",
            post(post_scene_preview_commit),
        )
        .route(
            "/api/scene-previews/:id/cancel",
            post(post_scene_preview_cancel),
        )
        .route(
            "/api/hub/credentials",
            put(put_hub_credentials).delete(delete_hub),
        )
        .route(
            "/api/hue/authority",
            get(get_hue_authority).put(put_hue_authority),
        )
        .route("/api/hub/retry", post(post_hub_retry))
        .route("/api/nodes/preferences", put(put_node_preferences))
        .route(
            "/api/nodes/motion-activation",
            put(put_node_motion_activation),
        )
        .route(
            "/api/nodes/profile-overrides",
            put(put_node_profile_overrides),
        )
        // Canonical device management
        .route("/api/devices/removed", get(get_removed_devices))
        .route("/api/devices/canonical", get(get_canonical_devices))
        .route(
            "/api/devices/canonical/:id",
            get(get_canonical_device)
                .put(put_canonical_device)
                .delete(delete_removed_device),
        )
        .route("/api/devices/canonical/:id/room", put(put_device_room))
        .route("/api/devices/canonical/:id/parent", put(put_device_parent))
        .route(
            "/api/devices/canonical/:id/preferred",
            put(put_device_preferred),
        )
        .route("/api/devices/canonical/:id/flash", post(post_device_flash))
        // Triage queue (unified — devices + rooms)
        .route("/api/triage", get(get_triage))
        .route("/api/triage/count", get(get_triage_count))
        .route("/api/triage/:id/merge", put(put_triage_merge))
        .route("/api/triage/:id/new", put(put_triage_new))
        .route("/api/triage/:id/dismiss", put(put_triage_dismiss))
        .route("/api/triage/:id/room", put(put_triage_room))
        .route("/api/triage/:id/bind", put(put_triage_bind))
        .route("/api/device-attention", get(get_device_attention))
        .route(
            "/api/device-attention/:id/snooze",
            put(put_device_attention_snooze),
        )
        .route(
            "/api/device-attention/:id/still-installed",
            put(put_device_attention_still_installed),
        )
        .route(
            "/api/device-attention/:id/removal-selected",
            put(put_device_attention_removal_selected),
        )
        // Topology room management
        .route(
            "/api/topology/rooms",
            get(get_topology_rooms).post(post_topology_room),
        )
        .route("/api/topology/nodes", get(get_topology_nodes))
        .route(
            "/api/topology/rooms/:id",
            put(put_topology_rename).delete(delete_topology_room),
        )
        .route("/api/topology/rooms/:id/merge", put(put_topology_merge))
        .route(
            "/api/topology/rooms/:id/devices/move",
            put(put_topology_move_device),
        )
        .route(
            "/api/topology/nodes/:id/controls/:kind",
            put(put_topology_node_control),
        )
        // Device pairing / unpairing (Matter commissioning, Zigbee permit join)
        .route("/api/devices/pair", post(post_pair_device))
        .route(
            "/api/devices/pair/:session_id",
            get(get_pair_device).delete(delete_pair_device),
        )
        .route("/api/devices/unpair", post(post_unpair_device))
        .route("/api/matter/captures", get(get_matter_captures))
        .route("/api/matter/captures/:id", get(get_matter_capture))
        .route("/api/matter/setup-code/:id", get(get_matter_setup_code))
        .route("/api/pairing/wifi-credentials", get(get_commissioning_wifi))
        .route(
            "/api/matter/wifi-change",
            post(post_wifi_change).get(get_latest_wifi_change),
        )
        .route("/api/matter/wifi-change/:id", get(get_wifi_change))
        .route("/api/matter/wifi-network/:id", get(get_wifi_network))
        .route(
            "/api/pairing/wifi-profiles",
            get(get_wifi_profiles).put(put_wifi_profiles),
        )
        .route(
            "/api/pairing/wifi-profiles/:id/credentials",
            get(get_wifi_profile_credentials),
        )
        .route("/api/matter/audition/run", post(post_matter_audition_run))
        .route(
            "/api/matter/audition/report",
            post(post_matter_audition_report),
        )
        .route("/api/matter/bulb-test/run", post(post_matter_bulb_test_run))
        .route(
            "/api/matter/bulb-test/report",
            post(post_matter_bulb_test_report),
        )
        // Curve visualization
        .route("/api/curve", get(get_curve).post(post_curve_preview))
        .route("/api/curve/now", get(get_curve_now))
        .route("/api/curve/solar", get(get_curve_solar))
        // Light profile selection
        .route("/api/light-profile", put(put_light_profile))
}

// ---------------------------------------------------------------------------
// Non-blocking handlers (thin wrappers)
// ---------------------------------------------------------------------------

async fn health() -> ApiResponse {
    handlers::handle_health()
}

async fn get_auth_status(
    State(state): State<SharedState>,
    auth_info: Option<Extension<crate::auth::ApiAuthRequestInfo>>,
) -> ApiResponse {
    crate::auth::handle_get_auth_status(&state, auth_info.map(|Extension(info)| info))
}

async fn post_auth_claim(State(state): State<SharedState>, Json(body): Json<Value>) -> ApiResponse {
    let label = body
        .get("label")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|label| !label.is_empty())
        .map(str::to_string);
    crate::auth::handle_claim_owner_token(&state, label)
}

async fn list_agent_tokens(
    State(state): State<SharedState>,
    info: Option<Extension<crate::auth::ApiAuthRequestInfo>>,
) -> Response {
    if !info.is_some_and(|Extension(i)| {
        i.role == Some(crate::auth::ApiTokenRole::Owner) && !i.via_remote_access
    }) {
        return StatusCode::FORBIDDEN.into_response();
    }
    let Ok(s) = state.lock() else {
        return StatusCode::INTERNAL_SERVER_ERROR.into_response();
    };
    let clients = &s.api_auth.agent_clients;
    let tokens: Vec<_> = clients
        .iter()
        .map(|c| {
            let mut item = serde_json::json!({"id":c.id,"kind":c.kind(),"unattended_changes":c.unattended_changes});
            if let Some(destination) = &c.destination {
                item["destination"] = serde_json::json!(destination);
            }
            item
        })
        .chain(
            s.api_auth
                .agent_tokens
                .iter()
                .filter(|token| !clients.iter().any(|c| c.id == token.id))
                .map(|token| serde_json::json!({"id":token.id,"kind":"bearer","unattended_changes":token.unattended_changes})),
        )
        .chain(s.api_auth.lighting_chat_tokens.iter().map(|token| {
            serde_json::json!({"id":token.id,"kind":"lighting_chat","destination":"Rhythm lighting chat","unattended_changes":false})
        }))
        .collect();
    (
        [("cache-control", "no-store")],
        Json(serde_json::json!({"tokens":tokens})),
    )
        .into_response()
}

async fn issue_agent_token(
    State(state): State<SharedState>,
    info: Option<Extension<crate::auth::ApiAuthRequestInfo>>,
    body: axum::body::Bytes,
) -> Response {
    let options = match crate::auth::AgentOptions::parse(&body) {
        Ok(options) => options,
        Err(status) => return status.into_response(),
    };
    (
        [("cache-control", "no-store")],
        run_blocking(move || {
            crate::auth::manage_agent_token(
                &state,
                info.map(|Extension(i)| i),
                None,
                options.unattended_changes,
            )
        })
        .await,
    )
        .into_response()
}

async fn revoke_agent_token(
    State(state): State<SharedState>,
    info: Option<Extension<crate::auth::ApiAuthRequestInfo>>,
    Path(id): Path<String>,
) -> ApiResponse {
    run_blocking(move || {
        crate::auth::manage_agent_token(&state, info.map(|Extension(i)| i), Some(&id), false)
    })
    .await
}

async fn issue_lighting_chat_token(
    State(state): State<SharedState>,
    info: Option<Extension<crate::auth::ApiAuthRequestInfo>>,
) -> Response {
    (
        [("cache-control", "no-store")],
        run_blocking(move || {
            crate::auth::issue_lighting_chat_token(&state, info.map(|Extension(i)| i))
        })
        .await,
    )
        .into_response()
}

async fn revoke_lighting_chat_token(
    State(state): State<SharedState>,
    token: Option<Extension<crate::auth::VerifiedApiToken>>,
) -> ApiResponse {
    run_blocking(move || {
        crate::auth::revoke_lighting_chat_token(&state, token.map(|Extension(t)| t))
    })
    .await
}

async fn post_auth_support_token(
    State(state): State<SharedState>,
    auth_info: Option<Extension<crate::auth::ApiAuthRequestInfo>>,
    Json(body): Json<Value>,
) -> ApiResponse {
    let label = body
        .get("label")
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|label| !label.is_empty())
        .map(str::to_string);
    crate::auth::handle_issue_support_token(&state, auth_info.map(|Extension(info)| info), label)
}

async fn post_auth_support_session_token(
    State(state): State<SharedState>,
    issuer: Option<Extension<crate::auth::VerifiedApiToken>>,
    auth_info: Option<Extension<crate::auth::ApiAuthRequestInfo>>,
    Json(body): Json<Value>,
) -> ApiResponse {
    crate::auth::handle_issue_support_session_token(
        &state,
        auth_info.map(|Extension(info)| info),
        issuer.as_ref().map(|Extension(token)| token.id.as_str()),
        &body,
    )
}

async fn post_auth_support_session_token_revoke(
    State(state): State<SharedState>,
    auth_info: Option<Extension<crate::auth::ApiAuthRequestInfo>>,
    Json(body): Json<Value>,
) -> ApiResponse {
    crate::auth::handle_revoke_support_session_token(
        &state,
        auth_info.map(|Extension(info)| info),
        &body,
    )
}

async fn put_auth_settings(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    crate::auth::handle_put_auth_settings(&state, &body)
}

async fn get_state(
    State(state): State<SharedState>,
    Query(params): Query<HashMap<String, String>>,
) -> ApiResponse {
    let authoritative = params
        .get("authoritative")
        .and_then(|value| value.parse::<bool>().ok())
        .unwrap_or(false);
    let refresh_observed_power = params
        .get("refresh_observed_power")
        .is_some_and(|value| value == "true");
    let selection = match crate::state_selection::StateSelection::parse(
        params.get("include").map(String::as_str),
    ) {
        Ok(selection) => selection,
        Err(error) => return ApiResponse::bad_request(error),
    };
    run_blocking(move || {
        let response =
            handlers::handle_get_state_with_selection(&state, authoritative, selection.as_ref());
        if response.status == 200 && refresh_observed_power && !authoritative {
            crate::commands::request_observed_power_refresh_on_resume(&state);
        }
        response
    })
    .await
}

async fn get_profile_bundle(State(state): State<SharedState>) -> ApiResponse {
    handlers::handle_get_profile_bundle(&state)
}

async fn get_lighting_settings(State(state): State<SharedState>) -> ApiResponse {
    handlers::handle_get_lighting_settings(&state)
}

async fn preview_lighting_settings(Json(body): Json<Value>) -> ApiResponse {
    run_blocking(move || handlers::handle_preview_lighting_settings(&body)).await
}

async fn put_lighting_settings(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_lighting_settings(&state, &body)).await
}

async fn put_profile_bundle(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_profile_bundle(&state, &body)).await
}

async fn get_factory_default_profile_bundle() -> ApiResponse {
    handlers::handle_get_factory_default_profile_bundle()
}

async fn post_profile_bundle_reset(State(state): State<SharedState>) -> ApiResponse {
    run_blocking(move || handlers::handle_post_profile_bundle_reset(&state)).await
}

async fn post_factory_reset(State(state): State<SharedState>) -> ApiResponse {
    run_blocking(move || handlers::handle_post_factory_reset(&state)).await
}

async fn get_backup(
    State(state): State<SharedState>,
    Query(params): Query<HashMap<String, String>>,
) -> ApiResponse {
    let include_secrets = params
        .get("include_secrets")
        .and_then(|value| value.parse::<bool>().ok())
        .unwrap_or(false);
    run_blocking(move || handlers::handle_get_backup(&state, include_secrets)).await
}

async fn put_backup(State(state): State<SharedState>, Json(body): Json<Value>) -> ApiResponse {
    run_blocking(move || handlers::handle_put_backup(&state, &body)).await
}

async fn get_nodes_state(
    State(state): State<SharedState>,
    Query(params): Query<HashMap<String, String>>,
) -> ApiResponse {
    let scope = match params.get("scope").map(String::as_str) {
        None | Some("all") => crate::state_selection::StateNodes::All,
        Some("controls") => crate::state_selection::StateNodes::Controls,
        _ => return ApiResponse::bad_request("unknown node state scope"),
    };
    run_blocking(
        move || match crate::commands::build_nodes_state_for_scope(&state, scope) {
            Ok(json) => ApiResponse::json_ok(json),
            Err(error) => ApiResponse::server_error(error),
        },
    )
    .await
}

async fn get_history(
    State(state): State<SharedState>,
    Query(params): Query<HashMap<String, String>>,
) -> ApiResponse {
    handlers::handle_get_history(&state, &params)
}

async fn delete_device(
    State(state): State<SharedState>,
    Query(params): Query<HashMap<String, String>>,
) -> ApiResponse {
    // run_blocking: unpairing can issue a Matter unpair RPC + persistence —
    // blocking work that must not run inline on a tokio worker (see module
    // comment on blocking clients panicking in async context).
    match params.get("id") {
        Some(id) => {
            let id = id.clone();
            run_blocking(move || handlers::handle_delete_device(&state, &id)).await
        }
        None => ApiResponse::bad_request("Missing ?id="),
    }
}

async fn node_action(State(state): State<SharedState>, Json(body): Json<Value>) -> ApiResponse {
    run_blocking(move || handlers::handle_node_action(&state, &body, true)).await
}

async fn set_node_brightness(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_set_node_brightness(&state, &body, true)).await
}

async fn set_node_curve(State(state): State<SharedState>, Json(body): Json<Value>) -> ApiResponse {
    run_blocking(move || handlers::handle_set_node_curve(&state, &body, true)).await
}

async fn set_node_color(State(state): State<SharedState>, Json(body): Json<Value>) -> ApiResponse {
    run_blocking(move || handlers::handle_set_node_color(&state, &body, true)).await
}

async fn set_node_time_offset(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_set_node_time_offset(&state, &body, true)).await
}

async fn get_config(
    State(state): State<SharedState>,
    Query(params): Query<HashMap<String, String>>,
) -> ApiResponse {
    handlers::handle_get_config(&state, params.get("id").map(|s| s.as_str()))
}

async fn put_config(
    State(state): State<SharedState>,
    Query(params): Query<HashMap<String, String>>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> ApiResponse {
    let apply_outputs = params
        .get("apply")
        .and_then(|value| value.parse::<bool>().ok())
        .unwrap_or(false);
    let expected_server_instance_id = headers
        .get("x-expected-server-instance-id")
        .and_then(|value| value.to_str().ok());
    let expected_resource_sha256 = headers
        .get("x-expected-resource-sha256")
        .and_then(|value| value.to_str().ok());
    handlers::handle_put_config_with_options_and_precondition(
        &state,
        params.get("id").map(|s| s.as_str()),
        &body,
        apply_outputs,
        expected_server_instance_id,
        expected_resource_sha256,
    )
}

async fn absorb_time_offset(
    State(state): State<SharedState>,
    Query(params): Query<HashMap<String, String>>,
    Json(body): Json<Value>,
) -> ApiResponse {
    let profile_id = params.get("id").cloned();
    run_blocking(move || handlers::handle_absorb_time_offset(&state, profile_id.as_deref(), &body))
        .await
}

async fn reset_config(
    State(state): State<SharedState>,
    Query(params): Query<HashMap<String, String>>,
) -> ApiResponse {
    handlers::handle_reset_config(&state, params.get("id").map(|s| s.as_str()))
}

async fn put_location(State(state): State<SharedState>, Json(body): Json<Value>) -> ApiResponse {
    handlers::handle_put_location(&state, &body)
}

async fn get_settings(State(state): State<SharedState>) -> ApiResponse {
    handlers::handle_get_settings(&state)
}

async fn put_settings(State(state): State<SharedState>, Json(body): Json<Value>) -> ApiResponse {
    run_blocking(move || handlers::handle_put_settings(&state, &body)).await
}

async fn get_light_runtime(State(state): State<SharedState>) -> ApiResponse {
    handlers::handle_get_light_runtime(&state)
}

async fn put_light_runtime(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_light_runtime(&state, &body)).await
}

async fn get_light_runtime_manifests(State(state): State<SharedState>) -> ApiResponse {
    handlers::handle_get_light_runtime_manifests(&state)
}

async fn get_light_runtime_manifest(
    State(state): State<SharedState>,
    Path(runtime_id): Path<String>,
) -> ApiResponse {
    handlers::handle_get_light_runtime_manifest(&state, &runtime_id)
}

async fn light_runtime_extension_get(
    State(state): State<SharedState>,
    Path((runtime_id, path)): Path<(String, String)>,
    Query(params): Query<HashMap<String, String>>,
) -> ApiResponse {
    light_runtime_extension(
        state,
        runtime_id,
        rhythm_runtime_api::RuntimeHttpMethod::Get,
        path,
        params,
        Value::Null,
    )
    .await
}

async fn light_runtime_extension_post(
    State(state): State<SharedState>,
    Path((runtime_id, path)): Path<(String, String)>,
    Query(params): Query<HashMap<String, String>>,
    body: Bytes,
) -> ApiResponse {
    let body = match parse_optional_json_body(body) {
        Ok(body) => body,
        Err(response) => return response,
    };
    light_runtime_extension(
        state,
        runtime_id,
        rhythm_runtime_api::RuntimeHttpMethod::Post,
        path,
        params,
        body,
    )
    .await
}

async fn light_runtime_extension_put(
    State(state): State<SharedState>,
    Path((runtime_id, path)): Path<(String, String)>,
    Query(params): Query<HashMap<String, String>>,
    body: Bytes,
) -> ApiResponse {
    let body = match parse_optional_json_body(body) {
        Ok(body) => body,
        Err(response) => return response,
    };
    light_runtime_extension(
        state,
        runtime_id,
        rhythm_runtime_api::RuntimeHttpMethod::Put,
        path,
        params,
        body,
    )
    .await
}

async fn light_runtime_extension_patch(
    State(state): State<SharedState>,
    Path((runtime_id, path)): Path<(String, String)>,
    Query(params): Query<HashMap<String, String>>,
    body: Bytes,
) -> ApiResponse {
    let body = match parse_optional_json_body(body) {
        Ok(body) => body,
        Err(response) => return response,
    };
    light_runtime_extension(
        state,
        runtime_id,
        rhythm_runtime_api::RuntimeHttpMethod::Patch,
        path,
        params,
        body,
    )
    .await
}

async fn light_runtime_extension_delete(
    State(state): State<SharedState>,
    Path((runtime_id, path)): Path<(String, String)>,
    Query(params): Query<HashMap<String, String>>,
) -> ApiResponse {
    light_runtime_extension(
        state,
        runtime_id,
        rhythm_runtime_api::RuntimeHttpMethod::Delete,
        path,
        params,
        Value::Null,
    )
    .await
}

async fn light_runtime_extension(
    state: SharedState,
    runtime_id: String,
    method: rhythm_runtime_api::RuntimeHttpMethod,
    path: String,
    params: HashMap<String, String>,
    body: Value,
) -> ApiResponse {
    let query = params.into_iter().collect::<BTreeMap<_, _>>();
    run_blocking(move || {
        handlers::handle_light_runtime_extension(&state, &runtime_id, method, &path, query, body)
    })
    .await
}

fn parse_optional_json_body(body: Bytes) -> Result<Value, ApiResponse> {
    if body.is_empty() {
        return Ok(Value::Null);
    }
    serde_json::from_slice(&body)
        .map_err(|e| ApiResponse::bad_request(&format!("Invalid JSON: {e}")))
}

async fn get_light_breaker(State(state): State<SharedState>) -> ApiResponse {
    handlers::handle_get_light_breaker(&state)
}

async fn put_light_breaker(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_light_breaker(&state, &body)).await
}

async fn get_mode(State(state): State<SharedState>) -> ApiResponse {
    handlers::handle_get_mode(&state)
}

async fn put_mode(State(state): State<SharedState>, Json(body): Json<Value>) -> ApiResponse {
    run_blocking(move || handlers::handle_put_mode(&state, &body)).await
}

async fn get_transitions(State(state): State<SharedState>) -> ApiResponse {
    handlers::handle_get_transitions(&state)
}

async fn put_transitions(State(state): State<SharedState>, Json(body): Json<Value>) -> ApiResponse {
    run_blocking(move || handlers::handle_put_transitions(&state, &body)).await
}

async fn post_transition_trigger(
    State(state): State<SharedState>,
    Path(id): Path<String>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_post_transition_trigger(&state, &id)).await
}

async fn get_light_schedules(State(state): State<SharedState>) -> ApiResponse {
    handlers::handle_get_light_schedules(&state)
}

async fn put_light_schedules(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_light_schedules(&state, &body)).await
}

async fn put_light_schedule_assignment(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_light_schedule_assignment(&state, &body)).await
}

async fn put_light_schedule_override(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_light_schedule_override(&state, &body)).await
}

async fn post_light_schedule_transition_trigger(
    State(state): State<SharedState>,
    Path((schedule_id, transition_id)): Path<(String, String)>,
) -> ApiResponse {
    run_blocking(move || {
        handlers::handle_post_light_schedule_transition_trigger(
            &state,
            &schedule_id,
            &transition_id,
        )
    })
    .await
}

async fn get_input_bindings(State(state): State<SharedState>) -> ApiResponse {
    handlers::handle_get_input_bindings(&state)
}

async fn post_input_binding(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_post_input_binding(&state, &body)).await
}

async fn put_input_binding(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_input_binding(&state, &id, &body)).await
}

async fn delete_input_binding(
    State(state): State<SharedState>,
    Path(id): Path<String>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_delete_input_binding(&state, &id)).await
}

async fn get_profiles(State(state): State<SharedState>) -> ApiResponse {
    handlers::handle_get_profiles(&state)
}

#[derive(serde::Deserialize)]
struct ScenesQuery {
    target_id: Option<String>,
}

async fn get_scenes(
    State(state): State<SharedState>,
    Query(query): Query<ScenesQuery>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_get_scenes(&state, query.target_id.as_deref())).await
}

async fn post_scene(State(state): State<SharedState>, Json(body): Json<Value>) -> ApiResponse {
    run_blocking(move || handlers::handle_post_scene(&state, &body)).await
}

async fn put_scene(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_scene(&state, &id, &body)).await
}

async fn delete_scene(State(state): State<SharedState>, Path(id): Path<String>) -> ApiResponse {
    run_blocking(move || handlers::handle_delete_scene(&state, &id)).await
}

async fn post_scene_apply(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_post_scene_apply(&state, &id, &body)).await
}

async fn post_home_scene_apply(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_post_home_scene_apply(&state, &id, &body)).await
}

async fn post_scene_preview(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_post_scene_preview(&state, &id, &body)).await
}

async fn post_scene_draft_preview(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_post_scene_draft_preview(&state, &body)).await
}

async fn post_scene_preview_commit(
    State(state): State<SharedState>,
    Path(id): Path<String>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_post_scene_preview_commit(&state, &id)).await
}

async fn post_scene_preview_cancel(
    State(state): State<SharedState>,
    Path(id): Path<String>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_post_scene_preview_cancel(&state, &id)).await
}

async fn put_node_preferences(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_node_preferences(&state, &body, true)).await
}

async fn put_node_motion_activation(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_node_motion_activation(&state, &body, true)).await
}

async fn put_node_profile_overrides(
    State(state): State<SharedState>,
    headers: HeaderMap,
    Json(body): Json<Value>,
) -> ApiResponse {
    let expected_server_instance_id = headers
        .get("x-expected-server-instance-id")
        .and_then(|value| value.to_str().ok())
        .map(str::to_string);
    let expected_resource_sha256 = headers
        .get("x-expected-resource-sha256")
        .and_then(|value| value.to_str().ok())
        .map(str::to_string);
    run_blocking(move || {
        handlers::handle_put_node_profile_overrides_with_precondition(
            &state,
            &body,
            true,
            expected_server_instance_id.as_deref(),
            expected_resource_sha256.as_deref(),
        )
    })
    .await
}

// ---------------------------------------------------------------------------
// Canonical device handlers
// ---------------------------------------------------------------------------

async fn get_canonical_devices(State(state): State<SharedState>) -> ApiResponse {
    run_canonical_read(move || handlers::handle_get_canonical_devices(&state)).await
}

async fn get_removed_devices(State(state): State<SharedState>) -> ApiResponse {
    run_canonical_read(move || handlers::handle_get_removed_devices(&state)).await
}

async fn delete_removed_device(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    headers: HeaderMap,
) -> ApiResponse {
    let correlation_id = headers
        .get("x-request-id")
        .and_then(|value| value.to_str().ok())
        .map(str::to_string);
    run_blocking(move || {
        handlers::handle_delete_removed_device(&state, &id, correlation_id.as_deref())
    })
    .await
}

async fn get_canonical_device(
    State(state): State<SharedState>,
    Path(id): Path<String>,
) -> ApiResponse {
    run_canonical_read(move || handlers::handle_get_canonical_device(&state, &id)).await
}

async fn put_canonical_device(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_canonical_device(&state, &id, &body)).await
}

async fn put_device_room(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_device_room(&state, &id, &body)).await
}

async fn put_device_parent(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_device_parent(&state, &id, &body)).await
}

async fn put_device_preferred(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_device_preferred(&state, &id, &body)).await
}

async fn post_device_flash(
    State(state): State<SharedState>,
    Path(id): Path<String>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_post_device_flash(&state, &id)).await
}

// ---------------------------------------------------------------------------
// Assistant contract handlers
// ---------------------------------------------------------------------------

async fn get_assistant_contract(State(state): State<SharedState>) -> ApiResponse {
    run_canonical_read(move || handlers::handle_get_assistant_contract(&state)).await
}

async fn get_assistant_topology(State(state): State<SharedState>) -> ApiResponse {
    run_canonical_read(move || handlers::handle_get_assistant_topology(&state)).await
}

async fn post_assistant_move_plan(
    State(state): State<SharedState>,
    auth: Option<Extension<crate::auth::ApiAuthRequestInfo>>,
    credential: Option<Extension<crate::auth::VerifiedApiToken>>,
    headers: axum::http::HeaderMap,
    Json(body): Json<Value>,
) -> Response {
    crate::assistant::transport::invoke_rest(
        state,
        crate::assistant::OP_PLAN_MOVE_DEVICE_ROOM,
        auth,
        credential,
        headers,
        body,
    )
    .await
}

async fn post_assistant_move_apply(
    State(state): State<SharedState>,
    auth: Option<Extension<crate::auth::ApiAuthRequestInfo>>,
    credential: Option<Extension<crate::auth::VerifiedApiToken>>,
    headers: axum::http::HeaderMap,
    Json(mut body): Json<Value>,
) -> Response {
    // The legacy owner/support endpoint predates the confirmed argument.
    if let Some(fields) = body.as_object_mut() {
        fields.entry("confirmed").or_insert(Value::Bool(true));
    }
    crate::assistant::transport::invoke_rest(
        state,
        crate::assistant::OP_APPLY_MOVE_DEVICE_ROOM_PLAN,
        auth,
        credential,
        headers,
        body,
    )
    .await
}

// ---------------------------------------------------------------------------
// Triage handlers
// ---------------------------------------------------------------------------

async fn get_triage(State(state): State<SharedState>) -> ApiResponse {
    handlers::handle_get_triage(&state)
}

async fn put_triage_merge(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResponse {
    handlers::handle_put_triage_merge(&state, &id, &body)
}

async fn put_triage_new(State(state): State<SharedState>, Path(id): Path<String>) -> ApiResponse {
    handlers::handle_put_triage_new(&state, &id)
}

async fn put_triage_dismiss(
    State(state): State<SharedState>,
    Path(id): Path<String>,
) -> ApiResponse {
    handlers::handle_put_triage_dismiss(&state, &id)
}

async fn put_triage_room(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResponse {
    handlers::handle_put_triage_room(&state, &id, &body)
}

async fn put_triage_bind(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResponse {
    handlers::handle_put_triage_bind(&state, &id, &body)
}

async fn get_triage_count(State(state): State<SharedState>) -> ApiResponse {
    handlers::handle_get_triage_count(&state)
}

async fn get_device_attention(State(state): State<SharedState>) -> ApiResponse {
    run_blocking(move || handlers::handle_get_device_attention(&state)).await
}

async fn put_device_attention_snooze(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_device_attention_snooze(&state, &id, &body)).await
}

async fn put_device_attention_still_installed(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_device_attention_still_installed(&state, &id, &body))
        .await
}

async fn put_device_attention_removal_selected(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_device_attention_removal_selected(&state, &id, &body))
        .await
}

// ---------------------------------------------------------------------------
// Topology handlers
// ---------------------------------------------------------------------------

async fn get_topology_rooms(State(state): State<SharedState>) -> ApiResponse {
    handlers::handle_get_topology_rooms(&state)
}

async fn get_topology_nodes(State(state): State<SharedState>) -> ApiResponse {
    handlers::handle_get_topology_nodes(&state)
}

async fn post_topology_room(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    handlers::handle_post_topology_room(&state, &body)
}

async fn delete_topology_room(
    State(state): State<SharedState>,
    Path(id): Path<String>,
) -> ApiResponse {
    handlers::handle_delete_topology_room(&state, &id)
}

async fn put_topology_rename(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResponse {
    handlers::handle_put_topology_rename(&state, &id, &body)
}

async fn put_topology_merge(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResponse {
    handlers::handle_put_topology_merge(&state, &id, &body)
}

async fn put_topology_move_device(
    State(state): State<SharedState>,
    Path(id): Path<String>,
    Json(body): Json<Value>,
) -> ApiResponse {
    handlers::handle_put_topology_move_device(&state, &id, &body)
}

async fn put_topology_node_control(
    State(state): State<SharedState>,
    Path((id, kind)): Path<(String, String)>,
    Json(body): Json<Value>,
) -> ApiResponse {
    handlers::handle_put_topology_node_control(&state, &id, &kind, &body)
}

// ---------------------------------------------------------------------------
// Curve visualization handlers
// ---------------------------------------------------------------------------

async fn get_curve(
    State(state): State<SharedState>,
    Query(params): Query<HashMap<String, String>>,
) -> ApiResponse {
    let qp = parse_curve_query(&params);
    handlers::handle_get_curve(&state, &qp)
}

async fn post_curve_preview(
    State(state): State<SharedState>,
    Query(params): Query<HashMap<String, String>>,
    Json(body): Json<Value>,
) -> ApiResponse {
    let qp = parse_curve_query(&params);
    handlers::handle_post_curve(&state, &body, &qp)
}

async fn get_curve_now(
    State(state): State<SharedState>,
    Query(params): Query<HashMap<String, String>>,
) -> ApiResponse {
    let hour = params.get("hour").and_then(|v| v.parse::<f32>().ok());
    handlers::handle_get_curve_now(&state, params.get("id").map(|s| s.as_str()), hour)
}

async fn get_curve_solar(
    State(state): State<SharedState>,
    Query(params): Query<HashMap<String, String>>,
) -> ApiResponse {
    handlers::handle_get_curve_solar(&state, params.get("date").map(|s| s.as_str()))
}

fn parse_curve_query(params: &HashMap<String, String>) -> handlers::CurveQueryParams {
    handlers::CurveQueryParams {
        id: params.get("id").cloned(),
        samples_per_hour: params.get("samples_per_hour").and_then(|v| v.parse().ok()),
        date: params.get("date").cloned(),
        start_hour: params.get("start_hour").and_then(|v| v.parse().ok()),
        max_steps: params.get("max_steps").and_then(|v| v.parse().ok()),
    }
}

async fn put_light_profile(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_light_profile(&state, &body)).await
}

// ---------------------------------------------------------------------------
// Blocking handlers — run on a real std::thread (not spawn_blocking)
// because reqwest::blocking::Client panics if used inside a tokio runtime.
// ---------------------------------------------------------------------------

const HTTP_HANDLER_STACK_SIZE: usize = 8 * 1024 * 1024;
const CANONICAL_READ_CONCURRENCY: usize = 2;

fn canonical_read_permits() -> std::sync::Arc<tokio::sync::Semaphore> {
    static PERMITS: std::sync::OnceLock<std::sync::Arc<tokio::sync::Semaphore>> =
        std::sync::OnceLock::new();
    PERMITS
        .get_or_init(|| {
            std::sync::Arc::new(tokio::sync::Semaphore::new(CANONICAL_READ_CONCURRENCY))
        })
        .clone()
}

/// Keep canonical snapshots off the async executor without creating one large
/// dedicated OS thread for every client request. The small global bound keeps
/// a faulty or stale client from turning repeated registry reads into a thread
/// and memory storm while shared state is contended.
async fn run_canonical_read<F, R>(f: F) -> ApiResponse
where
    F: FnOnce() -> R + Send + 'static,
    R: Into<ApiResponse> + Send + 'static,
{
    run_bounded_canonical_read(canonical_read_permits(), f).await
}

async fn run_bounded_canonical_read<F, R>(
    permits: std::sync::Arc<tokio::sync::Semaphore>,
    f: F,
) -> ApiResponse
where
    F: FnOnce() -> R + Send + 'static,
    R: Into<ApiResponse> + Send + 'static,
{
    let permit = match permits.acquire_owned().await {
        Ok(permit) => permit,
        Err(_) => return ApiResponse::server_error("Canonical read queue is unavailable"),
    };
    match tokio::task::spawn_blocking(move || {
        // The permit must remain owned by the blocking operation. If a client
        // disconnects and its async request future is dropped, the underlying
        // snapshot may still be running and must continue to count toward the
        // global concurrency bound.
        let _permit = permit;
        f()
    })
    .await
    {
        Ok(result) => result.into(),
        Err(_) => ApiResponse::server_error("Canonical read worker panicked"),
    }
}

/// Run a closure on a dedicated std::thread, returning the result via oneshot.
async fn run_blocking<F, R>(f: F) -> ApiResponse
where
    F: FnOnce() -> R + Send + 'static,
    R: Into<ApiResponse> + Send + 'static,
{
    let (tx, rx) = tokio::sync::oneshot::channel();
    std::thread::Builder::new()
        .name("http-handler".to_string())
        .stack_size(HTTP_HANDLER_STACK_SIZE)
        .spawn(move || {
            let result = f();
            let _ = tx.send(result.into());
        })
        .ok();
    match rx.await {
        Ok(resp) => resp,
        Err(_) => ApiResponse::server_error("Handler thread panicked"),
    }
}

struct PairingRequestCancellationGuard {
    context: Option<crate::pairing::PairingRequestContext>,
}

impl PairingRequestCancellationGuard {
    fn new(context: crate::pairing::PairingRequestContext) -> Self {
        Self {
            context: Some(context),
        }
    }

    fn disarm(&mut self) {
        self.context = None;
    }
}

impl Drop for PairingRequestCancellationGuard {
    fn drop(&mut self) {
        if let Some(context) = self.context.take() {
            context.cancel();
        }
    }
}

pub async fn put_hub_credentials(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_hub_credentials(&state, &body)).await
}

async fn get_hue_authority(State(state): State<SharedState>) -> ApiResponse {
    handlers::handle_get_hue_authority(&state)
}

async fn put_hue_authority(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_put_hue_authority(&state, &body)).await
}

pub async fn delete_hub(
    State(state): State<SharedState>,
    Query(params): Query<HashMap<String, String>>,
) -> ApiResponse {
    let hub_type = params.get("hub_type").cloned();
    let address = params.get("address").cloned();
    run_blocking(move || {
        handlers::handle_delete_hub(&state, hub_type.as_deref(), address.as_deref())
    })
    .await
}

pub async fn post_hub_retry(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_post_hub_retry(&state, &body)).await
}

pub async fn room_action(State(state): State<SharedState>, Json(body): Json<Value>) -> ApiResponse {
    run_blocking(move || handlers::handle_room_action(&state, &body, true)).await
}

pub async fn set_brightness(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_set_brightness(&state, &body, true)).await
}

pub async fn set_time_offset(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_set_time_offset(&state, &body, true)).await
}

pub async fn post_sync(State(state): State<SharedState>) -> ApiResponse {
    run_blocking(move || handlers::handle_post_sync(&state)).await
}

pub async fn post_pair_device(
    State(state): State<SharedState>,
    Json(body): Json<crate::pairing::PairingRequest>,
) -> ApiResponse {
    let context = crate::pairing::PairingRequestContext::accepted_now();
    let worker_context = context.clone();
    let mut cancel_on_drop = PairingRequestCancellationGuard::new(context);
    let response = run_blocking(move || {
        handlers::handle_pair_device_with_context(&state, &body, worker_context)
    })
    .await;
    cancel_on_drop.disarm();
    response
}

pub async fn get_pair_device(
    State(state): State<SharedState>,
    Path(session_id): Path<String>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_get_pair_device(&state, &session_id)).await
}

pub async fn delete_pair_device(
    State(state): State<SharedState>,
    Path(session_id): Path<String>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_delete_pair_device(&state, &session_id)).await
}

pub async fn post_unpair_device(
    State(state): State<SharedState>,
    Json(body): Json<crate::pairing::UnpairingRequest>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_unpair_device(&state, &body)).await
}

pub async fn get_matter_captures(State(state): State<SharedState>) -> ApiResponse {
    handlers::handle_get_matter_captures(&state)
}

pub async fn get_matter_capture(
    State(state): State<SharedState>,
    Path(id): Path<String>,
) -> ApiResponse {
    handlers::handle_get_matter_capture(&state, &id)
}

fn private_network_response(response: ApiResponse) -> Response {
    let mut response = response.into_response();
    response
        .headers_mut()
        .insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}

pub async fn get_wifi_network(
    State(state): State<SharedState>,
    Path(id): Path<String>,
) -> Response {
    private_network_response(
        run_blocking(move || crate::wifi_network::handle_read(&state, &id)).await,
    )
}

pub async fn get_latest_wifi_change(
    State(state): State<SharedState>,
    Query(query): Query<HashMap<String, String>>,
) -> Response {
    private_network_response(
        run_blocking(move || {
            crate::wifi_change::handle_latest(
                &state,
                query.get("device_id").map(String::as_str).unwrap_or(""),
            )
        })
        .await,
    )
}
pub async fn post_wifi_change(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> Response {
    private_network_response(
        run_blocking(move || crate::wifi_change::handle_start(&state, &body)).await,
    )
}
pub async fn get_wifi_change(State(state): State<SharedState>, Path(id): Path<String>) -> Response {
    private_network_response(
        run_blocking(move || crate::wifi_change::handle_status(&state, &id)).await,
    )
}

pub async fn get_wifi_profiles(State(state): State<SharedState>) -> Response {
    private_network_response(run_blocking(move || crate::wifi_profiles::handle_list(&state)).await)
}

pub async fn put_wifi_profiles(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> Response {
    private_network_response(
        run_blocking(move || crate::wifi_profiles::handle_update(&state, &body)).await,
    )
}

pub async fn get_wifi_profile_credentials(
    State(state): State<SharedState>,
    Path(id): Path<String>,
) -> Response {
    private_network_response(
        run_blocking(
            move || match crate::wifi_profiles::selected_credentials(&state, &id) {
                Ok(wifi) => ApiResponse::json_ok(serde_json::to_string(&wifi).unwrap()),
                Err(_) => ApiResponse::not_found("Saved network is unavailable"),
            },
        )
        .await,
    )
}

pub async fn get_commissioning_wifi(State(state): State<SharedState>) -> Response {
    let mut response = run_blocking(move || handlers::handle_get_commissioning_wifi(&state))
        .await
        .into_response();
    response
        .headers_mut()
        .insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}

pub async fn get_matter_setup_code(
    State(state): State<SharedState>,
    Path(id): Path<String>,
) -> Response {
    let mut response = run_blocking(move || handlers::handle_get_matter_setup_code(&state, &id))
        .await
        .into_response();
    response
        .headers_mut()
        .insert(CACHE_CONTROL, HeaderValue::from_static("no-store"));
    response
}

pub async fn post_matter_bulb_test_run(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_matter_bulb_test_run(&state, &body)).await
}

pub async fn post_matter_audition_run(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_matter_audition_run(&state, &body)).await
}

pub async fn post_matter_bulb_test_report(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_matter_bulb_test_report(&state, &body)).await
}

pub async fn post_matter_audition_report(
    State(state): State<SharedState>,
    Json(body): Json<Value>,
) -> ApiResponse {
    run_blocking(move || handlers::handle_matter_audition_report(&state, &body)).await
}

// ---------------------------------------------------------------------------
// SSE endpoint
// ---------------------------------------------------------------------------

// ---------------------------------------------------------------------------
// SSE endpoint
// ---------------------------------------------------------------------------

fn server_event_name(event: &ServerEvent) -> &'static str {
    match event {
        ServerEvent::NodeState { .. } => "node_state",
        ServerEvent::MotionTimer { .. } => "motion_timer",
        ServerEvent::InputEvent(_) => "input_event",
        ServerEvent::HubStatus { .. } => "hub_status",
        ServerEvent::DispatchFailure { .. } => "dispatch_failure",
        ServerEvent::SettingsChanged { .. } => "settings_changed",
        ServerEvent::LightBreakerChanged { .. } => "light_breaker_changed",
        ServerEvent::ModeChanged { .. } => "mode_changed",
        ServerEvent::AssistantAttention { .. } => "assistant_attention",
        ServerEvent::ConfigChanged => "config_changed",
        ServerEvent::NodesChanged => "nodes_changed",
        ServerEvent::TriageChanged { .. } => "triage_changed",
        ServerEvent::PairingProgress { .. } => "pairing_progress",
        ServerEvent::ScenePreviewExpired { .. } => "scene_preview_expired",
        ServerEvent::OtaUpdateProgress { .. } => "ota_update_progress",
    }
}

async fn sse_events(
    State(state): State<SharedState>,
    credential: Option<Extension<crate::auth::ApiAuthStreamToken>>,
) -> Sse<impl Stream<Item = Result<Event, Infallible>>> {
    let rx = state
        .lock()
        .ok()
        .and_then(|s| s.event_tx.as_ref().map(|tx| tx.subscribe()));

    let stream = futures::stream::unfold(
        (rx, state, credential),
        |(rx_opt, state, credential)| async move {
            let mut rx = rx_opt?;
            let authorized = || {
                credential.as_ref().map_or(true, |Extension(token)| {
                    state
                        .lock()
                        .ok()
                        .is_some_and(|s| s.api_auth.verify_token(&token.0))
                })
            };
            let received = loop {
                if !authorized() {
                    return None;
                }
                tokio::select! {
                    event = rx.recv() => break event,
                    _ = tokio::time::sleep(std::time::Duration::from_secs(1)), if credential.is_some() => {}
                }
            };
            // A credential may expire or be revoked while recv() is pending.
            // Recheck before publishing the event that woke the stream.
            if !authorized() {
                return None;
            }
            match received {
                Ok(event) => {
                    let event_type = server_event_name(&event);
                    let data = serde_json::to_string(&event).unwrap_or_default();
                    let sse_event = Event::default().event(event_type).data(data);
                    Some((
                        Ok::<_, Infallible>(sse_event),
                        (Some(rx), state, credential),
                    ))
                }
                Err(tokio::sync::broadcast::error::RecvError::Lagged(n)) => {
                    log::warn!(target: "sse", "SSE client lagged by {} events", n);
                    let event = Event::default().event("lagged").data("{}");
                    Some((Ok::<_, Infallible>(event), (Some(rx), state, credential)))
                }
                Err(tokio::sync::broadcast::error::RecvError::Closed) => None,
            }
        },
    );

    Sse::new(stream).keep_alive(KeepAlive::default())
}

// ---------------------------------------------------------------------------
// Tests
// ---------------------------------------------------------------------------

#[cfg(test)]
mod tests {
    use super::*;
    use std::sync::atomic::AtomicBool;
    use std::sync::{Arc, Mutex};
    use std::time::Duration;

    use axum::body::{to_bytes, Body};
    use axum::http::{Method as HttpMethod, Request, StatusCode};
    use rhythm_core::{LightProfileConfig, RoomSnapshot, RuntimeHandle, SolarTime};
    use serde_json::json;
    use tower::util::ServiceExt;

    use crate::canonical::identity::HubKey;
    use crate::hub::{ActiveHub, HubType};
    use crate::routes::SHARED_API_ROUTES;

    #[test]
    fn sse_event_name_includes_progress_events() {
        let input = ServerEvent::InputEvent(crate::server_event::InputEventResource::Motion {
            epoch_ms: 1778058932588,
            route: crate::server_event::InputEventRoute::NodeControl,
            hub_type: Some("test".to_string()),
            address: Some("hub.local".to_string()),
            source_node_id: Some("sensor-1".to_string()),
            target_node_id: Some("room-1".to_string()),
            source_room_id: Some("native-room-1".to_string()),
            native_sensor_id: "sensor-native-1".to_string(),
            detected: true,
        });
        assert_eq!(server_event_name(&input), "input_event");

        let pairing = ServerEvent::PairingProgress {
            hub_type: "matter".to_string(),
            session_id: Some("pair-1".to_string()),
            status: crate::pairing::PairingStatus::Searching,
            stage: crate::pairing::PairingStage::Requested,
            message: "Pairing request received".to_string(),
            device: None,
            devices: Vec::new(),
            warnings: Vec::new(),
            error: None,
            failure_stage: None,
        };
        assert_eq!(server_event_name(&pairing), "pairing_progress");

        let ota = ServerEvent::OtaUpdateProgress {
            stage: crate::server_event::OtaUpdateStage::Downloading,
            message: "Downloading update bundle".to_string(),
            current_version: Some("0.4.192-beta".to_string()),
            target_version: Some("0.4.193-beta".to_string()),
            update_available: Some(true),
            downloaded_bytes: Some(10),
            total_bytes: Some(100),
            percent: Some(10),
            checksum_verified: None,
            installed_targets: Vec::new(),
            error: None,
        };
        assert_eq!(server_event_name(&ota), "ota_update_progress");
    }

    struct ThreadRecordingRuntime {
        calls: Arc<Mutex<Vec<String>>>,
        snapshots: Vec<RoomSnapshot>,
        current_hour: f32,
    }

    impl ThreadRecordingRuntime {
        fn record(&self, op: &str) {
            let current_thread = std::thread::current();
            let thread_name = current_thread.name().unwrap_or("unnamed").to_string();
            self.calls
                .lock()
                .unwrap()
                .push(format!("{op}@{thread_name}"));
        }
    }

    impl RuntimeHandle for ThreadRecordingRuntime {
        fn handle_event(&self, _: &rhythm_core::InputEvent) -> anyhow::Result<bool> {
            self.record("handle_event");
            Ok(true)
        }

        fn sync_rooms(&self) -> anyhow::Result<()> {
            Ok(())
        }

        fn set_solar(&self, _: SolarTime) -> anyhow::Result<()> {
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

        fn engine_room_snapshot(&self, room_id: &str) -> Option<RoomSnapshot> {
            self.snapshots
                .iter()
                .find(|snap| snap.id == room_id)
                .cloned()
        }

        fn engine_all_room_snapshots(&self) -> Vec<RoomSnapshot> {
            self.snapshots.clone()
        }

        fn restore_room_state(&self, _: &str, _: rhythm_core::RestoredRoomState) {
            self.record("restore_room_state");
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
            self.record("apply_room_command");
            Ok(())
        }

        fn lights_off_room(&self, _: &str, _: Option<u32>) -> anyhow::Result<()> {
            self.record("lights_off_room");
            Ok(())
        }

        fn set_power_save(&self, _: bool) -> Vec<String> {
            Vec::new()
        }

        fn is_power_save(&self) -> bool {
            false
        }

        fn set_room_brightness(&self, _: &str, _: u8) -> anyhow::Result<()> {
            Ok(())
        }

        fn set_room_time_offset(&self, _: &str, _: f32) -> anyhow::Result<()> {
            self.record("set_room_time_offset");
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
            self.current_hour
        }

        fn set_light_profile(&self, _: &str) -> bool {
            self.record("set_light_profile");
            true
        }

        fn active_light_profile_id(&self) -> String {
            "rhythm".to_string()
        }
        fn available_light_profiles(&self) -> Vec<(String, String)> {
            vec![
                ("rhythm".into(), "Rhythm Curve".into()),
                ("sleep".into(), "Sleep Curve".into()),
            ]
        }
    }

    fn test_state_with_runtime(
        runtime: Arc<dyn RuntimeHandle>,
        observed_power: &[(&str, bool)],
    ) -> SharedState {
        let mut app_state = crate::state::AppState::default();
        let hub_type = HubType::new("test");
        let hub_key = HubKey::new(hub_type.clone(), "hub.local");
        app_state.hubs.insert(
            hub_key.clone(),
            ActiveHub {
                hub_type,
                hub_key,
                runtime: Some(runtime),
                hub_data: Box::new(()),
                registry: None,
                discovery: None,
                shutdown: Arc::new(AtomicBool::new(false)),
            },
        );
        for (room_id, lights_on) in observed_power {
            app_state.room_observed_power.insert(
                (*room_id).to_string(),
                crate::state::ObservedPowerState::new(
                    *lights_on,
                    crate::state::ObservedPowerSource::Command,
                ),
            );
        }
        Arc::new(Mutex::new(app_state))
    }

    #[test]
    fn api_response_server_error_adds_trace_context_extension() {
        let response = ApiResponse::server_error("boom").into_response();
        let context = response
            .extensions()
            .get::<ApiErrorContext>()
            .expect("500 responses should carry trace context");

        assert_eq!(context.0, "boom");
    }

    #[tokio::test]
    async fn commissioning_wifi_missing_and_failed_responses_disable_caching() {
        let state: SharedState = Arc::new(Mutex::new(crate::state::AppState::default()));
        for expected in [StatusCode::NOT_FOUND, StatusCode::INTERNAL_SERVER_ERROR] {
            let response = get_commissioning_wifi(State(state.clone())).await;
            assert_eq!(response.status(), expected);
            assert_eq!(response.headers()[CACHE_CONTROL], "no-store");
            state
                .lock()
                .unwrap()
                .commissioning_wifi_credentials_provider =
                Some(Arc::new(|| anyhow::bail!("secret")));
        }
    }

    #[tokio::test]
    async fn matter_setup_code_response_disables_caching() {
        let state: SharedState = Arc::new(Mutex::new(crate::state::AppState::default()));
        state.lock().unwrap().load_pairing_recovery_fn = Some(Arc::new(|_, _, _| {
            Ok(Some(crate::pairing::PairingRecoverySecret {
                payload_kind: "qr_code".to_string(),
                setup_payload: "MT:ROUTER-SECRET".to_string(),
                captured_at: "2026-08-14T12:00:00Z".to_string(),
            }))
        }));

        let response = get_matter_setup_code(State(state), Path("matter-42".to_string())).await;

        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.headers().get(CACHE_CONTROL).unwrap(), "no-store");
    }

    async fn call_json_route(
        app: Router,
        method: HttpMethod,
        uri: &str,
        body: serde_json::Value,
    ) -> StatusCode {
        let req = Request::builder()
            .method(method)
            .uri(uri)
            .header("content-type", "application/json")
            .body(Body::from(body.to_string()))
            .unwrap();
        app.oneshot(req).await.unwrap().status()
    }

    #[tokio::test(flavor = "current_thread")]
    async fn canonical_get_keeps_the_async_executor_responsive_while_state_is_locked() {
        let state: SharedState = Arc::new(Mutex::new(crate::state::AppState::default()));
        let blocker_state = state.clone();
        let (locked_tx, locked_rx) = std::sync::mpsc::sync_channel(1);
        let (release_tx, release_rx) = std::sync::mpsc::sync_channel(1);
        let blocker = std::thread::spawn(move || {
            let _guard = blocker_state.lock().unwrap();
            locked_tx.send(()).unwrap();
            // The timeout is only a deadlock failsafe for the regression's
            // deliberately broken/direct-handler case.
            let _ = release_rx.recv_timeout(Duration::from_secs(1));
        });
        locked_rx.recv().unwrap();

        let request = Request::builder()
            .method(HttpMethod::GET)
            .uri("/api/devices/canonical")
            .body(Body::empty())
            .unwrap();
        let response = api_routes().with_state(state).oneshot(request);
        tokio::pin!(response);

        tokio::select! {
            biased;
            result = &mut response => panic!(
                "canonical request unexpectedly completed while state was locked: {:?}",
                result.map(|response| response.status()),
            ),
            _ = tokio::time::sleep(Duration::from_millis(25)) => {}
        }

        release_tx.send(()).unwrap();
        assert_eq!(response.await.unwrap().status(), StatusCode::OK);
        blocker.join().unwrap();
    }

    #[tokio::test]
    async fn cancelled_canonical_request_keeps_its_blocking_permit_until_work_finishes() {
        let permits = Arc::new(tokio::sync::Semaphore::new(1));
        let (first_started_tx, first_started_rx) = tokio::sync::oneshot::channel();
        let (first_release_tx, first_release_rx) = std::sync::mpsc::sync_channel(1);
        let (first_finished_tx, first_finished_rx) = tokio::sync::oneshot::channel();

        let first = tokio::spawn(run_bounded_canonical_read(permits.clone(), move || {
            let _ = first_started_tx.send(());
            let _ = first_release_rx.recv_timeout(Duration::from_secs(5));
            let _ = first_finished_tx.send(());
            ApiResponse::no_content()
        }));
        first_started_rx.await.unwrap();
        first.abort();

        let (second_started_tx, mut second_started_rx) = tokio::sync::oneshot::channel();
        let second = tokio::spawn(run_bounded_canonical_read(permits, move || {
            let _ = second_started_tx.send(());
            ApiResponse::no_content()
        }));
        assert!(
            tokio::time::timeout(Duration::from_millis(50), &mut second_started_rx)
                .await
                .is_err(),
            "cancelling the request released its permit before blocking work ended",
        );

        first_release_tx.send(()).unwrap();
        tokio::time::timeout(Duration::from_secs(1), first_finished_rx)
            .await
            .expect("first blocking read did not finish")
            .unwrap();
        tokio::time::timeout(Duration::from_secs(1), &mut second_started_rx)
            .await
            .expect("second read did not acquire the released permit")
            .unwrap();
        assert_eq!(second.await.unwrap().status, 204);
    }

    #[tokio::test]
    async fn cancelled_pairing_request_stops_worker_and_releases_matter_slot() {
        let state: SharedState = Arc::new(Mutex::new(crate::state::AppState::default()));
        let (started_tx, started_rx) = tokio::sync::oneshot::channel();
        let (finished_tx, finished_rx) = tokio::sync::oneshot::channel();
        let started_tx = Arc::new(Mutex::new(Some(started_tx)));
        let finished_tx = Arc::new(Mutex::new(Some(finished_tx)));

        {
            let started_tx = started_tx.clone();
            let finished_tx = finished_tx.clone();
            let mut state = state.lock().unwrap();
            state.platform_type = "appliance";
            state.start_pairing_fn = Some(Arc::new(move |_, _, _, context| {
                if let Some(sender) = started_tx.lock().unwrap().take() {
                    let _ = sender.send(());
                }
                while !context.is_cancelled() {
                    std::thread::sleep(Duration::from_millis(5));
                }
                if let Some(sender) = finished_tx.lock().unwrap().take() {
                    let _ = sender.send(());
                }
                Ok(crate::pairing::PairingSession {
                    hub_type: "matter".to_string(),
                    status: crate::pairing::PairingStatus::Failed,
                    device: None,
                    devices: Vec::new(),
                    error: Some("cancelled".to_string()),
                    failure_stage: None,
                    warnings: Vec::new(),
                    details: None,
                })
            }));
        }

        let request = Request::builder()
            .method(HttpMethod::POST)
            .uri("/api/devices/pair")
            .header("content-type", "application/json")
            .body(Body::from(
                json!({
                    "hub_type": "matter",
                    "params": {
                        "setup_payload": "34970112332",
                        "rendezvous": "on_network",
                    },
                })
                .to_string(),
            ))
            .unwrap();
        let request_task = tokio::spawn(api_routes().with_state(state.clone()).oneshot(request));

        tokio::time::timeout(Duration::from_secs(2), started_rx)
            .await
            .expect("pairing worker did not start")
            .expect("pairing worker dropped start notification");
        assert!(state.lock().unwrap().pairing_in_progress.contains("matter"));

        request_task.abort();
        let _ = request_task.await;
        tokio::time::timeout(Duration::from_secs(2), finished_rx)
            .await
            .expect("cancelled pairing worker did not stop")
            .expect("pairing worker dropped finish notification");

        tokio::time::timeout(Duration::from_secs(2), async {
            loop {
                if state.lock().unwrap().pairing_in_progress.is_empty() {
                    break;
                }
                tokio::time::sleep(Duration::from_millis(5)).await;
            }
        })
        .await
        .expect("cancelled pairing worker did not release its Matter slot");
    }

    fn light_profile_config_hash_cases() -> serde_json::Value {
        serde_json::from_str(include_str!(
            "../../../../../testdata/light-profile-config-hash-cases.json"
        ))
        .expect("light profile config hash fixtures should be valid JSON")
    }

    fn room_state_json<'a>(body: &'a serde_json::Value, room_id: &str) -> &'a serde_json::Value {
        body["nodes"]
            .as_array()
            .expect("state nodes should be an array")
            .iter()
            .find(|node| node["id"].as_str() == Some(room_id))
            .expect("room should exist in state response")
    }

    /// Verify every shared route is registered in the axum router.
    ///
    /// Sends a request for each (path, method) in `SHARED_API_ROUTES` and
    /// asserts the response is NOT 404. A 404 means the route was never
    /// registered, which is the exact class of bug we want to catch.
    #[tokio::test]
    async fn shared_routes_are_registered() {
        let state: SharedState = Arc::new(Mutex::new(crate::state::AppState::default()));
        let app = api_routes().with_state(state);

        for route in SHARED_API_ROUTES {
            for method_str in route.methods {
                let method = HttpMethod::from_bytes(method_str.as_bytes())
                    .unwrap_or_else(|_| panic!("Invalid method: {}", method_str));

                let body = if method == HttpMethod::PUT || method == HttpMethod::POST {
                    axum::body::Body::from("{}")
                } else {
                    axum::body::Body::empty()
                };

                let req = Request::builder()
                    .method(&method)
                    .uri(route.path)
                    .header("content-type", "application/json")
                    .body(body)
                    .unwrap();

                let resp = app.clone().oneshot(req).await.unwrap();
                if resp.status() == StatusCode::NOT_FOUND {
                    let body = to_bytes(resp.into_body(), usize::MAX).await.unwrap();
                    assert!(
                        !body.is_empty(),
                        "Route {} {} returned the empty router 404 - not registered in axum router",
                        method_str,
                        route.path,
                    );
                }
            }
        }
    }

    #[tokio::test]
    async fn assistant_routes_expose_contract_snapshot_and_structured_errors() {
        let state: SharedState = Arc::new(Mutex::new(crate::state::AppState::default()));
        let app = api_routes().with_state(state);

        let contract_response = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri(LIGHT_ASSISTANT_CONTRACT_PATH)
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(contract_response.status(), StatusCode::OK);
        let contract: Value = serde_json::from_slice(
            &to_bytes(contract_response.into_body(), usize::MAX)
                .await
                .unwrap(),
        )
        .unwrap();
        assert_eq!(contract["schema_version"], 1);
        assert_eq!(contract["contract_sha256"].as_str().unwrap().len(), 64);
        assert!(contract["operations"]
            .as_array()
            .unwrap()
            .iter()
            .any(|operation| operation["id"] == crate::assistant::OP_IDENTIFY_DEVICE));

        let snapshot_response = app
            .clone()
            .oneshot(
                Request::builder()
                    .uri(LIGHT_ASSISTANT_TOPOLOGY_PATH)
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(snapshot_response.status(), StatusCode::OK);
        let snapshot: Value = serde_json::from_slice(
            &to_bytes(snapshot_response.into_body(), usize::MAX)
                .await
                .unwrap(),
        )
        .unwrap();
        assert_eq!(snapshot["nodes"], json!([]));
        assert_eq!(
            snapshot["topology_resource_sha256"].as_str().unwrap().len(),
            64
        );

        let invalid_plan_response = app
            .oneshot(
                Request::builder()
                    .method(HttpMethod::POST)
                    .uri(LIGHT_ASSISTANT_MOVE_PLAN_PATH)
                    .header("content-type", "application/json")
                    .body(Body::from("{}"))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(invalid_plan_response.status(), StatusCode::BAD_REQUEST);
        let invalid_plan: Value = serde_json::from_slice(
            &to_bytes(invalid_plan_response.into_body(), usize::MAX)
                .await
                .unwrap(),
        )
        .unwrap();
        assert_eq!(invalid_plan["error"]["code"], "invalid_request");
        assert_eq!(invalid_plan["error"]["mutation_may_have_applied"], false);
    }

    #[tokio::test]
    async fn absorb_offset_runs_on_handler_thread() {
        let calls = Arc::new(Mutex::new(Vec::new()));
        let runtime: Arc<dyn RuntimeHandle> = Arc::new(ThreadRecordingRuntime {
            calls: calls.clone(),
            snapshots: vec![RoomSnapshot {
                id: "room1".into(),
                name: "Room 1".into(),
                kind: rhythm_core::LightNodeKind::Room,
                parent_id: None,
                rhythm_enabled: true,
                disabled: false,
                time_offset_minutes: 15.0,
                brightness_offset: 0.0,
                soft_off: false,
                mood_active: false,
                standby_enabled: false,
                hard_off: false,
                profile_settings: rhythm_core::RoomProfileSettings::default(),
            }],
            current_hour: 8.0,
        });
        let state = test_state_with_runtime(runtime, &[]);
        let app = api_routes().with_state(state);

        let status = call_json_route(
            app,
            HttpMethod::POST,
            "/api/config/absorb-offset",
            json!({ "offset_minutes": 30.0 }),
        )
        .await;

        assert_eq!(status, StatusCode::OK);
        assert!(calls
            .lock()
            .unwrap()
            .iter()
            .any(|call| call == "restore_room_state@http-handler"));
        assert!(!calls
            .lock()
            .unwrap()
            .iter()
            .any(|call| call.starts_with("set_room_time_offset@")));
    }

    #[tokio::test]
    async fn put_config_query_id_targets_requested_profile() {
        let runtime: Arc<dyn RuntimeHandle> = Arc::new(ThreadRecordingRuntime {
            calls: Arc::new(Mutex::new(Vec::new())),
            snapshots: vec![],
            current_hour: 12.0,
        });
        let state = test_state_with_runtime(runtime, &[]);
        let app = api_routes().with_state(state.clone());

        let status = call_json_route(
            app,
            HttpMethod::PUT,
            "/api/config?id=sleep",
            json!({
                "id": "rhythm",
                "name": "Sleep",
                "curve": { "type": "super-gaussian" },
                "min_brightness": 8,
                "max_brightness": 18,
                "min_color_temp": 1000,
                "max_color_temp": 1500,
                "max_dim_steps": 4
            }),
        )
        .await;

        assert_eq!(status, StatusCode::NO_CONTENT);
        let state = state.lock().unwrap();
        assert_eq!(
            state
                .light_profile_config(rhythm_core::SLEEP_PROFILE_ID)
                .unwrap()
                .min_brightness,
            8
        );
        let factory_rhythm =
            crate::factory_default_config::factory_default_light_profile_config_map();
        assert_eq!(
            state
                .light_profile_config(rhythm_core::RHYTHM_PROFILE_ID)
                .unwrap()
                .min_brightness,
            factory_rhythm[rhythm_core::RHYTHM_PROFILE_ID].min_brightness
        );
    }

    #[tokio::test]
    async fn guarded_put_config_rejects_a_stale_hash_atomically() {
        let state = test_state_with_runtime(
            Arc::new(ThreadRecordingRuntime {
                calls: Arc::new(Mutex::new(Vec::new())),
                snapshots: vec![],
                current_hour: 12.0,
            }),
            &[],
        );
        let server_instance_id = state.lock().unwrap().server_instance_id.clone();
        let original_max_brightness = state
            .lock()
            .unwrap()
            .light_profile_config(rhythm_core::RHYTHM_PROFILE_ID)
            .unwrap()
            .max_brightness;
        let app = api_routes().with_state(state.clone());
        let request = Request::builder()
            .method(HttpMethod::PUT)
            .uri("/api/config?id=rhythm")
            .header("content-type", "application/json")
            .header("x-expected-server-instance-id", server_instance_id)
            .header("x-expected-resource-sha256", "0".repeat(64))
            .body(Body::from(
                json!({
                    "id": "rhythm",
                    "name": "Day",
                    "curve": { "type": "super-gaussian" },
                    "min_brightness": 8,
                    "max_brightness": 33,
                    "min_color_temp": 1000,
                    "max_color_temp": 3000,
                    "max_dim_steps": 4
                })
                .to_string(),
            ))
            .unwrap();

        let response = app.oneshot(request).await.unwrap();

        assert_eq!(response.status(), StatusCode::CONFLICT);
        assert_eq!(
            state
                .lock()
                .unwrap()
                .light_profile_config(rhythm_core::RHYTHM_PROFILE_ID)
                .unwrap()
                .max_brightness,
            original_max_brightness
        );
    }

    #[tokio::test]
    async fn guarded_node_profile_override_route_rejects_a_stale_nodes_hash() {
        let state = test_state_with_runtime(
            Arc::new(ThreadRecordingRuntime {
                calls: Arc::new(Mutex::new(Vec::new())),
                snapshots: vec![],
                current_hour: 12.0,
            }),
            &[],
        );
        let server_instance_id = state.lock().unwrap().server_instance_id.clone();
        let app = api_routes().with_state(state);
        let response = app
            .oneshot(
                Request::builder()
                    .method(HttpMethod::PUT)
                    .uri("/api/nodes/profile-overrides")
                    .header("content-type", "application/json")
                    .header("x-expected-server-instance-id", server_instance_id)
                    .header("x-expected-resource-sha256", "0".repeat(64))
                    .body(Body::from(
                        json!({
                            "node_id": "room1",
                            "replace": true,
                            "expected_profile_overrides": {},
                            "profile_overrides": {
                                "rhythm": {"min_brightness": 8}
                            }
                        })
                        .to_string(),
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(response.status(), StatusCode::CONFLICT);
    }

    #[tokio::test]
    async fn guarded_put_config_accepts_hashes_from_get_for_every_numeric_shape() {
        for case in light_profile_config_hash_cases()["cases"]
            .as_array()
            .expect("fixture cases should be an array")
        {
            let case_name = case["name"].as_str().expect("case should have a name");
            let config: LightProfileConfig = serde_json::from_value(case["config"].clone())
                .unwrap_or_else(|error| panic!("invalid config fixture {case_name}: {error}"));
            let expected_hash = case["sha256"]
                .as_str()
                .expect("case should have an expected hash");
            let state = test_state_with_runtime(
                Arc::new(ThreadRecordingRuntime {
                    calls: Arc::new(Mutex::new(Vec::new())),
                    snapshots: vec![],
                    current_hour: 12.0,
                }),
                &[],
            );
            state
                .lock()
                .unwrap()
                .set_light_profile_config(config.clone());
            let server_instance_id = state.lock().unwrap().server_instance_id.clone();
            let app = api_routes().with_state(state.clone());

            let get_response = app
                .clone()
                .oneshot(
                    Request::builder()
                        .method(HttpMethod::GET)
                        .uri("/api/config?id=rhythm")
                        .body(Body::empty())
                        .unwrap(),
                )
                .await
                .unwrap();
            assert_eq!(get_response.status(), StatusCode::OK, "{case_name}");
            let get_body: serde_json::Value = serde_json::from_slice(
                &to_bytes(get_response.into_body(), usize::MAX)
                    .await
                    .unwrap(),
            )
            .unwrap();
            assert_eq!(get_body, case["config"], "{case_name}");

            let mut candidate = config;
            candidate.max_brightness = candidate.max_brightness.saturating_sub(1);
            let put_response = app
                .oneshot(
                    Request::builder()
                        .method(HttpMethod::PUT)
                        .uri("/api/config?id=rhythm")
                        .header("content-type", "application/json")
                        .header("x-expected-server-instance-id", server_instance_id)
                        .header("x-expected-resource-sha256", expected_hash)
                        .body(Body::from(serde_json::to_vec(&candidate).unwrap()))
                        .unwrap(),
                )
                .await
                .unwrap();

            assert_eq!(
                put_response.status(),
                StatusCode::NO_CONTENT,
                "guarded write rejected GET hash for {case_name}"
            );
            assert_eq!(
                state
                    .lock()
                    .unwrap()
                    .light_profile_config(rhythm_core::RHYTHM_PROFILE_ID)
                    .unwrap()
                    .max_brightness,
                candidate.max_brightness,
                "{case_name}"
            );
        }
    }

    #[tokio::test]
    async fn put_config_apply_true_reapplies_active_profile() {
        let calls = Arc::new(Mutex::new(Vec::new()));
        let runtime: Arc<dyn RuntimeHandle> = Arc::new(ThreadRecordingRuntime {
            calls: calls.clone(),
            snapshots: vec![RoomSnapshot {
                id: "room1".into(),
                name: "Room 1".into(),
                kind: rhythm_core::LightNodeKind::Room,
                parent_id: None,
                rhythm_enabled: true,
                disabled: false,
                time_offset_minutes: 0.0,
                brightness_offset: 0.0,
                soft_off: false,
                mood_active: false,
                standby_enabled: false,
                hard_off: false,
                profile_settings: rhythm_core::RoomProfileSettings::default(),
            }],
            current_hour: 12.0,
        });
        let state = test_state_with_runtime(runtime, &[]);
        let app = api_routes().with_state(state);

        let status = call_json_route(
            app,
            HttpMethod::PUT,
            "/api/config?id=rhythm&apply=true",
            json!({
                "id": "rhythm",
                "name": "Day",
                "curve": { "type": "super-gaussian" },
                "min_brightness": 8,
                "max_brightness": 33,
                "min_color_temp": 1000,
                "max_color_temp": 3000,
                "max_dim_steps": 4
            }),
        )
        .await;

        assert_eq!(status, StatusCode::NO_CONTENT);
        let calls = calls.lock().unwrap();
        assert!(
            calls
                .iter()
                .any(|call| call.starts_with("apply_room_command@")),
            "expected apply_room_command call, saw {:?}",
            *calls
        );
    }

    #[tokio::test]
    async fn absorb_offset_query_id_targets_requested_profile() {
        let calls = Arc::new(Mutex::new(Vec::new()));
        let runtime: Arc<dyn RuntimeHandle> = Arc::new(ThreadRecordingRuntime {
            calls: calls.clone(),
            snapshots: vec![RoomSnapshot {
                id: "room1".into(),
                name: "Room 1".into(),
                kind: rhythm_core::LightNodeKind::Room,
                parent_id: None,
                rhythm_enabled: true,
                disabled: false,
                time_offset_minutes: 15.0,
                brightness_offset: 0.0,
                soft_off: false,
                mood_active: false,
                standby_enabled: false,
                hard_off: false,
                profile_settings: rhythm_core::RoomProfileSettings::default(),
            }],
            current_hour: 8.0,
        });
        let state = test_state_with_runtime(runtime, &[]);
        let mut day_alt = rhythm_core::default_rhythm_profile();
        day_alt.id = "day_alt".into();
        state.lock().unwrap().set_light_profile_config(day_alt);
        let before_day_alt = state
            .lock()
            .unwrap()
            .light_profile_config("day_alt")
            .unwrap()
            .clone();
        let before_rhythm = state
            .lock()
            .unwrap()
            .light_profile_config(rhythm_core::RHYTHM_PROFILE_ID)
            .unwrap()
            .clone();
        let app = api_routes().with_state(state.clone());

        let status = call_json_route(
            app,
            HttpMethod::POST,
            "/api/config/absorb-offset?id=day_alt",
            json!({ "offset_minutes": 30.0 }),
        )
        .await;

        assert_eq!(status, StatusCode::OK);
        let state = state.lock().unwrap();
        assert_ne!(
            state.light_profile_config("day_alt").unwrap(),
            &before_day_alt
        );
        assert_eq!(
            state
                .light_profile_config(rhythm_core::RHYTHM_PROFILE_ID)
                .unwrap(),
            &before_rhythm
        );
        assert!(calls
            .lock()
            .unwrap()
            .iter()
            .any(|call| call == "restore_room_state@http-handler"));
        assert!(!calls
            .lock()
            .unwrap()
            .iter()
            .any(|call| call.starts_with("set_room_time_offset@")));
    }

    #[tokio::test]
    async fn get_state_authoritative_query_reconciles_stale_observed_power() {
        let runtime: Arc<dyn RuntimeHandle> = Arc::new(ThreadRecordingRuntime {
            calls: Arc::new(Mutex::new(Vec::new())),
            snapshots: vec![RoomSnapshot {
                id: "room1".into(),
                name: "Room 1".into(),
                kind: rhythm_core::LightNodeKind::Room,
                parent_id: None,
                rhythm_enabled: true,
                disabled: false,
                time_offset_minutes: 0.0,
                brightness_offset: 0.0,
                soft_off: false,
                mood_active: false,
                standby_enabled: false,
                hard_off: false,
                profile_settings: rhythm_core::RoomProfileSettings::default(),
            }],
            current_hour: 12.0,
        });
        let state = test_state_with_runtime(runtime, &[("room1", true)]);
        let app = api_routes().with_state(state.clone());

        let stale_request = Request::builder()
            .method(HttpMethod::GET)
            .uri("/api/state")
            .body(Body::empty())
            .unwrap();
        let stale_response = app.clone().oneshot(stale_request).await.unwrap();
        assert_eq!(stale_response.status(), StatusCode::OK);
        let stale_body = serde_json::from_slice::<serde_json::Value>(
            &to_bytes(stale_response.into_body(), usize::MAX)
                .await
                .unwrap(),
        )
        .unwrap();
        let stale_room = room_state_json(&stale_body, "room1");
        assert_eq!(stale_room["lights_on"].as_bool(), Some(true));
        assert_eq!(
            stale_room["observed_power"]["source"].as_str(),
            Some("command")
        );

        let fresh_request = Request::builder()
            .method(HttpMethod::GET)
            .uri("/api/state?authoritative=true")
            .body(Body::empty())
            .unwrap();
        let fresh_response = app.oneshot(fresh_request).await.unwrap();
        assert_eq!(fresh_response.status(), StatusCode::OK);
        let fresh_body = serde_json::from_slice::<serde_json::Value>(
            &to_bytes(fresh_response.into_body(), usize::MAX)
                .await
                .unwrap(),
        )
        .unwrap();
        let fresh_room = room_state_json(&fresh_body, "room1");
        assert_eq!(fresh_room["lights_on"].as_bool(), Some(false));
        assert_eq!(
            fresh_room["observed_power"]["lights_on"].as_bool(),
            Some(false)
        );
        assert_eq!(
            fresh_room["observed_power"]["source"].as_str(),
            Some("authoritative_refresh")
        );
        assert_eq!(fresh_room["observed_power"]["fresh"].as_bool(), Some(true));
        assert_eq!(
            state
                .lock()
                .unwrap()
                .room_observed_power
                .get("room1")
                .map(|observed| observed.lights_on),
            Some(false)
        );
    }

    #[tokio::test]
    async fn get_state_authoritative_query_refreshes_inline_when_worker_configured() {
        let runtime: Arc<dyn RuntimeHandle> = Arc::new(ThreadRecordingRuntime {
            calls: Arc::new(Mutex::new(Vec::new())),
            snapshots: vec![RoomSnapshot {
                id: "room1".into(),
                name: "Room 1".into(),
                kind: rhythm_core::LightNodeKind::Room,
                parent_id: None,
                rhythm_enabled: true,
                disabled: false,
                time_offset_minutes: 0.0,
                brightness_offset: 0.0,
                soft_off: false,
                mood_active: false,
                standby_enabled: false,
                hard_off: false,
                profile_settings: rhythm_core::RoomProfileSettings::default(),
            }],
            current_hour: 12.0,
        });
        let state = test_state_with_runtime(runtime, &[("room1", true)]);
        let (tx, rx) = std::sync::mpsc::sync_channel(8);
        state.lock().unwrap().work_tx = Some(tx);
        let app = api_routes().with_state(state.clone());

        let request = Request::builder()
            .method(HttpMethod::GET)
            .uri("/api/state?authoritative=true")
            .body(Body::empty())
            .unwrap();
        let response = app.oneshot(request).await.unwrap();
        assert_eq!(response.status(), StatusCode::OK);
        let body = serde_json::from_slice::<serde_json::Value>(
            &to_bytes(response.into_body(), usize::MAX).await.unwrap(),
        )
        .unwrap();
        let room = room_state_json(&body, "room1");
        assert_eq!(room["lights_on"].as_bool(), Some(false));
        assert_eq!(room["observed_power"]["lights_on"].as_bool(), Some(false));
        assert_eq!(
            room["observed_power"]["source"].as_str(),
            Some("authoritative_refresh")
        );
        assert_eq!(room["observed_power"]["fresh"].as_bool(), Some(true));
        assert_eq!(
            state
                .lock()
                .unwrap()
                .room_observed_power
                .get("room1")
                .map(|observed| observed.lights_on),
            Some(false)
        );
        assert!(matches!(
            rx.try_recv(),
            Err(std::sync::mpsc::TryRecvError::Empty)
        ));
    }

    #[tokio::test]
    async fn set_sleep_profile_runs_on_handler_thread() {
        let calls = Arc::new(Mutex::new(Vec::new()));
        let runtime: Arc<dyn RuntimeHandle> = Arc::new(ThreadRecordingRuntime {
            calls: calls.clone(),
            snapshots: vec![RoomSnapshot {
                id: "room1".into(),
                name: "Room 1".into(),
                kind: rhythm_core::LightNodeKind::Room,
                parent_id: None,
                rhythm_enabled: true,
                disabled: false,
                time_offset_minutes: 0.0,
                brightness_offset: 0.0,
                soft_off: false,
                mood_active: false,
                standby_enabled: false,
                hard_off: false,
                profile_settings: rhythm_core::RoomProfileSettings::default(),
            }],
            current_hour: 12.0,
        });
        let state = test_state_with_runtime(runtime, &[("room1", true)]);
        let app = api_routes().with_state(state);

        let req = Request::builder()
            .method(HttpMethod::PUT)
            .uri("/api/light-profile")
            .header("content-type", "application/json")
            .body(Body::from(r#"{"id":"sleep"}"#))
            .unwrap();
        let status = app.oneshot(req).await.unwrap().status();

        assert_eq!(status, StatusCode::BAD_REQUEST);
        let calls = calls.lock().unwrap();
        assert!(!calls
            .iter()
            .any(|call| call == "set_light_profile@http-handler"));
        assert!(!calls.iter().any(|call| call == "handle_event@http-handler"));
    }

    #[tokio::test]
    async fn set_rhythm_profile_runs_on_handler_thread() {
        let calls = Arc::new(Mutex::new(Vec::new()));
        let runtime: Arc<dyn RuntimeHandle> = Arc::new(ThreadRecordingRuntime {
            calls: calls.clone(),
            snapshots: vec![RoomSnapshot {
                id: "room1".into(),
                name: "Room 1".into(),
                kind: rhythm_core::LightNodeKind::Room,
                parent_id: None,
                rhythm_enabled: true,
                disabled: false,
                time_offset_minutes: 0.0,
                brightness_offset: 0.0,
                soft_off: false,
                mood_active: false,
                standby_enabled: false,
                hard_off: false,
                profile_settings: rhythm_core::RoomProfileSettings::default(),
            }],
            current_hour: 12.0,
        });
        let state = test_state_with_runtime(runtime, &[("room1", true)]);
        let app = api_routes().with_state(state);

        let req = Request::builder()
            .method(HttpMethod::PUT)
            .uri("/api/light-profile")
            .header("content-type", "application/json")
            .body(Body::from(r#"{"id":"rhythm"}"#))
            .unwrap();
        let status = app.oneshot(req).await.unwrap().status();

        assert_eq!(status, StatusCode::BAD_REQUEST);
        let calls = calls.lock().unwrap();
        assert!(!calls
            .iter()
            .any(|call| call == "set_light_profile@http-handler"));
        assert!(!calls.iter().any(|call| call == "handle_event@http-handler"));
    }
}
