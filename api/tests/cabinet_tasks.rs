//! Tests d'intégration : `/v1/cabinet/tasks` — CRUD des tâches internes du
//! cabinet + notification à l'assigné (#7211), et son raccourci
//! `POST /v1/appointments/:id/tasks`.

use axum::{
    body::Body,
    http::{Request, StatusCode},
};
use jsonwebtoken::{encode, EncodingKey, Header};
use serde_json::json;
use sqlx::{PgPool, Row};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};
use tower::ServiceExt;
use uuid::Uuid;

use nubia_api::{app, AppState, StubMailer};

const JWT_SECRET: &str = "test-secret-cabinet-tasks";

fn db_available() -> bool {
    std::env::var("APP_DATABASE_URL").is_ok() && std::env::var("DATABASE_URL").is_ok()
}

async fn owner_pool() -> PgPool {
    let url = std::env::var("DATABASE_URL")
        .unwrap_or_else(|_| "postgres://nubia_owner@localhost:5432/nubia".into());
    PgPool::connect(&url).await.unwrap()
}

async fn app_pool() -> PgPool {
    let url = std::env::var("APP_DATABASE_URL")
        .unwrap_or_else(|_| "postgres://nubia_app@localhost:5432/nubia".into());
    PgPool::connect(&url).await.unwrap()
}

fn state_with(db: PgPool) -> AppState {
    AppState {
        db,
        jwt_secret: JWT_SECRET.to_string(),
        mailer: Arc::new(StubMailer),
    }
}

fn exp() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs()
        + 900
}

fn make_pro_token(sub: Uuid, cabinet_id: Uuid, role: &str) -> String {
    encode(
        &Header::default(),
        &json!({
            "sub": sub,
            "kind": "pro",
            "cabinet_id": cabinet_id,
            "role": role,
            "exp": exp(),
        }),
        &EncodingKey::from_secret(JWT_SECRET.as_bytes()),
    )
    .unwrap()
}

fn make_patient_token(sub: Uuid, account_id: Uuid) -> String {
    encode(
        &Header::default(),
        &json!({
            "sub": sub,
            "kind": "patient",
            "account_id": account_id,
            "exp": exp(),
        }),
        &EncodingKey::from_secret(JWT_SECRET.as_bytes()),
    )
    .unwrap()
}

struct Fixture {
    cabinet_id: Uuid,
    /// Secrétaire — crée les tâches.
    secretary_id: Uuid,
    /// Praticien — assigné des tâches.
    assignee_id: Uuid,
    patient_id: Uuid,
    appointment_id: Uuid,
}

async fn seed(db: &PgPool) -> Fixture {
    let cabinet_id = Uuid::new_v4();
    let secretary_id = Uuid::new_v4();
    let assignee_id = Uuid::new_v4();
    let prac_id = Uuid::new_v4();
    let patient_id = Uuid::new_v4();
    let appointment_id = Uuid::new_v4();

    for (user_id, tag) in [(secretary_id, "sec"), (assignee_id, "prac")] {
        sqlx::query(
            "INSERT INTO app_user (id, email, password_hash, kind, first_name, last_name) \
             VALUES ($1, $2, 'hash', 'pro', $3, $4)",
        )
        .bind(user_id)
        .bind(format!("task-{tag}+{user_id}@nubia.test"))
        .bind("Jean")
        .bind("Dupont")
        .execute(db)
        .await
        .unwrap();
    }

    let mut tx = db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO cabinet (id, raison_sociale, specialite) \
         VALUES ($1, 'Cabinet Tasks Test', 'dentaire')",
    )
    .bind(cabinet_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO cabinet_membership (cabinet_id, user_id, role) VALUES ($1, $2, 'secretary')",
    )
    .bind(cabinet_id)
    .bind(secretary_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO cabinet_membership (cabinet_id, user_id, role) VALUES ($1, $2, 'practitioner')",
    )
    .bind(cabinet_id)
    .bind(assignee_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    sqlx::query("INSERT INTO practitioner (id, cabinet_id, user_id) VALUES ($1, $2, $3)")
        .bind(prac_id)
        .bind(cabinet_id)
        .bind(assignee_id)
        .execute(&mut *tx)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO patient (id, cabinet_id, first_name, last_name) \
         VALUES ($1, $2, 'Patient', 'Task')",
    )
    .bind(patient_id)
    .bind(cabinet_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO appointment \
         (id, cabinet_id, patient_id, practitioner_id, starts_at, ends_at, status, motif) \
         VALUES ($1, $2, $3, $4, now() + interval '1 day', \
                  now() + interval '1 day 30 minutes', 'confirmed', 'contrôle')",
    )
    .bind(appointment_id)
    .bind(cabinet_id)
    .bind(patient_id)
    .bind(prac_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    tx.commit().await.unwrap();

    Fixture {
        cabinet_id,
        secretary_id,
        assignee_id,
        patient_id,
        appointment_id,
    }
}

