//! Tests d'intégration : GET /v1/pharmacies — annuaire public (lot B1, issue #3306)

use axum::{
    body::Body,
    http::{Request, StatusCode},
};
use sqlx::PgPool;
use std::sync::Arc;
use tower::ServiceExt;
use uuid::Uuid;

use nubia_api::{app, AppState, StubMailer};

const JWT_SECRET: &str = "test-jwt-secret-pharmacies-search";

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

fn test_state(db: PgPool) -> AppState {
    AppState {
        db,
        jwt_secret: JWT_SECRET.to_string(),
        mailer: Arc::new(StubMailer),
    }
}

/// Insère une pharmacie avec géolocalisation optionnelle (lng, lat).
async fn seed_pharmacy(
    db: &PgPool,
    name: &str,
    is_listed: bool,
    lnglat: Option<(f64, f64)>,
) -> Uuid {
    let id = Uuid::new_v4();
    sqlx::query(
        "INSERT INTO pharmacy (id, raison_sociale, is_listed, geo) \
         VALUES ($1, $2, $3, \
                 CASE WHEN $4::float8 IS NOT NULL \
                      THEN ST_SetSRID(ST_MakePoint($4, $5), 4326)::geography END)",
    )
    .bind(id)
    .bind(name)
    .bind(is_listed)
    .bind(lnglat.map(|(lng, _)| lng))
    .bind(lnglat.map(|(_, lat)| lat))
    .execute(db)
    .await
    .unwrap();
    id
}

/// Insère une pharmacie listée avec une adresse JSONB (line1/postal_code/city).
async fn seed_pharmacy_with_address(
    db: &PgPool,
    name: &str,
    city: &str,
    postal_code: &str,
) -> Uuid {
    let id = Uuid::new_v4();
    sqlx::query(
        "INSERT INTO pharmacy (id, raison_sociale, is_listed, address) \
         VALUES ($1, $2, true, \
                 jsonb_build_object('line1', '1 rue Test', 'postal_code', $3, 'city', $4))",
    )
    .bind(id)
    .bind(name)
    .bind(postal_code)
    .bind(city)
    .execute(db)
    .await
    .unwrap();
    id
}

async fn get_pharmacies(uri: &str) -> (StatusCode, serde_json::Value) {
    let response = app(test_state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("GET")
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
    let v: serde_json::Value =
        serde_json::from_slice(&body).unwrap_or_else(|_| serde_json::json!({}));
    (status, v)
}

// ── Test 1 : recherche par nom → seule la pharmacie listée sort ───────────────

#[tokio::test]
async fn search_returns_listed_pharmacy_only() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let marker = Uuid::new_v4().simple().to_string();
    let listed_id = seed_pharmacy(&db, &format!("Pharma-{marker} Listée"), true, None).await;
    seed_pharmacy(&db, &format!("Pharma-{marker} Cachée"), false, None).await;

    let (status, v) = get_pharmacies(&format!("/v1/pharmacies?q=Pharma-{marker}")).await;
    assert_eq!(status, StatusCode::OK);
    let data = v["data"].as_array().unwrap();
    assert_eq!(data.len(), 1, "seule la pharmacie listée doit sortir");
    assert_eq!(data[0]["id"], serde_json::json!(listed_id));
    assert!(
        data[0]["distance_m"].is_null(),
        "pas de point → pas de distance"
    );
}

// ── Test 1bis : recherche par ville / code postal (#3463) ─────────────────────

