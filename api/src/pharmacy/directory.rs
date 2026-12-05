//! Annuaire public des pharmacies : `GET /v1/pharmacies`.

use axum::extract::{Query, State};
use axum::Json;
use serde::{Deserialize, Serialize};
use sqlx::Row;
use uuid::Uuid;

use crate::auth::AppError;
use crate::AppState;

/// Paramètres de `GET /v1/pharmacies`.
#[derive(Deserialize)]
pub struct SearchPharmaciesQuery {
    pub q: Option<String>,
    /// #8855 : `address.city` est le champ que CETTE réponse publie elle-même
    /// — un client qui refiltre avec le nom qu'il vient de lire en sortie
    /// le voyait silencieusement jeté par `Query<…>` (pas de
    /// `deny_unknown_fields`) : 200 avec l'annuaire entier, sans aucun signal.
    pub city: Option<String>,
    pub lat: Option<f64>,
    pub lng: Option<f64>,
    pub radius_km: Option<f64>,
    pub per_page: Option<i64>,
    /// #8948 : seul moyen d'atteindre une page après la première — avant,
    /// `per_page` bornait déjà le résultat mais rien ne permettait d'avancer
    /// dedans (`page`/`offset`/`cursor` jetés en silence par `Query<…>`, pas
    /// de `deny_unknown_fields`), les pharmacies au-delà de `per_page` étant
    /// de fait inatteignables. Même doctrine `page`+`per_page` que l'annuaire
    /// jumeau `/v1/search/providers` (`SearchProvidersQuery`).
    pub page: Option<i64>,
    /// Capté uniquement pour rejeter explicitement `?offset` (#8948 : cet
    /// annuaire pagine par `page`, pas par `offset`, contrairement au
    /// domaine cabinet).
    pub offset: Option<String>,
    /// Idem pour `?limit` (#8948).
    pub limit: Option<String>,
    /// Idem pour `?cursor` (#8948).
    pub cursor: Option<String>,
    /// Idem pour `?perPage` (#8948).
    #[serde(rename = "perPage")]
    pub per_page_camel: Option<String>,
    /// Idem pour `?pageSize` (#8948).
    #[serde(rename = "pageSize")]
    pub page_size: Option<String>,
}

/// Une pharmacie de l'annuaire public.
#[derive(Serialize)]
pub struct PharmacyItem {
    pub id: Uuid,
    pub raison_sociale: String,
    pub address: serde_json::Value,
    pub phone: Option<String>,
    pub distance_m: Option<f64>,
}

/// Réponse de `GET /v1/pharmacies`.
#[derive(Serialize)]
pub struct SearchPharmaciesResponse {
    pub data: Vec<PharmacyItem>,
    /// #8948 : avant, la réponse ne publiait aucun total — un client qui
    /// recevait une page pleine (`n == per_page`) ne pouvait même pas savoir
    /// s'il restait des pharmacies à aller chercher.
    pub page: crate::marketplace::SearchPageInfo,
}

