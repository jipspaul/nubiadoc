//! Tests d'intégration : bons de travaux prothétiques (#4148)
//! - GET/POST /v1/cabinet/lab-work-orders
//! - PATCH /v1/cabinet/lab-work-orders/{id}
//! - POST /v1/cabinet/lab-work-orders/{id}/relaunch (#8694)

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

const JWT_SECRET: &str = "test-secret-lab-work-orders";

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

fn make_practitioner_token(sub: Uuid, cabinet_id: Uuid) -> String {
    let exp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs()
        + 900;
    encode(
        &Header::default(),
        &json!({
            "sub": sub,
            "kind": "pro",
            "cabinet_id": cabinet_id,
            "role": "practitioner",
            "exp": exp
        }),
        &EncodingKey::from_secret(JWT_SECRET.as_bytes()),
    )
    .unwrap()
}

struct Fixture {
    cabinet_id: Uuid,
    user_id: Uuid,
    patient_id: Uuid,
    prac_id: Uuid,
}

async fn seed(db: &PgPool) -> Fixture {
    let cabinet_id = Uuid::new_v4();
    let user_id = Uuid::new_v4();
    let prac_id = Uuid::new_v4();
    let patient_id = Uuid::new_v4();

    sqlx::query(
        "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'pro')",
    )
    .bind(user_id)
    .bind(format!("labwork+{user_id}@nubia.test"))
    .execute(db)
    .await
    .unwrap();

    let mut tx = db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO cabinet (id, raison_sociale, specialite) \
         VALUES ($1, 'Cabinet LabWork Test', 'dentaire')",
    )
    .bind(cabinet_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    sqlx::query("INSERT INTO practitioner (id, cabinet_id, user_id) VALUES ($1, $2, $3)")
        .bind(prac_id)
        .bind(cabinet_id)
        .bind(user_id)
        .execute(&mut *tx)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO patient (id, cabinet_id, first_name, last_name) \
         VALUES ($1, $2, 'Patient', 'LabWork')",
    )
    .bind(patient_id)
    .bind(cabinet_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    // Appointment passé : le praticien a consulté ce patient (garde §14, #4414).
    sqlx::query(
        "INSERT INTO appointment \
         (id, cabinet_id, patient_id, practitioner_id, starts_at, ends_at, status, motif) \
         VALUES ($1, $2, $3, $4, now() - interval '1 hour', now(), 'done', 'contrôle')",
    )
    .bind(Uuid::new_v4())
    .bind(cabinet_id)
    .bind(patient_id)
    .bind(prac_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    tx.commit().await.unwrap();

    Fixture {
        cabinet_id,
        user_id,
        patient_id,
        prac_id,
    }
}

async fn cleanup(db: &PgPool, f: &Fixture) {
    let mut tx = db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(f.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM lab_work_order WHERE cabinet_id = $1")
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
    sqlx::query("DELETE FROM cabinet WHERE id = $1")
        .bind(f.cabinet_id)
        .execute(&mut *tx)
        .await
        .ok();
    tx.commit().await.ok();
    sqlx::query("DELETE FROM app_user WHERE id = $1")
        .bind(f.user_id)
        .execute(db)
        .await
        .ok();
}

fn state_with(db: PgPool) -> AppState {
    AppState {
        db,
        jwt_secret: JWT_SECRET.to_string(),
        mailer: Arc::new(StubMailer),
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

// ── Test 1 : sent → returned (saute try_in) réussit ──────────────────────────

#[tokio::test]
async fn transition_sent_to_returned_succeeds() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let (status, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "Labo Dentaire Alpha",
            "purchase_price_cents": 15000
        })),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);
    let order_id = created["order_id"].as_str().unwrap().to_string();

    let (status, resp) = call(
        state_with(app_pool().await),
        "PATCH",
        &format!("/v1/cabinet/lab-work-orders/{order_id}"),
        &token,
        Some(json!({"status": "returned"})),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(resp["status"], "returned");

    let (status, list) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/lab-work-orders",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let orders = list.as_array().unwrap();
    assert_eq!(orders.len(), 1);
    assert_eq!(orders[0]["status"], "returned");

    cleanup(&db, &f).await;
}

// ── Test 2 : fitted → sent (retour arrière) → 409 invalid_status ────────────

#[tokio::test]
async fn backward_transition_returns_409() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let (_, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "Labo Dentaire Beta",
            "purchase_price_cents": 20000
        })),
    )
    .await;
    let order_id = created["order_id"].as_str().unwrap().to_string();

    let (status, _) = call(
        state_with(app_pool().await),
        "PATCH",
        &format!("/v1/cabinet/lab-work-orders/{order_id}"),
        &token,
        Some(json!({"status": "fitted"})),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::OK,
        "sent → fitted (saut direct) doit réussir"
    );

    let (status, resp) = call(
        state_with(app_pool().await),
        "PATCH",
        &format!("/v1/cabinet/lab-work-orders/{order_id}"),
        &token,
        Some(json!({"status": "sent"})),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT);
    assert_eq!(resp["code"], "invalid_status");

    cleanup(&db, &f).await;
}