async fn cleanup(db: &PgPool, f: &Fixture) {
    let mut tx = db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(f.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM cabinet_task WHERE cabinet_id = $1")
        .bind(f.cabinet_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM appointment WHERE cabinet_id = $1")
        .bind(f.cabinet_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM practitioner WHERE cabinet_id = $1")
        .bind(f.cabinet_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM patient WHERE cabinet_id = $1")
        .bind(f.cabinet_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM cabinet_membership WHERE cabinet_id = $1")
        .bind(f.cabinet_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM cabinet WHERE id = $1")
        .bind(f.cabinet_id)
        .execute(&mut *tx)
        .await
        .ok();
    tx.commit().await.ok();

    for user_id in [f.secretary_id, f.assignee_id] {
        sqlx::query("DELETE FROM notification WHERE app_user_id = $1")
            .bind(user_id)
            .execute(db)
            .await
            .ok();
        sqlx::query("DELETE FROM app_user WHERE id = $1")
            .bind(user_id)
            .execute(db)
            .await
            .ok();
    }
}

async fn call(
    state: AppState,
    method: &str,
    uri: &str,
    token: &str,
    body: Option<serde_json::Value>,
) -> (StatusCode, serde_json::Value) {
    let mut builder = Request::builder()
        .method(method)
        .uri(uri)
        .header("Authorization", format!("Bearer {token}"));
    let body = match body {
        Some(v) => {
            builder = builder.header("Content-Type", "application/json");
            Body::from(v.to_string())
        }
        None => Body::empty(),
    };
    let response = app(state)
        .oneshot(builder.body(body).unwrap())
        .await
        .unwrap();
    let status = response.status();
    let bytes = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let value = serde_json::from_slice(&bytes).unwrap_or(serde_json::Value::Null);
    (status, value)
}

// ── Création + notification à l'assigné ──────────────────────────────────

#[tokio::test]
async fn create_task_with_assignee_notifies_and_appears_in_list() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_pro_token(f.secretary_id, f.cabinet_id, "secretary");

    let (status, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/tasks",
        &token,
        Some(json!({
            "title": "Préparer le dossier",
            "assignee_user_id": f.assignee_id,
            "patient_id": f.patient_id,
        })),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);
    let task_id = created["id"].as_str().unwrap().to_string();

    // L'assigné a bien reçu une notification in-app `task_assigned`.
    let notif_count: i64 = sqlx::query(
        "SELECT count(*) AS n FROM notification WHERE app_user_id = $1 AND kind = 'task_assigned'",
    )
    .bind(f.assignee_id)
    .fetch_one(&db)
    .await
    .unwrap()
    .try_get("n")
    .unwrap();
    assert_eq!(notif_count, 1, "l'assigné doit recevoir une notification");

    let (status, list) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/tasks",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let items = list.as_array().unwrap();
    let item = items
        .iter()
        .find(|t| t["id"] == task_id)
        .expect("tâche présente dans la liste");
    assert_eq!(item["title"], "Préparer le dossier");
    assert_eq!(item["status"], "open");
    assert_eq!(item["assignee_user_id"], f.assignee_id.to_string());

    cleanup(&db, &f).await;
}

// ── Filtre par assignee_id / statut ───────────────────────────────────────

#[tokio::test]
async fn list_filters_by_assignee_and_status() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_pro_token(f.secretary_id, f.cabinet_id, "secretary");

    let (_, unassigned) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/tasks",
        &token,
        Some(json!({ "title": "Tâche sans assigné" })),
    )
    .await;
    let unassigned_id = unassigned["id"].as_str().unwrap().to_string();

    let (_, assigned) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/tasks",
        &token,
        Some(json!({
            "title": "Tâche assignée",
            "assignee_user_id": f.assignee_id,
        })),
    )
    .await;
    let assigned_id = assigned["id"].as_str().unwrap().to_string();

    let (status, filtered) = call(
        state_with(app_pool().await),
        "GET",
        &format!("/v1/cabinet/tasks?assignee_id={}", f.assignee_id),
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let ids: Vec<String> = filtered
        .as_array()
        .unwrap()
        .iter()
        .map(|t| t["id"].as_str().unwrap().to_string())
        .collect();
    assert!(ids.contains(&assigned_id));
    assert!(!ids.contains(&unassigned_id));

    let (status, _) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/tasks?status=bogus",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);

    cleanup(&db, &f).await;
}

// ── PATCH puis clôture ────────────────────────────────────────────────────

#[tokio::test]
async fn patch_then_complete_transitions_status() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_pro_token(f.secretary_id, f.cabinet_id, "secretary");

    let (_, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/tasks",
        &token,
        Some(json!({ "title": "Rappeler le labo" })),
    )
    .await;
    let task_id = created["id"].as_str().unwrap().to_string();

    let (status, patched) = call(
        state_with(app_pool().await),
        "PATCH",
        &format!("/v1/cabinet/tasks/{task_id}"),
        &token,
        Some(json!({ "assignee_user_id": f.assignee_id, "due_date": "2026-10-01" })),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(patched["status"], "open");

    let (status, completed) = call(
        state_with(app_pool().await),
        "POST",
        &format!("/v1/cabinet/tasks/{task_id}/complete"),
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(completed["status"], "done");

    // Une tâche déjà close ne peut pas être re-close → 409.
    let (status, resp) = call(
        state_with(app_pool().await),
        "POST",
        &format!("/v1/cabinet/tasks/{task_id}/complete"),
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT);
    assert_eq!(resp["code"], "invalid_status");

    let (status, list) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/tasks?status=done",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let item = list
        .as_array()
        .unwrap()
        .iter()
        .find(|t| t["id"] == task_id)
        .expect("tâche close présente dans le filtre status=done");
    assert_eq!(item["due_date"], "2026-10-01");
    assert!(item["done_at"].is_string());

    cleanup(&db, &f).await;
}

// ── Raccourci POST /v1/appointments/:id/tasks ─────────────────────────────

#[tokio::test]
async fn create_from_appointment_prefills_patient_and_appointment() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_pro_token(f.secretary_id, f.cabinet_id, "secretary");

    let (status, created) = call(
        state_with(app_pool().await),
        "POST",
        &format!("/v1/appointments/{}/tasks", f.appointment_id),
        &token,
        Some(json!({
            "title": "Prépare le guide chirurgical",
            "assignee_user_id": f.assignee_id,
        })),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);
    let task_id = created["id"].as_str().unwrap().to_string();

    let (status, list) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/tasks",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let item = list
        .as_array()
        .unwrap()
        .iter()
        .find(|t| t["id"] == task_id)
        .expect("tâche créée depuis le RDV");
    assert_eq!(item["patient_id"], f.patient_id.to_string());
    assert_eq!(item["appointment_id"], f.appointment_id.to_string());

    cleanup(&db, &f).await;
}

// ── RBAC : un patient n'accède pas aux tâches du cabinet ──────────────────

#[tokio::test]
async fn patient_token_forbidden() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_patient_token(Uuid::new_v4(), Uuid::new_v4());

    let (status, _) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/tasks",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN);

    let (status, _) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/tasks",
        &token,
        Some(json!({ "title": "Interdit" })),
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN);

    cleanup(&db, &f).await;
}

// ── Validation : titre vide → 422, assigné hors cabinet → 404 ────────────

#[tokio::test]
async fn blank_title_returns_422_and_foreign_assignee_returns_404() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_pro_token(f.secretary_id, f.cabinet_id, "secretary");

    let (status, _) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/tasks",
        &token,
        Some(json!({ "title": "   " })),
    )
    .await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);

    let (status, _) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/tasks",
        &token,
        Some(json!({
            "title": "Assigné inconnu",
            "assignee_user_id": Uuid::new_v4(),
        })),
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);

    cleanup(&db, &f).await;
}

