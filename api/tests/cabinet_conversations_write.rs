//! Tests d'intégration : POST /v1/cabinet/conversations/:id/messages + /read (#3238)

use axum::{
    body::Body,
    http::{Request, StatusCode},
};
use jsonwebtoken::{encode, EncodingKey, Header};
use sqlx::{PgPool, Row};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};
use tower::ServiceExt;
use uuid::Uuid;

use nubia_api::{app, AppState, StubMailer};

const JWT_SECRET: &str = "test-secret-cabinet-conv-write";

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

fn make_pro_token(cabinet_id: Uuid, role: &str, secretariat_id: Option<Uuid>) -> String {
    #[derive(serde::Serialize)]
    struct Claims {
        sub: Uuid,
        kind: String,
        cabinet_id: Uuid,
        role: String,
        secretariat_id: Option<Uuid>,
        exp: u64,
    }
    let exp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs()
        + 900;
    encode(
        &Header::default(),
        &Claims {
            sub: Uuid::new_v4(),
            kind: "pro".into(),
            cabinet_id,
            role: role.into(),
            secretariat_id,
            exp,
        },
        &EncodingKey::from_secret(JWT_SECRET.as_bytes()),
    )
    .unwrap()
}

/// Fixture : cabinet + secrétariat + praticien (rattaché au secrétariat) +
/// patient + RDV existant (requis par le filtre R10, #5715) + conversation.
async fn insert_fixture(db: &PgPool) -> (Uuid, Uuid, Uuid, Uuid) {
    let cabinet_id = Uuid::new_v4();
    let patient_id = Uuid::new_v4();
    let conversation_id = Uuid::new_v4();
    let prac_user_id = Uuid::new_v4();
    let prac_id = Uuid::new_v4();
    let provider_id = Uuid::new_v4();
    let secretariat_id = Uuid::new_v4();

    sqlx::query(
        "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'pro')",
    )
    .bind(prac_user_id)
    .bind(format!("convwrite+{}@nubia.test", prac_user_id))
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
         VALUES ($1, 'Cabinet ConvWrite', 'dentaire')",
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
        "INSERT INTO secretariat (id, cabinet_id, name) VALUES ($1, $2, 'Secrétariat ConvWrite')",
    )
    .bind(secretariat_id)
    .bind(cabinet_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO provider (id, practitioner_id, cabinet_id, user_id, display_name, specialite) \
         VALUES ($1, $2, $3, $4, 'Dr ConvWrite', 'dentaire')",
    )
    .bind(provider_id)
    .bind(prac_id)
    .bind(cabinet_id)
    .bind(prac_user_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO provider_secretariat (provider_id, secretariat_id, active) \
         VALUES ($1, $2, true)",
    )
    .bind(provider_id)
    .bind(secretariat_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO patient (id, cabinet_id, first_name, last_name) \
         VALUES ($1, $2, 'Conv', 'Write')",
    )
    .bind(patient_id)
    .bind(cabinet_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO appointment \
         (id, cabinet_id, patient_id, practitioner_id, starts_at, ends_at, status) \
         VALUES ($1, $2, $3, $4, now() - interval '1 day', \
                 now() - interval '1 day' + interval '30 min', 'confirmed')",
    )
    .bind(Uuid::new_v4())
    .bind(cabinet_id)
    .bind(patient_id)
    .bind(prac_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    sqlx::query("INSERT INTO conversation (id, cabinet_id, patient_id) VALUES ($1, $2, $3)")
        .bind(conversation_id)
        .bind(cabinet_id)
        .bind(patient_id)
        .execute(&mut *tx)
        .await
        .unwrap();
    tx.commit().await.unwrap();

    (cabinet_id, patient_id, conversation_id, secretariat_id)
}

