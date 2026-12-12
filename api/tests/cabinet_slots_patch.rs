//! Tests d'intégration : PATCH /v1/cabinet/slots/:id
//!
//! Couvre : le retime d'un créneau initialement futur vers le passé doit être
//! rejeté (422), même si le créneau était valide à sa création (#3808).

use axum::{
    body::Body,
    http::{Request, StatusCode},
};
use jsonwebtoken::{encode, EncodingKey, Header};
use serde_json::json;
use sqlx::PgPool;
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};
use tower::ServiceExt;
use uuid::Uuid;

use nubia_api::{app, AppState, StubMailer};

const JWT_SECRET: &str = "test-jwt-secret-cabinet-slots-patch";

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

fn make_admin_token(sub: Uuid, cabinet_id: Uuid) -> String {
    let exp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs()
        + 3600;
    encode(
        &Header::default(),
        &json!({
            "sub": sub,
            "kind": "pro",
            "cabinet_id": cabinet_id,
            "role": "admin",
            "exp": exp
        }),
        &EncodingKey::from_secret(JWT_SECRET.as_bytes()),
    )
    .unwrap()
}

fn make_practitioner_token(sub: Uuid, cabinet_id: Uuid) -> String {
    let exp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs()
        + 3600;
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

struct SlotFixture {
    cabinet_id: Uuid,
    user_id: Uuid,
    practitioner_id: Uuid,
    slot_id: Uuid,
}

/// Crée cabinet + user + practitioner + provider + slot futur (état initial valide).
async fn insert_slot_fixture(db: &PgPool, suffix: &str) -> SlotFixture {
    let cabinet_id = Uuid::new_v4();
    let user_id = Uuid::new_v4();
    let practitioner_id = Uuid::new_v4();
    let provider_id = Uuid::new_v4();
    let slot_id = Uuid::new_v4();

    sqlx::query(
        "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'pro')",
    )
    .bind(user_id)
    .bind(format!("csp-pro-{}@nubia.test", suffix))
    .execute(db)
    .await
    .unwrap();

    sqlx::query("INSERT INTO cabinet (id, raison_sociale, specialite) VALUES ($1, $2, 'dentaire')")
        .bind(cabinet_id)
        .bind(format!("Cabinet CSP {}", suffix))
        .execute(db)
        .await
        .unwrap();

    sqlx::query("INSERT INTO practitioner (id, cabinet_id, user_id) VALUES ($1, $2, $3)")
        .bind(practitioner_id)
        .bind(cabinet_id)
        .bind(user_id)
        .execute(db)
        .await
        .unwrap();

    sqlx::query(
        "INSERT INTO provider (id, cabinet_id, user_id, display_name, rpps_verified, is_listed) \
         VALUES ($1, $2, $3, $4, true, false)",
    )
    .bind(provider_id)
    .bind(cabinet_id)
    .bind(user_id)
    .bind(format!("Dr CSP {}", suffix))
    .execute(db)
    .await
    .unwrap();

    sqlx::query(
        "INSERT INTO availability_slot \
         (id, provider_id, cabinet_id, practitioner_id, starts_at, ends_at, status) \
         VALUES ($1, $2, $3, $4, \
                 now() + interval '5 days', \
                 now() + interval '5 days 30 minutes', \
                 'open')",
    )
    .bind(slot_id)
    .bind(provider_id)
    .bind(cabinet_id)
    .bind(practitioner_id)
    .execute(db)
    .await
    .unwrap();

    SlotFixture {
        cabinet_id,
        user_id,
        practitioner_id,
        slot_id,
    }
}

async fn cleanup(db: &PgPool, cabinet_id: Uuid, user_id: Uuid) {
    sqlx::query("DELETE FROM appointment WHERE cabinet_id = $1")
        .bind(cabinet_id)
        .execute(db)
        .await
        .ok();
    sqlx::query("DELETE FROM patient WHERE cabinet_id = $1")
        .bind(cabinet_id)
        .execute(db)
        .await
        .ok();
    sqlx::query("DELETE FROM availability_slot WHERE cabinet_id = $1")
        .bind(cabinet_id)
        .execute(db)
        .await
        .ok();
    sqlx::query("DELETE FROM provider WHERE cabinet_id = $1")
        .bind(cabinet_id)
        .execute(db)
        .await
        .ok();
    sqlx::query("DELETE FROM practitioner WHERE cabinet_id = $1")
        .bind(cabinet_id)
        .execute(db)
        .await
        .ok();
    sqlx::query("DELETE FROM cabinet WHERE id = $1")
        .bind(cabinet_id)
        .execute(db)
        .await
        .ok();
    sqlx::query("DELETE FROM app_user WHERE id = $1")
        .bind(user_id)
        .execute(db)
        .await
        .ok();
}

// ── Test : retime d'un créneau futur vers le passé → 422 (#3808) ────────────

#[tokio::test]
async fn patch_slot_retime_to_past_returns_422() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let suffix = Uuid::new_v4().to_string();
    let f = insert_slot_fixture(&db, &suffix).await;

    let token = make_admin_token(f.user_id, f.cabinet_id);
    let state = AppState {
        db: app_pool().await,
        jwt_secret: JWT_SECRET.into(),
        mailer: Arc::new(StubMailer),
    };

    let resp = app(state)
        .oneshot(
            Request::builder()
                .method("PATCH")
                .uri(format!("/v1/cabinet/slots/{}", f.slot_id))
                .header("Authorization", format!("Bearer {}", token))
                .header("Content-Type", "application/json")
                .body(Body::from(
                    serde_json::to_string(&json!({
                        "starts_at": "2019-01-01T09:00:00Z",
                    }))
                    .unwrap(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        resp.status(),
        StatusCode::UNPROCESSABLE_ENTITY,
        "retime vers le passé d'un créneau initialement futur doit être rejeté (422)"
    );

    cleanup(&db, f.cabinet_id, f.user_id).await;
}

// ── Test : PATCH mono-champ qui inverse l'intervalle → 422, pas 500 (#3841) ──
// La garde de cohérence n'exigeait auparavant QUE les deux champs fournis
// ensemble ; un champ seul comparé implicitement à la borne opposée EXISTANTE
// en base faisait éclater le CHECK SQL (23514, non mappé) → 500.

#[tokio::test]
async fn patch_slot_single_field_inverting_interval_returns_422() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let suffix = Uuid::new_v4().to_string();
    let f = insert_slot_fixture(&db, &suffix).await;

    let token = make_admin_token(f.user_id, f.cabinet_id);
    let state = AppState {
        db: app_pool().await,
        jwt_secret: JWT_SECRET.into(),
        mailer: Arc::new(StubMailer),
    };

    // starts_at seul, placé APRÈS ends_at existant (now + 5 jours 30 min).
    let resp = app(state.clone())
        .oneshot(
            Request::builder()
                .method("PATCH")
                .uri(format!("/v1/cabinet/slots/{}", f.slot_id))
                .header("Authorization", format!("Bearer {}", token))
                .header("Content-Type", "application/json")
                .body(Body::from(
                    serde_json::to_string(&json!({
                        "starts_at": (chrono::Utc::now() + chrono::Duration::days(6)).to_rfc3339(),
                    }))
                    .unwrap(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        resp.status(),
        StatusCode::UNPROCESSABLE_ENTITY,
        "starts_at seul après ends_at existant doit être rejeté (422), pas planter en 500"
    );

    // ends_at seul, placé AVANT starts_at existant (now + 5 jours).
    let resp = app(state)
        .oneshot(
            Request::builder()
                .method("PATCH")
                .uri(format!("/v1/cabinet/slots/{}", f.slot_id))
                .header("Authorization", format!("Bearer {}", token))
                .header("Content-Type", "application/json")
                .body(Body::from(
                    serde_json::to_string(&json!({
                        "ends_at": (chrono::Utc::now() + chrono::Duration::days(4)).to_rfc3339(),
                    }))
                    .unwrap(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        resp.status(),
        StatusCode::UNPROCESSABLE_ENTITY,
        "ends_at seul avant starts_at existant doit être rejeté (422), pas planter en 500"
    );

    cleanup(&db, f.cabinet_id, f.user_id).await;
}

// ── Test : retime d'un créneau `held` → 409 (#3743) ──────────────────────────
// Repro : un créneau tenu par un patient (hold en cours) ne doit pas pouvoir
// être retimé — sinon /bookings crée le RDV à une heure jamais sélectionnée.

#[tokio::test]
async fn patch_slot_retime_while_held_returns_409() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let suffix = Uuid::new_v4().to_string();
    let f = insert_slot_fixture(&db, &suffix).await;

    sqlx::query("UPDATE availability_slot SET status = 'held' WHERE id = $1")
        .bind(f.slot_id)
        .execute(&db)
        .await
        .unwrap();

    let token = make_admin_token(f.user_id, f.cabinet_id);
    let state = AppState {
        db: app_pool().await,
        jwt_secret: JWT_SECRET.into(),
        mailer: Arc::new(StubMailer),
    };

    let resp = app(state)
        .oneshot(
            Request::builder()
                .method("PATCH")
                .uri(format!("/v1/cabinet/slots/{}", f.slot_id))
                .header("Authorization", format!("Bearer {}", token))
                .header("Content-Type", "application/json")
                .body(Body::from(
                    serde_json::to_string(&json!({
                        "starts_at": (chrono::Utc::now() + chrono::Duration::days(3)).to_rfc3339(),
                        "ends_at": (chrono::Utc::now() + chrono::Duration::days(3) + chrono::Duration::minutes(30)).to_rfc3339(),
                    }))
                    .unwrap(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        resp.status(),
        StatusCode::CONFLICT,
        "un créneau held ne doit pas pouvoir être retimé pendant qu'un patient le tient"
    );

    // Les heures n'ont pas bougé.
    let starts_at: chrono::DateTime<chrono::Utc> =
        sqlx::query_scalar("SELECT starts_at FROM availability_slot WHERE id = $1")
            .bind(f.slot_id)
            .fetch_one(&db)
            .await
            .unwrap();
    assert!(
        starts_at < chrono::Utc::now() + chrono::Duration::days(6),
        "starts_at ne doit pas avoir été déplacé vers le nouveau créneau demandé"
    );

    cleanup(&db, f.cabinet_id, f.user_id).await;
}

// ── Test : status/motif restent modifiables sur un créneau `held` ───────────
// Seules les heures sont bloquées (#3743) — pas de sur-blocage du reste.

#[tokio::test]
async fn patch_slot_motif_while_held_returns_200() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let suffix = Uuid::new_v4().to_string();
    let f = insert_slot_fixture(&db, &suffix).await;

    sqlx::query("UPDATE availability_slot SET status = 'held' WHERE id = $1")
        .bind(f.slot_id)
        .execute(&db)
        .await
        .unwrap();

    let token = make_admin_token(f.user_id, f.cabinet_id);
    let state = AppState {
        db: app_pool().await,
        jwt_secret: JWT_SECRET.into(),
        mailer: Arc::new(StubMailer),
    };

    let resp = app(state)
        .oneshot(
            Request::builder()
                .method("PATCH")
                .uri(format!("/v1/cabinet/slots/{}", f.slot_id))
                .header("Authorization", format!("Bearer {}", token))
                .header("Content-Type", "application/json")
                .body(Body::from(
                    serde_json::to_string(&json!({"motif": "détartrage"})).unwrap(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(resp.status(), StatusCode::OK);

    cleanup(&db, f.cabinet_id, f.user_id).await;
}

// ── Test : praticien → 403 (mêmes rôles que create_cabinet_slot, #3742) ─────

#[tokio::test]
async fn patch_slot_practitioner_returns_403() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let suffix = Uuid::new_v4().to_string();
    let f = insert_slot_fixture(&db, &suffix).await;

    let token = make_practitioner_token(f.user_id, f.cabinet_id);
    let state = AppState {
        db: app_pool().await,
        jwt_secret: JWT_SECRET.into(),
        mailer: Arc::new(StubMailer),
    };

    let resp = app(state)
        .oneshot(
            Request::builder()
                .method("PATCH")
                .uri(format!("/v1/cabinet/slots/{}", f.slot_id))
                .header("Authorization", format!("Bearer {}", token))
                .header("Content-Type", "application/json")
                .body(Body::from(
                    serde_json::to_string(&json!({"status": "blocked"})).unwrap(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        resp.status(),
        StatusCode::FORBIDDEN,
        "un praticien ne doit pas pouvoir modifier un créneau (secretary/admin uniquement)"
    );

    cleanup(&db, f.cabinet_id, f.user_id).await;
}

// ── Test : PUT .../online praticien → 403 (mêmes rôles, #3742) ──────────────

#[tokio::test]
async fn put_slot_online_practitioner_returns_403() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let suffix = Uuid::new_v4().to_string();
    let f = insert_slot_fixture(&db, &suffix).await;

    let token = make_practitioner_token(f.user_id, f.cabinet_id);
    let state = AppState {
        db: app_pool().await,
        jwt_secret: JWT_SECRET.into(),
        mailer: Arc::new(StubMailer),
    };

    let resp = app(state)
        .oneshot(
            Request::builder()
                .method("PUT")
                .uri(format!("/v1/cabinet/slots/{}/online", f.slot_id))
                .header("Authorization", format!("Bearer {}", token))
                .header("Content-Type", "application/json")
                .body(Body::from(
                    serde_json::to_string(&json!({"online_booking": true})).unwrap(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        resp.status(),
        StatusCode::FORBIDDEN,
        "un praticien ne doit pas pouvoir changer l'exposition en ligne d'un créneau"
    );

    cleanup(&db, f.cabinet_id, f.user_id).await;
}

// ── Test : PUT .../online sur créneau booked → 409 (#3892) ──────────────────

#[tokio::test]
async fn put_slot_online_booked_returns_409() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let suffix = Uuid::new_v4().to_string();
    let f = insert_slot_fixture(&db, &suffix).await;

    sqlx::query("UPDATE availability_slot SET status = 'booked' WHERE id = $1")
        .bind(f.slot_id)
        .execute(&db)
        .await
        .unwrap();

    // RDV actif référençant le créneau (#9157 : un créneau `booked` SANS RDV
    // actif doit au contraire rester modifiable, cf.
    // put_slot_online_orphaned_booked_returns_200 ci-dessous).
    let patient_id = Uuid::new_v4();
    sqlx::query(
        "INSERT INTO patient (id, cabinet_id, first_name, last_name) VALUES ($1, $2, 'Alice', 'Test')",
    )
    .bind(patient_id)
    .bind(f.cabinet_id)
    .execute(&db)
    .await
    .unwrap();

    sqlx::query(
        "INSERT INTO appointment \
         (id, cabinet_id, patient_id, practitioner_id, starts_at, ends_at, status, slot_id) \
         VALUES ($1, $2, $3, $4, \
                 now() + interval '5 days', \
                 now() + interval '5 days 30 minutes', \
                 'confirmed', $5)",
    )
    .bind(Uuid::new_v4())
    .bind(f.cabinet_id)
    .bind(patient_id)
    .bind(f.practitioner_id)
    .bind(f.slot_id)
    .execute(&db)
    .await
    .unwrap();

    let token = make_admin_token(f.user_id, f.cabinet_id);
    let state = AppState {
        db: app_pool().await,
        jwt_secret: JWT_SECRET.into(),
        mailer: Arc::new(StubMailer),
    };

    let resp = app(state)
        .oneshot(
            Request::builder()
                .method("PUT")
                .uri(format!("/v1/cabinet/slots/{}/online", f.slot_id))
                .header("Authorization", format!("Bearer {}", token))
                .header("Content-Type", "application/json")
                .body(Body::from(
                    serde_json::to_string(&json!({"online_booking": true})).unwrap(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        resp.status(),
        StatusCode::CONFLICT,
        "un créneau booked ne doit pas pouvoir basculer online_booking, même garde que PATCH"
    );

    let online_booking: bool =
        sqlx::query_scalar("SELECT online_booking FROM availability_slot WHERE id = $1")
            .bind(f.slot_id)
            .fetch_one(&db)
            .await
            .unwrap();
    assert!(
        !online_booking,
        "online_booking ne doit pas avoir été modifié"
    );

    cleanup(&db, f.cabinet_id, f.user_id).await;
}

// ── Test : PATCH status=open sur créneau booked ORPHELIN → 200 (#9157) ─────
// Un créneau `booked` sans AUCUN RDV actif (ex. annulation dont la libération
// a échoué sur la contrainte d'exclusion) doit pouvoir être rouvert — sinon
// il reste bloqué indéfiniment, invisible à la réservation ET irrécupérable.

#[tokio::test]
async fn patch_slot_orphaned_booked_can_be_reopened() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let suffix = Uuid::new_v4().to_string();
    let f = insert_slot_fixture(&db, &suffix).await;

    // Créneau `booked` mais sans aucun RDV référençant ce slot_id : l'état
    // orphelin produit par un release manqué (cf. cancel_cabinet_appointment_tx).
    sqlx::query("UPDATE availability_slot SET status = 'booked' WHERE id = $1")
        .bind(f.slot_id)
        .execute(&db)
        .await
        .unwrap();

    let token = make_admin_token(f.user_id, f.cabinet_id);
    let state = AppState {
        db: app_pool().await,
        jwt_secret: JWT_SECRET.into(),
        mailer: Arc::new(StubMailer),
    };

    let resp = app(state)
        .oneshot(
            Request::builder()
                .method("PATCH")
                .uri(format!("/v1/cabinet/slots/{}", f.slot_id))
                .header("Authorization", format!("Bearer {}", token))
                .header("Content-Type", "application/json")
                .body(Body::from(
                    serde_json::to_string(&json!({"status": "open"})).unwrap(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        resp.status(),
        StatusCode::OK,
        "un créneau booked orphelin (aucun RDV actif) doit pouvoir être rouvert"
    );

    let status: String = sqlx::query_scalar("SELECT status FROM availability_slot WHERE id = $1")
        .bind(f.slot_id)
        .fetch_one(&db)
        .await
        .unwrap();
    assert_eq!(status, "open");

    cleanup(&db, f.cabinet_id, f.user_id).await;
}

// ── Test : PUT .../online sur créneau booked ORPHELIN → 200 (#9157) ────────

#[tokio::test]
async fn put_slot_online_orphaned_booked_returns_200() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let suffix = Uuid::new_v4().to_string();
    let f = insert_slot_fixture(&db, &suffix).await;

    sqlx::query("UPDATE availability_slot SET status = 'booked' WHERE id = $1")
        .bind(f.slot_id)
        .execute(&db)
        .await
        .unwrap();

    let token = make_admin_token(f.user_id, f.cabinet_id);
    let state = AppState {
        db: app_pool().await,
        jwt_secret: JWT_SECRET.into(),
        mailer: Arc::new(StubMailer),
    };

    let resp = app(state)
        .oneshot(
            Request::builder()
                .method("PUT")
                .uri(format!("/v1/cabinet/slots/{}/online", f.slot_id))
                .header("Authorization", format!("Bearer {}", token))
                .header("Content-Type", "application/json")
                .body(Body::from(
                    serde_json::to_string(&json!({"online_booking": true})).unwrap(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        resp.status(),
        StatusCode::OK,
        "un créneau booked orphelin (aucun RDV actif) doit pouvoir basculer online_booking"
    );

    cleanup(&db, f.cabinet_id, f.user_id).await;
}

// ── Test : PATCH déplaçant un créneau sur un RDV actif → 409 (#9158) ────────
// Même garde que create_cabinet_slot (scheduling.rs:3509-3528) : un créneau ne
// doit jamais pouvoir être repositionné sur une plage où le praticien a déjà
// un rendez-vous actif, sous peine de créneau "fantôme" (is_available:true
// dans l'agenda mais 409 slot_taken à toute tentative de réservation).

#[tokio::test]
async fn patch_slot_overlapping_active_appointment_returns_409() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let suffix = Uuid::new_v4().to_string();
    let f = insert_slot_fixture(&db, &suffix).await;

    let practitioner_id: Uuid =
        sqlx::query_scalar("SELECT practitioner_id FROM availability_slot WHERE id = $1")
            .bind(f.slot_id)
            .fetch_one(&db)
            .await
            .unwrap();

    let patient_id = Uuid::new_v4();
    let appt_id = Uuid::new_v4();
    let appt_starts_at = chrono::Utc::now() + chrono::Duration::days(10);
    let appt_ends_at = appt_starts_at + chrono::Duration::minutes(30);

    sqlx::query(
        "INSERT INTO patient (id, cabinet_id, first_name, last_name) \
         VALUES ($1, $2, 'Marc', 'Dubois')",
    )
    .bind(patient_id)
    .bind(f.cabinet_id)
    .execute(&db)
    .await
    .unwrap();

    sqlx::query(
        "INSERT INTO appointment \
         (id, cabinet_id, patient_id, practitioner_id, starts_at, ends_at, status, motif) \
         VALUES ($1, $2, $3, $4, $5, $6, 'confirmed', 'test')",
    )
    .bind(appt_id)
    .bind(f.cabinet_id)
    .bind(patient_id)
    .bind(practitioner_id)
    .bind(appt_starts_at)
    .bind(appt_ends_at)
    .execute(&db)
    .await
    .unwrap();

    let token = make_admin_token(f.user_id, f.cabinet_id);
    let state = AppState {
        db: app_pool().await,
        jwt_secret: JWT_SECRET.into(),
        mailer: Arc::new(StubMailer),
    };

    let resp = app(state)
        .oneshot(
            Request::builder()
                .method("PATCH")
                .uri(format!("/v1/cabinet/slots/{}", f.slot_id))
                .header("Authorization", format!("Bearer {}", token))
                .header("Content-Type", "application/json")
                .body(Body::from(
                    serde_json::to_string(&json!({
                        "starts_at": appt_starts_at.to_rfc3339(),
                        "ends_at": appt_ends_at.to_rfc3339(),
                    }))
                    .unwrap(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        resp.status(),
        StatusCode::CONFLICT,
        "déplacer un créneau sur un RDV actif doit être refusé (même garde que POST)"
    );

    let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(v["code"], "slot_taken", "code doit être slot_taken");

    // Le créneau n'a pas bougé : pas de fantôme publié sur la plage occupée.
    let starts_at: chrono::DateTime<chrono::Utc> =
        sqlx::query_scalar("SELECT starts_at FROM availability_slot WHERE id = $1")
            .bind(f.slot_id)
            .fetch_one(&db)
            .await
            .unwrap();
    assert!(
        starts_at < appt_starts_at,
        "starts_at ne doit pas avoir été déplacé sur la plage du RDV actif"
    );

    cleanup(&db, f.cabinet_id, f.user_id).await;
}

// ── Test : PATCH déplaçant un créneau dans un congé approuvé → 409 (#9191) ──
// Même garde que create_cabinet_slot (#9190, scheduling.rs:3609-3637) : sans
// elle, un créneau ouvert hors congé puis déplacé ICI dans le congé validé
// reproduisait exactement le créneau "fantôme" (is_available:true dans
// l'agenda, 409 slot_taken à toute réservation) que la garde de création
// existe pour empêcher.

#[tokio::test]
async fn patch_slot_moved_into_approved_leave_returns_409_staff_on_leave() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let suffix = Uuid::new_v4().to_string();
    let f = insert_slot_fixture(&db, &suffix).await;

    let leave_starts_at = chrono::Utc::now() + chrono::Duration::days(10);
    let leave_ends_at = leave_starts_at + chrono::Duration::days(2);

    {
        let mut tx = db.begin().await.unwrap();
        sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
            .bind(f.cabinet_id.to_string())
            .execute(&mut *tx)
            .await
            .unwrap();
        sqlx::query(
            "INSERT INTO leave_request (id, cabinet_id, user_id, starts_at, ends_at, kind, status) \
             VALUES ($1, $2, $3, $4, $5, 'paid_leave', 'approved')",
        )
        .bind(Uuid::new_v4())
        .bind(f.cabinet_id)
        .bind(f.user_id)
        .bind(leave_starts_at)
        .bind(leave_ends_at)
        .execute(&mut *tx)
        .await
        .unwrap();
        tx.commit().await.unwrap();
    }

    let token = make_admin_token(f.user_id, f.cabinet_id);
    let state = AppState {
        db: app_pool().await,
        jwt_secret: JWT_SECRET.into(),
        mailer: Arc::new(StubMailer),
    };

    let new_starts_at = leave_starts_at + chrono::Duration::hours(6);
    let new_ends_at = new_starts_at + chrono::Duration::minutes(30);

    let resp = app(state)
        .oneshot(
            Request::builder()
                .method("PATCH")
                .uri(format!("/v1/cabinet/slots/{}", f.slot_id))
                .header("Authorization", format!("Bearer {}", token))
                .header("Content-Type", "application/json")
                .body(Body::from(
                    serde_json::to_string(&json!({
                        "starts_at": new_starts_at.to_rfc3339(),
                        "ends_at": new_ends_at.to_rfc3339(),
                    }))
                    .unwrap(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        resp.status(),
        StatusCode::CONFLICT,
        "déplacer un créneau dans un congé validé doit être refusé (même garde que POST)"
    );

    let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(v["code"], "staff_on_leave", "code doit être staff_on_leave");
    assert_eq!(v["leave"]["kind"], "paid_leave");

    // Le créneau n'a pas bougé : pas de fantôme publié en pleine période de congé.
    let starts_at: chrono::DateTime<chrono::Utc> =
        sqlx::query_scalar("SELECT starts_at FROM availability_slot WHERE id = $1")
            .bind(f.slot_id)
            .fetch_one(&db)
            .await
            .unwrap();
    assert!(
        starts_at < leave_starts_at,
        "starts_at ne doit pas avoir été déplacé sur la plage du congé validé"
    );

    sqlx::query("DELETE FROM leave_request WHERE cabinet_id = $1")
        .bind(f.cabinet_id)
        .execute(&db)
        .await
        .ok();
    cleanup(&db, f.cabinet_id, f.user_id).await;
}