// ── Test 3 : prix d'achat manquant → 422 ─────────────────────────────────────

#[tokio::test]
async fn missing_purchase_price_returns_422() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let (status, _) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "Labo sans prix"
        })),
    )
    .await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);

    cleanup(&db, &f).await;
}

// ── Test : purchase_price_cents hors borne haute → 422 (#8495) ─────────────

#[tokio::test]
async fn purchase_price_above_max_returns_422() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let (status, _) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "QA-R161 Labo borne",
            "purchase_price_cents": i32::MAX
        })),
    )
    .await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);

    cleanup(&db, &f).await;
}

// ── Test : lab_name hors borne haute → 422 (#8776) ──────────────────────────

#[tokio::test]
async fn lab_name_above_max_len_returns_422() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let (status, _) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "A".repeat(201),
            "purchase_price_cents": 1000
        })),
    )
    .await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);

    cleanup(&db, &f).await;
}

// ── Test : appointment_id d'un AUTRE patient du cabinet → 404 (#4353) ───────

#[tokio::test]
async fn create_with_appointment_of_another_patient_returns_404() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let other_patient_id = Uuid::new_v4();
    let other_appointment_id = Uuid::new_v4();
    let prac_user_id = Uuid::new_v4();
    let prac_id = Uuid::new_v4();
    sqlx::query(
        "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'pro')",
    )
    .bind(prac_user_id)
    .bind(format!("labwork-prac+{prac_user_id}@nubia.test"))
    .execute(&db)
    .await
    .unwrap();
    {
        let mut tx = db.begin().await.unwrap();
        sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
            .bind(f.cabinet_id.to_string())
            .execute(&mut *tx)
            .await
            .unwrap();
        sqlx::query(
            "INSERT INTO patient (id, cabinet_id, first_name, last_name) \
             VALUES ($1, $2, 'Autre', 'Patient')",
        )
        .bind(other_patient_id)
        .bind(f.cabinet_id)
        .execute(&mut *tx)
        .await
        .unwrap();
        sqlx::query("INSERT INTO practitioner (id, cabinet_id, user_id) VALUES ($1, $2, $3)")
            .bind(prac_id)
            .bind(f.cabinet_id)
            .bind(prac_user_id)
            .execute(&mut *tx)
            .await
            .unwrap();
        sqlx::query(
            "INSERT INTO appointment \
             (id, cabinet_id, patient_id, practitioner_id, starts_at, ends_at, status) \
             VALUES ($1, $2, $3, $4, now() + interval '1 day', \
                      now() + interval '1 day 30 minutes', 'confirmed')",
        )
        .bind(other_appointment_id)
        .bind(f.cabinet_id)
        .bind(other_patient_id)
        .bind(prac_id)
        .execute(&mut *tx)
        .await
        .unwrap();
        tx.commit().await.unwrap();
    }

    let (status, _) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "appointment_id": other_appointment_id,
            "lab_name": "QA Lab CrossPatient",
            "purchase_price_cents": 12000
        })),
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);

    let count: i64 =
        sqlx::query_scalar("SELECT count(*) FROM lab_work_order WHERE cabinet_id = $1")
            .bind(f.cabinet_id)
            .fetch_one(&db)
            .await
            .unwrap();
    assert_eq!(count, 0, "aucun bon créé");

    {
        let mut tx = db.begin().await.unwrap();
        sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
            .bind(f.cabinet_id.to_string())
            .execute(&mut *tx)
            .await
            .unwrap();
        sqlx::query("DELETE FROM appointment WHERE id = $1")
            .bind(other_appointment_id)
            .execute(&mut *tx)
            .await
            .ok();
        sqlx::query("DELETE FROM practitioner WHERE id = $1")
            .bind(prac_id)
            .execute(&mut *tx)
            .await
            .ok();
        sqlx::query("DELETE FROM patient WHERE id = $1")
            .bind(other_patient_id)
            .execute(&mut *tx)
            .await
            .ok();
        tx.commit().await.unwrap();
    }
    sqlx::query("DELETE FROM app_user WHERE id = $1")
        .bind(prac_user_id)
        .execute(&db)
        .await
        .ok();

    cleanup(&db, &f).await;
}

