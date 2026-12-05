//! Tests d'intégration : GET /v1/search/providers

use axum::{
    body::Body,
    http::{Request, StatusCode},
};
use sqlx::PgPool;
use std::sync::Arc;
use tower::ServiceExt;
use uuid::Uuid;

use nubia_api::{app, AppState, StubMailer};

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

// ── Helpers de fixture ────────────────────────────────────────────────────────

/// Insère un provider listé (is_listed=true) avec son cabinet et son app_user.
/// Retourne le provider_id.
async fn insert_provider(db: &PgPool, suffix: &str) -> Uuid {
    let cabinet_id = Uuid::new_v4();
    let user_id = Uuid::new_v4();
    let provider_id = Uuid::new_v4();

    sqlx::query("INSERT INTO cabinet (id, raison_sociale, specialite) VALUES ($1, $2, 'dentaire')")
        .bind(cabinet_id)
        .bind(format!("Cabinet Providers Test {}", suffix))
        .execute(db)
        .await
        .unwrap();

    sqlx::query(
        "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'pro')",
    )
    .bind(user_id)
    .bind(format!("providers-pro-{}@nubia.test", suffix))
    .execute(db)
    .await
    .unwrap();

    sqlx::query(
        "INSERT INTO provider (id, cabinet_id, user_id, display_name, rpps_verified, is_listed) \
         VALUES ($1, $2, $3, $4, true, true)",
    )
    .bind(provider_id)
    .bind(cabinet_id)
    .bind(user_id)
    .bind(format!("Dr Providers {}", suffix))
    .execute(db)
    .await
    .unwrap();

    provider_id
}

/// Insère un provider non listé (is_listed=false).
/// Retourne le provider_id.
async fn insert_unlisted_provider(db: &PgPool, suffix: &str) -> Uuid {
    let cabinet_id = Uuid::new_v4();
    let user_id = Uuid::new_v4();
    let provider_id = Uuid::new_v4();

    sqlx::query("INSERT INTO cabinet (id, raison_sociale, specialite) VALUES ($1, $2, 'dentaire')")
        .bind(cabinet_id)
        .bind(format!("Cabinet Unlisted {}", suffix))
        .execute(db)
        .await
        .unwrap();

    sqlx::query(
        "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'pro')",
    )
    .bind(user_id)
    .bind(format!("unlisted-pro-{}@nubia.test", suffix))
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
    .bind(format!("Dr Unlisted {}", suffix))
    .execute(db)
    .await
    .unwrap();

    provider_id
}

/// Insère un provider listé rattaché à une spécialité donnée (via specialty_id).
/// Retourne le provider_id. Sert à tester le matching `q` = nom de profession (#3417).
async fn insert_provider_with_specialty(db: &PgPool, suffix: &str, specialty_id: Uuid) -> Uuid {
    let cabinet_id = Uuid::new_v4();
    let user_id = Uuid::new_v4();
    let provider_id = Uuid::new_v4();

    sqlx::query("INSERT INTO cabinet (id, raison_sociale, specialite) VALUES ($1, $2, 'dentaire')")
        .bind(cabinet_id)
        .bind(format!("Cabinet Spec Test {}", suffix))
        .execute(db)
        .await
        .unwrap();

    sqlx::query(
        "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'pro')",
    )
    .bind(user_id)
    .bind(format!("spec-pro-{}@nubia.test", suffix))
    .execute(db)
    .await
    .unwrap();

    sqlx::query(
        "INSERT INTO provider (id, cabinet_id, user_id, display_name, specialty_id, rpps_verified, is_listed) \
         VALUES ($1, $2, $3, $4, $5, true, true)",
    )
    .bind(provider_id)
    .bind(cabinet_id)
    .bind(user_id)
    .bind(format!("Dr Spec {}", suffix))
    .bind(specialty_id)
    .execute(db)
    .await
    .unwrap();

    provider_id
}