// ── Validation : title/description bornés en haut (#7344) ────────────────

#[tokio::test]
async fn oversized_title_and_description_return_422() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_pro_token(f.secretary_id, f.cabinet_id, "secretary");

    let (status, _) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/tasks",
        &token,
        Some(json!({ "title": "T".repeat(20_000) })),
    )
    .await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);

    let (status, _) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/tasks",
        &token,
        Some(json!({
            "title": "Tâche normale",
            "description": "D".repeat(100_000),
        })),
    )
    .await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);

    cleanup(&db, &f).await;
}

// ── PATCH ne doit pas contourner la garde de statut de complete (#7344) ──

#[tokio::test]
async fn patch_cannot_resurrect_done_or_cancelled_task() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_pro_token(f.secretary_id, f.cabinet_id, "secretary");

    let (_, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/tasks",
        &token,
        Some(json!({ "title": "Tâche QA R82 nominale" })),
    )
    .await;
    let task_id = created["id"].as_str().unwrap().to_string();

    let (status, completed) = call(
        state_with(app_pool().await),
        "POST",
        &format!("/v1/cabinet/tasks/{task_id}/complete"),
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(completed["status"], "done");

    // `done` → `open` via PATCH : pas de résurrection.
    let (status, _) = call(
        state_with(app_pool().await),
        "PATCH",
        &format!("/v1/cabinet/tasks/{task_id}"),
        &token,
        Some(json!({ "status": "open" })),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT);

    // `done` → `cancelled` via PATCH : bloqué, tâche déjà dans un état terminal.
    let (status, _) = call(
        state_with(app_pool().await),
        "PATCH",
        &format!("/v1/cabinet/tasks/{task_id}"),
        &token,
        Some(json!({ "status": "cancelled" })),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT);

    // Sur une tâche `open` puis annulée, `cancelled` → `done` via PATCH doit
    // être refusé comme le serait `POST .../complete` (409 sur cette même
    // transition, cf. corps de l'issue #7344).
    let (_, created2) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/tasks",
        &token,
        Some(json!({ "title": "Tâche QA R82 annulée" })),
    )
    .await;
    let task_id2 = created2["id"].as_str().unwrap().to_string();

    let (status, cancelled) = call(
        state_with(app_pool().await),
        "PATCH",
        &format!("/v1/cabinet/tasks/{task_id2}"),
        &token,
        Some(json!({ "status": "cancelled" })),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(cancelled["status"], "cancelled");

    let (status, complete_resp) = call(
        state_with(app_pool().await),
        "POST",
        &format!("/v1/cabinet/tasks/{task_id2}/complete"),
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT);
    assert_eq!(complete_resp["code"], "invalid_status");

    let (status, patch_resp) = call(
        state_with(app_pool().await),
        "PATCH",
        &format!("/v1/cabinet/tasks/{task_id2}"),
        &token,
        Some(json!({ "status": "done" })),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::CONFLICT,
        "PATCH ne doit pas accepter une transition que /complete refuse"
    );
    assert_eq!(patch_resp["code"], "invalid_status");

    cleanup(&db, &f).await;
}