/// Insère un RDV de pose (`status = 'confirmed'`) décalé de `offset_interval`
/// (ex. `"1 day"`) par rapport à maintenant, pour tester la fenêtre
/// aujourd'hui/demain de `GET /v1/cabinet/lab-work-orders/today` (#7208).
async fn insert_appointment_at_offset(db: &PgPool, f: &Fixture, offset_interval: &str) -> Uuid {
    let appointment_id = Uuid::new_v4();
    let mut tx = db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(f.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO appointment \
         (id, cabinet_id, patient_id, practitioner_id, starts_at, ends_at, status, motif) \
         VALUES ($1, $2, $3, $4, now() + $5::interval, \
                  now() + $5::interval + interval '30 minutes', 'confirmed', 'pose prothèse')",
    )
    .bind(appointment_id)
    .bind(f.cabinet_id)
    .bind(f.patient_id)
    .bind(f.prac_id)
    .bind(offset_interval)
    .execute(&mut *tx)
    .await
    .unwrap();
    tx.commit().await.unwrap();
    appointment_id
}

// ── Test (#7208) : `today` renvoie les bons dont le RDV de pose est demain,
// exclut ceux d'aujourd'hui+2j et ceux sans appointment_id ─────────────────

#[tokio::test]
async fn today_lists_orders_with_appointment_tomorrow_only() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let tomorrow_appointment_id = insert_appointment_at_offset(&db, &f, "1 day").await;
    let far_appointment_id = insert_appointment_at_offset(&db, &f, "3 days").await;

    let (status, _tomorrow_created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "appointment_id": tomorrow_appointment_id,
            "lab_name": "Labo Dentaire Demain",
            "purchase_price_cents": 9000
        })),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);

    let (status, _far_created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "appointment_id": far_appointment_id,
            "lab_name": "Labo Dentaire Trop Loin",
            "purchase_price_cents": 9500
        })),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);

    let (status, _no_appointment_created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "Labo Dentaire Sans RDV",
            "purchase_price_cents": 7000
        })),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);

    let (status, today_list) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/lab-work-orders/today",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let orders = today_list.as_array().unwrap();
    assert_eq!(orders.len(), 1, "orders={orders:?}");
    assert_eq!(orders[0]["lab_name"], "Labo Dentaire Demain");
    assert_eq!(
        orders[0]["appointment_id"],
        tomorrow_appointment_id.to_string()
    );
    assert!(orders[0]["appointment_starts_at"].as_str().is_some());
    assert_eq!(orders[0]["status"], "sent");

    cleanup(&db, &f).await;
}

// ── Test (#7208) : PATCH shipped/received horodate shipped_at/received_at ──