/// Insère un provider listé rattaché à un établissement dont l'adresse porte
/// la ville donnée (clé `ville`, même convention que le seed #8855/#7658).
/// Retourne le provider_id.
async fn insert_provider_with_city(db: &PgPool, suffix: &str, ville: &str) -> Uuid {
    let cabinet_id = Uuid::new_v4();
    let user_id = Uuid::new_v4();
    let provider_id = Uuid::new_v4();
    let establishment_id = Uuid::new_v4();

    sqlx::query("INSERT INTO cabinet (id, raison_sociale, specialite) VALUES ($1, $2, 'dentaire')")
        .bind(cabinet_id)
        .bind(format!("Cabinet City Test {}", suffix))
        .execute(db)
        .await
        .unwrap();

    sqlx::query(
        "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'pro')",
    )
    .bind(user_id)
    .bind(format!("city-pro-{}@nubia.test", suffix))
    .execute(db)
    .await
    .unwrap();

    sqlx::query("INSERT INTO establishment (id, name, address) VALUES ($1, $2, $3)")
        .bind(establishment_id)
        .bind(format!("Établissement {}", suffix))
        .bind(serde_json::json!({"rue": "1 rue Test", "cp": "00000", "ville": ville}))
        .execute(db)
        .await
        .unwrap();

    sqlx::query(
        "INSERT INTO provider (id, cabinet_id, user_id, establishment_id, display_name, rpps_verified, is_listed) \
         VALUES ($1, $2, $3, $4, $5, true, true)",
    )
    .bind(provider_id)
    .bind(cabinet_id)
    .bind(user_id)
    .bind(establishment_id)
    .bind(format!("Dr City {}", suffix))
    .execute(db)
    .await
    .unwrap();

    provider_id
}

// ── Régression #8855 : `?city=` était silencieusement jeté par `Query<…>`
// (champ non déclaré sur `SearchProvidersQuery`, pas de `deny_unknown_fields`)
// → 200 avec l'annuaire national entier au lieu de filtrer.

#[tokio::test]
async fn search_providers_city_filters_providers() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let suffix = Uuid::new_v4().to_string();
    let ville = format!("Ville{}", suffix.replace('-', ""));
    let in_city_id = insert_provider_with_city(&db, &format!("in-{suffix}"), &ville).await;
    let other_city_id =
        insert_provider_with_city(&db, &format!("other-{suffix}"), "Autre-Ville").await;

    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri(format!(
                    "/v1/search/providers?per_page=100&city={}",
                    ville.to_lowercase()
                ))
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
    let data = v["data"].as_array().expect("data doit être un tableau");

    assert!(
        data.iter()
            .any(|e| e["provider_id"].as_str() == Some(&in_city_id.to_string())),
        "city=<ville> doit retourner le praticien de cette ville (#8855)"
    );
    assert!(
        !data
            .iter()
            .any(|e| e["provider_id"].as_str() == Some(&other_city_id.to_string())),
        "city=<ville> ne doit PAS retourner un praticien d'une autre ville — \
         le filtre doit être réellement appliqué, pas silencieusement jeté (#8855)"
    );

    sqlx::query("DELETE FROM provider WHERE id = ANY($1)")
        .bind([in_city_id, other_city_id].as_slice())
        .execute(&db)
        .await
        .ok();
}

// ── Régression #8886 : `?q=` n'échappait pas les métacaractères `LIKE`
// (`%`/`_`) — `?q=%25` (un `%` tapé par mégarde) rendait l'annuaire entier au
// lieu d'« aucun résultat », comme #8855 l'avait déjà corrigé pour `city`.

#[tokio::test]
async fn search_providers_q_percent_is_literal_not_wildcard() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let suffix = Uuid::new_v4().to_string();
    let provider_id = insert_provider_with_city(&db, &suffix, "Ville Percent").await;

    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?per_page=100&q=%25")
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
    let data = v["data"].as_array().expect("data doit être un tableau");

    assert!(
        !data
            .iter()
            .any(|e| e["provider_id"].as_str() == Some(&provider_id.to_string())),
        "q=% doit être cherché littéralement (aucun praticien ne s'appelle « % ») \
         et non interprété comme le joker LIKE qui matche tout l'annuaire (#8886)"
    );

    sqlx::query("DELETE FROM provider WHERE id = $1")
        .bind(provider_id)
        .execute(&db)
        .await
        .ok();
}

// ── Test : `q` = nom de profession → retourne les praticiens de cette profession (#3417) ──

#[tokio::test]
async fn search_providers_q_profession_name_returns_practitioners() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    // Spécialité seedée « Omnipratique » rattachée à la profession « Chirurgien-dentiste ».
    let omnipratique_id: Uuid = "d2000000-0000-0000-0000-000000000001".parse().unwrap();
    let provider_id =
        insert_provider_with_specialty(&db, &Uuid::new_v4().to_string(), omnipratique_id).await;

    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    // « dentiste » ne matche aucun label de spécialité (Omnipratique/Implantologie/…)
    // mais matche la profession « Chirurgien-dentiste » → le provider doit apparaître.
    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?q=dentiste")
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
    let data = v["data"].as_array().expect("data doit être un tableau");

    let found = data
        .iter()
        .any(|e| e["provider_id"].as_str() == Some(&provider_id.to_string()));
    assert!(
        found,
        "q=dentiste (profession) doit retourner un praticien Omnipratique (#3417)"
    );

    sqlx::query("DELETE FROM provider WHERE id = $1")
        .bind(provider_id)
        .execute(&db)
        .await
        .ok();
}

