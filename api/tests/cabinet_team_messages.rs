//! Tests d'intégration : GET/POST /v1/cabinet/messages (messagerie interne
//! d'équipe, #4156).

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

const JWT_SECRET: &str = "test-secret-cabinet-team-messages";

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

fn make_state(db: PgPool) -> AppState {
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
    #[derive(serde::Serialize)]
    struct Claims {
        sub: Uuid,
        kind: String,
        cabinet_id: Uuid,
        role: String,
        exp: u64,
    }
    encode(
        &Header::default(),
        &Claims {
            sub,
            kind: "pro".into(),
            cabinet_id,
            role: role.into(),
            exp: exp(),
        },
        &EncodingKey::from_secret(JWT_SECRET.as_bytes()),
    )
    .unwrap()
}

fn make_patient_token(sub: Uuid, account_id: Uuid) -> String {
    #[derive(serde::Serialize)]
    struct Claims {
        sub: Uuid,
        kind: String,
        account_id: Uuid,
        exp: u64,
    }
    encode(
        &Header::default(),
        &Claims {
            sub,
            kind: "patient".into(),
            account_id,
            exp: exp(),
        },
        &EncodingKey::from_secret(JWT_SECRET.as_bytes()),
    )
    .unwrap()
}

struct Fixtures {
    cabinet_id: Uuid,
    user_id: Uuid,
}

/// Insère cabinet + app_user (secretary, pas de fiche practitioner/provider)
/// + son `cabinet_membership` (role secretary, #6543 : source de `sender_role`).
async fn insert_fixtures(db: &PgPool) -> Fixtures {
    let cabinet_id = Uuid::new_v4();
    let user_id = Uuid::new_v4();

    sqlx::query(
        "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'pro')",
    )
    .bind(user_id)
    .bind(format!("team-msg+{}@nubia.test", user_id))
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
         VALUES ($1, 'Cabinet Team Messages Test', 'dentaire')",
    )
    .bind(cabinet_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO cabinet_membership (cabinet_id, user_id, role) VALUES ($1, $2, 'secretary')",
    )
    .bind(cabinet_id)
    .bind(user_id)
    .execute(&mut *tx)
    .await
    .unwrap();
    tx.commit().await.unwrap();

    Fixtures {
        cabinet_id,
        user_id,
    }
}

async fn cleanup_fixtures(db: &PgPool, f: &Fixtures) {
    let mut tx = db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(f.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .ok();
    sqlx::query("DELETE FROM cabinet_messages WHERE cabinet_id = $1")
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
    sqlx::query("DELETE FROM app_user WHERE id = $1")
        .bind(f.user_id)
        .execute(db)
        .await
        .ok();
}

// ── Test 1 : POST puis GET → message présent avec repli "Membre du cabinet" ──

#[tokio::test]
async fn post_then_get_returns_message_with_generic_fallback_name() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = insert_fixtures(&db).await;
    let token = make_pro_token(f.user_id, f.cabinet_id, "secretary");

    let post_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/messages")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(
                    json!({ "body": "Réunion d'équipe à 12h30." }).to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(post_resp.status(), StatusCode::CREATED);
    let post_bytes = axum::body::to_bytes(post_resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let posted: serde_json::Value = serde_json::from_slice(&post_bytes).unwrap();
    let message_id = posted["id"].as_str().unwrap().to_string();

    let get_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("GET")
                .uri("/v1/cabinet/messages")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(get_resp.status(), StatusCode::OK);
    let get_bytes = axum::body::to_bytes(get_resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&get_bytes).unwrap();
    let data = v["data"].as_array().unwrap();
    let item = data
        .iter()
        .find(|m| m["id"] == message_id)
        .expect("message présent dans le fil");
    assert_eq!(item["body"], "Réunion d'équipe à 12h30.");
    // Pas de fiche provider ni de prénom/nom pour cette secrétaire (#6714) →
    // repli sur le libellé générique documenté, jamais sur l'e-mail.
    assert_eq!(item["sender_name"], "Membre du cabinet");

    cleanup_fixtures(&db, &f).await;
}

// ── Test 2 : body vide → 422, rien inséré ─────────────────────────────────────

#[tokio::test]
async fn post_empty_body_returns_422() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = insert_fixtures(&db).await;
    let token = make_pro_token(f.user_id, f.cabinet_id, "secretary");

    let resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/messages")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(json!({ "body": "   " }).to_string()))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::UNPROCESSABLE_ENTITY);

    let mut tx = db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(f.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .unwrap();
    let count: i64 =
        sqlx::query("SELECT count(*) AS n FROM cabinet_messages WHERE cabinet_id = $1")
            .bind(f.cabinet_id)
            .fetch_one(&mut *tx)
            .await
            .unwrap()
            .try_get("n")
            .unwrap();
    tx.commit().await.unwrap();
    assert_eq!(count, 0);

    cleanup_fixtures(&db, &f).await;
}

// ── Test 2ter (#7738) : body réduit à `@` (mention amorcée puis abandonnée)
// → 422, rien inséré ─────────────────────────────────────────────────────────

#[tokio::test]
async fn post_bare_mention_sigil_body_returns_422() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = insert_fixtures(&db).await;
    let token = make_pro_token(f.user_id, f.cabinet_id, "secretary");

    let resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/messages")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(json!({ "body": "@" }).to_string()))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::UNPROCESSABLE_ENTITY);

    let mut tx = db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(f.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .unwrap();
    let count: i64 =
        sqlx::query("SELECT count(*) AS n FROM cabinet_messages WHERE cabinet_id = $1")
            .bind(f.cabinet_id)
            .fetch_one(&mut *tx)
            .await
            .unwrap()
            .try_get("n")
            .unwrap();
    tx.commit().await.unwrap();
    assert_eq!(count, 0);

    cleanup_fixtures(&db, &f).await;
}

// ── Test 2bis (#4410) : octet NUL dans body → 422 (pas 500) ─────────────────

#[tokio::test]
async fn post_nul_byte_in_body_returns_422() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = insert_fixtures(&db).await;
    let token = make_pro_token(f.user_id, f.cabinet_id, "secretary");

    let resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/messages")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(json!({ "body": "a\u{0}b" }).to_string()))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::UNPROCESSABLE_ENTITY);

    cleanup_fixtures(&db, &f).await;
}

