//! Tests d'intégration : GET/POST/PATCH/DELETE /v1/cabinet/members

use axum::{
    body::Body,
    http::{Request, StatusCode},
};
use jsonwebtoken::{encode, EncodingKey, Header};
use serde_json::json;
use sqlx::PgPool;
use std::sync::Arc;
use tower::ServiceExt;
use uuid::Uuid;

use nubia_api::{app, AppState, StubMailer};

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

fn db_available() -> bool {
    std::env::var("APP_DATABASE_URL").is_ok() && std::env::var("DATABASE_URL").is_ok()
}

/// Crée un JWT signé avec le rôle `manager` (même secret que le stub).
fn make_manager_token(sub: Uuid, cabinet_id: Uuid) -> String {
    #[derive(serde::Serialize)]
    struct Claims {
        sub: Uuid,
        kind: String,
        cabinet_id: Uuid,
        role: String,
        exp: u64,
    }
    let exp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs()
        + 900;
    encode(
        &Header::default(),
        &Claims {
            sub,
            kind: "pro".into(),
            cabinet_id,
            role: "manager".into(),
            exp,
        },
        &EncodingKey::from_secret(b"test-secret"),
    )
    .unwrap()
}

/// Crée un JWT signé avec le rôle `admin` (même secret que le stub) — sert à
/// simuler le jeton leurre anti-énumération (#3748) de `POST /v1/pro/register`,
/// dont le `cabinet_id` n'existe jamais en base.
fn make_admin_token(sub: Uuid, cabinet_id: Uuid) -> String {
    #[derive(serde::Serialize)]
    struct Claims {
        sub: Uuid,
        kind: String,
        cabinet_id: Uuid,
        role: String,
        exp: u64,
    }
    let exp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs()
        + 900;
    encode(
        &Header::default(),
        &Claims {
            sub,
            kind: "pro".into(),
            cabinet_id,
            role: "admin".into(),
            exp,
        },
        &EncodingKey::from_secret(b"test-secret"),
    )
    .unwrap()
}

/// Crée un JWT signé avec le rôle `secretary` (même secret que le stub).
fn make_secretary_token(sub: Uuid, cabinet_id: Uuid) -> String {
    #[derive(serde::Serialize)]
    struct Claims {
        sub: Uuid,
        kind: String,
        cabinet_id: Uuid,
        role: String,
        exp: u64,
    }
    let exp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs()
        + 900;
    encode(
        &Header::default(),
        &Claims {
            sub,
            kind: "pro".into(),
            cabinet_id,
            role: "secretary".into(),
            exp,
        },
        &EncodingKey::from_secret(b"test-secret"),
    )
    .unwrap()
}

fn make_state(db: PgPool) -> AppState {
    AppState {
        db,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    }
}

/// Enregistre un pro, renvoie `(access_token, account_id, cabinet_id)`.
async fn register_pro(db: PgPool, email: &str) -> (String, Uuid, Uuid) {
    let body = json!({
        "email": email,
        "password": "password1",
        "cabinet": { "raison_sociale": "Cabinet Membres", "siret": null, "specialite": "dentaire" },
        "practitioner": { "first_name": "Alice", "last_name": "Martin", "rpps": null, "adeli": null }
    });
    let response = app(make_state(db))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/pro/register")
                .header("content-type", "application/json")
                .body(Body::from(body.to_string()))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(response.status(), StatusCode::CREATED);
    let bytes = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    let token = v["access_token"].as_str().unwrap().to_string();
    let account_id: Uuid = v["account_id"].as_str().unwrap().parse().unwrap();
    let cabinet_id: Uuid = v["cabinet_id"].as_str().unwrap().parse().unwrap();
    (token, account_id, cabinet_id)
}

// ── Test 1 : POST /v1/cabinet/members avec email existant → 409 ──────────────

#[tokio::test]
async fn post_cabinet_members_duplicate_email_returns_409() {
    if !db_available() {
        return;
    }
    let admin_email = format!("members_admin_{}@test.local", Uuid::new_v4());
    let member_email = format!("members_dup_{}@test.local", Uuid::new_v4());
    let db = app_pool().await;
    let (token, _, _) = register_pro(db.clone(), &admin_email).await;

    let member_body = json!({
        "email": member_email,
        "role": "secretary",
        "first_name": "Bob",
        "last_name": "Dupont"
    });

    // Première invitation → 201
    let r1 = app(make_state(db.clone()))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/members")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(member_body.to_string()))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(r1.status(), StatusCode::CREATED);

    // Deuxième invitation (même email, même cabinet) → 409
    let r2 = app(make_state(db))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/members")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(member_body.to_string()))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(r2.status(), StatusCode::CONFLICT);

    let bytes = axum::body::to_bytes(r2.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(v["code"], "member_already_exists");

    let owner = owner_pool().await;
    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&admin_email)
        .execute(&owner)
        .await
        .ok();
    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&member_email)
        .execute(&owner)
        .await
        .ok();
}