// ── Test : `specialty_id` (alias de `specialty`, #8184) filtre réellement l'annuaire ──

#[tokio::test]
async fn search_providers_specialty_id_filters_providers() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    // Spécialités seedées, rattachées à la profession « Chirurgien-dentiste ».
    let omnipratique_id: Uuid = "d2000000-0000-0000-0000-000000000001".parse().unwrap();
    let orthodontie_id: Uuid = "d2000000-0000-0000-0000-000000000003".parse().unwrap();
    let suffix = Uuid::new_v4().to_string();
    let omni_provider_id =
        insert_provider_with_specialty(&db, &format!("omni-{suffix}"), omnipratique_id).await;
    let ortho_provider_id =
        insert_provider_with_specialty(&db, &format!("ortho-{suffix}"), orthodontie_id).await;

    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri(format!(
                    "/v1/search/providers?per_page=100&specialty_id={orthodontie_id}"
                ))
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
    let data = v["data"].as_array().expect("data doit être un tableau");

    assert!(
        data.iter()
            .any(|e| e["provider_id"].as_str() == Some(&ortho_provider_id.to_string())),
        "specialty_id=<orthodontie> doit retourner le praticien Orthodontie (#8184)"
    );
    assert!(
        !data
            .iter()
            .any(|e| e["provider_id"].as_str() == Some(&omni_provider_id.to_string())),
        "specialty_id=<orthodontie> ne doit PAS retourner le praticien Omnipratique — \
         le filtre doit être réellement appliqué, pas silencieusement jeté (#8184)"
    );

    sqlx::query("DELETE FROM provider WHERE id = ANY($1)")
        .bind([omni_provider_id, ortho_provider_id].as_slice())
        .execute(&db)
        .await
        .ok();
}

// ── Test 1 : happy path — provider listé → apparaît dans data avec structure correcte ──

#[tokio::test]
async fn search_providers_happy_path_returns_listed_provider() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let provider_id = insert_provider(&db, &Uuid::new_v4().to_string()).await;

    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers")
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

    // Structure de réponse correcte
    let data = v["data"].as_array().expect("data doit être un tableau");
    assert!(v["facets"].is_object(), "facets doit être un objet");
    assert!(v["page"].is_object(), "page doit être un objet");
    assert!(
        v["page"]["page"].is_number(),
        "page.page doit être un nombre"
    );
    assert!(
        v["page"]["per_page"].is_number(),
        "page.per_page doit être un nombre"
    );
    assert!(
        v["page"]["total"].is_number(),
        "page.total doit être un nombre"
    );

    // Le provider inséré doit apparaître
    let entry = data
        .iter()
        .find(|e| e["provider_id"].as_str() == Some(&provider_id.to_string()))
        .expect("le provider listé doit apparaître dans data");

    // Structure d'un item
    assert!(
        entry["provider_id"].is_string(),
        "provider_id doit être une string"
    );
    assert!(
        entry["display_name"].is_string(),
        "display_name doit être une string"
    );
    assert!(
        entry["is_listed"].as_bool() == Some(true),
        "is_listed doit être true"
    );

    // Nettoyage
    sqlx::query("DELETE FROM provider WHERE id = $1")
        .bind(provider_id)
        .execute(&db)
        .await
        .ok();
}

// ── Test 2 : provider non listé → absent de data ──────────────────────────────

#[tokio::test]
async fn search_providers_unlisted_provider_excluded() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let provider_id = insert_unlisted_provider(&db, &Uuid::new_v4().to_string()).await;

    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers")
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
    let data = v["data"].as_array().expect("data doit être un tableau");

    // Le provider non listé NE DOIT PAS apparaître
    let found = data
        .iter()
        .any(|e| e["provider_id"].as_str() == Some(&provider_id.to_string()));
    assert!(
        !found,
        "provider is_listed=false ne doit pas apparaître dans data"
    );

    // Nettoyage
    sqlx::query("DELETE FROM provider WHERE id = $1")
        .bind(provider_id)
        .execute(&db)
        .await
        .ok();
}

// ── Test 3 : `near` malformé → 422 UNPROCESSABLE_ENTITY ──────────────────────

#[tokio::test]
async fn search_providers_near_malformed_returns_422() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    // "near=abc" ne contient pas de virgule → parsing lat échoue → 422
    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?near=abc")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::UNPROCESSABLE_ENTITY);
}

