//! Annuaire public géolocalisé des infirmières : `GET /v1/search/nurses`.
//!
//! Quand/Pourquoi : le patient (ou l'app) cherche les infirmières proches avant de
//! poser une demande de visite ; c'est aussi la base du matching de proximité
//! (mêmes prédicats `ST_DWithin`/`ST_Distance` que le fan-out d'offres). Route
//! publique sans JWT (pattern `GET /v1/pharmacies` / `search_providers`) : la RLS
//! `nurse_public_read` ne laisse passer que `is_listed AND deleted_at IS NULL`,
//! filtre répété dans le WHERE en défense en profondeur.
//! Modes d'échec : `lat`/`lng` fournis l'un sans l'autre, ou `radius_km` sans
//! point → 422.

use axum::extract::{Query, State};
use axum::Json;
use serde::{Deserialize, Serialize};
use sqlx::Row;
use uuid::Uuid;

use crate::auth::AppError;
use crate::AppState;

/// Paramètres de `GET /v1/search/nurses`.
#[derive(Deserialize)]
pub struct SearchNursesQuery {
    pub q: Option<String>,
    pub lat: Option<f64>,
    pub lng: Option<f64>,
    pub radius_km: Option<f64>,
    /// Ne renvoyer que les infirmières actuellement en ligne (dispo).
    pub online_only: Option<bool>,
    pub per_page: Option<i64>,
}

/// Une infirmière de l'annuaire public.
#[derive(Serialize)]
pub struct NurseItem {
    pub id: Uuid,
    pub display_name: String,
    pub address: serde_json::Value,
    pub phone: Option<String>,
    pub is_online: bool,
    pub distance_m: Option<f64>,
}

/// Réponse de `GET /v1/search/nurses`.
#[derive(Serialize)]
pub struct SearchNursesResponse {
    pub data: Vec<NurseItem>,
}

/// `GET /v1/search/nurses` — annuaire public des infirmières listées, trié par
/// proximité si `lat`+`lng`. `online_only=true` borne aux disponibles.
pub async fn search_nurses(
    State(state): State<AppState>,
    Query(params): Query<SearchNursesQuery>,
) -> Result<Json<SearchNursesResponse>, AppError> {
    // #7817 : même doctrine géo que /v1/search/providers et /v1/search/slots
    // (#7774) — bornes de validation lat/lng/radius_km ET rayon par défaut
    // (`GEO_DEFAULT_RADIUS_KM`) via `resolve_geo_filter`, plutôt qu'une
    // validation inline affaiblie qui laissait passer `lat=999`/`NaN`/
    // `radius_km<=0` et ne bornait pas le filtre géo quand `radius_km` était
    // omis (annuaire national renvoyé au lieu d'un rayon de 20km).
    let (near_lat, near_lng, radius_km) = crate::marketplace::resolve_geo_filter(
        None,
        params.lat,
        params.lng,
        None,
        params.radius_km,
    )?;

    if let Some(q) = params.q.as_deref() {
        crate::text_validation::reject_nul_byte(q)?;
    }

    let radius_m: Option<f64> = radius_km.map(|r| r * 1000.0);
    let per_page = params.per_page.unwrap_or(20).clamp(1, 50);
    let online_only = params.online_only.unwrap_or(false);
    // #8886 : échappement des métacaractères LIKE (`%`/`_`) — AVANT translate(),
    // qui ne les touche pas et laisserait sinon passer un motif tel quel.
    let q = params
        .q
        .as_deref()
        .map(|s| s.trim().to_lowercase())
        .filter(|q| !q.is_empty())
        .map(|q| crate::text_validation::escape_like_pattern(&q));

    // #6776 : l'annuaire ne bornait que sur le `radius_km` optionnel de
    // l'appelant ($3), jamais sur `service_radius_m` de l'infirmière —
    // contrairement au fan-out d'offres (`requests.rs`), qui applique bien ce
    // dernier. Une infirmière à des centaines de km pouvait donc être listée
    // alors qu'elle ne recevrait jamais l'offre correspondante. On applique
    // maintenant les deux bornes : le `radius_km` de l'appelant ET le
    // `service_radius_m` déclaré par l'infirmière.
    // $1=lat $2=lng $3=radius_m $4=q $5=online_only $6=limit
    let rows = sqlx::query(
        "SELECT id, display_name, address, phone, is_online, \
                CASE WHEN $1::float8 IS NOT NULL AND geo IS NOT NULL \
                     THEN ST_Distance(geo, ST_SetSRID(ST_MakePoint($2, $1), 4326)::geography) \
                END AS distance_m \
         FROM nurse \
         WHERE is_listed AND deleted_at IS NULL \
           AND (NOT $5::bool OR is_online) \
           AND ($4::text IS NULL \
                OR translate(lower(display_name), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                     LIKE '%' || translate($4, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') || '%' ESCAPE '\\' \
                OR translate(lower(address->>'city'), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                     LIKE '%' || translate($4, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') || '%' ESCAPE '\\' \
                OR address->>'postal_code' ILIKE '%' || $4 || '%' ESCAPE '\\') \
           AND ($3::float8 IS NULL \
                OR (geo IS NOT NULL \
                    AND ST_DWithin(geo, ST_SetSRID(ST_MakePoint($2, $1), 4326)::geography, $3))) \
           AND ($1::float8 IS NULL \
                OR (geo IS NOT NULL \
                    AND ST_DWithin(geo, ST_SetSRID(ST_MakePoint($2, $1), 4326)::geography, service_radius_m))) \
         ORDER BY distance_m ASC NULLS LAST, display_name ASC \
         LIMIT $6",
    )
    .bind(near_lat) // $1
    .bind(near_lng) // $2
    .bind(radius_m) // $3
    .bind(q.as_deref()) // $4
    .bind(online_only) // $5
    .bind(per_page) // $6
    .fetch_all(&state.db)
    .await
    .map_err(|_| AppError::Internal)?;

    let mut data = Vec::with_capacity(rows.len());
    for row in rows {
        data.push(NurseItem {
            id: row.try_get("id").map_err(|_| AppError::Internal)?,
            display_name: row
                .try_get("display_name")
                .map_err(|_| AppError::Internal)?,
            address: row.try_get("address").map_err(|_| AppError::Internal)?,
            phone: row.try_get("phone").map_err(|_| AppError::Internal)?,
            is_online: row.try_get("is_online").map_err(|_| AppError::Internal)?,
            distance_m: row.try_get("distance_m").map_err(|_| AppError::Internal)?,
        });
    }

    Ok(Json(SearchNursesResponse { data }))
}