// ── Test 1b : jeton leurre anti-énumération (#3748) → 201, pas 500 (#8435) ──
// Régression #8435 : un jeton admin leurre (émis par `POST /v1/pro/register`
// pour masquer un email déjà pris) porte un `cabinet_id` jamais inséré en
// base. L'INSERT dans `cabinet_membership` levait alors une violation FK
// (23503), remontée en 500 — un oracle d'existence de compte encore plus
// fiable que le 409 que le leurre devait masquer. Doit répondre 201 comme un
// vrai succès, sans qu'aucune ligne ne soit persistée.

#[tokio::test]
async fn post_cabinet_members_with_decoy_token_returns_201_not_500() {
    if !db_available() {
        return;
    }
    let decoy_cabinet_id = Uuid::new_v4();
    let decoy_sub = Uuid::new_v4();
    let decoy_token = make_admin_token(decoy_sub, decoy_cabinet_id);
    let invitee_email = format!("decoy_invitee_{}@test.local", Uuid::new_v4());

    let db = app_pool().await;
    let member_body = json!({
        "email": invitee_email,
        "role": "secretary",
        "first_name": "Eve",
        "last_name": "Leurre"
    });

    let resp = app(make_state(db))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/members")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", decoy_token))
                .body(Body::from(member_body.to_string()))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(resp.status(), StatusCode::CREATED);

    let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(v["email"], invitee_email);
    assert_eq!(v["cabinet_id"], decoy_cabinet_id.to_string());

    // Rien ne doit avoir été persisté (rollback implicite de la transaction).
    let owner = owner_pool().await;
    let count: i64 = sqlx::query_scalar("SELECT count(*) FROM app_user WHERE email = $1")
        .bind(&invitee_email)
        .fetch_one(&owner)
        .await
        .unwrap();
    assert_eq!(
        count, 0,
        "aucune ligne app_user ne doit être créée pour le jeton leurre"
    );
}

// ── Test 2 : GET /v1/cabinet/members → 200 liste le créateur du cabinet ──────

#[tokio::test]
async fn get_cabinet_members_returns_list_with_admin() {
    if !db_available() {
        return;
    }
    let email = format!("members_list_{}@test.local", Uuid::new_v4());
    let db = app_pool().await;
    let (token, account_id, _) = register_pro(db.clone(), &email).await;

    let resp = app(make_state(db))
        .oneshot(
            Request::builder()
                .method("GET")
                .uri("/v1/cabinet/members")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(resp.status(), StatusCode::OK);

    let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let members: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    let arr = members.as_array().expect("réponse doit être un tableau");
    assert!(
        arr.iter().any(|m| {
            m["user_id"].as_str().and_then(|s| s.parse::<Uuid>().ok()) == Some(account_id)
                && m["role"] == "admin"
        }),
        "le créateur admin doit figurer dans la liste"
    );

    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&email)
        .execute(&owner_pool().await)
        .await
        .ok();
}

// ── Test 3 : GET /v1/cabinet/members secretary/practitioner → 200 ────────────
// #7351 : lire le roster de son propre cabinet n'est pas un acte
// d'administration — c'est le pré-requis du sélecteur « Assigné à » des
// tâches (#7210/#7211), inatteignable pour ces deux rôles tant que
// l'endpoint était réservé à `admin`.