// ── Test 4 : `bbox` malformé (3 parts au lieu de 4) → 422 ───────────────────

#[tokio::test]
async fn search_providers_bbox_malformed_returns_422() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    // bbox attend 4 valeurs : minLng,minLat,maxLng,maxLat → 3 ici → 422
    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?bbox=2.0,48.0,3.0")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::UNPROCESSABLE_ENTITY);
}

// ── Test 6 : `near` avec lat seule (pas de virgule, pas de lng) → 422 ─────────

#[tokio::test]
async fn search_providers_near_lat_only_returns_422() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    // "near=48.85" contient un float valide comme lat, mais aucun séparateur → lng absente → 422.
    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?near=48.85")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::UNPROCESSABLE_ENTITY);
}

// ── Régression #5694 : NUL byte dans `sector`/`languages` → 422 ─────────────
// Auparavant seul `q` était protégé (#4394) ; `sector`/`languages` liés bruts
// faisaient échouer le bind Postgres → 500 masqué en Internal.

#[tokio::test]
async fn search_providers_nul_byte_in_sector_returns_422() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?sector=%00")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::UNPROCESSABLE_ENTITY);
}

#[tokio::test]
async fn search_providers_nul_byte_in_languages_returns_422() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?languages=%00")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::UNPROCESSABLE_ENTITY);
}

// ── Régression #8675 : `sector` hors vocabulaire → 400 ──────────────────────
// Auparavant seul `reject_nul_byte` gardait `sector` ; toute autre valeur
// (y compris la chaîne vide) passait telle quelle dans `WHERE p.sector = $n`
// et rendait silencieusement une liste vide au lieu d'un 400.

#[tokio::test]
async fn search_providers_invalid_sector_returns_400() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?sector=bogus_zzz")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::BAD_REQUEST);
}

#[tokio::test]
async fn search_providers_empty_sector_returns_400() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?sector=")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::BAD_REQUEST);
}

// ── Régression #8698 : `sort` hors vocabulaire → 400 ────────────────────────
// Auparavant le bras `_` attrape-tout du match sur `sort` absorbait toute
// valeur hors vocabulaire (y compris une casse différente d'une valeur
// valide) et retombait silencieusement sur le tri par défaut au lieu d'un 400.

#[tokio::test]
async fn search_providers_invalid_sort_returns_400() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?sort=prix")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::BAD_REQUEST);
}

#[tokio::test]
async fn search_providers_sort_wrong_case_returns_400() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?sort=RATING")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::BAD_REQUEST);
}

#[tokio::test]
async fn search_providers_empty_sort_returns_400() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?sort=")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::BAD_REQUEST);
}

// ── Régression #8758 : `languages` hors vocabulaire → 400 ───────────────────
// Auparavant seul `reject_nul_byte` (#5694) gardait `languages` ; toute autre
// valeur passait telle quelle dans le chevauchement de tableaux
// `p.languages && $n` et rendait silencieusement une liste vide au lieu
// d'un 400.

#[tokio::test]
async fn search_providers_invalid_languages_returns_400() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?per_page=50&languages=ZZZ")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::BAD_REQUEST);
}

#[tokio::test]
async fn search_providers_languages_list_with_one_invalid_returns_400() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?per_page=50&languages=fr,ZZZ")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::BAD_REQUEST);
}

#[tokio::test]
async fn search_providers_empty_languages_returns_200() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?per_page=50&languages=")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::OK);
}

#[tokio::test]
async fn search_providers_default_pagination() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers")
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

    // Valeurs par défaut : page=1, per_page=20
    assert_eq!(
        v["page"]["page"].as_i64(),
        Some(1),
        "page par défaut doit être 1"
    );
    assert_eq!(
        v["page"]["per_page"].as_i64(),
        Some(20),
        "per_page par défaut doit être 20"
    );
    // data ne dépasse jamais per_page
    let data = v["data"].as_array().expect("data doit être un tableau");
    assert!(
        data.len() <= 20,
        "data ne doit pas dépasser per_page=20 résultats"
    );
}

// ── Test (#3840) : total indépendant de la page demandée (page hors plage) ──
// COUNT(*) OVER() était porté par les LIGNES PAGINÉES elles-mêmes : une page
// hors plage (OFFSET > nb de résultats) renvoie 0 ligne, donc total retombait
// à 0 au lieu du vrai total.

