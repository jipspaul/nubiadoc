//! Tests d'intégration : traçabilité stérilisation (#4138)
//! - GET/POST /v1/cabinet/sterilization-cycles
//! - GET/POST /v1/cabinet/sterilization-cycles/{id}/pouches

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

const JWT_SECRET: &str = "test-secret-sterilization";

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
            "exp": exp
        }),
        &EncodingKey::from_secret(JWT_SECRET.as_bytes()),
    )
    .unwrap()
}

struct Fixture {
    cabinet_id: Uuid,
    user_id: Uuid,
}

async fn seed(db: &PgPool) -> Fixture {
    let cabinet_id = Uuid::new_v4();
    let user_id = Uuid::new_v4();

    sqlx::query(
        "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'pro')",
    )
    .bind(user_id)
    .bind(format!("steril+{user_id}@nubia.test"))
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
         VALUES ($1, 'Cabinet Sterilization Test', 'dentaire')",
    )
    .bind(cabinet_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    tx.commit().await.unwrap();

    Fixture {
        cabinet_id,
        user_id,
    }
}

async fn cleanup(db: &PgPool, f: &Fixture) {
    let mut tx = db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(f.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM sterilized_pouch WHERE cabinet_id = $1")
        .bind(f.cabinet_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM sterilization_cycle WHERE cabinet_id = $1")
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

// ── Test 1 : cycle non conforme → association d'une pochette reste possible ──

#[tokio::test]
async fn pouch_can_be_added_to_non_conforme_cycle() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_secretary_token(f.user_id, f.cabinet_id);

    let (status, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/sterilization-cycles",
        &token,
        Some(json!({
            "autoclave_ref": "Autoclave-1",
            "cycle_number": 12,
            "test_kind": "bowie_dick",
            "test_result": "virage incomplet",
            "status": "non_conforme"
        })),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);
    let cycle_id = created["cycle_id"].as_str().unwrap().to_string();

    let (status, resp) = call(
        state_with(app_pool().await),
        "POST",
        &format!("/v1/cabinet/sterilization-cycles/{cycle_id}/pouches"),
        &token,
        Some(json!({"code": "DM-000042"})),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::CREATED,
        "la traçabilité doit rester possible même sur un cycle non conforme"
    );
    assert!(resp["pouch_id"].is_string());

    let (status, list) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/sterilization-cycles",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let cycles = list.as_array().unwrap();
    assert_eq!(cycles.len(), 1);
    assert_eq!(cycles[0]["status"], "non_conforme");

    cleanup(&db, &f).await;
}

// ── Test 1a (#4489) : même (autoclave_ref, cycle_number) → 409 ──────────────

#[tokio::test]
async fn duplicate_cycle_number_returns_409() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_secretary_token(f.user_id, f.cabinet_id);

    let body = json!({
        "autoclave_ref": "Autoclave-Dup",
        "cycle_number": 42,
        "test_kind": "helix",
        "test_result": "conforme",
        "status": "conforme"
    });

    let (status, _) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/sterilization-cycles",
        &token,
        Some(body.clone()),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);

    let (status, resp) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/sterilization-cycles",
        &token,
        Some(body),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::CONFLICT,
        "un 2e cycle avec le même (autoclave_ref, cycle_number) doit être refusé : {resp}"
    );
    assert_eq!(resp["code"], "sterilization_cycle_number_already_used");

    let (status, list) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/sterilization-cycles",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(
        list.as_array().unwrap().len(),
        1,
        "un seul cycle doit exister, pas de doublon persisté"
    );

    cleanup(&db, &f).await;
}

// ── Test 1c (#7047) : `test_result:"echec"` incompatible avec `status:"conforme"` ──