// ── Test 2quater (#8209) : body au-delà de MAX_TEAM_MESSAGE_LEN → 422,
// rien inséré ──────────────────────────────────────────────────────────────

#[tokio::test]
async fn post_body_over_max_len_returns_422() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = insert_fixtures(&db).await;
    let token = make_pro_token(f.user_id, f.cabinet_id, "secretary");

    let resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/messages")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(
                    json!({ "body": "x".repeat(50_000) }).to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::UNPROCESSABLE_ENTITY);

    let mut tx = db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(f.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .unwrap();
    let count: i64 =
        sqlx::query("SELECT count(*) AS n FROM cabinet_messages WHERE cabinet_id = $1")
            .bind(f.cabinet_id)
            .fetch_one(&mut *tx)
            .await
            .unwrap()
            .try_get("n")
            .unwrap();
    tx.commit().await.unwrap();
    assert_eq!(count, 0);

    cleanup_fixtures(&db, &f).await;
}

// ── Test 3 : patient → 403 sur GET et POST ────────────────────────────────────

#[tokio::test]
async fn patient_token_forbidden() {
    if !db_available() {
        return;
    }
    let token = make_patient_token(Uuid::new_v4(), Uuid::new_v4());

    let get_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("GET")
                .uri("/v1/cabinet/messages")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(get_resp.status(), StatusCode::FORBIDDEN);

    let post_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/messages")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(json!({ "body": "Salut" }).to_string()))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(post_resp.status(), StatusCode::FORBIDDEN);
}

// ── Test 4bis (#4416) : un COLLÈGUE (autre user) voit le message dans le fil ──
// Repro exacte de l'issue : secrétaire poste, praticien (autre app_user, même
// cabinet) lit — avant le fix, GET renvoyait toujours {"data":[]} pour
// quiconque (INNER JOIN app_user sous RLS self-only éliminait tout).