#[tokio::test]
async fn search_providers_total_stable_on_out_of_range_page() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let suffix = Uuid::new_v4().to_string();
    let provider_id = insert_provider(&db, &suffix).await;

    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    // Page 1 : le provider est visible, total=1.
    let response = app(state.clone())
        .oneshot(
            Request::builder()
                .uri(format!(
                    "/v1/search/providers?q={}&page=1&per_page=5",
                    suffix
                ))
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
    assert_eq!(v["page"]["total"].as_i64(), Some(1));

    // Page 1000 (hors plage) : data vide, mais total doit rester 1.
    let response = app(state)
        .oneshot(
            Request::builder()
                .uri(format!(
                    "/v1/search/providers?q={}&page=1000&per_page=5",
                    suffix
                ))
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

    let data = v["data"].as_array().expect("data doit être un tableau");
    assert!(data.is_empty(), "page hors plage → data vide");
    assert_eq!(
        v["page"]["total"].as_i64(),
        Some(1),
        "total doit rester 1, indépendamment de la page demandée"
    );

    sqlx::query("DELETE FROM provider WHERE id = $1")
        .bind(provider_id)
        .execute(&db)
        .await
        .ok();
}

// ── Test (#3753) : `place` filtre géographiquement via le lookup statique ────
// Repro exacte de l'issue : "dentiste à Paris" ne doit pas renvoyer un
// praticien de Lyon. `place=Paris` doit borner les résultats à la même zone
// que `near=48.8566,2.3522` (Paris).

#[tokio::test]
async fn search_providers_place_filters_by_known_city() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let suffix = Uuid::new_v4().to_string();
    let paris_id = insert_provider(&db, &format!("paris-{suffix}")).await;
    let lyon_id = insert_provider(&db, &format!("lyon-{suffix}")).await;

    sqlx::query(
        "UPDATE provider SET geo = ST_SetSRID(ST_MakePoint(2.3522, 48.8566), 4326)::geography \
         WHERE id = $1",
    )
    .bind(paris_id)
    .execute(&db)
    .await
    .unwrap();
    sqlx::query(
        "UPDATE provider SET geo = ST_SetSRID(ST_MakePoint(4.8357, 45.7640), 4326)::geography \
         WHERE id = $1",
    )
    .bind(lyon_id)
    .execute(&db)
    .await
    .unwrap();

    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?place=Paris")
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
    let data = v["data"].as_array().expect("data doit être un tableau");

    assert!(
        data.iter()
            .any(|p| p["provider_id"].as_str() == Some(&paris_id.to_string())),
        "le praticien parisien doit apparaître pour place=Paris"
    );
    assert!(
        !data
            .iter()
            .any(|p| p["provider_id"].as_str() == Some(&lyon_id.to_string())),
        "le praticien lyonnais ne doit PAS apparaître pour place=Paris"
    );

    sqlx::query("DELETE FROM provider WHERE id = $1 OR id = $2")
        .bind(paris_id)
        .bind(lyon_id)
        .execute(&db)
        .await
        .ok();
}

// ── Régression #4387 : `near` sans `radius_km` applique un rayon par défaut ──
// Repro exacte de l'issue : `near=<Paris>` seul (sans radius_km) ne doit PAS
// renvoyer l'annuaire national — même rayon par défaut que `place`.

#[tokio::test]
async fn search_providers_near_without_radius_applies_default_radius() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let suffix = Uuid::new_v4().to_string();
    let paris_id = insert_provider(&db, &format!("paris-near-{suffix}")).await;
    let lyon_id = insert_provider(&db, &format!("lyon-near-{suffix}")).await;

    sqlx::query(
        "UPDATE provider SET geo = ST_SetSRID(ST_MakePoint(2.3522, 48.8566), 4326)::geography \
         WHERE id = $1",
    )
    .bind(paris_id)
    .execute(&db)
    .await
    .unwrap();
    sqlx::query(
        "UPDATE provider SET geo = ST_SetSRID(ST_MakePoint(4.8357, 45.7640), 4326)::geography \
         WHERE id = $1",
    )
    .bind(lyon_id)
    .execute(&db)
    .await
    .unwrap();

    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?near=48.8566,2.3522")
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
    let data = v["data"].as_array().expect("data doit être un tableau");

    assert!(
        data.iter()
            .any(|p| p["provider_id"].as_str() == Some(&paris_id.to_string())),
        "le praticien parisien doit apparaître pour near=Paris sans radius_km"
    );
    assert!(
        !data
            .iter()
            .any(|p| p["provider_id"].as_str() == Some(&lyon_id.to_string())),
        "le praticien lyonnais ne doit PAS apparaître : near sans radius_km \
         doit borner par le rayon par défaut, pas renvoyer l'annuaire national"
    );

    sqlx::query("DELETE FROM provider WHERE id = $1 OR id = $2")
        .bind(paris_id)
        .bind(lyon_id)
        .execute(&db)
        .await
        .ok();
}