#[tokio::test]
async fn echec_test_result_rejects_conforme_status() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_secretary_token(f.user_id, f.cabinet_id);

    let (status, resp) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/sterilization-cycles",
        &token,
        Some(json!({
            "autoclave_ref": "Autoclave-Echec",
            "cycle_number": 1,
            "test_kind": "bowie_dick",
            "test_result": "echec",
            "status": "conforme"
        })),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::UNPROCESSABLE_ENTITY,
        "un test en échec ne peut pas produire un cycle conforme : {resp}"
    );

    let (status, list) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/sterilization-cycles",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(
        list.as_array().unwrap().len(),
        0,
        "le cycle rejeté ne doit pas être persisté"
    );

    cleanup(&db, &f).await;
}

// ── Test 1c-bis (#8848) : variantes accentuées/espacées de "echec"/"non_conforme" ──

#[tokio::test]
async fn accented_or_spaced_test_result_rejects_conforme_status() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_secretary_token(f.user_id, f.cabinet_id);

    for (cycle_number, test_result) in [
        (1, "Échec"),
        (2, "échec"),
        (3, "ECHEC"),
        (4, "Non conforme"),
        (5, "non conforme"),
        (6, "NON CONFORME"),
    ] {
        let (status, resp) = call(
            state_with(app_pool().await),
            "POST",
            "/v1/cabinet/sterilization-cycles",
            &token,
            Some(json!({
                "autoclave_ref": "Autoclave-Echec-8848",
                "cycle_number": cycle_number,
                "test_kind": "bowie_dick",
                "test_result": test_result,
                "status": "conforme"
            })),
        )
        .await;
        assert_eq!(
            status,
            StatusCode::UNPROCESSABLE_ENTITY,
            "test_result={test_result:?} doit être reconnu comme un verdict d'échec, quelle que soit son orthographe : {resp}"
        );
    }

    let (status, list) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/sterilization-cycles",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(
        list.as_array().unwrap().len(),
        0,
        "aucun des cycles rejetés ne doit être persisté"
    );

    cleanup(&db, &f).await;
}

// ── Test 1d (#7047) : plafond de longueur sur `autoclave_ref`/`test_result` ──

#[tokio::test]
async fn oversized_free_text_fields_are_rejected() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_secretary_token(f.user_id, f.cabinet_id);

    let (status, resp) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/sterilization-cycles",
        &token,
        Some(json!({
            "autoclave_ref": "A".repeat(5000),
            "cycle_number": 1,
            "test_kind": "helix",
            "test_result": "X".repeat(5000),
            "status": "conforme"
        })),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::UNPROCESSABLE_ENTITY,
        "des champs texte de 5000 caractères doivent être refusés : {resp}"
    );

    cleanup(&db, &f).await;
}

// ── Test 1b : GET liste les pochettes d'un cycle (#4354) ─────────────────────

#[tokio::test]
async fn list_pouches_for_cycle_returns_scanned_codes() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_secretary_token(f.user_id, f.cabinet_id);

    let (_, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/sterilization-cycles",
        &token,
        Some(json!({
            "autoclave_ref": "Autoclave-1",
            "cycle_number": 42,
            "test_kind": "helix",
            "test_result": "virage complet",
            "status": "conforme"
        })),
    )
    .await;
    let cycle_id = created["cycle_id"].as_str().unwrap().to_string();

    for code in ["DM-LIST-1", "DM-LIST-2"] {
        let (status, _) = call(
            state_with(app_pool().await),
            "POST",
            &format!("/v1/cabinet/sterilization-cycles/{cycle_id}/pouches"),
            &token,
            Some(json!({"code": code})),
        )
        .await;
        assert_eq!(status, StatusCode::CREATED);
    }

    let (status, list) = call(
        state_with(app_pool().await),
        "GET",
        &format!("/v1/cabinet/sterilization-cycles/{cycle_id}/pouches"),
        &token,
        None,
    )
    .await;
    assert_eq!(
        status,
        StatusCode::OK,
        "le GET doit exister (#4354, était 405)"
    );
    let pouches = list.as_array().unwrap();
    assert_eq!(pouches.len(), 2);
    let codes: Vec<&str> = pouches
        .iter()
        .map(|p| p["code"].as_str().unwrap())
        .collect();
    assert!(codes.contains(&"DM-LIST-1"));
    assert!(codes.contains(&"DM-LIST-2"));

    cleanup(&db, &f).await;
}