#[tokio::test]
async fn patch_shipped_then_received_stamps_timestamps() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let (_, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "Labo Dentaire Delta",
            "purchase_price_cents": 11000
        })),
    )
    .await;
    let order_id = created["order_id"].as_str().unwrap().to_string();
    let order_uuid = Uuid::parse_str(&order_id).unwrap();

    let (status, resp) = call(
        state_with(app_pool().await),
        "PATCH",
        &format!("/v1/cabinet/lab-work-orders/{order_id}"),
        &token,
        Some(json!({"status": "shipped"})),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(resp["status"], "shipped");

    let row = sqlx::query("SELECT shipped_at, received_at FROM lab_work_order WHERE id = $1")
        .bind(order_uuid)
        .fetch_one(&db)
        .await
        .unwrap();
    let shipped_at: Option<chrono::DateTime<chrono::Utc>> = row.try_get("shipped_at").unwrap();
    let received_at: Option<chrono::DateTime<chrono::Utc>> = row.try_get("received_at").unwrap();
    assert!(shipped_at.is_some(), "shipped_at doit être horodaté");
    assert!(received_at.is_none(), "received_at pas encore posé");

    let (status, resp) = call(
        state_with(app_pool().await),
        "PATCH",
        &format!("/v1/cabinet/lab-work-orders/{order_id}"),
        &token,
        Some(json!({"status": "received"})),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(resp["status"], "received");

    let row = sqlx::query("SELECT received_at FROM lab_work_order WHERE id = $1")
        .bind(order_uuid)
        .fetch_one(&db)
        .await
        .unwrap();
    let received_at: Option<chrono::DateTime<chrono::Utc>> = row.try_get("received_at").unwrap();
    assert!(received_at.is_some(), "received_at doit être horodaté");

    cleanup(&db, &f).await;
}

// ── Test (#6878) : PATCH fitted horodate fitted_at, exposé par GET list ────

#[tokio::test]
async fn patch_to_fitted_stamps_fitted_at_and_list_exposes_it() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let (_, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "Labo Dentaire Pose",
            "purchase_price_cents": 9000
        })),
    )
    .await;
    let order_id = created["order_id"].as_str().unwrap().to_string();
    let order_uuid = Uuid::parse_str(&order_id).unwrap();

    let (status, resp) = call(
        state_with(app_pool().await),
        "PATCH",
        &format!("/v1/cabinet/lab-work-orders/{order_id}"),
        &token,
        Some(json!({"status": "fitted"})),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(resp["status"], "fitted");

    let row = sqlx::query("SELECT fitted_at FROM lab_work_order WHERE id = $1")
        .bind(order_uuid)
        .fetch_one(&db)
        .await
        .unwrap();
    let fitted_at: Option<chrono::DateTime<chrono::Utc>> = row.try_get("fitted_at").unwrap();
    assert!(fitted_at.is_some(), "fitted_at doit être horodaté");

    let (_, orders) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/lab-work-orders",
        &token,
        None,
    )
    .await;
    let order = orders
        .as_array()
        .unwrap()
        .iter()
        .find(|o| o["id"] == order_id)
        .unwrap();
    assert!(
        order["fitted_at"].as_str().is_some(),
        "GET list doit exposer fitted_at pour un bon posé"
    );

    cleanup(&db, &f).await;
}

/// Ajoute un second praticien au cabinet, SANS aucun `appointment` avec le
/// patient (pour tester la garde §14, #4414). Retourne son `user_id`.
async fn insert_practitioner_without_care_relationship(db: &PgPool, cabinet_id: Uuid) -> Uuid {
    let user_id = Uuid::new_v4();
    let prac_id = Uuid::new_v4();

    sqlx::query(
        "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'pro')",
    )
    .bind(user_id)
    .bind(format!("labwork-norel+{user_id}@nubia.test"))
    .execute(db)
    .await
    .unwrap();

    let mut tx = db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .unwrap();
    sqlx::query("INSERT INTO practitioner (id, cabinet_id, user_id) VALUES ($1, $2, $3)")
        .bind(prac_id)
        .bind(cabinet_id)
        .bind(user_id)
        .execute(&mut *tx)
        .await
        .unwrap();
    tx.commit().await.unwrap();

    user_id
}

// ── Test (#4414) : praticien sans relation de soin avec le patient → 403 ────

#[tokio::test]
async fn create_no_care_relationship_returns_403() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let other_user_id = insert_practitioner_without_care_relationship(&db, f.cabinet_id).await;
    let token = make_practitioner_token(other_user_id, f.cabinet_id);

    let (status, _) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "Labo sans relation",
            "purchase_price_cents": 5000
        })),
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN);

    cleanup(&db, &f).await;
    sqlx::query("DELETE FROM app_user WHERE id = $1")
        .bind(other_user_id)
        .execute(&db)
        .await
        .ok();
}

// ── Test (#6673) : GET liste sans relation de soin → bon absent, pas 500 ────
//
// Le correctif #4414 n'avait posé la garde §14 que sur le PATCH — la liste
// remontait tous les bons du cabinet, y compris ceux de patients que le
// praticien appelant n'a jamais soignés.