#[tokio::test]
async fn get_cabinet_members_secretary_returns_200() {
    if !db_available() {
        return;
    }
    let email = format!("members_secretary_{}@test.local", Uuid::new_v4());
    let db = app_pool().await;
    let (_, account_id, cabinet_id) = register_pro(db.clone(), &email).await;

    let secretary_token = make_secretary_token(account_id, cabinet_id);

    let resp = app(make_state(db))
        .oneshot(
            Request::builder()
                .method("GET")
                .uri("/v1/cabinet/members")
                .header("Authorization", format!("Bearer {}", secretary_token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(resp.status(), StatusCode::OK);

    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&email)
        .execute(&owner_pool().await)
        .await
        .ok();
}

// ── Test 4 : POST /v1/cabinet/members non-admin → 403 ────────────────────────

#[tokio::test]
async fn post_cabinet_members_non_admin_returns_403() {
    if !db_available() {
        return;
    }
    let email = format!("members_secretary_post_{}@test.local", Uuid::new_v4());
    let db = app_pool().await;
    let (_, account_id, cabinet_id) = register_pro(db.clone(), &email).await;

    let secretary_token = make_secretary_token(account_id, cabinet_id);
    let member_body = json!({
        "email": format!("invitee_{}@test.local", Uuid::new_v4()),
        "role": "secretary",
        "first_name": "Carl",
        "last_name": "Dupont"
    });

    let resp = app(make_state(db))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/members")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", secretary_token))
                .body(Body::from(member_body.to_string()))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(resp.status(), StatusCode::FORBIDDEN);

    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&email)
        .execute(&owner_pool().await)
        .await
        .ok();
}

// ── Test 5 : DELETE /v1/cabinet/members/:user_id admin OK → 204 ──────────────

#[tokio::test]
async fn delete_cabinet_member_admin_ok_returns_204() {
    if !db_available() {
        return;
    }
    let admin_email = format!("del_admin_{}@test.local", Uuid::new_v4());
    let member_email = format!("del_member_{}@test.local", Uuid::new_v4());
    let db = app_pool().await;
    let (token, _, _) = register_pro(db.clone(), &admin_email).await;

    // Invite a second member (secretary)
    let member_body = json!({
        "email": member_email,
        "role": "secretary",
        "first_name": "Dan",
        "last_name": "Durand"
    });
    let r_post = app(make_state(db.clone()))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/members")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(member_body.to_string()))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(r_post.status(), StatusCode::CREATED);
    let bytes = axum::body::to_bytes(r_post.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    let member_id = v["user_id"].as_str().unwrap().to_string();

    // DELETE the secretary
    let resp = app(make_state(db))
        .oneshot(
            Request::builder()
                .method("DELETE")
                .uri(format!("/v1/cabinet/members/{}", member_id))
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::NO_CONTENT);

    let owner = owner_pool().await;
    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&admin_email)
        .execute(&owner)
        .await
        .ok();
    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&member_email)
        .execute(&owner)
        .await
        .ok();
}

// ── Test 5b : ré-invitation d'un membre retiré → 200, adhésion réactivée ─────
// Régression #3878 : un membre soft-deleted (active=false) ne pouvait jamais
// être ré-invité, POST /v1/cabinet/members renvoyait 409 member_already_exists
// à vie (violation d'unicité sur app_user.email, sans chemin de réactivation).