// ── due_date en format année étendue rejetée, comme compliance-items (#7799) ──

#[tokio::test]
async fn create_and_patch_reject_extended_year_due_date() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_pro_token(f.secretary_id, f.cabinet_id, "secretary");

    // `chrono` accepte le format année étendue `+AAAAAA-MM-JJ` (calendrier
    // grégorien proleptique) sans erreur de parsing — seule la borne
    // applicative (partagée avec `compliance-items`, #7656/#7799) le rejette.
    let (status, resp) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/tasks",
        &token,
        Some(json!({ "title": "Tâche", "due_date": "+010000-01-01" })),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::UNPROCESSABLE_ENTITY,
        "une due_date en année étendue doit être rejetée à la création : {resp}"
    );

    let (status, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/tasks",
        &token,
        Some(json!({ "title": "Tâche" })),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);
    let task_id = created["id"].as_str().unwrap().to_string();

    let (status, resp) = call(
        state_with(app_pool().await),
        "PATCH",
        &format!("/v1/cabinet/tasks/{task_id}"),
        &token,
        Some(json!({ "due_date": "+010000-01-01" })),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::UNPROCESSABLE_ENTITY,
        "une due_date en année étendue doit être rejetée en PATCH : {resp}"
    );

    cleanup(&db, &f).await;
}