#[tokio::test]
async fn list_excludes_orders_without_care_relationship() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let owner_token = make_practitioner_token(f.user_id, f.cabinet_id);

    let (status, _created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &owner_token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "Labo Dentaire Gamma",
            "purchase_price_cents": 8000
        })),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);

    let other_user_id = insert_practitioner_without_care_relationship(&db, f.cabinet_id).await;
    let other_token = make_practitioner_token(other_user_id, f.cabinet_id);

    let (status, list) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/lab-work-orders",
        &other_token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(
        list.as_array().unwrap().len(),
        0,
        "praticien sans relation de soin ne doit voir aucun bon de ce patient"
    );

    let (status, list) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/lab-work-orders",
        &owner_token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(list.as_array().unwrap().len(), 1);

    cleanup(&db, &f).await;
    sqlx::query("DELETE FROM app_user WHERE id = $1")
        .bind(other_user_id)
        .execute(&db)
        .await
        .ok();
}

// ── Tests (#8694) : POST .../relaunch horodate relaunched_at ───────────────
//
// Jusqu'ici "Relancer le labo" (front) n'appelait aucun endpoint — la
// snackbar de succès s'affichait sans qu'aucune requête ne parte ni qu'aucune
// trace ne soit gardée côté serveur.

#[tokio::test]
async fn relaunch_stamps_relaunched_at_and_list_exposes_it() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let (_, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "Labo Dentaire Relance",
            "purchase_price_cents": 13000
        })),
    )
    .await;
    let order_id = created["order_id"].as_str().unwrap().to_string();
    let order_uuid = Uuid::parse_str(&order_id).unwrap();

    let (status, resp) = call(
        state_with(app_pool().await),
        "POST",
        &format!("/v1/cabinet/lab-work-orders/{order_id}/relaunch"),
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert!(resp["relaunched_at"].as_str().is_some());

    let row = sqlx::query("SELECT relaunched_at FROM lab_work_order WHERE id = $1")
        .bind(order_uuid)
        .fetch_one(&db)
        .await
        .unwrap();
    let relaunched_at: Option<chrono::DateTime<chrono::Utc>> =
        row.try_get("relaunched_at").unwrap();
    assert!(relaunched_at.is_some(), "relaunched_at doit être horodaté");

    let (_, orders) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/lab-work-orders",
        &token,
        None,
    )
    .await;
    let order = orders
        .as_array()
        .unwrap()
        .iter()
        .find(|o| o["id"] == order_id)
        .unwrap();
    assert!(
        order["relaunched_at"].as_str().is_some(),
        "GET list doit exposer relaunched_at après relance"
    );

    cleanup(&db, &f).await;
}

#[tokio::test]
async fn relaunch_on_fitted_order_returns_409() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let (_, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "Labo Dentaire Posé",
            "purchase_price_cents": 14000
        })),
    )
    .await;
    let order_id = created["order_id"].as_str().unwrap().to_string();

    let (status, _) = call(
        state_with(app_pool().await),
        "PATCH",
        &format!("/v1/cabinet/lab-work-orders/{order_id}"),
        &token,
        Some(json!({"status": "fitted"})),
    )
    .await;
    assert_eq!(status, StatusCode::OK);

    let (status, resp) = call(
        state_with(app_pool().await),
        "POST",
        &format!("/v1/cabinet/lab-work-orders/{order_id}/relaunch"),
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT);
    assert_eq!(resp["code"], "invalid_status");

    cleanup(&db, &f).await;
}

#[tokio::test]
async fn relaunch_unknown_order_returns_404() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let (status, _) = call(
        state_with(app_pool().await),
        "POST",
        &format!("/v1/cabinet/lab-work-orders/{}/relaunch", Uuid::new_v4()),
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);

    cleanup(&db, &f).await;
}

#[tokio::test]
async fn relaunch_no_care_relationship_returns_403() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let owner_token = make_practitioner_token(f.user_id, f.cabinet_id);

    let (_, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &owner_token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "Labo Dentaire Sans Relation",
            "purchase_price_cents": 8500
        })),
    )
    .await;
    let order_id = created["order_id"].as_str().unwrap().to_string();

    let other_user_id = insert_practitioner_without_care_relationship(&db, f.cabinet_id).await;
    let other_token = make_practitioner_token(other_user_id, f.cabinet_id);

    let (status, _) = call(
        state_with(app_pool().await),
        "POST",
        &format!("/v1/cabinet/lab-work-orders/{order_id}/relaunch"),
        &other_token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN);

    cleanup(&db, &f).await;
    sqlx::query("DELETE FROM app_user WHERE id = $1")
        .bind(other_user_id)
        .execute(&db)
        .await
        .ok();
}