#[tokio::test]
async fn search_matches_city_and_postal_code() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let marker = Uuid::new_v4().simple().to_string();
    let city = format!("Ville{marker}");
    let postal = "75099";
    let in_city =
        seed_pharmacy_with_address(&db, &format!("Pharma-{marker} Centre"), &city, postal).await;
    // Pharmacie d'une autre ville : ne doit PAS sortir sur la requête ville.
    seed_pharmacy_with_address(
        &db,
        &format!("Pharma-{marker} Ailleurs"),
        &format!("Autre{marker}"),
        "13001",
    )
    .await;

    // Recherche par ville (insensible à la casse).
    let (status, v) = get_pharmacies(&format!("/v1/pharmacies?q={}", city.to_lowercase())).await;
    assert_eq!(status, StatusCode::OK);
    let data = v["data"].as_array().unwrap();
    assert_eq!(data.len(), 1, "seule la pharmacie de la ville doit sortir");
    assert_eq!(data[0]["id"], serde_json::json!(in_city));

    // Recherche par code postal.
    let (status, v) = get_pharmacies(&format!("/v1/pharmacies?q={postal}")).await;
    assert_eq!(status, StatusCode::OK);
    let data = v["data"].as_array().unwrap();
    assert_eq!(data.len(), 1, "match sur le code postal");
    assert_eq!(data[0]["id"], serde_json::json!(in_city));
}

// ── Régression #8855 : `?city=` était silencieusement jeté par `Query<…>`
// (champ non déclaré sur `SearchPharmaciesQuery`, pas de `deny_unknown_fields`)
// → 200 avec l'annuaire entier au lieu de filtrer, et une ville sans aucune
// pharmacie rendait tout l'annuaire plutôt qu'une liste vide.

#[tokio::test]
async fn search_city_filters_pharmacies() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let marker = Uuid::new_v4().simple().to_string();
    let city = format!("Ville{marker}");
    let in_city =
        seed_pharmacy_with_address(&db, &format!("Pharma-{marker} Centre"), &city, "00001").await;
    seed_pharmacy_with_address(
        &db,
        &format!("Pharma-{marker} Ailleurs"),
        &format!("Autre{marker}"),
        "00002",
    )
    .await;

    // `city` doit filtrer (insensible casse/accents) et exclure l'autre ville.
    let (status, v) = get_pharmacies(&format!("/v1/pharmacies?city={}", city.to_lowercase())).await;
    assert_eq!(status, StatusCode::OK);
    let data = v["data"].as_array().unwrap();
    assert_eq!(
        data.len(),
        1,
        "city=<ville> doit filtrer l'annuaire (#8855)"
    );
    assert_eq!(data[0]["id"], serde_json::json!(in_city));

    // Une ville sans aucune pharmacie doit rendre une liste VIDE, pas
    // l'annuaire entier (symptôme exact de l'issue : `city=Reykjavik`).
    let (status, v) = get_pharmacies(&format!("/v1/pharmacies?city=Inexistante-{marker}")).await;
    assert_eq!(status, StatusCode::OK);
    let data = v["data"].as_array().unwrap();
    assert_eq!(
        data.len(),
        0,
        "une ville sans pharmacie doit renvoyer une liste vide, pas l'annuaire entier (#8855)"
    );
}

// ── Régression #8886 : `?q=` n'échappait pas les métacaractères `LIKE`
// (`%`/`_`) — `?q=%25` (un `%` tapé par mégarde) rendait l'annuaire entier au
// lieu d'« aucun résultat », comme #8855 l'avait déjà corrigé pour `city`.

#[tokio::test]
async fn search_q_percent_is_literal_not_wildcard() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let marker = Uuid::new_v4().simple().to_string();
    seed_pharmacy_with_address(
        &db,
        &format!("Pharma-{marker}"),
        &format!("Ville{marker}"),
        "00003",
    )
    .await;

    let (status, v) = get_pharmacies("/v1/pharmacies?q=%25").await;
    assert_eq!(status, StatusCode::OK);
    let data = v["data"].as_array().unwrap();
    assert_eq!(
        data.len(),
        0,
        "q=% doit être cherché littéralement (aucune pharmacie ne s'appelle « % ») \
         et non interprété comme le joker LIKE qui matche tout l'annuaire (#8886)"
    );
}

// ── Test 2 : tri par distance + rayon ─────────────────────────────────────────