async fn cleanup_fixture(db: &PgPool, cabinet_id: Uuid, patient_id: Uuid, conversation_id: Uuid) {
    let mut tx = db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM message WHERE conversation_id = $1")
        .bind(conversation_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM conversation WHERE id = $1")
        .bind(conversation_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM appointment WHERE cabinet_id = $1")
        .bind(cabinet_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM patient WHERE id = $1")
        .bind(patient_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query(
        "DELETE FROM provider_secretariat \
         WHERE provider_id IN (SELECT id FROM provider WHERE cabinet_id = $1)",
    )
    .bind(cabinet_id)
    .execute(&mut *tx)
    .await
    .ok();
    sqlx::query("DELETE FROM provider WHERE cabinet_id = $1")
        .bind(cabinet_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM secretariat WHERE cabinet_id = $1")
        .bind(cabinet_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM practitioner WHERE cabinet_id = $1")
        .bind(cabinet_id)
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM cabinet WHERE id = $1")
        .bind(cabinet_id)
        .execute(&mut *tx)
        .await
        .ok();
    tx.commit().await.ok();
}

async fn state() -> AppState {
    AppState {
        db: app_pool().await,
        jwt_secret: JWT_SECRET.to_string(),
        mailer: Arc::new(StubMailer),
    }
}

async fn post(token: &str, uri: String, body: Option<&str>) -> (StatusCode, serde_json::Value) {
    let response = app(state().await)
        .oneshot(
            Request::builder()
                .method("POST")
                .uri(uri)
                .header("authorization", format!("Bearer {}", token))
                .header("content-type", "application/json")
                .body(match body {
                    Some(b) => Body::from(b.to_string()),
                    None => Body::empty(),
                })
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    let bytes = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let json = serde_json::from_slice(&bytes).unwrap_or(serde_json::Value::Null);
    (status, json)
}

// ── Test 1 : secrétaire envoie un message → 201 + sender_kind=secretary ──────

#[tokio::test]
async fn secretary_sends_message_201() {
    if !db_available() {
        return;
    }
    let owner = owner_pool().await;
    let (cabinet_id, patient_id, conversation_id, secretariat_id) = insert_fixture(&owner).await;

    let token = make_pro_token(cabinet_id, "secretary", Some(secretariat_id));
    let (status, json) = post(
        &token,
        format!("/v1/cabinet/conversations/{conversation_id}/messages"),
        Some(r#"{"body":"Bonjour, votre RDV est confirmé."}"#),
    )
    .await;

    assert_eq!(status, StatusCode::CREATED, "body: {json}");
    let message_id = json["message_id"].as_str().expect("message_id présent");

    // Vérifie le sender_kind en base.
    let mut tx = owner.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .unwrap();
    let row = sqlx::query("SELECT sender_kind FROM message WHERE id = $1")
        .bind(Uuid::parse_str(message_id).unwrap())
        .fetch_one(&mut *tx)
        .await
        .unwrap();
    let kind: String = row.try_get("sender_kind").unwrap();
    assert_eq!(kind, "secretary");
    drop(tx);

    cleanup_fixture(&owner, cabinet_id, patient_id, conversation_id).await;
}

// ── Test 2 : conversation d'un autre cabinet → 404 ───────────────────────────

#[tokio::test]
async fn cross_tenant_send_returns_404() {
    if !db_available() {
        return;
    }
    let owner = owner_pool().await;
    let (cabinet_id, patient_id, conversation_id, _secretariat_id) = insert_fixture(&owner).await;

    let token = make_pro_token(Uuid::new_v4(), "practitioner", None);
    let (status, _) = post(
        &token,
        format!("/v1/cabinet/conversations/{conversation_id}/messages"),
        Some(r#"{"body":"intrusion"}"#),
    )
    .await;

    assert_eq!(status, StatusCode::NOT_FOUND);

    cleanup_fixture(&owner, cabinet_id, patient_id, conversation_id).await;
}

// ── Test 3 : body vide → 422 ──────────────────────────────────────────────────

#[tokio::test]
async fn empty_body_returns_422() {
    if !db_available() {
        return;
    }
    let owner = owner_pool().await;
    let (cabinet_id, patient_id, conversation_id, _secretariat_id) = insert_fixture(&owner).await;

    let token = make_pro_token(cabinet_id, "practitioner", None);
    let (status, _) = post(
        &token,
        format!("/v1/cabinet/conversations/{conversation_id}/messages"),
        Some(r#"{"body":"   "}"#),
    )
    .await;

    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);

    cleanup_fixture(&owner, cabinet_id, patient_id, conversation_id).await;
}

// ── Test 3bis : body contenant un octet NUL → 422 (#6968) ────────────────────

#[tokio::test]
async fn nul_byte_in_body_returns_422() {
    if !db_available() {
        return;
    }
    let owner = owner_pool().await;
    let (cabinet_id, patient_id, conversation_id, _secretariat_id) = insert_fixture(&owner).await;

    let token = make_pro_token(cabinet_id, "practitioner", None);
    let (status, _) = post(
        &token,
        format!("/v1/cabinet/conversations/{conversation_id}/messages"),
        Some(&serde_json::json!({ "body": "QA-R72b\0x" }).to_string()),
    )
    .await;

    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);

    let count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM message WHERE conversation_id = $1")
        .bind(conversation_id)
        .fetch_one(&owner)
        .await
        .unwrap();
    assert_eq!(count, 0, "aucun message ne doit être inséré avec un NUL");

    cleanup_fixture(&owner, cabinet_id, patient_id, conversation_id).await;
}

// ── Test 3ter : body au-delà de la borne de longueur → 422 (#6968) ───────────

#[tokio::test]
async fn body_over_max_len_returns_422() {
    if !db_available() {
        return;
    }
    let owner = owner_pool().await;
    let (cabinet_id, patient_id, conversation_id, _secretariat_id) = insert_fixture(&owner).await;

    let token = make_pro_token(cabinet_id, "practitioner", None);
    let too_long = "L".repeat(4_001);
    let (status, _) = post(
        &token,
        format!("/v1/cabinet/conversations/{conversation_id}/messages"),
        Some(&serde_json::json!({ "body": too_long }).to_string()),
    )
    .await;

    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);

    let count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM message WHERE conversation_id = $1")
        .bind(conversation_id)
        .fetch_one(&owner)
        .await
        .unwrap();
    assert_eq!(
        count, 0,
        "aucun message ne doit être inséré au-delà de la borne"
    );

    cleanup_fixture(&owner, cabinet_id, patient_id, conversation_id).await;
}

// ── Test 4 : read → 204 et read_at posé sur les messages patient ─────────────

#[tokio::test]
async fn mark_read_204_sets_read_at() {
    if !db_available() {
        return;
    }
    let owner = owner_pool().await;
    let (cabinet_id, patient_id, conversation_id, secretariat_id) = insert_fixture(&owner).await;

    // Insère un message patient non-lu.
    let message_id = Uuid::new_v4();
    {
        let mut tx = owner.begin().await.unwrap();
        sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
            .bind(cabinet_id.to_string())
            .execute(&mut *tx)
            .await
            .unwrap();
        sqlx::query(
            "INSERT INTO message (id, cabinet_id, conversation_id, sender_kind, sender_id, \
             body_ciphertext, body_key_ref) \
             VALUES ($1, $2, $3, 'patient', $4, 'msg'::bytea, 'poc-stub')",
        )
        .bind(message_id)
        .bind(cabinet_id)
        .bind(conversation_id)
        .bind(Uuid::new_v4())
        .execute(&mut *tx)
        .await
        .unwrap();
        tx.commit().await.unwrap();
    }

    let token = make_pro_token(cabinet_id, "secretary", Some(secretariat_id));
    let (status, _) = post(
        &token,
        format!("/v1/cabinet/conversations/{conversation_id}/read"),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::NO_CONTENT);

    let mut tx = owner.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .unwrap();
    let row = sqlx::query("SELECT read_at FROM message WHERE id = $1")
        .bind(message_id)
        .fetch_one(&mut *tx)
        .await
        .unwrap();
    let read_at: Option<chrono::DateTime<chrono::Utc>> = row.try_get("read_at").unwrap();
    assert!(read_at.is_some(), "read_at doit être posé après /read");
    drop(tx);

    cleanup_fixture(&owner, cabinet_id, patient_id, conversation_id).await;
}

// ── GET /v1/cabinet/conversations/:id/messages (#3366) ──────────────────────

async fn get(token: &str, uri: String) -> (StatusCode, serde_json::Value) {
    let response = app(state().await)
        .oneshot(
            Request::builder()
                .method("GET")
                .uri(uri)
                .header("authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    let bytes = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let json = serde_json::from_slice(&bytes).unwrap_or(serde_json::Value::Null);
    (status, json)
}

/// #3366 : ouvrir un fil côté cabinet renvoyait 405 (route GET absente).
/// Le fil doit lister les messages en clair (POC UTF-8) avec `sender`.
#[tokio::test]
async fn cabinet_reads_conversation_messages_200() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let (cabinet_id, patient_id, conversation_id, secretariat_id) = insert_fixture(&db).await;

    let token = make_pro_token(cabinet_id, "secretary", Some(secretariat_id));

    // Un message envoyé par le cabinet, pour peupler le fil.
    let (status, sent) = post(
        &token,
        format!("/v1/cabinet/conversations/{conversation_id}/messages"),
        Some(r#"{"body":"Bonjour, votre devis est prêt."}"#),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);
    // La réponse du POST est un message complet (le front la parse en
    // MessageDto : id/body/sender/created_at).
    assert!(sent["id"].is_string(), "id présent dans la réponse du POST");
    assert_eq!(sent["body"], "Bonjour, votre devis est prêt.");
    assert_eq!(sent["sender"], "secretary");
    assert!(sent["created_at"].is_string());

    let (status, json) = get(
        &token,
        format!("/v1/cabinet/conversations/{conversation_id}/messages"),
    )
    .await;
    assert_eq!(status, StatusCode::OK, "GET fil cabinet doit répondre 200");
    let data = json["data"].as_array().expect("data[]");
    assert_eq!(data.len(), 1);
    assert_eq!(data[0]["body"], "Bonjour, votre devis est prêt.");
    assert_eq!(data[0]["sender"], "secretary");
    assert_eq!(data[0]["sender_kind"], "secretary");
    assert!(data[0]["created_at"].is_string());

    cleanup_fixture(&db, cabinet_id, patient_id, conversation_id).await;
}

/// Cross-tenant : le fil d'un autre cabinet est indistinguable d'un fil
/// inexistant (404).
#[tokio::test]
async fn cabinet_reads_messages_cross_tenant_404() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let (cabinet_id, patient_id, conversation_id, _secretariat_id) = insert_fixture(&db).await;

    let other_token = make_pro_token(Uuid::new_v4(), "practitioner", None);
    let (status, _) = get(
        &other_token,
        format!("/v1/cabinet/conversations/{conversation_id}/messages"),
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);

    cleanup_fixture(&db, cabinet_id, patient_id, conversation_id).await;
}

/// #3373 : la liste cabinet doit exposer l'aperçu du dernier message —
/// sans lui, l'UI affichait « Aucun message » sous chaque fil actif.
#[tokio::test]
async fn cabinet_list_exposes_last_message_preview() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let (cabinet_id, patient_id, conversation_id, _secretariat_id) = insert_fixture(&db).await;

    let token = make_pro_token(cabinet_id, "practitioner", None);
    let (status, _) = post(
        &token,
        format!("/v1/cabinet/conversations/{conversation_id}/messages"),
        Some(r#"{"body":"Aperçu attendu dans la liste."}"#),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);

    let (status, json) = get(&token, "/v1/cabinet/conversations".to_string()).await;
    assert_eq!(status, StatusCode::OK);
    let conv = json["data"]
        .as_array()
        .expect("data[]")
        .iter()
        .find(|c| c["id"] == conversation_id.to_string())
        .expect("la conversation de la fixture doit être listée")
        .clone();
    assert_eq!(
        conv["last_message_preview"], "Aperçu attendu dans la liste.",
        "aperçu du dernier message présent (#3373)"
    );
    assert!(conv["last_message_at"].is_string());

    cleanup_fixture(&db, cabinet_id, patient_id, conversation_id).await;
}

// ── Filtres de qualification GET /v1/cabinet/conversations (#7151) ──────────

/// Pose directement les colonnes de qualification (migration 0298, #7152) —
/// pas d'endpoint de seed dédié, ces tests visent le filtre en lecture, pas
/// l'écriture (couverte par `cabinet_conversation_patch.rs`).
async fn set_qualification(
    db: &PgPool,
    cabinet_id: Uuid,
    conversation_id: Uuid,
    status: &str,
    priority: Option<&str>,
    origin: Option<&str>,
    assignee_user_id: Option<Uuid>,
) {
    let mut tx = db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .unwrap();
    sqlx::query(
        "UPDATE conversation SET status = $1, priority = $2, origin = $3, assignee_user_id = $4 \
         WHERE id = $5",
    )
    .bind(status)
    .bind(priority)
    .bind(origin)
    .bind(assignee_user_id)
    .bind(conversation_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    tx.commit().await.unwrap();
}

#[tokio::test]
async fn filter_by_status_matches_and_excludes() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let (cabinet_id, patient_id, conversation_id, secretariat_id) = insert_fixture(&db).await;
    set_qualification(
        &db,
        cabinet_id,
        conversation_id,
        "in_progress",
        None,
        None,
        None,
    )
    .await;

    let token = make_pro_token(cabinet_id, "secretary", Some(secretariat_id));

    let (status, json) = get(
        &token,
        "/v1/cabinet/conversations?status=in_progress".to_string(),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert!(
        json["data"]
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c["id"] == conversation_id.to_string()),
        "status=in_progress doit inclure la conversation qualifiée in_progress"
    );

    let (status, json) = get(&token, "/v1/cabinet/conversations?status=open".to_string()).await;
    assert_eq!(status, StatusCode::OK);
    assert!(
        !json["data"]
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c["id"] == conversation_id.to_string()),
        "status=open ne doit pas inclure une conversation in_progress"
    );

    cleanup_fixture(&db, cabinet_id, patient_id, conversation_id).await;
}

#[tokio::test]
async fn filter_by_invalid_status_returns_422() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let (cabinet_id, patient_id, conversation_id, secretariat_id) = insert_fixture(&db).await;

    let token = make_pro_token(cabinet_id, "secretary", Some(secretariat_id));
    let (status, _) = get(&token, "/v1/cabinet/conversations?status=bogus".to_string()).await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);

    cleanup_fixture(&db, cabinet_id, patient_id, conversation_id).await;
}

#[tokio::test]
async fn filter_by_priority_matches_and_excludes() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let (cabinet_id, patient_id, conversation_id, secretariat_id) = insert_fixture(&db).await;
    set_qualification(
        &db,
        cabinet_id,
        conversation_id,
        "open",
        Some("urgent"),
        None,
        None,
    )
    .await;

    let token = make_pro_token(cabinet_id, "secretary", Some(secretariat_id));

    let (status, json) = get(
        &token,
        "/v1/cabinet/conversations?priority=urgent".to_string(),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert!(json["data"]
        .as_array()
        .unwrap()
        .iter()
        .any(|c| c["id"] == conversation_id.to_string()));

    let (status, json) = get(&token, "/v1/cabinet/conversations?priority=low".to_string()).await;
    assert_eq!(status, StatusCode::OK);
    assert!(!json["data"]
        .as_array()
        .unwrap()
        .iter()
        .any(|c| c["id"] == conversation_id.to_string()));

    cleanup_fixture(&db, cabinet_id, patient_id, conversation_id).await;
}

#[tokio::test]
async fn filter_by_origin_matches_and_excludes() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let (cabinet_id, patient_id, conversation_id, secretariat_id) = insert_fixture(&db).await;
    set_qualification(
        &db,
        cabinet_id,
        conversation_id,
        "open",
        None,
        Some("phone"),
        None,
    )
    .await;

    let token = make_pro_token(cabinet_id, "secretary", Some(secretariat_id));

    let (status, json) = get(&token, "/v1/cabinet/conversations?origin=phone".to_string()).await;
    assert_eq!(status, StatusCode::OK);
    assert!(json["data"]
        .as_array()
        .unwrap()
        .iter()
        .any(|c| c["id"] == conversation_id.to_string()));

    let (status, json) = get(&token, "/v1/cabinet/conversations?origin=web".to_string()).await;
    assert_eq!(status, StatusCode::OK);
    assert!(!json["data"]
        .as_array()
        .unwrap()
        .iter()
        .any(|c| c["id"] == conversation_id.to_string()));

    cleanup_fixture(&db, cabinet_id, patient_id, conversation_id).await;
}

#[tokio::test]
async fn filter_by_scope_matches_and_excludes() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    // La conversation de la fixture a `scope='patient_cabinet'` (défaut, migration 0007).
    let (cabinet_id, patient_id, conversation_id, secretariat_id) = insert_fixture(&db).await;

    let token = make_pro_token(cabinet_id, "secretary", Some(secretariat_id));

    let (status, json) = get(
        &token,
        "/v1/cabinet/conversations?scope=patient_cabinet".to_string(),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert!(
        json["data"]
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c["id"] == conversation_id.to_string()),
        "scope=patient_cabinet doit inclure la conversation de même scope"
    );

    let (status, json) = get(
        &token,
        "/v1/cabinet/conversations?scope=patient_pharmacy".to_string(),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert!(
        !json["data"]
            .as_array()
            .unwrap()
            .iter()
            .any(|c| c["id"] == conversation_id.to_string()),
        "scope=patient_pharmacy ne doit pas inclure une conversation patient_cabinet"
    );

    cleanup_fixture(&db, cabinet_id, patient_id, conversation_id).await;
}

// ── Régression #8707 : `scope` hors vocabulaire → 422 (pas le complémentaire
// silencieux de `clinical`) ──────────────────────────────────────────────────

#[tokio::test]
async fn filter_by_invalid_scope_returns_422() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let (cabinet_id, patient_id, conversation_id, secretariat_id) = insert_fixture(&db).await;

    let token = make_pro_token(cabinet_id, "secretary", Some(secretariat_id));

    let (status, _) = get(&token, "/v1/cabinet/conversations?scope=bogus".to_string()).await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);

    // Casse différente d'une valeur valide (`CLINICAL` au lieu de `clinical`) :
    // tombait auparavant dans le bras `_` attrape-tout et rendait le
    // complémentaire exact (tout sauf clinical) au lieu d'un refus.
    let (status, _) = get(
        &token,
        "/v1/cabinet/conversations?scope=PATIENT_CABINET".to_string(),
    )
    .await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);

    let (status, _) = get(&token, "/v1/cabinet/conversations?scope=".to_string()).await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);

    cleanup_fixture(&db, cabinet_id, patient_id, conversation_id).await;
}

#[tokio::test]
async fn filter_by_assignee_matches_and_excludes() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let (cabinet_id, patient_id, conversation_id, secretariat_id) = insert_fixture(&db).await;
    let assignee_id = Uuid::new_v4();
    sqlx::query(
        "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'pro')",
    )
    .bind(assignee_id)
    .bind(format!("convfilter-assignee+{}@nubia.test", assignee_id))
    .execute(&db)
    .await
    .unwrap();
    set_qualification(
        &db,
        cabinet_id,
        conversation_id,
        "open",
        None,
        None,
        Some(assignee_id),
    )
    .await;

    let token = make_pro_token(cabinet_id, "secretary", Some(secretariat_id));

    let (status, json) = get(
        &token,
        format!("/v1/cabinet/conversations?assignee={assignee_id}"),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert!(json["data"]
        .as_array()
        .unwrap()
        .iter()
        .any(|c| c["id"] == conversation_id.to_string()));

    let (status, json) = get(
        &token,
        format!("/v1/cabinet/conversations?assignee={}", Uuid::new_v4()),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert!(!json["data"]
        .as_array()
        .unwrap()
        .iter()
        .any(|c| c["id"] == conversation_id.to_string()));

    cleanup_fixture(&db, cabinet_id, patient_id, conversation_id).await;
}

/// Régression #7614 : `motif` (migration 0298, #7152) était persisté par le
/// `PATCH` mais jamais restitué par `GET /v1/cabinet/conversations`.
#[tokio::test]
async fn motif_is_returned_by_get() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let (cabinet_id, patient_id, conversation_id, secretariat_id) = insert_fixture(&db).await;

    let mut tx = db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .unwrap();
    sqlx::query("UPDATE conversation SET motif = $1 WHERE id = $2")
        .bind("QA-R97 rappel ordonnance")
        .bind(conversation_id)
        .execute(&mut *tx)
        .await
        .unwrap();
    tx.commit().await.unwrap();

    let token = make_pro_token(cabinet_id, "secretary", Some(secretariat_id));
    let (status, json) = get(&token, "/v1/cabinet/conversations".to_string()).await;
    assert_eq!(status, StatusCode::OK);
    let conv = json["data"]
        .as_array()
        .expect("data[]")
        .iter()
        .find(|c| c["id"] == conversation_id.to_string())
        .expect("la conversation de la fixture doit être listée");
    assert_eq!(conv["motif"], "QA-R97 rappel ordonnance");

    cleanup_fixture(&db, cabinet_id, patient_id, conversation_id).await;
}

/// #7608 : practitioner/admin portent aussi un `secretariat_id` dans leur JWT
/// (rattachement à un secrétariat) — la liste ne doit pas 500 pour autant,
/// seule `secretary` applique le cloisonnement R10 sur ce paramètre.
#[tokio::test]
async fn practitioner_and_admin_with_secretariat_id_get_200() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let (cabinet_id, patient_id, conversation_id, secretariat_id) = insert_fixture(&db).await;

    for role in ["practitioner", "admin"] {
        let token = make_pro_token(cabinet_id, role, Some(secretariat_id));
        let (status, json) = get(&token, "/v1/cabinet/conversations".to_string()).await;
        assert_eq!(status, StatusCode::OK, "role={role}");
        assert!(
            json["data"]
                .as_array()
                .expect("data[]")
                .iter()
                .any(|c| c["id"] == conversation_id.to_string()),
            "role={role} doit lister la conversation de la fixture"
        );
    }

    cleanup_fixture(&db, cabinet_id, patient_id, conversation_id).await;
}