#[tokio::test]
async fn colleague_sees_message_in_shared_thread() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = insert_fixtures(&db).await;
    let sender_token = make_pro_token(f.user_id, f.cabinet_id, "secretary");

    // Second membre du même cabinet — le "collègue" qui va lire le fil.
    let colleague_id = Uuid::new_v4();
    sqlx::query(
        "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'pro')",
    )
    .bind(colleague_id)
    .bind(format!("team-msg-colleague+{}@nubia.test", colleague_id))
    .execute(&db)
    .await
    .unwrap();
    let colleague_token = make_pro_token(colleague_id, f.cabinet_id, "practitioner");

    let post_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/messages")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", sender_token))
                .body(Body::from(
                    json!({ "body": "QA-teamproof-marker-777" }).to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(post_resp.status(), StatusCode::CREATED);

    let get_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("GET")
                .uri("/v1/cabinet/messages")
                .header("Authorization", format!("Bearer {}", colleague_token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(get_resp.status(), StatusCode::OK);
    let bytes = axum::body::to_bytes(get_resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    let data = v["data"].as_array().unwrap();
    let item = data
        .iter()
        .find(|m| m["body"] == "QA-teamproof-marker-777")
        .expect("le message du collègue doit être visible dans le fil partagé");
    // #6543 : le nom de l'émetteur est résolu par sender (GUC repositionné
    // par auteur), pas par viewer — visible même sans fiche provider.
    // #6714 : sans prénom/nom, repli générique, jamais l'e-mail.
    assert_eq!(item["sender_name"], "Membre du cabinet");
    assert_eq!(item["sender_role"], "Secrétaire");

    sqlx::query("DELETE FROM app_user WHERE id = $1")
        .bind(colleague_id)
        .execute(&db)
        .await
        .ok();
    cleanup_fixtures(&db, &f).await;
}

// ── Test 4ter (#6543) : secrétaire avec prénom/nom → nom lisible + pastille ──
// Repro exacte de l'issue : sans fiche provider, sender_name partait
// jusqu'ici sur l'e-mail brut, et sender_role n'existait pas dans le contrat.

#[tokio::test]
async fn secretary_with_name_gets_readable_name_and_role_label() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = insert_fixtures(&db).await;
    sqlx::query("UPDATE app_user SET first_name = $1, last_name = $2 WHERE id = $3")
        .bind("Sonia")
        .bind("Accueil")
        .bind(f.user_id)
        .execute(&db)
        .await
        .unwrap();
    let token = make_pro_token(f.user_id, f.cabinet_id, "secretary");

    let post_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/messages")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(
                    json!({ "body": "QA-team-role-marker" }).to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(post_resp.status(), StatusCode::CREATED);

    let get_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("GET")
                .uri("/v1/cabinet/messages")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(get_resp.status(), StatusCode::OK);
    let bytes = axum::body::to_bytes(get_resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    let data = v["data"].as_array().unwrap();
    let item = data
        .iter()
        .find(|m| m["body"] == "QA-team-role-marker")
        .expect("message présent dans le fil");
    // Nom lisible, pas l'e-mail technique.
    assert_eq!(item["sender_name"], "Sonia Accueil");
    assert_eq!(item["sender_role"], "Secrétaire");

    cleanup_fixtures(&db, &f).await;
}

// ── Test 5 (#8208) : mentions `@Nom` dérivées du body à la lecture ──────────

#[tokio::test]
async fn get_derives_mentions_from_body() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = insert_fixtures(&db).await;
    let token = make_pro_token(f.user_id, f.cabinet_id, "secretary");

    let post_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/messages")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(
                    json!({ "body": "@Sarah tu peux la contacter ?" }).to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(post_resp.status(), StatusCode::CREATED);

    let get_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("GET")
                .uri("/v1/cabinet/messages")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(get_resp.status(), StatusCode::OK);
    let bytes = axum::body::to_bytes(get_resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    let data = v["data"].as_array().unwrap();
    let item = data
        .iter()
        .find(|m| m["body"] == "@Sarah tu peux la contacter ?")
        .expect("message présent dans le fil");
    assert_eq!(item["mentions"], json!(["Sarah"]));
    assert!(item["reference"].is_null());

    cleanup_fixtures(&db, &f).await;
}

// ── Test 6 (#8208) : reference jointe à l'envoi → carte en ligne alimentable ─

#[tokio::test]
async fn post_with_reference_then_get_returns_it() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = insert_fixtures(&db).await;
    let token = make_pro_token(f.user_id, f.cabinet_id, "secretary");
    let target_id = Uuid::new_v4();

    let post_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/messages")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(
                    json!({
                        "body": "Peux-tu reprogrammer le labo ?",
                        "reference": {
                            "type": "lab_work_order",
                            "target_id": target_id,
                            "title": "Couronne céramo-métallique · dent 26",
                            "subtitle": "Labo Kléber · à programmer",
                        }
                    })
                    .to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(post_resp.status(), StatusCode::CREATED);

    let get_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("GET")
                .uri("/v1/cabinet/messages")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(get_resp.status(), StatusCode::OK);
    let bytes = axum::body::to_bytes(get_resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    let data = v["data"].as_array().unwrap();
    let item = data
        .iter()
        .find(|m| m["body"] == "Peux-tu reprogrammer le labo ?")
        .expect("message présent dans le fil");
    assert_eq!(
        item["reference"],
        json!({
            "type": "lab_work_order",
            "target_id": target_id,
            "title": "Couronne céramo-métallique · dent 26",
            "subtitle": "Labo Kléber · à programmer",
        })
    );

    cleanup_fixtures(&db, &f).await;
}

// ── Test 7 (#8208) : reference de type inconnu → 422, rien inséré ───────────

#[tokio::test]
async fn post_with_unknown_reference_type_returns_422() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = insert_fixtures(&db).await;
    let token = make_pro_token(f.user_id, f.cabinet_id, "secretary");

    let resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/messages")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(
                    json!({
                        "body": "Message",
                        "reference": {
                            "type": "not_a_real_type",
                            "target_id": Uuid::new_v4(),
                            "title": "Titre",
                            "subtitle": "Sous-titre",
                        }
                    })
                    .to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::UNPROCESSABLE_ENTITY);

    let mut tx = db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(f.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .unwrap();
    let count: i64 =
        sqlx::query("SELECT count(*) AS n FROM cabinet_messages WHERE cabinet_id = $1")
            .bind(f.cabinet_id)
            .fetch_one(&mut *tx)
            .await
            .unwrap()
            .try_get("n")
            .unwrap();
    tx.commit().await.unwrap();
    assert_eq!(count, 0);

    cleanup_fixtures(&db, &f).await;
}

// ── Test 7bis (#8229) : reference.title / reference.subtitle au-delà de
// MAX_REFERENCE_LABEL_LEN → 422, rien inséré ────────────────────────────────

#[tokio::test]
async fn post_with_reference_title_over_max_len_returns_422() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = insert_fixtures(&db).await;
    let token = make_pro_token(f.user_id, f.cabinet_id, "secretary");

    let resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/messages")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(
                    json!({
                        "body": "Message",
                        "reference": {
                            "type": "lab_work_order",
                            "target_id": Uuid::new_v4(),
                            "title": "T".repeat(50_000),
                            "subtitle": "Sous-titre",
                        }
                    })
                    .to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::UNPROCESSABLE_ENTITY);

    let mut tx = db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(f.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .unwrap();
    let count: i64 =
        sqlx::query("SELECT count(*) AS n FROM cabinet_messages WHERE cabinet_id = $1")
            .bind(f.cabinet_id)
            .fetch_one(&mut *tx)
            .await
            .unwrap()
            .try_get("n")
            .unwrap();
    tx.commit().await.unwrap();
    assert_eq!(count, 0);

    cleanup_fixtures(&db, &f).await;
}

// ── Test 4 : isolation tenant — un cabinet ne voit pas les messages de l'autre ─

#[tokio::test]
async fn cross_tenant_isolation() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f1 = insert_fixtures(&db).await;
    let f2 = insert_fixtures(&db).await;
    let token1 = make_pro_token(f1.user_id, f1.cabinet_id, "secretary");
    let token2 = make_pro_token(f2.user_id, f2.cabinet_id, "secretary");

    let post_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/messages")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token1))
                .body(Body::from(
                    json!({ "body": "Message cabinet 1" }).to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(post_resp.status(), StatusCode::CREATED);

    let get_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("GET")
                .uri("/v1/cabinet/messages")
                .header("Authorization", format!("Bearer {}", token2))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(get_resp.status(), StatusCode::OK);
    let bytes = axum::body::to_bytes(get_resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(v["data"].as_array().unwrap().len(), 0);

    cleanup_fixtures(&db, &f1).await;
    cleanup_fixtures(&db, &f2).await;
}

// ── Test 8 (#8205) : GET /v1/cabinet/messages/pinned renvoie les épinglés
// quelle que soit la fenêtre de pagination de GET /v1/cabinet/messages ─────

#[tokio::test]
async fn pinned_endpoint_returns_only_pinned_messages() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = insert_fixtures(&db).await;
    let token = make_pro_token(f.user_id, f.cabinet_id, "secretary");

    let post_unpinned = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/messages")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(
                    json!({ "body": "QA-pinned-endpoint-not-pinned" }).to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(post_unpinned.status(), StatusCode::CREATED);

    let post_pinned = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/messages")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(
                    json!({ "body": "QA-pinned-endpoint-pinned" }).to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(post_pinned.status(), StatusCode::CREATED);
    let bytes = axum::body::to_bytes(post_pinned.into_body(), usize::MAX)
        .await
        .unwrap();
    let pinned_id: String = serde_json::from_slice::<serde_json::Value>(&bytes).unwrap()["id"]
        .as_str()
        .unwrap()
        .to_string();

    let pin_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri(format!("/v1/cabinet/messages/{}/pin", pinned_id))
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(pin_resp.status(), StatusCode::OK);

    let get_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("GET")
                .uri("/v1/cabinet/messages/pinned")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(get_resp.status(), StatusCode::OK);
    let bytes = axum::body::to_bytes(get_resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    let data = v["data"].as_array().unwrap();
    assert_eq!(data.len(), 1);
    assert_eq!(data[0]["id"], pinned_id);
    assert_eq!(data[0]["pinned"], true);

    cleanup_fixtures(&db, &f).await;
}

// ── Test 8b (#9133) : plusieurs épinglages sur le même cabinet sont TOUS
// renvoyés par GET /v1/cabinet/messages/pinned, le plus récent en tête ────

#[tokio::test]
async fn pinned_endpoint_returns_all_pins_most_recent_first() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = insert_fixtures(&db).await;
    let token = make_pro_token(f.user_id, f.cabinet_id, "secretary");

    let mut pinned_ids = Vec::new();
    for body in ["QA-9133-pin-1", "QA-9133-pin-2", "QA-9133-pin-3"] {
        let post_resp = app(make_state(app_pool().await))
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/v1/cabinet/messages")
                    .header("content-type", "application/json")
                    .header("Authorization", format!("Bearer {}", token))
                    .body(Body::from(json!({ "body": body }).to_string()))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(post_resp.status(), StatusCode::CREATED);
        let bytes = axum::body::to_bytes(post_resp.into_body(), usize::MAX)
            .await
            .unwrap();
        let message_id: String =
            serde_json::from_slice::<serde_json::Value>(&bytes).unwrap()["id"]
                .as_str()
                .unwrap()
                .to_string();

        let pin_resp = app(make_state(app_pool().await))
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri(format!("/v1/cabinet/messages/{}/pin", message_id))
                    .header("Authorization", format!("Bearer {}", token))
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(pin_resp.status(), StatusCode::OK);
        pinned_ids.push(message_id);
    }

    let get_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("GET")
                .uri("/v1/cabinet/messages/pinned")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(get_resp.status(), StatusCode::OK);
    let bytes = axum::body::to_bytes(get_resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    let data = v["data"].as_array().unwrap();
    assert_eq!(
        data.len(),
        3,
        "les 3 épinglages doivent être renvoyés, pas seulement le plus ancien"
    );
    let returned_ids: Vec<&str> = data.iter().map(|m| m["id"].as_str().unwrap()).collect();
    let expected_ids: Vec<&str> = pinned_ids.iter().rev().map(String::as_str).collect();
    assert_eq!(
        returned_ids, expected_ids,
        "le plus récent épinglage doit arriver en tête"
    );

    cleanup_fixtures(&db, &f).await;
}

// ── Test 9 (#8205) : un message épinglé plus ancien que la fenêtre des 100
// derniers messages reste visible via GET /v1/cabinet/messages/pinned ─────

#[tokio::test]
async fn pinned_endpoint_survives_default_window() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = insert_fixtures(&db).await;
    let token = make_pro_token(f.user_id, f.cabinet_id, "secretary");

    let post_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/messages")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(
                    json!({ "body": "QA-pinned-old-message" }).to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(post_resp.status(), StatusCode::CREATED);
    let bytes = axum::body::to_bytes(post_resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let old_id: String = serde_json::from_slice::<serde_json::Value>(&bytes).unwrap()["id"]
        .as_str()
        .unwrap()
        .to_string();

    let pin_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri(format!("/v1/cabinet/messages/{}/pin", old_id))
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(pin_resp.status(), StatusCode::OK);

    // Simule une fenêtre de 100 messages plus récents que le message
    // épinglé, sans recréer 100 fixtures : on recule `created_at` du
    // message épinglé plutôt que d'insérer 100 messages plus récents.
    let mut tx = db.begin().await.unwrap();
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(f.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .unwrap();
    sqlx::query(
        "UPDATE cabinet_messages SET created_at = now() - interval '200 days' WHERE id = $1",
    )
    .bind(Uuid::parse_str(&old_id).unwrap())
    .execute(&mut *tx)
    .await
    .unwrap();
    tx.commit().await.unwrap();

    for i in 0..100 {
        let resp = app(make_state(app_pool().await))
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/v1/cabinet/messages")
                    .header("content-type", "application/json")
                    .header("Authorization", format!("Bearer {}", token))
                    .body(Body::from(
                        json!({ "body": format!("QA-filler-{}", i) }).to_string(),
                    ))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::CREATED);
    }

    let get_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("GET")
                .uri("/v1/cabinet/messages")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    let bytes = axum::body::to_bytes(get_resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    let data = v["data"].as_array().unwrap();
    assert!(
        !data.iter().any(|m| m["id"] == old_id),
        "le message épinglé doit être sorti de la fenêtre par défaut de GET /v1/cabinet/messages"
    );

    let pinned_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("GET")
                .uri("/v1/cabinet/messages/pinned")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(pinned_resp.status(), StatusCode::OK);
    let bytes = axum::body::to_bytes(pinned_resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    let data = v["data"].as_array().unwrap();
    assert_eq!(
        data.iter().filter(|m| m["id"] == old_id).count(),
        1,
        "le message épinglé doit rester visible via /pinned malgré son âge"
    );

    cleanup_fixtures(&db, &f).await;
}

// ── Test 10 (#8204) : DELETE /v1/cabinet/messages/:id/pin désépingle un
// message, de façon idempotente, et le retire de GET /v1/cabinet/messages/pinned ─

#[tokio::test]
async fn unpin_removes_message_from_pinned_list_and_is_idempotent() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = insert_fixtures(&db).await;
    let token = make_pro_token(f.user_id, f.cabinet_id, "secretary");

    let post_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/messages")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(
                    json!({ "body": "QA-unpin-endpoint" }).to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(post_resp.status(), StatusCode::CREATED);
    let bytes = axum::body::to_bytes(post_resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let message_id: String = serde_json::from_slice::<serde_json::Value>(&bytes).unwrap()["id"]
        .as_str()
        .unwrap()
        .to_string();

    let pin_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri(format!("/v1/cabinet/messages/{}/pin", message_id))
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(pin_resp.status(), StatusCode::OK);

    // Première désépinglage : doit réussir et sortir le message de /pinned.
    let unpin_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("DELETE")
                .uri(format!("/v1/cabinet/messages/{}/pin", message_id))
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(unpin_resp.status(), StatusCode::OK);
    let bytes = axum::body::to_bytes(unpin_resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(v["pinned"], false);

    let pinned_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("GET")
                .uri("/v1/cabinet/messages/pinned")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(pinned_resp.status(), StatusCode::OK);
    let bytes = axum::body::to_bytes(pinned_resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    let data = v["data"].as_array().unwrap();
    assert!(
        !data.iter().any(|m| m["id"] == message_id),
        "le message désépinglé ne doit plus apparaître dans /pinned"
    );

    // Rejeu : idempotent, toujours 200.
    let unpin_again = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("DELETE")
                .uri(format!("/v1/cabinet/messages/{}/pin", message_id))
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(unpin_again.status(), StatusCode::OK);

    cleanup_fixtures(&db, &f).await;
}

// ── Test 11 (#8204) : DELETE /v1/cabinet/messages/:id/pin — id inconnu → 404,
// jeton patient → 403 ──────────────────────────────────────────────────────

#[tokio::test]
async fn unpin_unknown_id_404_and_patient_forbidden() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let f = insert_fixtures(&db).await;
    let token = make_pro_token(f.user_id, f.cabinet_id, "secretary");

    let unknown_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("DELETE")
                .uri(format!("/v1/cabinet/messages/{}/pin", Uuid::new_v4()))
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(unknown_resp.status(), StatusCode::NOT_FOUND);

    let post_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/messages")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(
                    json!({ "body": "QA-unpin-patient-forbidden" }).to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(post_resp.status(), StatusCode::CREATED);
    let bytes = axum::body::to_bytes(post_resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let message_id: String = serde_json::from_slice::<serde_json::Value>(&bytes).unwrap()["id"]
        .as_str()
        .unwrap()
        .to_string();

    let patient_token = make_patient_token(Uuid::new_v4(), Uuid::new_v4());
    let patient_resp = app(make_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("DELETE")
                .uri(format!("/v1/cabinet/messages/{}/pin", message_id))
                .header("Authorization", format!("Bearer {}", patient_token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(patient_resp.status(), StatusCode::FORBIDDEN);

    cleanup_fixtures(&db, &f).await;
}