#[tokio::test]
async fn post_cabinet_members_reinvite_after_removal_returns_200_reactivated() {
    if !db_available() {
        return;
    }
    let admin_email = format!("reinvite_admin_{}@test.local", Uuid::new_v4());
    let member_email = format!("reinvite_member_{}@test.local", Uuid::new_v4());
    let db = app_pool().await;
    let (token, _, _) = register_pro(db.clone(), &admin_email).await;

    let member_body = json!({
        "email": member_email,
        "role": "secretary",
        "first_name": "Eve",
        "last_name": "Renvoyée"
    });

    // Invitation initiale → 201
    let r_post = app(make_state(db.clone()))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/members")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(member_body.to_string()))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(r_post.status(), StatusCode::CREATED);
    let bytes = axum::body::to_bytes(r_post.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    let member_id = v["user_id"].as_str().unwrap().to_string();

    // Retrait → 204
    let r_delete = app(make_state(db.clone()))
        .oneshot(
            Request::builder()
                .method("DELETE")
                .uri(format!("/v1/cabinet/members/{}", member_id))
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(r_delete.status(), StatusCode::NO_CONTENT);

    // Ré-invitation du même email → 200 (réactivation), pas 409
    let r_reinvite = app(make_state(db.clone()))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/members")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(member_body.to_string()))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(r_reinvite.status(), StatusCode::OK);

    let reinvite_bytes = axum::body::to_bytes(r_reinvite.into_body(), usize::MAX)
        .await
        .unwrap();
    let rv: serde_json::Value = serde_json::from_slice(&reinvite_bytes).unwrap();
    assert_eq!(
        rv["user_id"], member_id,
        "réactive le même compte, n'en recrée pas un"
    );
    assert_eq!(rv["active"], true);
    assert_eq!(rv["email"], member_email);

    // GET /v1/cabinet/members confirme l'adhésion active à nouveau.
    let r_get = app(make_state(db))
        .oneshot(
            Request::builder()
                .method("GET")
                .uri("/v1/cabinet/members")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(r_get.status(), StatusCode::OK);
    let get_bytes = axum::body::to_bytes(r_get.into_body(), usize::MAX)
        .await
        .unwrap();
    let members: serde_json::Value = serde_json::from_slice(&get_bytes).unwrap();
    let reactivated = members
        .as_array()
        .unwrap()
        .iter()
        .find(|m| m["user_id"] == member_id)
        .expect("le membre réactivé doit apparaître dans la liste");
    assert_eq!(reactivated["active"], true);

    let owner = owner_pool().await;
    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&admin_email)
        .execute(&owner)
        .await
        .ok();
    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&member_email)
        .execute(&owner)
        .await
        .ok();
}

// ── Test 6 : DELETE /v1/cabinet/members/:user_id last admin → 409 ────────────

#[tokio::test]
async fn delete_cabinet_member_last_admin_returns_409() {
    if !db_available() {
        return;
    }
    let admin_email = format!("del_lastadmin_{}@test.local", Uuid::new_v4());
    let db = app_pool().await;
    let (token, account_id, _) = register_pro(db.clone(), &admin_email).await;

    // Try to delete the only admin (himself via a direct request using his own ID)
    // The handler blocks self-delete with 403, so we invite a second member first,
    // promote them to admin, then remove them — leaving the original as last admin.
    // Simpler: create a second admin and attempt to delete the first via token of second.
    // Easiest path: call DELETE on the admin's own ID from another admin's token is not possible
    // without a second admin token. Instead, create a non-admin member and make him admin,
    // then call DELETE /members/:original_admin from the second admin's token.
    // But POST promote is PATCH, not trivially available here.
    //
    // Simplest valid test: register a second pro (second cabinet), then try to remove
    // the only admin of the first cabinet using a manufactured token.
    // Actually the cleanest: invite a secretary, make admin (PATCH), then try deleting
    // the original admin — but we need a second JWT for that cabinet with role=admin.
    //
    // Cleanest feasible path without PATCH dependency:
    // Use make_secretary_token with role admin to impersonate a second admin,
    // then try to DELETE the real admin (account_id). The guard checks active admin count,
    // which is 1, so it should return 409.

    #[derive(serde::Serialize)]
    struct Claims {
        sub: uuid::Uuid,
        kind: String,
        cabinet_id: uuid::Uuid,
        role: String,
        exp: u64,
    }
    let exp = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .unwrap()
        .as_secs()
        + 900;
    // Parse the real cabinet_id from the register response is already done via account_id.
    // We need cabinet_id — extract it from the original token we have.
    // Re-parse the JWT to get cabinet_id.
    use jsonwebtoken::{decode, Algorithm, DecodingKey, Validation};
    #[derive(serde::Deserialize)]
    struct PartialClaims {
        cabinet_id: uuid::Uuid,
    }
    let mut val = Validation::new(Algorithm::HS256);
    val.validate_exp = false;
    let cabinet_id =
        decode::<PartialClaims>(&token, &DecodingKey::from_secret(b"test-secret"), &val)
            .unwrap()
            .claims
            .cabinet_id;

    // Forge a second-admin token (same cabinet, different sub so self-delete check passes).
    let fake_second_admin_id = Uuid::new_v4();
    let second_admin_token = jsonwebtoken::encode(
        &jsonwebtoken::Header::default(),
        &Claims {
            sub: fake_second_admin_id,
            kind: "pro".into(),
            cabinet_id,
            role: "admin".into(),
            exp,
        },
        &jsonwebtoken::EncodingKey::from_secret(b"test-secret"),
    )
    .unwrap();

    // Try to delete the only real admin using this forged second-admin token.
    let resp = app(make_state(db))
        .oneshot(
            Request::builder()
                .method("DELETE")
                .uri(format!("/v1/cabinet/members/{}", account_id))
                .header("Authorization", format!("Bearer {}", second_admin_token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::CONFLICT);

    let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(v["code"], "last_admin_cannot_be_removed");

    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&admin_email)
        .execute(&owner_pool().await)
        .await
        .ok();
}

// ── Test 8 : PATCH /v1/cabinet/members/:user_id admin OK → 200 ───────────────

#[tokio::test]
async fn patch_cabinet_member_admin_ok_returns_200() {
    if !db_available() {
        return;
    }
    let admin_email = format!("patch_admin_{}@test.local", Uuid::new_v4());
    let member_email = format!("patch_member_{}@test.local", Uuid::new_v4());
    let db = app_pool().await;
    let (token, _, _) = register_pro(db.clone(), &admin_email).await;

    // Invite a secretary
    let member_body = json!({
        "email": member_email,
        "role": "secretary",
        "first_name": "Eve",
        "last_name": "Durand"
    });
    let r_post = app(make_state(db.clone()))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/members")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(member_body.to_string()))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(r_post.status(), StatusCode::CREATED);
    let bytes = axum::body::to_bytes(r_post.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    let member_id = v["user_id"].as_str().unwrap().to_string();

    // PATCH → promotion vers un rôle cabinet VALIDE ("manager" est un
    // rôle de secrétariat, refusé par la contrainte cabinet_membership).
    let patch_body = json!({ "role": "practitioner" });
    let resp = app(make_state(db))
        .oneshot(
            Request::builder()
                .method("PATCH")
                .uri(format!("/v1/cabinet/members/{}", member_id))
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(patch_body.to_string()))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::OK);

    let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(v["role"], "practitioner");
    assert_eq!(v["user_id"].as_str().unwrap(), member_id);

    let owner = owner_pool().await;
    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&admin_email)
        .execute(&owner)
        .await
        .ok();
    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&member_email)
        .execute(&owner)
        .await
        .ok();
}