// ── Tests (#6911) : `expected_return_at` enfin écrivable ────────────────────
//
// Avant ce correctif, le champ était lisible (`GET`) mais n'avait aucun
// chemin d'écriture : `POST` le rejetait en 422 (`deny_unknown_fields`) et le
// `PATCH` ne portait que `status`. Les tuiles « en retard »/« attendus cette
// semaine » du front restaient donc figées à 0 (tous les bons ont
// `expected_return_at = NULL`).

#[tokio::test]
async fn create_with_expected_return_at_is_persisted() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let (status, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "QA-R64 Labo date",
            "purchase_price_cents": 5000,
            "expected_return_at": "2026-09-15T10:00:00Z"
        })),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);
    let order_id = created["order_id"].as_str().unwrap().to_string();

    let (status, list) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/lab-work-orders",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let orders = list.as_array().unwrap();
    assert_eq!(orders.len(), 1);
    assert_eq!(orders[0]["id"], order_id);
    assert_eq!(orders[0]["expected_return_at"], "2026-09-15T10:00:00+00:00");

    cleanup(&db, &f).await;
}

#[tokio::test]
async fn create_with_invalid_expected_return_at_returns_422() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let (status, _) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "QA-R64 Labo date invalide",
            "purchase_price_cents": 5000,
            "expected_return_at": "pas une date"
        })),
    )
    .await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);

    cleanup(&db, &f).await;
}

#[tokio::test]
async fn patch_can_set_expected_return_at() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let (_, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "Labo Dentaire Epsilon",
            "purchase_price_cents": 9000
        })),
    )
    .await;
    let order_id = created["order_id"].as_str().unwrap().to_string();
    let order_uuid = Uuid::parse_str(&order_id).unwrap();

    // `fitted` ne porte pas de timestamp dédié — la date attendue doit
    // néanmoins être posée à cette occasion.
    let (status, _) = call(
        state_with(app_pool().await),
        "PATCH",
        &format!("/v1/cabinet/lab-work-orders/{order_id}"),
        &token,
        Some(json!({
            "status": "fitted",
            "expected_return_at": "2026-09-20T08:30:00Z"
        })),
    )
    .await;
    assert_eq!(status, StatusCode::OK);

    let row = sqlx::query("SELECT expected_return_at FROM lab_work_order WHERE id = $1")
        .bind(order_uuid)
        .fetch_one(&db)
        .await
        .unwrap();
    let expected_return_at: Option<chrono::DateTime<chrono::Utc>> =
        row.try_get("expected_return_at").unwrap();
    assert_eq!(
        expected_return_at.map(|d| d.to_rfc3339()),
        Some("2026-09-20T08:30:00+00:00".to_string())
    );

    cleanup(&db, &f).await;
}

#[tokio::test]
async fn patch_without_expected_return_at_leaves_it_unchanged() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let (_, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "Labo Dentaire Zeta",
            "purchase_price_cents": 7000,
            "expected_return_at": "2026-09-10T09:00:00Z"
        })),
    )
    .await;
    let order_id = created["order_id"].as_str().unwrap().to_string();
    let order_uuid = Uuid::parse_str(&order_id).unwrap();

    let (status, _) = call(
        state_with(app_pool().await),
        "PATCH",
        &format!("/v1/cabinet/lab-work-orders/{order_id}"),
        &token,
        Some(json!({"status": "fitted"})),
    )
    .await;
    assert_eq!(status, StatusCode::OK);

    let row = sqlx::query("SELECT expected_return_at FROM lab_work_order WHERE id = $1")
        .bind(order_uuid)
        .fetch_one(&db)
        .await
        .unwrap();
    let expected_return_at: Option<chrono::DateTime<chrono::Utc>> =
        row.try_get("expected_return_at").unwrap();
    assert_eq!(
        expected_return_at.map(|d| d.to_rfc3339()),
        Some("2026-09-10T09:00:00+00:00".to_string())
    );

    cleanup(&db, &f).await;
}

// ── `expected_return_at` hors de l'horizon métier (#8572) ───────────────────
//
// #8529 avait corrigé la borne basse (`0001`) via `validate_due_date`, mais
// celle-ci ne borne que le *format* (1900-9999) : l'an 9999, valide au
// format, traversait toujours.