#[tokio::test]
async fn search_sorts_by_distance_and_honors_radius() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let marker = Uuid::new_v4().simple().to_string();
    // Paris centre (2.35, 48.86) ; proche ~1 km ; lointaine ~ Marseille.
    let near_id = seed_pharmacy(
        &db,
        &format!("Geo-{marker} Proche"),
        true,
        Some((2.36, 48.86)),
    )
    .await;
    let far_id = seed_pharmacy(
        &db,
        &format!("Geo-{marker} Lointaine"),
        true,
        Some((5.37, 43.30)),
    )
    .await;

    // Sans rayon explicite : #7817, même doctrine que /v1/search/providers
    // (#7774/#4387) via `resolve_geo_filter` — un rayon par défaut
    // (`GEO_DEFAULT_RADIUS_KM` = 20km) est appliqué, donc seule la pharmacie
    // proche sort (la lointaine, ~660km, ne doit PAS apparaître — sinon
    // l'annuaire national serait renvoyé au lieu d'un filtre de proximité).
    let (status, v) =
        get_pharmacies(&format!("/v1/pharmacies?q=Geo-{marker}&lat=48.86&lng=2.35")).await;
    assert_eq!(status, StatusCode::OK);
    let data = v["data"].as_array().unwrap();
    assert_eq!(
        data.len(),
        1,
        "sans radius_km, le rayon par défaut de 20km doit exclure la pharmacie lointaine"
    );
    assert_eq!(data[0]["id"], serde_json::json!(near_id));

    // Avec un rayon large (1000 km, supérieur au défaut) : les deux sortent,
    // la plus proche d'abord, distance_m renseignée.
    let (status, v) = get_pharmacies(&format!(
        "/v1/pharmacies?q=Geo-{marker}&lat=48.86&lng=2.35&radius_km=1000"
    ))
    .await;
    assert_eq!(status, StatusCode::OK);
    let data = v["data"].as_array().unwrap();
    assert_eq!(data.len(), 2);
    assert_eq!(data[0]["id"], serde_json::json!(near_id));
    assert_eq!(data[1]["id"], serde_json::json!(far_id));
    assert!(data[0]["distance_m"].as_f64().unwrap() < data[1]["distance_m"].as_f64().unwrap());

    // Avec rayon 10 km : seule la proche sort.
    let (status, v) = get_pharmacies(&format!(
        "/v1/pharmacies?q=Geo-{marker}&lat=48.86&lng=2.35&radius_km=10"
    ))
    .await;
    assert_eq!(status, StatusCode::OK);
    let data = v["data"].as_array().unwrap();
    assert_eq!(data.len(), 1, "la pharmacie hors rayon doit être exclue");
    assert_eq!(data[0]["id"], serde_json::json!(near_id));
}

// ── Test 3 : lat sans lng → 422 ───────────────────────────────────────────────

#[tokio::test]
async fn search_lat_without_lng_returns_422() {
    if !db_available() {
        return;
    }
    let (status, _) = get_pharmacies("/v1/pharmacies?lat=48.86").await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);
}

// ── Test 4 : radius sans point → 422 ──────────────────────────────────────────

#[tokio::test]
async fn search_radius_without_point_returns_422() {
    if !db_available() {
        return;
    }
    let (status, _) = get_pharmacies("/v1/pharmacies?radius_km=5").await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);
}

// ── Régression #7817 : bornes lat/lng/radius_km via `resolve_geo_filter` ─────
// Le correctif #7774 n'avait couvert que /v1/search/providers et
// /v1/search/slots ; /v1/pharmacies avait sa propre validation inline
// affaiblie qui laissait passer `lat` hors plage, `NaN` ou `radius_km<=0`.

#[tokio::test]
async fn search_lat_out_of_range_returns_422() {
    if !db_available() {
        return;
    }
    let (status, _) = get_pharmacies("/v1/pharmacies?lat=999&lng=2.35").await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);
}

#[tokio::test]
async fn search_lat_nan_returns_422() {
    if !db_available() {
        return;
    }
    let (status, _) = get_pharmacies("/v1/pharmacies?lat=NaN&lng=2.35").await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);
}