// ── Test 9 : PATCH /v1/cabinet/members/:user_id non-admin → 403 ──────────────

#[tokio::test]
async fn patch_cabinet_member_non_admin_returns_403() {
    if !db_available() {
        return;
    }
    let email = format!("patch_secretary_{}@test.local", Uuid::new_v4());
    let db = app_pool().await;
    let (_, account_id, cabinet_id) = register_pro(db.clone(), &email).await;

    let secretary_token = make_secretary_token(account_id, cabinet_id);
    let patch_body = json!({ "role": "admin" });

    let resp = app(make_state(db))
        .oneshot(
            Request::builder()
                .method("PATCH")
                .uri(format!("/v1/cabinet/members/{}", account_id))
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", secretary_token))
                .body(Body::from(patch_body.to_string()))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::FORBIDDEN);

    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&email)
        .execute(&owner_pool().await)
        .await
        .ok();
}

// ── Test 10 : PATCH /v1/cabinet/members/:user_id user not member → 404 ────────

#[tokio::test]
async fn patch_cabinet_member_not_member_returns_404() {
    if !db_available() {
        return;
    }
    let admin_email = format!("patch_notmember_{}@test.local", Uuid::new_v4());
    let db = app_pool().await;
    let (token, _, _) = register_pro(db.clone(), &admin_email).await;

    let unknown_user_id = Uuid::new_v4();
    let patch_body = json!({ "role": "secretary" });

    let resp = app(make_state(db))
        .oneshot(
            Request::builder()
                .method("PATCH")
                .uri(format!("/v1/cabinet/members/{}", unknown_user_id))
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(patch_body.to_string()))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::NOT_FOUND);

    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&admin_email)
        .execute(&owner_pool().await)
        .await
        .ok();
}

// ── Test 7 : DELETE /v1/cabinet/members/:user_id non-admin → 403 ─────────────