// ── Régression #3796 : recherche insensible aux accents ──────────────────────
// q="amelie" (sans accent, clavier courant) doit matcher un provider nommé
// "Dr Providers Amélie" (avec accent) — comme /ccam/acts le fait déjà.

#[tokio::test]
async fn search_providers_accent_insensitive_match() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let provider_id = insert_provider(&db, "Amélie").await;

    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?q=amelie")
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
    let data = v["data"].as_array().expect("data doit être un tableau");

    assert!(
        data.iter()
            .any(|p| p["provider_id"].as_str() == Some(&provider_id.to_string())),
        "q=amelie (sans accent) doit matcher 'Dr Providers Amélie'"
    );

    sqlx::query("DELETE FROM provider WHERE id = $1")
        .bind(provider_id)
        .execute(&db)
        .await
        .ok();
}

// ── Régression #7718 : `lat`/`lng`/`radius_km` silencieusement jetés ─────────
// L'annuaire jumeau `/v1/pharmacies` prend ses coordonnées sous `lat`/`lng` ;
// `/v1/search/providers` ne connaissait que `near` et jetait silencieusement
// `lat`/`lng` (pas de `deny_unknown_fields`) : 200, annuaire complet, sans
// signal. `lat`/`lng` doivent maintenant filtrer par distance comme `near`.

#[tokio::test]
async fn search_providers_lat_lng_filters_by_distance() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let suffix = Uuid::new_v4().to_string();
    let paris_id = insert_provider(&db, &format!("paris-latlng-{suffix}")).await;
    let lyon_id = insert_provider(&db, &format!("lyon-latlng-{suffix}")).await;

    sqlx::query(
        "UPDATE provider SET geo = ST_SetSRID(ST_MakePoint(2.3522, 48.8566), 4326)::geography \
         WHERE id = $1",
    )
    .bind(paris_id)
    .execute(&db)
    .await
    .unwrap();
    sqlx::query(
        "UPDATE provider SET geo = ST_SetSRID(ST_MakePoint(4.8357, 45.7640), 4326)::geography \
         WHERE id = $1",
    )
    .bind(lyon_id)
    .execute(&db)
    .await
    .unwrap();

    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?lat=45.7578&lng=4.8320&radius_km=1")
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
    let data = v["data"].as_array().expect("data doit être un tableau");

    assert!(
        data.iter()
            .any(|p| p["provider_id"].as_str() == Some(&lyon_id.to_string())),
        "lat/lng=Lyon + radius_km=1 doit retenir le praticien lyonnais"
    );
    assert!(
        !data
            .iter()
            .any(|p| p["provider_id"].as_str() == Some(&paris_id.to_string())),
        "lat/lng=Lyon + radius_km=1 ne doit PAS retenir le praticien parisien \
         (~390 km) : lat/lng doivent filtrer comme near, pas être ignorés"
    );

    sqlx::query("DELETE FROM provider WHERE id = $1 OR id = $2")
        .bind(paris_id)
        .bind(lyon_id)
        .execute(&db)
        .await
        .ok();
}

#[tokio::test]
async fn search_providers_lat_without_lng_is_validation_error() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?lat=45.75&per_page=50")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        response.status(),
        StatusCode::UNPROCESSABLE_ENTITY,
        "lat sans lng doit être refusé (422), pas silencieusement ignoré"
    );
}

#[tokio::test]
async fn search_providers_radius_km_without_point_is_validation_error() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?radius_km=1&per_page=50")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        response.status(),
        StatusCode::UNPROCESSABLE_ENTITY,
        "radius_km sans near/lat+lng/place doit être refusé (422), pas \
         silencieusement ignoré"
    );
}

// ── Régression #7773 : coordonnées/rayon hors plage rendaient 200 vide ───────
// `lat=999`, `lng=500`, `NaN` ou `radius_km<=0` sont des valeurs
// géométriquement impossibles, pas des filtres légitimes qui ne matchent
// rien : elles doivent être refusées (422), même doctrine que #6997/#7718.

#[tokio::test]
async fn search_providers_lat_out_of_range_is_validation_error() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?lat=999&lng=4.85&radius_km=50")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        response.status(),
        StatusCode::UNPROCESSABLE_ENTITY,
        "lat=999 (hors [-90,90]) doit être refusé (422), pas rendre un \
         annuaire vide silencieux"
    );
}

#[tokio::test]
async fn search_providers_lng_out_of_range_is_validation_error() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?lat=45.75&lng=500&radius_km=50")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        response.status(),
        StatusCode::UNPROCESSABLE_ENTITY,
        "lng=500 (hors [-180,180]) doit être refusé (422), pas rendre un \
         annuaire vide silencieux"
    );
}