/// #4354 : cycle inexistant/hors tenant → 404 sur le GET aussi.
#[tokio::test]
async fn list_pouches_unknown_cycle_returns_404() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_secretary_token(f.user_id, f.cabinet_id);

    let (status, _) = call(
        state_with(app_pool().await),
        "GET",
        &format!(
            "/v1/cabinet/sterilization-cycles/{}/pouches",
            Uuid::new_v4()
        ),
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);

    cleanup(&db, &f).await;
}

// ── Test 2 : code déjà scanné dans ce cabinet → 409 ──────────────────────────

#[tokio::test]
async fn duplicate_pouch_code_returns_409() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_secretary_token(f.user_id, f.cabinet_id);

    let (_, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/sterilization-cycles",
        &token,
        Some(json!({
            "autoclave_ref": "Autoclave-1",
            "cycle_number": 1,
            "test_kind": "helix",
            "test_result": "virage complet",
            "status": "conforme"
        })),
    )
    .await;
    let cycle_id = created["cycle_id"].as_str().unwrap().to_string();

    let (status, _) = call(
        state_with(app_pool().await),
        "POST",
        &format!("/v1/cabinet/sterilization-cycles/{cycle_id}/pouches"),
        &token,
        Some(json!({"code": "DM-DUP-001"})),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);

    let (status, resp) = call(
        state_with(app_pool().await),
        "POST",
        &format!("/v1/cabinet/sterilization-cycles/{cycle_id}/pouches"),
        &token,
        Some(json!({"code": "DM-DUP-001"})),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT);
    assert_eq!(resp["code"], "pouch_code_already_used");

    cleanup(&db, &f).await;
}

// ── Test 2b (#7253) : plafond de longueur sur `code` ─────────────────────────

#[tokio::test]
async fn oversized_pouch_code_is_rejected() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_secretary_token(f.user_id, f.cabinet_id);

    let (_, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/sterilization-cycles",
        &token,
        Some(json!({
            "autoclave_ref": "Autoclave-1",
            "cycle_number": 1,
            "test_kind": "helix",
            "test_result": "virage complet",
            "status": "conforme"
        })),
    )
    .await;
    let cycle_id = created["cycle_id"].as_str().unwrap().to_string();

    let (status, resp) = call(
        state_with(app_pool().await),
        "POST",
        &format!("/v1/cabinet/sterilization-cycles/{cycle_id}/pouches"),
        &token,
        Some(json!({"code": "Z".repeat(20_000)})),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::UNPROCESSABLE_ENTITY,
        "un code de sachet de 20000 caractères doit être refusé (étiquette \
         sans QR sinon) : {resp}"
    );

    cleanup(&db, &f).await;
}

// ── Test 3 : scan hors tenant → 404 ──────────────────────────────────────────

#[tokio::test]
async fn scan_from_other_cabinet_returns_404() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_secretary_token(f.user_id, f.cabinet_id);

    let (_, created) = call(
        state_with(app_pool().await),
        "POST",
        "/v1/cabinet/sterilization-cycles",
        &token,
        Some(json!({
            "autoclave_ref": "Autoclave-1",
            "cycle_number": 1,
            "test_kind": "helix",
            "test_result": "virage complet",
            "status": "conforme"
        })),
    )
    .await;
    let cycle_id = created["cycle_id"].as_str().unwrap().to_string();

    let other_cabinet_id = Uuid::new_v4();
    let other_user_id = Uuid::new_v4();
    {
        let mut tx = db.begin().await.unwrap();
        sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
            .bind(other_cabinet_id.to_string())
            .execute(&mut *tx)
            .await
            .unwrap();
        sqlx::query(
            "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'pro')",
        )
        .bind(other_user_id)
        .bind(format!("steril-other+{other_user_id}@nubia.test"))
        .execute(&mut *tx)
        .await
        .unwrap();
        sqlx::query(
            "INSERT INTO cabinet (id, raison_sociale, specialite) \
             VALUES ($1, 'Cabinet Sterilization Other', 'dentaire')",
        )
        .bind(other_cabinet_id)
        .execute(&mut *tx)
        .await
        .unwrap();
        tx.commit().await.unwrap();
    }
    let other_token = make_secretary_token(other_user_id, other_cabinet_id);

    let (status, _) = call(
        state_with(app_pool().await),
        "POST",
        &format!("/v1/cabinet/sterilization-cycles/{cycle_id}/pouches"),
        &other_token,
        Some(json!({"code": "DM-999999"})),
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);

    {
        let mut tx = db.begin().await.unwrap();
        sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
            .bind(other_cabinet_id.to_string())
            .execute(&mut *tx)
            .await
            .ok();
        sqlx::query("DELETE FROM cabinet WHERE id = $1")
            .bind(other_cabinet_id)
            .execute(&mut *tx)
            .await
            .ok();
        tx.commit().await.ok();
    }
    sqlx::query("DELETE FROM app_user WHERE id = $1")
        .bind(other_user_id)
        .execute(&db)
        .await
        .ok();

    cleanup(&db, &f).await;
}