#[tokio::test]
async fn delete_cabinet_member_non_admin_returns_403() {
    if !db_available() {
        return;
    }
    let email = format!("del_secretary_{}@test.local", Uuid::new_v4());
    let db = app_pool().await;
    let (_, account_id, cabinet_id) = register_pro(db.clone(), &email).await;

    let secretary_token = make_secretary_token(account_id, cabinet_id);

    let resp = app(make_state(db))
        .oneshot(
            Request::builder()
                .method("DELETE")
                .uri(format!("/v1/cabinet/members/{}", account_id))
                .header("Authorization", format!("Bearer {}", secretary_token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(resp.status(), StatusCode::FORBIDDEN);

    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&email)
        .execute(&owner_pool().await)
        .await
        .ok();
}

// ── Test 11 : POST /v1/cabinet/members admin → 201 ───────────────────────────

#[tokio::test]
async fn post_cabinet_members_admin_returns_201() {
    if !db_available() {
        return;
    }
    let admin_email = format!("post201_admin_{}@test.local", Uuid::new_v4());
    let member_email = format!("post201_member_{}@test.local", Uuid::new_v4());
    let db = app_pool().await;
    let (token, _, _) = register_pro(db.clone(), &admin_email).await;

    let body = json!({
        "email": member_email,
        "role": "practitioner",
        "first_name": "Frank",
        "last_name": "Leblanc"
    });

    let resp = app(make_state(db.clone()))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/members")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::from(body.to_string()))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(resp.status(), StatusCode::CREATED);

    let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(v["role"], "practitioner");
    assert_eq!(v["email"], member_email);

    let owner = owner_pool().await;
    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&admin_email)
        .execute(&owner)
        .await
        .ok();
    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&member_email)
        .execute(&owner)
        .await
        .ok();
}

// ── Test : POST /v1/cabinet/members email malformé → 422, rien persisté (#3879) ──

#[tokio::test]
async fn post_cabinet_members_malformed_email_returns_422() {
    if !db_available() {
        return;
    }
    let admin_email = format!("post422_admin_{}@test.local", Uuid::new_v4());
    let db = app_pool().await;
    let (token, _, _) = register_pro(db.clone(), &admin_email).await;

    for bad_email in [
        "not-an-email",
        "missing-domain@",
        "@missing-local.test",
        "no-at-sign.test",
    ] {
        let body = json!({
            "email": bad_email,
            "role": "secretary",
            "first_name": "Bad",
            "last_name": "Email"
        });

        let resp = app(make_state(db.clone()))
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/v1/cabinet/members")
                    .header("content-type", "application/json")
                    .header("Authorization", format!("Bearer {}", token))
                    .body(Body::from(body.to_string()))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(
            resp.status(),
            StatusCode::UNPROCESSABLE_ENTITY,
            "email '{bad_email}' doit être rejeté en 422"
        );
    }

    // owner_pool (nubia_owner) contourne RLS — app_pool renverrait toujours 0
    // sans app.current_user_id posé (fail-closed, policy user_self_select),
    // ce qui rendrait cette assertion vraie même en cas de régression.
    let owner = owner_pool().await;
    let count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM app_user WHERE email = ANY($1)")
        .bind(vec![
            "not-an-email".to_string(),
            "missing-domain@".to_string(),
            "@missing-local.test".to_string(),
            "no-at-sign.test".to_string(),
        ])
        .fetch_one(&owner)
        .await
        .unwrap();
    assert_eq!(
        count, 0,
        "aucun compte orphelin ne doit être créé pour un email malformé"
    );

    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&admin_email)
        .execute(&owner)
        .await
        .ok();
}

// ── Test 12 : POST /v1/cabinet/members manager → 403 ─────────────────────────
// (issue #5719 : manager pouvait créer des membres, y compris role=admin, alors
// que GET/PATCH/DELETE lui sont refusés — gestion des membres = prérogative admin)

#[tokio::test]
async fn post_cabinet_members_manager_returns_403() {
    if !db_available() {
        return;
    }
    let admin_email = format!("post403_mgr_admin_{}@test.local", Uuid::new_v4());
    let member_email = format!("post403_mgr_member_{}@test.local", Uuid::new_v4());
    let db = app_pool().await;
    let (_, account_id, cabinet_id) = register_pro(db.clone(), &admin_email).await;

    let manager_token = make_manager_token(account_id, cabinet_id);

    let body = json!({
        "email": member_email,
        "role": "secretary",
        "first_name": "Grace",
        "last_name": "Morin"
    });

    let resp = app(make_state(db.clone()))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/cabinet/members")
                .header("content-type", "application/json")
                .header("Authorization", format!("Bearer {}", manager_token))
                .body(Body::from(body.to_string()))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(resp.status(), StatusCode::FORBIDDEN);

    let owner = owner_pool().await;
    let count: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM app_user WHERE email = $1")
        .bind(&member_email)
        .fetch_one(&owner)
        .await
        .unwrap();
    assert_eq!(count, 0, "aucun membre ne doit être créé par un manager");

    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&admin_email)
        .execute(&owner)
        .await
        .ok();
}