// ── due_date hors de la fenêtre métier ±366j, comme staff_leave/provider_unavailability (#8187) ──

#[tokio::test]
async fn create_rejects_due_date_beyond_business_horizon() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_pro_token(f.secretary_id, f.cabinet_id, "secretary");

    // `validate_due_date` seul ne bornait que le *format* (1900-9999) : une
    // échéance en l'an 9999, valide au format, traversait quand même (#8187).
    let (status, resp) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/tasks",
        &token,
        Some(json!({ "title": "Tâche", "due_date": "9999-01-01" })),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::UNPROCESSABLE_ENTITY,
        "une due_date hors de l'horizon métier doit être rejetée à la création : {resp}"
    );

    let (status, resp) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/tasks",
        &token,
        Some(json!({ "title": "Tâche", "due_date": "1200-01-01" })),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::UNPROCESSABLE_ENTITY,
        "une due_date trop ancienne doit être rejetée à la création : {resp}"
    );

    cleanup(&db, &f).await;
}

// ── Tests (#8919) : GET /v1/cabinet/tasks borne via limit/offset ───────────
//
// Jusqu'ici l'endpoint n'avait aucun extracteur de pagination et rendait
// systématiquement la liste entière du cabinet (200), sans aucun signal — à
// la différence des jumeaux déjà corrigés (`cabinet_quotes`,
// `cabinet/lab-work-orders`, #8830/#8908).

#[tokio::test]
async fn list_limit_and_offset_paginate_by_due_date() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_pro_token(f.secretary_id, f.cabinet_id, "secretary");

    let mut task_ids = Vec::new();
    for (title, due_date) in [
        ("Tâche Un", "2026-12-10"),
        ("Tâche Deux", "2026-12-11"),
        ("Tâche Trois", "2026-12-12"),
    ] {
        let (status, created) = call(
            state_with(app_pool().await),
            "POST",
            "/v1/cabinet/tasks",
            &token,
            Some(json!({ "title": title, "due_date": due_date })),
        )
        .await;
        assert_eq!(status, StatusCode::CREATED);
        task_ids.push(created["id"].as_str().unwrap().to_string());
    }

    let (status, page1) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/tasks?limit=1",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let data1 = page1.as_array().unwrap();
    assert_eq!(data1.len(), 1, "?limit=1 doit borner à 1 élément : {page1}");
    assert_eq!(
        data1[0]["id"],
        json!(task_ids[0]),
        "échéance la plus proche d'abord"
    );

    let (status, page2) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/tasks?limit=1&offset=1",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let data2 = page2.as_array().unwrap();
    assert_eq!(data2.len(), 1, "?limit=1&offset=1 : {page2}");
    assert_eq!(data2[0]["id"], json!(task_ids[1]));

    let (status, all) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/tasks",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(
        all.as_array().unwrap().len(),
        3,
        "sans limit/offset, défaut 200 doit toujours couvrir les 3 tâches : {all}"
    );

    cleanup(&db, &f).await;
}

#[tokio::test]
async fn list_page_param_variants_return_400() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_pro_token(f.secretary_id, f.cabinet_id, "secretary");

    for (query, expected_param) in [
        ("page=2", "page"),
        ("per_page=2", "per_page"),
        ("perPage=2", "perPage"),
        ("pageSize=2", "pageSize"),
    ] {
        let (status, resp) = call(
            state_with(app_pool().await),
            "GET",
            &format!("/v1/cabinet/tasks?{query}"),
            &token,
            None,
        )
        .await;
        assert_eq!(status, StatusCode::BAD_REQUEST, "query: {query} : {resp}");
        assert_eq!(
            resp["code"], "unsupported_pagination_param",
            "query: {query}"
        );
        assert!(
            resp["message"]
                .as_str()
                .unwrap()
                .contains(&format!("`{expected_param}`")),
            "query: {query}, message: {}",
            resp["message"]
        );
    }

    cleanup(&db, &f).await;
}
