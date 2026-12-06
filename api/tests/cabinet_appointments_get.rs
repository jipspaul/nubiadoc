//! Tests d'intégration : GET /v1/cabinet/appointments

use axum::{
    body::Body,
    http::{Request, StatusCode},
};
use chrono::{Duration, Utc};
use jsonwebtoken::{encode, EncodingKey, Header};
use serde_json::json;
use sqlx::PgPool;
use std::time::{SystemTime, UNIX_EPOCH};
use tower::ServiceExt;
use uuid::Uuid;

use nubia_api::{app, AppState, StubMailer};

const JWT_SECRET: &str = "test-secret-cabinet-appointments-get";

fn db_available() -> bool {
    std::env::var("APP_DATABASE_URL").is_ok() && std::env::var("DATABASE_URL").is_ok()
}

async fn seed_pool() -> PgPool {
    let url = std::env::var("SEED_DATABASE_URL")
        .unwrap_or_else(|_| "postgres://nubia_seed@localhost:5432/nubia".into());
    PgPool::connect(&url).await.unwrap()
}

async fn app_pool() -> PgPool {
    let url = std::env::var("APP_DATABASE_URL")
        .unwrap_or_else(|_| "postgres://nubia_app@localhost:5432/nubia".into());
    PgPool::connect(&url).await.unwrap()
}

fn make_secretary_token(sub: Uuid, cabinet_id: Uuid) -> String {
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
            "role": "secretary",
            "exp": exp,
        }),
        &EncodingKey::from_secret(JWT_SECRET.as_bytes()),
    )
    .unwrap()
}

// `make_secretary_token` n'émet pas de `secretariat_id` : sans lui, un rôle
// secretary est systématiquement vide côté handler (#8180, R10 — secrétaire
// hors secrétariat actif = aucun résultat, cf. `get_cabinet_appointments`).
// `list_appointments_from_date_excludes_past_includes_future` vérifie le
// contenu retourné (pas juste le statut 200), il lui faut donc un rôle non
// filtré par le secrétariat : practitioner, comme admin, voit tout le
// cabinet sur cet endpoint.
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
            "exp": exp,
        }),
        &EncodingKey::from_secret(JWT_SECRET.as_bytes()),
    )
    .unwrap()
}

/// Insère les fixtures minimales : cabinet + praticien + secrétariat + patient + RDV.
/// Retourne `(cabinet_id, prac_id, prac_user_id, sec_user_id, appt_id)`.
async fn insert_fixture(db: &PgPool, status: &str) -> (Uuid, Uuid, Uuid, Uuid, Uuid) {
    let cabinet_id = Uuid::new_v4();
    let prac_user_id = Uuid::new_v4();
    let prac_id = Uuid::new_v4();
    let sec_user_id = Uuid::new_v4();
    let patient_id = Uuid::new_v4();
    let appt_id = Uuid::new_v4();

    let mut tx = db.begin().await.unwrap();

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .unwrap();

    sqlx::query(
        "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'pro')",
    )
    .bind(prac_user_id)
    .bind(format!("appts-get-prac+{}@nubia.test", prac_user_id))
    .execute(&mut *tx)
    .await
    .unwrap();

    sqlx::query(
        "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'pro')",
    )
    .bind(sec_user_id)
    .bind(format!("appts-get-sec+{}@nubia.test", sec_user_id))
    .execute(&mut *tx)
    .await
    .unwrap();

    sqlx::query(
        "INSERT INTO cabinet (id, raison_sociale, specialite) \
         VALUES ($1, 'Cabinet Appointments Get Test', 'dentaire')",
    )
    .bind(cabinet_id)
    .execute(&mut *tx)
    .await
    .unwrap();

    sqlx::query("INSERT INTO practitioner (id, cabinet_id, user_id) VALUES ($1, $2, $3)")
        .bind(prac_id)
        .bind(cabinet_id)
        .bind(prac_user_id)
        .execute(&mut *tx)
        .await
        .unwrap();

    sqlx::query(
        "INSERT INTO patient (id, cabinet_id, first_name, last_name) \
         VALUES ($1, $2, 'Patient', 'AppointmentsGet')",
    )
    .bind(patient_id)
    .bind(cabinet_id)
    .execute(&mut *tx)
    .await
    .unwrap();

    sqlx::query(
        "INSERT INTO appointment \
         (id, cabinet_id, patient_id, practitioner_id, starts_at, ends_at, status, motif) \
         VALUES ($1, $2, $3, $4, now() + interval '2 hours', now() + interval '3 hours', $5, 'détartrage')",
    )
    .bind(appt_id)
    .bind(cabinet_id)
    .bind(patient_id)
    .bind(prac_id)
    .bind(status)
    .execute(&mut *tx)
    .await
    .unwrap();

    tx.commit().await.unwrap();

    (cabinet_id, prac_id, prac_user_id, sec_user_id, appt_id)
}