#[tokio::test]
async fn search_providers_near_out_of_range_is_validation_error() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?near=999,999&radius_km=50")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        response.status(),
        StatusCode::UNPROCESSABLE_ENTITY,
        "near=999,999 (hors plage) doit être refusé (422) comme lat/lng, \
         même trou via near"
    );
}

#[tokio::test]
async fn search_providers_negative_radius_km_is_validation_error() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?lat=45.75&lng=4.85&radius_km=-5")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        response.status(),
        StatusCode::UNPROCESSABLE_ENTITY,
        "radius_km négatif doit être refusé (422), pas rendre un annuaire \
         vide silencieux"
    );
}

#[tokio::test]
async fn search_providers_zero_radius_km_is_validation_error() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?lat=45.75&lng=4.85&radius_km=0")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        response.status(),
        StatusCode::UNPROCESSABLE_ENTITY,
        "radius_km=0 doit être refusé (422), pas rendre un annuaire vide \
         silencieux"
    );
}

#[tokio::test]
async fn search_providers_nan_lat_is_validation_error() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?lat=NaN&lng=4.85&radius_km=50")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        response.status(),
        StatusCode::UNPROCESSABLE_ENTITY,
        "lat=NaN doit être refusé (422), pas accepté silencieusement par \
         serde f64"
    );
}

#[tokio::test]
async fn search_providers_sort_distance_without_point_is_validation_error() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?sort=distance&per_page=50")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        response.status(),
        StatusCode::UNPROCESSABLE_ENTITY,
        "sort=distance sans near/lat+lng/place doit être refusé (422), pas \
         retomber muettement sur un tri alphabétique"
    );
}

// ── Régression #7732 : `place` inconnu + `radius_km` court-circuitait le ────
// garde-fou posé par #7718. Un `place` que le lookup géo statique ne sait pas
// résoudre n'est pas un point d'ancrage : `radius_km` devient inapplicable et
// doit être refusé (422), pas rendu muettement en ignorant le filtre (ce qui
// renvoyait l'annuaire national entier avec `distance_m: null`).
#[tokio::test]
async fn search_providers_unknown_place_with_radius_km_is_validation_error() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?place=Zzzzville&radius_km=5&per_page=50")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        response.status(),
        StatusCode::UNPROCESSABLE_ENTITY,
        "place inconnu + radius_km doit être refusé (422), pas rendre \
         l'annuaire national entier avec distance_m: null"
    );
}

// ── Régression #6997 : `place` inconnu SEUL (sans `radius_km`) retombait ────
// muettement sur « aucun filtre géo » et rendait l'annuaire national entier
// en 200, comme si aucune recherche n'avait été demandée. `place=zzzzz` doit
// être refusé (422), même verdict que `place` inconnu + `radius_km` (#7732).
#[tokio::test]
async fn search_providers_unknown_place_alone_is_validation_error() {
    if !db_available() {
        return;
    }
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?place=zzzzz&per_page=100")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(
        response.status(),
        StatusCode::UNPROCESSABLE_ENTITY,
        "place inconnu (sans radius_km) doit être refusé (422), pas rendre \
         l'annuaire national entier comme si aucun filtre n'avait été demandé"
    );
}