// ── Tests (#8930) : GET /v1/cabinet/members borne via limit/offset ─────────
//
// Aucun extracteur de pagination n'existait sur ce handler (doctrine
// #8882/#8908/#8919) : le roster entier du cabinet était rendu quel que soit
// le paramètre fourni.

async fn get_members(db: PgPool, token: &str, query: &str) -> (StatusCode, serde_json::Value) {
    let uri = if query.is_empty() {
        "/v1/cabinet/members".to_string()
    } else {
        format!("/v1/cabinet/members?{query}")
    };
    let resp = app(make_state(db))
        .oneshot(
            Request::builder()
                .method("GET")
                .uri(uri)
                .header("Authorization", format!("Bearer {}", token))
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    let status = resp.status();
    let bytes = axum::body::to_bytes(resp.into_body(), usize::MAX)
        .await
        .unwrap();
    let value = serde_json::from_slice(&bytes).unwrap_or(serde_json::Value::Null);
    (status, value)
}

#[tokio::test]
async fn list_limit_and_offset_paginate_by_joined_at() {
    if !db_available() {
        return;
    }
    let admin_email = format!("members_page_admin_{}@test.local", Uuid::new_v4());
    let db = app_pool().await;
    let (token, _account_id, _cabinet_id) = register_pro(db.clone(), &admin_email).await;

    let mut member_emails = Vec::new();
    for i in 0..2 {
        let member_email = format!("members_page_{}_{}@test.local", i, Uuid::new_v4());
        let body = json!({
            "email": member_email,
            "role": "secretary",
            "first_name": "Membre",
            "last_name": format!("Page{i}")
        });
        let resp = app(make_state(db.clone()))
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/v1/cabinet/members")
                    .header("content-type", "application/json")
                    .header("Authorization", format!("Bearer {}", token))
                    .body(Body::from(body.to_string()))
                    .unwrap(),
            )
            .await
            .unwrap();
        assert_eq!(resp.status(), StatusCode::CREATED);
        member_emails.push(member_email);
    }

    // On ne présume pas quel user_id gagne le tie-break de `created_at ASC`
    // (résolution micro-seconde du défaut `now()`) : on vérifie plutôt que
    // chaque offset renvoie bien un élément distinct des autres (preuve que
    // `limit`/`offset` sont honorés, pas avalés comme avant #8930).
    let mut seen_user_ids = Vec::new();
    for offset in [0, 1, 2] {
        let (status, page) =
            get_members(db.clone(), &token, &format!("limit=1&offset={offset}")).await;
        assert_eq!(status, StatusCode::OK);
        let data = page.as_array().unwrap();
        assert_eq!(
            data.len(),
            1,
            "?limit=1&offset={offset} doit borner à 1 élément : {page}"
        );
        seen_user_ids.push(data[0]["user_id"].as_str().unwrap().to_string());
    }
    seen_user_ids.sort();

    let (status, all) = get_members(db.clone(), &token, "").await;
    assert_eq!(status, StatusCode::OK);
    let mut all_ids: Vec<String> = all
        .as_array()
        .unwrap()
        .iter()
        .map(|m| m["user_id"].as_str().unwrap().to_string())
        .collect();
    assert_eq!(
        all_ids.len(),
        3,
        "sans limit/offset, défaut 200 doit toujours couvrir les 3 membres : {all}"
    );
    all_ids.sort();
    assert_eq!(
        seen_user_ids, all_ids,
        "les 3 offsets doivent couvrir les 3 membres sans doublon"
    );

    let owner = owner_pool().await;
    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&admin_email)
        .execute(&owner)
        .await
        .ok();
    for member_email in &member_emails {
        sqlx::query("DELETE FROM app_user WHERE email = $1")
            .bind(member_email)
            .execute(&owner)
            .await
            .ok();
    }
}

#[tokio::test]
async fn list_page_param_variants_return_400() {
    if !db_available() {
        return;
    }
    let admin_email = format!("members_page400_admin_{}@test.local", Uuid::new_v4());
    let db = app_pool().await;
    let (token, _, _) = register_pro(db.clone(), &admin_email).await;

    for (query, expected_param) in [
        ("page=2", "page"),
        ("per_page=2", "per_page"),
        ("perPage=2", "perPage"),
        ("pageSize=2", "pageSize"),
    ] {
        let (status, resp) = get_members(db.clone(), &token, query).await;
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

    sqlx::query("DELETE FROM app_user WHERE email = $1")
        .bind(&admin_email)
        .execute(&owner_pool().await)
        .await
        .ok();
}