async fn cleanup_fixture(
    seed_db: &PgPool,
    app_db: &PgPool,
    cabinet_id: Uuid,
    prac_id: Uuid,
    prac_user_id: Uuid,
    sec_user_id: Uuid,
    appt_id: Uuid,
) {
    let mut tx = app_db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM appointment WHERE id = $1")
        .bind(appt_id)
        .execute(&mut *tx)
        .await
        .ok();
    tx.commit().await.ok();

    let mut tx = seed_db.begin().await.unwrap();
    sqlx::query("DELETE FROM patient WHERE cabinet_id = $1")
        .bind(cabinet_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM practitioner WHERE id = $1")
        .bind(prac_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM cabinet WHERE id = $1")
        .bind(cabinet_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM app_user WHERE id = $1 OR id = $2")
        .bind(prac_user_id)
        .bind(sec_user_id)
        .execute(&mut *tx)
        .await
        .ok();
    tx.commit().await.ok();
}

// ── Test (#4420) : status valide → 200, filtre appliqué ────────────────────────

#[tokio::test]
async fn list_appointments_valid_status_filter_returns_200() {
    if !db_available() {
        return;
    }
    let seed_db = seed_pool().await;
    let (cabinet_id, prac_id, prac_user_id, sec_user_id, appt_id) =
        insert_fixture(&seed_db, "confirmed").await;

    let state = AppState {
        db: app_pool().await,
        jwt_secret: JWT_SECRET.to_string(),
        mailer: std::sync::Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .method("GET")
                .uri("/v1/cabinet/appointments?status=confirmed")
                .header(
                    "Authorization",
                    format!("Bearer {}", make_secretary_token(sec_user_id, cabinet_id)),
                )
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::OK);
    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
    let data = v["data"].as_array().unwrap();
    assert!(data.iter().all(|a| a["status"] == "confirmed"));

    cleanup_fixture(
        &seed_pool().await,
        &app_pool().await,
        cabinet_id,
        prac_id,
        prac_user_id,
        sec_user_id,
        appt_id,
    )
    .await;
}

// ── Test (#4420) : status hors énum → 400, pas une liste vide silencieuse ─────

#[tokio::test]
async fn list_appointments_invalid_status_filter_returns_400() {
    if !db_available() {
        return;
    }
    let seed_db = seed_pool().await;
    let (cabinet_id, prac_id, prac_user_id, sec_user_id, appt_id) =
        insert_fixture(&seed_db, "confirmed").await;

    let state = AppState {
        db: app_pool().await,
        jwt_secret: JWT_SECRET.to_string(),
        mailer: std::sync::Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .method("GET")
                .uri("/v1/cabinet/appointments?status=zzz")
                .header(
                    "Authorization",
                    format!("Bearer {}", make_secretary_token(sec_user_id, cabinet_id)),
                )
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::BAD_REQUEST);
    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
    assert_eq!(v["code"], "invalid_status_filter");

    cleanup_fixture(
        &seed_pool().await,
        &app_pool().await,
        cabinet_id,
        prac_id,
        prac_user_id,
        sec_user_id,
        appt_id,
    )
    .await;
}

// ── Test (#8816) : `per_page`/`perPage`/`pageSize` refusés comme `page` ───────
//
// La garde #7223 rejetait `?page` mais laissait passer `per_page` (honoré par
// `/v1/search/providers` dans la même API) : silencieusement jeté, il
// renvoyait la liste entière au lieu de la page demandée.

#[tokio::test]
async fn list_appointments_per_page_variants_return_400() {
    if !db_available() {
        return;
    }
    let seed_db = seed_pool().await;
    let (cabinet_id, prac_id, prac_user_id, sec_user_id, appt_id) =
        insert_fixture(&seed_db, "confirmed").await;

    for (query, expected_param) in [
        ("per_page=5", "per_page"),
        ("perPage=5", "perPage"),
        ("pageSize=5", "pageSize"),
    ] {
        let state = AppState {
            db: app_pool().await,
            jwt_secret: JWT_SECRET.to_string(),
            mailer: std::sync::Arc::new(StubMailer),
        };

        let response = app(state)
            .oneshot(
                Request::builder()
                    .method("GET")
                    .uri(format!("/v1/cabinet/appointments?{query}"))
                    .header(
                        "Authorization",
                        format!("Bearer {}", make_secretary_token(sec_user_id, cabinet_id)),
                    )
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(response.status(), StatusCode::BAD_REQUEST, "query: {query}");
        let body = axum::body::to_bytes(response.into_body(), usize::MAX)
            .await
            .unwrap();
        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(v["code"], "unsupported_pagination_param", "query: {query}");
        assert!(
            v["message"]
                .as_str()
                .unwrap()
                .contains(&format!("`{expected_param}`")),
            "query: {query}, message: {}",
            v["message"]
        );
    }

    cleanup_fixture(
        &seed_pool().await,
        &app_pool().await,
        cabinet_id,
        prac_id,
        prac_user_id,
        sec_user_id,
        appt_id,
    )
    .await;
}

// ── Test (#8977) : `cursor` est refusé explicitement, pas jeté ──────────────
//
// `cursor` n'existait pas dans `CabinetAppointmentsQuery` : `axum::extract::
// Query` le désérialisait dans le néant sans erreur, et l'appelant recevait
// silencieusement la liste par défaut (les 200 RDV les plus anciens du
// cabinet) en croyant avoir avancé d'une page — `cursor` est pourtant honoré
// par `GET /v1/notifications` dans la même API.

#[tokio::test]
async fn list_appointments_cursor_returns_400() {
    if !db_available() {
        return;
    }
    let seed_db = seed_pool().await;
    let (cabinet_id, prac_id, prac_user_id, sec_user_id, appt_id) =
        insert_fixture(&seed_db, "confirmed").await;

    for query in [
        "cursor=abc",
        "cursor=1796538994813390%7Cf8e2e599-1687-431f-8688-d38f6d84834e",
    ] {
        let state = AppState {
            db: app_pool().await,
            jwt_secret: JWT_SECRET.to_string(),
            mailer: std::sync::Arc::new(StubMailer),
        };

        let response = app(state)
            .oneshot(
                Request::builder()
                    .method("GET")
                    .uri(format!("/v1/cabinet/appointments?{query}"))
                    .header(
                        "Authorization",
                        format!("Bearer {}", make_secretary_token(sec_user_id, cabinet_id)),
                    )
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(response.status(), StatusCode::BAD_REQUEST, "query: {query}");
        let body = axum::body::to_bytes(response.into_body(), usize::MAX)
            .await
            .unwrap();
        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(v["code"], "unsupported_pagination_param", "query: {query}");
        assert!(
            v["message"].as_str().unwrap().contains("`cursor`"),
            "query: {query}, message: {}",
            v["message"]
        );
    }

    cleanup_fixture(
        &seed_pool().await,
        &app_pool().await,
        cabinet_id,
        prac_id,
        prac_user_id,
        sec_user_id,
        appt_id,
    )
    .await;
}

// ── Test (#8840, #8871) : `from`/`to`/`to_date` sont refusés explicitement,
// pas jetés ───────────────────────────────────────────────────────────────
//
// Avant #8840, `from`/`to` n'existaient pas dans `CabinetAppointmentsQuery` :
// `axum::extract::Query` (serde) les désérialisait dans le néant sans erreur,
// et l'appelant recevait silencieusement la liste par défaut (les 200 RDV
// les plus anciens du cabinet) en croyant avoir filtré sur une fenêtre de
// dates — `from`/`to` sont pourtant honorés par l'endpoint sœur
// `GET /v1/cabinet/slots` du même domaine scheduling.
//
// Avant #8871, `to_date` (sibling le plus plausible de `from_date`, et celui
// vers lequel le message d'erreur `from`/`to` pousse l'appelant) subissait le
// même sort : jeté en silence, laissant `from_date` seul appliquer sa
// fenêtre ouverte de 100 ans au lieu de la borne de fin demandée.

#[tokio::test]
async fn list_appointments_from_to_return_400() {
    if !db_available() {
        return;
    }
    let seed_db = seed_pool().await;
    let (cabinet_id, prac_id, prac_user_id, sec_user_id, appt_id) =
        insert_fixture(&seed_db, "confirmed").await;

    for (query, expected_param) in [
        ("from=2026-12-04", "from"),
        ("to=2026-12-05", "to"),
        ("from=2026-12-04&to=2026-12-05", "from"),
        ("to_date=2026-12-05", "to_date"),
        ("from_date=2026-12-04&to_date=1999-01-01", "to_date"),
    ] {
        let state = AppState {
            db: app_pool().await,
            jwt_secret: JWT_SECRET.to_string(),
            mailer: std::sync::Arc::new(StubMailer),
        };

        let response = app(state)
            .oneshot(
                Request::builder()
                    .method("GET")
                    .uri(format!("/v1/cabinet/appointments?{query}"))
                    .header(
                        "Authorization",
                        format!("Bearer {}", make_secretary_token(sec_user_id, cabinet_id)),
                    )
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(response.status(), StatusCode::BAD_REQUEST, "query: {query}");
        let body = axum::body::to_bytes(response.into_body(), usize::MAX)
            .await
            .unwrap();
        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(v["code"], "unsupported_date_window_param", "query: {query}");
        assert!(
            v["message"]
                .as_str()
                .unwrap()
                .contains(&format!("`{expected_param}`")),
            "query: {query}, message: {}",
            v["message"]
        );
    }

    cleanup_fixture(
        &seed_pool().await,
        &app_pool().await,
        cabinet_id,
        prac_id,
        prac_user_id,
        sec_user_id,
        appt_id,
    )
    .await;
}

// ── Test (#8180) : `from_date` exclut l'historique, inclut l'actionnable ──────
//
// Avant #8180, l'écran secrétariat n'envoyait ni `date` ni `limit`/`offset`
// ancré sur aujourd'hui : sur un cabinet volumineux, la page par défaut
// (`ORDER BY starts_at ASC LIMIT 200`) ne contenait que les 200 RDV les plus
// anciens, jamais les RDV récents/futurs. `from_date` permet d'ancrer la
// requête sur "aujourd'hui et après" sans avoir à paginer tout l'historique.

#[tokio::test]
async fn list_appointments_from_date_excludes_past_includes_future() {
    if !db_available() {
        return;
    }
    let seed_db = seed_pool().await;
    let cabinet_id = Uuid::new_v4();
    let prac_user_id = Uuid::new_v4();
    let prac_id = Uuid::new_v4();
    let sec_user_id = Uuid::new_v4();
    let patient_id = Uuid::new_v4();
    let past_appt_id = Uuid::new_v4();
    let future_appt_id = Uuid::new_v4();

    {
        let mut tx = seed_db.begin().await.unwrap();

        sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
            .bind(cabinet_id.to_string())
            .execute(&mut *tx)
            .await
            .unwrap();

        sqlx::query(
            "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'pro')",
        )
        .bind(prac_user_id)
        .bind(format!("appts-get-prac-fd+{}@nubia.test", prac_user_id))
        .execute(&mut *tx)
        .await
        .unwrap();

        sqlx::query(
            "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'pro')",
        )
        .bind(sec_user_id)
        .bind(format!("appts-get-sec-fd+{}@nubia.test", sec_user_id))
        .execute(&mut *tx)
        .await
        .unwrap();

        sqlx::query(
            "INSERT INTO cabinet (id, raison_sociale, specialite) \
             VALUES ($1, 'Cabinet Appointments FromDate Test', 'dentaire')",
        )
        .bind(cabinet_id)
        .execute(&mut *tx)
        .await
        .unwrap();

        sqlx::query("INSERT INTO practitioner (id, cabinet_id, user_id) VALUES ($1, $2, $3)")
            .bind(prac_id)
            .bind(cabinet_id)
            .bind(prac_user_id)
            .execute(&mut *tx)
            .await
            .unwrap();

        sqlx::query(
            "INSERT INTO patient (id, cabinet_id, first_name, last_name) \
             VALUES ($1, $2, 'Patient', 'AppointmentsFromDate')",
        )
        .bind(patient_id)
        .bind(cabinet_id)
        .execute(&mut *tx)
        .await
        .unwrap();

        sqlx::query(
            "INSERT INTO appointment \
             (id, cabinet_id, patient_id, practitioner_id, starts_at, ends_at, status, motif) \
             VALUES ($1, $2, $3, $4, now() - interval '10 days', now() - interval '10 days' + interval '1 hour', 'requested', 'ancien')",
        )
        .bind(past_appt_id)
        .bind(cabinet_id)
        .bind(patient_id)
        .bind(prac_id)
        .execute(&mut *tx)
        .await
        .unwrap();

        sqlx::query(
            "INSERT INTO appointment \
             (id, cabinet_id, patient_id, practitioner_id, starts_at, ends_at, status, motif) \
             VALUES ($1, $2, $3, $4, now() + interval '2 hours', now() + interval '3 hours', 'requested', 'recent')",
        )
        .bind(future_appt_id)
        .bind(cabinet_id)
        .bind(patient_id)
        .bind(prac_id)
        .execute(&mut *tx)
        .await
        .unwrap();

        tx.commit().await.unwrap();
    }

    let state = AppState {
        db: app_pool().await,
        jwt_secret: JWT_SECRET.to_string(),
        mailer: std::sync::Arc::new(StubMailer),
    };

    // Veille UTC : couvre le RDV futur (+2h) quel que soit le décalage
    // Europe/Paris, tout en restant largement après le RDV passé (-10j).
    let from_date = (Utc::now() - Duration::days(1)).format("%Y-%m-%d");

    let response = app(state)
        .oneshot(
            Request::builder()
                .method("GET")
                .uri(format!("/v1/cabinet/appointments?from_date={from_date}"))
                .header(
                    "Authorization",
                    format!(
                        "Bearer {}",
                        make_practitioner_token(prac_user_id, cabinet_id)
                    ),
                )
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::OK);
    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
    let ids: Vec<String> = v["data"]
        .as_array()
        .unwrap()
        .iter()
        .map(|a| a["id"].as_str().unwrap().to_string())
        .collect();
    assert!(
        ids.contains(&future_appt_id.to_string()),
        "le RDV à venir doit être présent : {ids:?}"
    );
    assert!(
        !ids.contains(&past_appt_id.to_string()),
        "le RDV passé ne doit pas être présent : {ids:?}"
    );

    let app_db = app_pool().await;
    let mut tx = app_db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM appointment WHERE cabinet_id = $1")
        .bind(cabinet_id)
        .execute(&mut *tx)
        .await
        .ok();
    tx.commit().await.ok();

    let mut tx = seed_db.begin().await.unwrap();
    sqlx::query("DELETE FROM patient WHERE cabinet_id = $1")
        .bind(cabinet_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM practitioner WHERE id = $1")
        .bind(prac_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM cabinet WHERE id = $1")
        .bind(cabinet_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM app_user WHERE id = $1 OR id = $2")
        .bind(prac_user_id)
        .bind(sec_user_id)
        .execute(&mut *tx)
        .await
        .ok();
    tx.commit().await.ok();
}