// ── Régression #8277 : `place` code postal (émis par #8267/`detect_place`) ──
// était rejeté en 422 par `resolve_geo_filter`, qui ne résolvait que des noms
// de ville (`KNOWN_CITY_COORDS`). `/search/parse` produisait donc un `place`
// que `/search/providers`, son seul consommateur, refusait systématiquement.
#[tokio::test]
async fn search_providers_postal_code_place_is_accepted() {
    if !db_available() {
        return;
    }
    for place in ["75002", "69006", "75001", "13001"] {
        let state = AppState {
            db: app_pool().await,
            jwt_secret: "test-secret".into(),
            mailer: Arc::new(StubMailer),
        };

        let response = app(state)
            .oneshot(
                Request::builder()
                    .uri(format!("/v1/search/providers?place={place}"))
                    .body(Body::empty())
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(
            response.status(),
            StatusCode::OK,
            "place={place} (code postal émis par /search/parse) doit être \
             accepté, pas refusé en 422"
        );
    }
}

// ── Régression #8814 : `has_saturday_slot=false` doit être l'exacte négation
// du champ de réponse `has_saturday_slot`, pas « a un créneau non-samedi »
// (ancien bug #8810 : négation poussée SOUS le EXISTS). Un praticien avec un
// mélange samedi + non-samedi doit être EXCLU (il a un samedi), et un
// praticien sans AUCUN créneau doit être INCLUS (il n'a pas de samedi).
#[tokio::test]
async fn search_providers_has_saturday_slot_false_is_exact_negation() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let suffix = Uuid::new_v4().to_string();

    // Mélange : 1 créneau samedi + 1 créneau non-samedi (ex. "Dr Hugo Marin").
    let mixed_provider = insert_provider(&db, &format!("mixed-{suffix}")).await;
    sqlx::query(
        "INSERT INTO availability_slot \
         (id, provider_id, starts_at, ends_at, status, online_booking) VALUES \
         ($1, $2, date_trunc('week', now()) + interval '12 days', \
                  date_trunc('week', now()) + interval '12 days 30 minutes', 'open', true), \
         ($3, $2, date_trunc('week', now()) + interval '10 days', \
                  date_trunc('week', now()) + interval '10 days 30 minutes', 'open', true)",
    )
    .bind(Uuid::new_v4())
    .bind(mixed_provider)
    .bind(Uuid::new_v4())
    .execute(&db)
    .await
    .unwrap();

    // Aucun créneau du tout (ex. "Dr Annuaire Test").
    let empty_provider = insert_provider(&db, &format!("empty-{suffix}")).await;

    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };

    let response = app(state)
        .oneshot(
            Request::builder()
                .uri("/v1/search/providers?has_saturday_slot=false&per_page=100")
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
    let data = v["data"].as_array().expect("data doit être un tableau");

    assert!(
        !data
            .iter()
            .any(|e| e["provider_id"].as_str() == Some(&mixed_provider.to_string())),
        "has_saturday_slot=false doit EXCLURE un praticien qui a un créneau \
         samedi, même s'il en a aussi des non-samedi"
    );
    assert!(
        data.iter()
            .any(|e| e["provider_id"].as_str() == Some(&empty_provider.to_string())),
        "has_saturday_slot=false doit INCLURE un praticien sans aucun créneau \
         (il n'a, a fortiori, pas de créneau samedi)"
    );

    // Nettoyage
    sqlx::query("DELETE FROM availability_slot WHERE provider_id = $1")
        .bind(mixed_provider)
        .execute(&db)
        .await
        .ok();
    sqlx::query("DELETE FROM provider WHERE id = $1")
        .bind(mixed_provider)
        .execute(&db)
        .await
        .ok();
    sqlx::query("DELETE FROM provider WHERE id = $1")
        .bind(empty_provider)
        .execute(&db)
        .await
        .ok();
}

// ── Régression #8948 : `limit`/`offset`/`cursor`/`perPage`/`pageSize` étaient
// jetés en silence par `Query<…>` (pas de `deny_unknown_fields`) — un
// appelant qui réutilisait `limit` (nom canonique partout ailleurs dans
// cette API) recevait 200 avec l'annuaire entier, croyant avoir borné le
// résultat. Refusés explicitement, comme leurs jumeaux du domaine cabinet.

#[tokio::test]
async fn search_providers_limit_param_returns_400() {
    if !db_available() {
        return;
    }
    let (status, v) = get_providers_raw("/v1/search/providers?limit=2").await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert_eq!(v["code"], "unsupported_pagination_param");
}

#[tokio::test]
async fn search_providers_offset_param_returns_400() {
    if !db_available() {
        return;
    }
    let (status, v) = get_providers_raw("/v1/search/providers?offset=3").await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert_eq!(v["code"], "unsupported_pagination_param");
}

#[tokio::test]
async fn search_providers_cursor_param_returns_400() {
    if !db_available() {
        return;
    }
    let (status, v) = get_providers_raw("/v1/search/providers?cursor=abc").await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert_eq!(v["code"], "unsupported_pagination_param");
}

#[tokio::test]
async fn search_providers_per_page_camel_param_returns_400() {
    if !db_available() {
        return;
    }
    let (status, v) = get_providers_raw("/v1/search/providers?perPage=2").await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert_eq!(v["code"], "unsupported_pagination_param");
}

#[tokio::test]
async fn search_providers_page_size_param_returns_400() {
    if !db_available() {
        return;
    }
    let (status, v) = get_providers_raw("/v1/search/providers?pageSize=2").await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert_eq!(v["code"], "unsupported_pagination_param");
}

async fn get_providers_raw(uri: &str) -> (StatusCode, serde_json::Value) {
    let state = AppState {
        db: app_pool().await,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    };
    let response = app(state)
        .oneshot(
            Request::builder()
                .uri(uri)
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&body).unwrap_or_else(|_| serde_json::json!({}));
    (status, v)
}