/// `GET /v1/pharmacies` — annuaire public des pharmacies listées.
///
/// Route publique, pas de JWT (pattern `GET /v1/search/providers`). La policy RLS
/// `pharmacy_public_read` ne laisse passer que `is_listed AND deleted_at IS NULL`
/// (aucun GUC posé) ; le filtre est répété dans le WHERE en défense en profondeur.
///
/// Filtres : `q` (raison sociale, ville ou code postal, insensible à la casse
/// ET aux accents — cf. `search_ccam_acts`, #3578), `city` (égalité stricte
/// sur `address.city`, même pli casse/accents, #8855), `lat`+`lng` (tri par
/// distance, PostGIS) et `radius_km` (borne la recherche).
/// `422` si `lat`/`lng` sont fournis l'un sans l'autre ou si `radius_km` est
/// fourni sans point. Paginé par `page`+`per_page` (défaut page 1, 20 par
/// page, max 50) — même doctrine que l'annuaire jumeau
/// `/v1/search/providers` (#8948 : avant, `per_page` bornait déjà le
/// résultat mais rien ne permettait d'avancer dedans). `?offset`/`?limit`/
/// `?cursor`/`?perPage`/`?pageSize` sont refusés explicitement
/// (`400 unsupported_pagination_param`).
pub async fn search_pharmacies(
    State(state): State<AppState>,
    Query(params): Query<SearchPharmaciesQuery>,
) -> Result<Json<SearchPharmaciesResponse>, AppError> {
    // #8948 : jetés en silence jusqu'ici par `Query<…>` (pas de
    // `deny_unknown_fields`) — refusés explicitement plutôt que swallowed.
    if params.offset.is_some() {
        return Err(AppError::UnsupportedPaginationParam("offset"));
    }
    if params.limit.is_some() {
        return Err(AppError::UnsupportedPaginationParam("limit"));
    }
    if params.cursor.is_some() {
        return Err(AppError::UnsupportedPaginationParam("cursor"));
    }
    if params.per_page_camel.is_some() {
        return Err(AppError::UnsupportedPaginationParam("perPage"));
    }
    if params.page_size.is_some() {
        return Err(AppError::UnsupportedPaginationParam("pageSize"));
    }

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

    // #4394 : NUL byte non filtré → 500 au bind (translate()/ILIKE).
    if let Some(q) = params.q.as_deref() {
        crate::text_validation::reject_nul_byte(q)?;
    }
    if let Some(city) = params.city.as_deref() {
        crate::text_validation::reject_nul_byte(city)?;
    }

    let radius_m: Option<f64> = radius_km.map(|r| r * 1000.0);
    let page = params.page.unwrap_or(1).max(1);
    let per_page = params.per_page.unwrap_or(20).clamp(1, 50);
    let offset = (page - 1).saturating_mul(per_page);
    // q normalisée (trim + minuscules) ; la normalisation des accents se fait
    // en SQL via translate(), même pattern que search_ccam_acts (#3226).
    // #8886 : échappement des métacaractères LIKE (`%`/`_`) — AVANT translate(),
    // qui ne les touche pas et laisserait sinon passer un motif tel quel.
    let q = params
        .q
        .as_deref()
        .map(|s| s.trim().to_lowercase())
        .filter(|q| !q.is_empty())
        .map(|q| crate::text_validation::escape_like_pattern(&q));
    // #8855 : même normalisation que `q` ; comparaison stricte (pas LIKE) une
    // fois pliée casse/accents — `city` est un nom de ville, pas un motif.
    let city = params
        .city
        .as_deref()
        .map(|s| s.trim().to_lowercase())
        .filter(|c| !c.is_empty());

    // $1=lat  $2=lng  $3=radius_m  $4=q  $5=city
    //
    // WHERE partagé entre le COUNT et la page elle-même (#8948, même pattern
    // que marketplace::search_providers, #3840) : un COUNT(*) OVER() porté
    // par les lignes paginées retomberait à 0 sur une page hors plage
    // (OFFSET > nb de résultats) au lieu du vrai total.
    const WHERE_CLAUSE: &str = "FROM pharmacy \
         WHERE is_listed AND deleted_at IS NULL \
           AND ($4::text IS NULL \
                OR translate(lower(raison_sociale), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                     LIKE '%' || translate($4, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') || '%' ESCAPE '\\' \
                OR translate(lower(address->>'city'), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                     LIKE '%' || translate($4, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') || '%' ESCAPE '\\' \
                OR address->>'postal_code' ILIKE '%' || $4 || '%' ESCAPE '\\') \
           AND ($5::text IS NULL \
                OR translate(lower(address->>'city'), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                     = translate($5, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn')) \
           AND ($3::float8 IS NULL \
                OR (geo IS NOT NULL \
                    AND ST_DWithin(geo, ST_SetSRID(ST_MakePoint($2, $1), 4326)::geography, $3)))";

    let total: i64 = sqlx::query(&format!("SELECT COUNT(*) AS total_count {WHERE_CLAUSE}"))
        .bind(near_lat) // $1
        .bind(near_lng) // $2
        .bind(radius_m) // $3
        .bind(q.as_deref()) // $4
        .bind(city.as_deref()) // $5
        .fetch_one(&state.db)
        .await
        .map_err(|_| AppError::Internal)?
        .try_get("total_count")
        .map_err(|_| AppError::Internal)?;

    let rows = sqlx::query(&format!(
        "SELECT id, raison_sociale, address, phone, \
                CASE WHEN $1::float8 IS NOT NULL AND geo IS NOT NULL \
                     THEN ST_Distance(geo, ST_SetSRID(ST_MakePoint($2, $1), 4326)::geography) \
                END AS distance_m \
         {WHERE_CLAUSE} \
         ORDER BY distance_m ASC NULLS LAST, raison_sociale ASC \
         LIMIT $6 OFFSET $7"
    ))
    .bind(near_lat) // $1
    .bind(near_lng) // $2
    .bind(radius_m) // $3
    .bind(q.as_deref()) // $4
    .bind(city.as_deref()) // $5
    .bind(per_page) // $6
    .bind(offset) // $7
    .fetch_all(&state.db)
    .await
    .map_err(|_| AppError::Internal)?;

    let mut data = Vec::with_capacity(rows.len());
    for row in rows {
        data.push(PharmacyItem {
            id: row.try_get("id").map_err(|_| AppError::Internal)?,
            raison_sociale: row
                .try_get("raison_sociale")
                .map_err(|_| AppError::Internal)?,
            address: row.try_get("address").map_err(|_| AppError::Internal)?,
            phone: row.try_get("phone").map_err(|_| AppError::Internal)?,
            distance_m: row.try_get("distance_m").map_err(|_| AppError::Internal)?,
        });
    }

    Ok(Json(SearchPharmaciesResponse {
        data,
        page: crate::marketplace::SearchPageInfo {
            page,
            per_page,
            total,
        },
    }))
}