#[tokio::test]
async fn search_radius_negative_returns_422() {
    if !db_available() {
        return;
    }
    let (status, _) = get_pharmacies("/v1/pharmacies?lat=48.86&lng=2.35&radius_km=-5").await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);
}

// ── Test 5 : route publique, sans JWT → 200 ───────────────────────────────────

#[tokio::test]
async fn search_is_public_no_jwt_required() {
    if !db_available() {
        return;
    }
    let (status, v) = get_pharmacies("/v1/pharmacies").await;
    assert_eq!(status, StatusCode::OK);
    assert!(v["data"].is_array());
}

// ── Régression #8948 : `per_page` était honoré mais rien ne permettait
// d'atteindre la page 2 (`page`/`offset`/`cursor` jetés en silence par
// `Query<…>`, pas de `deny_unknown_fields`). `page` pagine désormais le
// résultat, et la réponse publie un total — `offset`/`limit`/`cursor`/
// `perPage`/`pageSize` sont refusés explicitement plutôt qu'avalés.

#[tokio::test]
async fn search_page_reaches_second_page_and_publishes_total() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let marker = Uuid::new_v4().simple().to_string();
    let mut ids = Vec::new();
    for i in 0..5 {
        ids.push(seed_pharmacy(&db, &format!("Pharma-{marker}-{i}"), true, None).await);
    }

    let (status, v) =
        get_pharmacies(&format!("/v1/pharmacies?q=Pharma-{marker}&per_page=3")).await;
    assert_eq!(status, StatusCode::OK);
    let page1 = v["data"].as_array().unwrap();
    assert_eq!(page1.len(), 3);
    assert_eq!(v["page"]["total"].as_i64(), Some(5));

    let (status, v) = get_pharmacies(&format!(
        "/v1/pharmacies?q=Pharma-{marker}&per_page=3&page=2"
    ))
    .await;
    assert_eq!(status, StatusCode::OK);
    let page2 = v["data"].as_array().unwrap();
    assert_eq!(page2.len(), 2, "page 2 doit rendre le reliquat (5 - 3)");
    assert_eq!(v["page"]["total"].as_i64(), Some(5));

    let page1_ids: Vec<_> = page1.iter().map(|p| p["id"].clone()).collect();
    let page2_ids: Vec<_> = page2.iter().map(|p| p["id"].clone()).collect();
    for id in &page2_ids {
        assert!(
            !page1_ids.contains(id),
            "page 2 ne doit pas répéter les lignes de la page 1"
        );
    }

    for id in ids {
        sqlx::query("DELETE FROM pharmacy WHERE id = $1")
            .bind(id)
            .execute(&db)
            .await
            .ok();
    }
}

#[tokio::test]
async fn search_offset_param_returns_400() {
    if !db_available() {
        return;
    }
    let (status, v) = get_pharmacies("/v1/pharmacies?offset=3").await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert_eq!(v["code"], "unsupported_pagination_param");
}

#[tokio::test]
async fn search_limit_param_returns_400() {
    if !db_available() {
        return;
    }
    let (status, v) = get_pharmacies("/v1/pharmacies?limit=2").await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert_eq!(v["code"], "unsupported_pagination_param");
}

#[tokio::test]
async fn search_cursor_param_returns_400() {
    if !db_available() {
        return;
    }
    let (status, v) = get_pharmacies("/v1/pharmacies?cursor=abc").await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert_eq!(v["code"], "unsupported_pagination_param");
}

#[tokio::test]
async fn search_per_page_camel_param_returns_400() {
    if !db_available() {
        return;
    }
    let (status, v) = get_pharmacies("/v1/pharmacies?perPage=2").await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert_eq!(v["code"], "unsupported_pagination_param");
}

#[tokio::test]
async fn search_page_size_param_returns_400() {
    if !db_available() {
        return;
    }
    let (status, v) = get_pharmacies("/v1/pharmacies?pageSize=2").await;
    assert_eq!(status, StatusCode::BAD_REQUEST);
    assert_eq!(v["code"], "unsupported_pagination_param");
}