#[tokio::test]
async fn create_rejects_expected_return_at_beyond_business_horizon() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let (status, resp) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "QA-R175 borne 9999",
            "purchase_price_cents": 1000,
            "expected_return_at": "9999-12-31T00:00:00Z"
        })),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::UNPROCESSABLE_ENTITY,
        "un expected_return_at hors de l'horizon métier doit être rejeté à la création : {resp}"
    );

    cleanup(&db, &f).await;
}

#[tokio::test]
async fn patch_rejects_expected_return_at_beyond_business_horizon() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let (_, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/lab-work-orders",
        &token,
        Some(json!({
            "patient_id": f.patient_id,
            "lab_name": "Labo Dentaire Eta",
            "purchase_price_cents": 6000
        })),
    )
    .await;
    let order_id = created["order_id"].as_str().unwrap().to_string();

    let (status, resp) = call(
        state_with(app_pool().await),
        "PATCH",
        &format!("/v1/cabinet/lab-work-orders/{order_id}"),
        &token,
        Some(json!({
            "status": "fitted",
            "expected_return_at": "9999-12-31T00:00:00Z"
        })),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::UNPROCESSABLE_ENTITY,
        "un expected_return_at hors de l'horizon métier doit être rejeté en PATCH : {resp}"
    );

    cleanup(&db, &f).await;
}

// ── Tests (#8908) : GET /v1/cabinet/lab-work-orders borne via limit/offset ──
//
// Jusqu'ici l'endpoint avalait `limit`/`page`/`offset` en silence et rendait
// systématiquement la liste entière du cabinet (200), sans aucun signal — à
// la différence des jumeaux déjà corrigés (`cabinet_quotes`,
// `cabinet/appointments`, #8816/#8822/#8830).

#[tokio::test]
async fn list_limit_and_offset_paginate_most_recent_first() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    let mut order_ids = Vec::new();
    for lab_name in [
        "Labo Dentaire Un",
        "Labo Dentaire Deux",
        "Labo Dentaire Trois",
    ] {
        let (status, created) = call(
            state_with(app_pool().await),
            "POST",
            "/v1/cabinet/lab-work-orders",
            &token,
            Some(json!({
                "patient_id": f.patient_id,
                "lab_name": lab_name,
                "purchase_price_cents": 5000
            })),
        )
        .await;
        assert_eq!(status, StatusCode::CREATED);
        order_ids.push(created["order_id"].as_str().unwrap().to_string());
    }

    // `sent_at` croissant avec l'ordre de création, pour un tri déterministe
    // (DESC) indépendant de l'horodatage réel d'insertion.
    let mut tx = db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(f.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .unwrap();
    for (i, order_id) in order_ids.iter().enumerate() {
        sqlx::query("UPDATE lab_work_order SET sent_at = now() - ($2::int * interval '1 hour') WHERE id = $1")
            .bind(Uuid::parse_str(order_id).unwrap())
            .bind((order_ids.len() - 1 - i) as i32)
            .execute(&mut *tx)
            .await
            .unwrap();
    }
    tx.commit().await.unwrap();

    let (status, page1) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/lab-work-orders?limit=1",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let data1 = page1.as_array().unwrap();
    assert_eq!(data1.len(), 1, "?limit=1 doit borner à 1 élément : {page1}");
    assert_eq!(
        data1[0]["id"],
        json!(order_ids[2]),
        "le plus récent d'abord"
    );

    let (status, page2) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/lab-work-orders?limit=1&offset=1",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let data2 = page2.as_array().unwrap();
    assert_eq!(data2.len(), 1, "?limit=1&offset=1 : {page2}");
    assert_eq!(data2[0]["id"], json!(order_ids[1]));

    let (status, all) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/lab-work-orders",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(
        all.as_array().unwrap().len(),
        3,
        "sans limit/offset, défaut 200 doit toujours couvrir les 3 bons : {all}"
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
    let token = make_practitioner_token(f.user_id, f.cabinet_id);

    for (query, expected_param) in [
        ("page=2", "page"),
        ("per_page=2", "per_page"),
        ("perPage=2", "perPage"),
        ("pageSize=2", "pageSize"),
    ] {
        let (status, resp) = call(
            state_with(app_pool().await),
            "GET",
            &format!("/v1/cabinet/lab-work-orders?{query}"),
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