// ── Tests (#8930) : GET /v1/cabinet/sterilization-cycles borne via limit/offset
//
// #8920 avait propagé `?status=` à cet endpoint sans appliquer la doctrine
// jumelle de pagination (#8882/#8908/#8919) : tous les cycles du cabinet
// étaient rendus quel que soit le paramètre fourni.

#[tokio::test]
async fn list_limit_and_offset_paginate_by_started_at_desc() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = seed(&db).await;
    let token = make_secretary_token(f.user_id, f.cabinet_id);

    for cycle_number in [1, 2, 3] {
        let (status, created) = call(
            state_with(app_pool().await),
            "POST",
            "/v1/cabinet/sterilization-cycles",
            &token,
            Some(json!({
                "autoclave_ref": "Autoclave-Pagination",
                "cycle_number": cycle_number,
                "test_kind": "helix",
                "test_result": "conforme",
                "status": "conforme"
            })),
        )
        .await;
        assert_eq!(status, StatusCode::CREATED, "{created}");
    }

    // On ne présume pas quel cycle_number gagne le tie-break de `started_at
    // DESC` (résolution micro-seconde du défaut `now()`) : on vérifie plutôt
    // que chaque offset renvoie bien un élément distinct des autres (preuve
    // que `limit`/`offset` sont honorés, pas avalés comme avant #8930, où
    // `?limit=1` et `?limit=1&offset=1` renvoyaient tous deux les 3 cycles).
    let mut seen_cycle_numbers = Vec::new();
    for offset in [0, 1, 2] {
        let (status, page) = call(
            state_with(app_pool().await),
            "GET",
            &format!("/v1/cabinet/sterilization-cycles?limit=1&offset={offset}"),
            &token,
            None,
        )
        .await;
        assert_eq!(status, StatusCode::OK);
        let data = page.as_array().unwrap();
        assert_eq!(
            data.len(),
            1,
            "?limit=1&offset={offset} doit borner à 1 élément : {page}"
        );
        seen_cycle_numbers.push(data[0]["cycle_number"].as_i64().unwrap());
    }
    seen_cycle_numbers.sort_unstable();
    assert_eq!(
        seen_cycle_numbers,
        vec![1, 2, 3],
        "les 3 offsets doivent couvrir les 3 cycles sans doublon"
    );

    let (status, all) = call(
        state_with(app_pool().await),
        "GET",
        "/v1/cabinet/sterilization-cycles",
        &token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(
        all.as_array().unwrap().len(),
        3,
        "sans limit/offset, défaut 200 doit toujours couvrir les 3 cycles : {all}"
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
    let token = make_secretary_token(f.user_id, f.cabinet_id);

    for (query, expected_param) in [
        ("page=2", "page"),
        ("per_page=2", "per_page"),
        ("perPage=2", "perPage"),
        ("pageSize=2", "pageSize"),
    ] {
        let (status, resp) = call(
            state_with(app_pool().await),
            "GET",
            &format!("/v1/cabinet/sterilization-cycles?{query}"),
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
