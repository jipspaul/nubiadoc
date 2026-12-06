//! Référentiels marketplace : routes publiques (pas de JWT requis).

use axum::extract::{Path, Query, State};
use axum::http::StatusCode;
use axum::Json;
use serde::{Deserialize, Serialize};
use sqlx::Row;
use uuid::Uuid;

use crate::{
    auth::{AppError, PatientAccountClaims},
    AppState,
};

#[derive(Serialize)]
pub struct ProfessionItem {
    pub id: Uuid,
    pub label: String,
}

#[derive(Serialize)]
pub struct ListProfessionsResponse {
    pub data: Vec<ProfessionItem>,
}

#[derive(Deserialize)]
pub struct ListSpecialtiesQuery {
    pub profession_id: Option<Uuid>,
}

#[derive(Serialize)]
pub struct SpecialtyItem {
    pub id: Uuid,
    pub profession_id: Option<Uuid>,
    pub label: String,
}

#[derive(Serialize)]
pub struct ListSpecialtiesResponse {
    pub data: Vec<SpecialtyItem>,
}

/// `GET /v1/specialties` — spécialités filtrables par profession (docs/12 §12.1).
///
/// Route publique, pas de JWT. Profession inconnue → tableau vide.
pub async fn list_specialties(
    State(state): State<AppState>,
    Query(params): Query<ListSpecialtiesQuery>,
) -> Result<Json<ListSpecialtiesResponse>, AppError> {
    let rows = sqlx::query_as!(
        SpecialtyItem,
        "SELECT id, profession_id, label FROM specialty \
         WHERE ($1::uuid IS NULL OR profession_id = $1) ORDER BY label",
        params.profession_id
    )
    .fetch_all(&state.db)
    .await
    .map_err(|_| AppError::Internal)?;

    Ok(Json(ListSpecialtiesResponse { data: rows }))
}

#[derive(Deserialize)]
pub struct ListActsQuery {
    pub specialty_id: Option<Uuid>,
    /// Filtre plein-texte sur le libellé OU les motifs (#8956), insensible à
    /// la casse et aux accents — même repli que `search_ccam_acts` (#3578).
    pub q: Option<String>,
    /// Taille de page (défaut 100, max 200) — #8956 : jusqu'ici absent de la
    /// struct, silencieusement jeté par `Query<…>` (pas de
    /// `deny_unknown_fields`).
    pub limit: Option<i64>,
    /// Seul moyen d'avancer dans la fenêtre bornée par `limit` (#8963 : avant,
    /// `limit` bornait déjà le résultat mais rien ne permettait d'atteindre
    /// les actes au-delà de la première page). Même doctrine `limit`+`offset`
    /// que `stock_items::list_stock_items` (#8930).
    pub offset: Option<i64>,
    /// Capté uniquement pour rejeter explicitement `?page` (#8963).
    pub page: Option<String>,
    /// Idem pour `?cursor` (#8963).
    pub cursor: Option<String>,
    /// Idem pour `?per_page` (#8963).
    pub per_page: Option<String>,
    /// Idem pour `?perPage` (#8963).
    #[serde(rename = "perPage")]
    pub per_page_camel: Option<String>,
    /// Idem pour `?pageSize` (#8963).
    #[serde(rename = "pageSize")]
    pub page_size: Option<String>,
}

#[derive(Serialize)]
pub struct ActItem {
    pub id: Uuid,
    pub specialty_id: Option<Uuid>,
    pub label: String,
    pub motifs: Vec<String>,
}

#[derive(Serialize)]
pub struct ListActsResponse {
    pub data: Vec<ActItem>,
    /// #8963 : avant, la réponse ne publiait aucun total — un client qui
    /// recevait une page pleine (`n == limit`) ne pouvait même pas savoir
    /// s'il restait des actes à aller chercher.
    pub page: SearchPageInfo,
}

/// `GET /v1/acts` — actes CCAM filtrables par spécialité (docs/12 §12.1).
///
/// Route publique, pas de JWT. `motifs` = synonymes texte du besoin patient.
/// `q` filtre sur le libellé OU les motifs (#8956) — avant, il était déclaré
/// nulle part sur `ListActsQuery` et `axum::extract::Query` le jetait sans
/// bruit (pas de `deny_unknown_fields`) : une recherche absurde rendait le
/// catalogue entier. `limit` (défaut 100, max 200) et `offset` bornent et
/// paginent le résultat, `page`/`cursor`/`per_page`/`perPage`/`pageSize` sont
/// refusés explicitement (`400 unsupported_pagination_param`, #8963 : avant,
/// `limit` bornait déjà le résultat (#8956) mais rien ne permettait
/// d'atteindre les actes au-delà de la première page, et ces six paramètres
/// étaient silencieusement jetés). Même doctrine `limit`+`offset` que
/// `stock_items::list_stock_items` (#8930).
pub async fn list_acts(
    State(state): State<AppState>,
    Query(params): Query<ListActsQuery>,
) -> Result<Json<ListActsResponse>, AppError> {
    // #8963 : jetés en silence jusqu'ici par `Query<…>` (pas de
    // `deny_unknown_fields`) — refusés explicitement plutôt que swallowed.
    if params.page.is_some() {
        return Err(AppError::UnsupportedPageParam("page", "offset"));
    }
    if params.cursor.is_some() {
        return Err(AppError::UnsupportedPageParam("cursor", "offset"));
    }
    if params.per_page.is_some() {
        return Err(AppError::UnsupportedPageParam("per_page", "offset"));
    }
    if params.per_page_camel.is_some() {
        return Err(AppError::UnsupportedPageParam("perPage", "offset"));
    }
    if params.page_size.is_some() {
        return Err(AppError::UnsupportedPageParam("pageSize", "offset"));
    }

    if let Some(q) = params.q.as_deref() {
        crate::text_validation::reject_nul_byte(q)?;
    }
    // #8886 : échappement des métacaractères LIKE (`%`/`_`) avant translate(),
    // même garde que suggest_search/search_ccam_acts.
    let q = params
        .q
        .as_deref()
        .map(|s| s.trim().to_lowercase())
        .filter(|s| !s.is_empty())
        .map(|s| crate::text_validation::escape_like_pattern(&s));
    let limit: i64 = params.limit.unwrap_or(100).clamp(1, 200);
    let offset: i64 = params.offset.unwrap_or(0).max(0);

    // Requête de comptage séparée de la requête paginée (#8963, même classe
    // que #3840/#3864 sur marketplace::search_providers/reviews::list_reviews) :
    // un `COUNT(*) OVER()` porté par les lignes retournées retomberait à 0 sur
    // un `offset` hors plage au lieu du vrai total.
    let total: i64 = sqlx::query(
        "SELECT COUNT(*) AS total_count FROM medical_act \
         WHERE ($1::uuid IS NULL OR specialty_id = $1) \
         AND ($2::text IS NULL \
              OR translate(lower(label), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                   LIKE '%' || translate($2, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') || '%' ESCAPE '\\' \
              OR EXISTS (SELECT 1 FROM unnest(motifs) AS m \
                         WHERE translate(lower(m), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                                LIKE '%' || translate($2, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') || '%' ESCAPE '\\'))",
    )
    .bind(params.specialty_id)
    .bind(q.as_deref())
    .fetch_one(&state.db)
    .await
    .map_err(|_| AppError::Internal)?
    .try_get("total_count")
    .map_err(|_| AppError::Internal)?;

    let rows = sqlx::query_as!(
        ActItem,
        "SELECT id, specialty_id, label, motifs as \"motifs!\" FROM medical_act \
         WHERE ($1::uuid IS NULL OR specialty_id = $1) \
         AND ($2::text IS NULL \
              OR translate(lower(label), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                   LIKE '%' || translate($2, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') || '%' ESCAPE '\\' \
              OR EXISTS (SELECT 1 FROM unnest(motifs) AS m \
                         WHERE translate(lower(m), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                                LIKE '%' || translate($2, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') || '%' ESCAPE '\\')) \
         ORDER BY label LIMIT $3 OFFSET $4",
        params.specialty_id,
        q,
        limit,
        offset
    )
    .fetch_all(&state.db)
    .await
    .map_err(|_| AppError::Internal)?;

    Ok(Json(ListActsResponse {
        data: rows,
        page: SearchPageInfo {
            page: offset / limit + 1,
            per_page: limit,
            total,
        },
    }))
}

#[derive(Deserialize)]
pub struct SuggestQuery {
    #[serde(default)]
    pub q: String,
}

#[derive(Serialize)]
pub struct SuggestItem {
    pub id: Uuid,
    pub label: String,
    pub score: f64,
}

#[derive(Serialize)]
pub struct SuggestResponse {
    pub specialties: Vec<SuggestItem>,
    pub acts: Vec<SuggestItem>,
    /// #3788 : la profession est le terme de recherche n°1 (« dentiste ») —
    /// `parse`/`search/providers` la reconnaissaient déjà, l'autocomplétion non.
    pub professions: Vec<SuggestItem>,
}

struct SuggestRow {
    id: Uuid,
    label: String,
}

/// `GET /v1/search/suggest` — autocomplete professions + spécialités + actes (docs/12 §12.1).
///
/// Route publique, pas de JWT. `q` min 2 chars → 422. Score fixé à 1.0 au MVP.
/// Garde-fou réglementaire : labels d'orientation uniquement, jamais de diagnostic (07 §8).
pub async fn suggest_search(
    State(state): State<AppState>,
    Query(params): Query<SuggestQuery>,
) -> Result<Json<SuggestResponse>, AppError> {
    if params.q.chars().count() < 2 {
        return Err(AppError::ValidationError);
    }
    // #4394 : Postgres text refuse l'octet NUL au bind — non filtré, il
    // faisait échouer les 3 requêtes ci-dessous en 500 (masqué Internal).
    crate::text_validation::reject_nul_byte(&params.q)?;
    // #3796 : repli d'accents (« detartrage » doit matcher « Détartrage »),
    // même schéma que search_ccam_acts (consultations.rs) et la recherche
    // pharmacie — normalisation Rust (minuscules) + translate() SQL des deux
    // côtés de la comparaison.
    // #8886 : échappement des métacaractères LIKE (`%`/`_`) — AVANT translate(),
    // qui ne touche pas à ces caractères et laisserait sinon passer un motif tel quel.
    let q = crate::text_validation::escape_like_pattern(&params.q.trim().to_lowercase());

    let specialty_rows = sqlx::query_as!(
        SuggestRow,
        "SELECT id, label FROM specialty \
         WHERE translate(lower(label), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                LIKE '%' || translate($1, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') || '%' ESCAPE '\\' \
         ORDER BY label LIMIT 5",
        q
    )
    .fetch_all(&state.db)
    .await
    .map_err(|_| AppError::Internal)?;

    let act_rows = sqlx::query_as!(
        SuggestRow,
        "SELECT id, label FROM medical_act \
         WHERE translate(lower(label), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                LIKE '%' || translate($1, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') || '%' ESCAPE '\\' \
            OR EXISTS (SELECT 1 FROM unnest(motifs) AS m \
                       WHERE translate(lower(m), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                              LIKE '%' || translate($1, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') || '%' ESCAPE '\\') \
         ORDER BY label LIMIT 5",
        q
    )
    .fetch_all(&state.db)
    .await
    .map_err(|_| AppError::Internal)?;

    // #4398 : cette branche liait params.q BRUT (ni trim ni translate),
    // contrairement à specialties/acts ci-dessus — un espace de tête ou un
    // accent faisait silencieusement disparaître la profession n°1 des
    // termes de recherche (marketplace.rs:118-120).
    let profession_rows = sqlx::query_as!(
        SuggestRow,
        "SELECT id, label FROM profession \
         WHERE translate(lower(label), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                LIKE '%' || translate($1, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') || '%' ESCAPE '\\' \
         ORDER BY label LIMIT 5",
        q
    )
    .fetch_all(&state.db)
    .await
    .map_err(|_| AppError::Internal)?;

    let specialties = specialty_rows
        .into_iter()
        .map(|r| SuggestItem {
            id: r.id,
            label: r.label,
            score: 1.0,
        })
        .collect();
    let acts = act_rows
        .into_iter()
        .map(|r| SuggestItem {
            id: r.id,
            label: r.label,
            score: 1.0,
        })
        .collect();
    let professions = profession_rows
        .into_iter()
        .map(|r| SuggestItem {
            id: r.id,
            label: r.label,
            score: 1.0,
        })
        .collect();

    Ok(Json(SuggestResponse {
        specialties,
        acts,
        professions,
    }))
}

/// `GET /v1/professions` — liste exhaustive des professions de santé (docs/12 §12.1).
///
/// Route publique, pas de JWT. Pas de RLS (table plateforme — migration 0009).
pub async fn list_professions(
    State(state): State<AppState>,
) -> Result<Json<ListProfessionsResponse>, AppError> {
    let rows = sqlx::query_as!(
        ProfessionItem,
        "SELECT id, label FROM profession ORDER BY label"
    )
    .fetch_all(&state.db)
    .await
    .map_err(|_| AppError::Internal)?;

    Ok(Json(ListProfessionsResponse { data: rows }))
}

// ── Provider search ──────────────────────────────────────────────────────────

/// `Clone` : le tunnel web SSR (#6318) réutilise les mêmes filtres pour
/// interroger successivement `search_providers` (liste) et `search_slots`
/// (grille de créneaux des mêmes praticiens) sans les reconstruire à la main.
#[derive(Deserialize, Clone)]
pub struct SearchProvidersQuery {
    pub q: Option<String>,
    pub specialty: Option<Uuid>,
    /// Alias de `specialty` (#8184) : `GET /v1/specialties` et `/v1/acts`
    /// exposent tous les deux leurs filtres d'identifiant sous `<entité>_id`
    /// (`profession_id`, `specialty_id`) — un client qui réutilise ce nom ici
    /// le voyait silencieusement jeté par `Query<…>` (pas de
    /// `deny_unknown_fields`) : 200 avec l'annuaire entier, sans aucun signal.
    /// `specialty` reste prioritaire si les deux sont fournis.
    pub specialty_id: Option<Uuid>,
    pub near: Option<String>,
    /// Alias de `near` sous forme de deux champs séparés (#7718) : l'annuaire
    /// jumeau `/v1/pharmacies` (`SearchPharmaciesQuery`) prend ses coordonnées
    /// sous `lat`/`lng` — un client qui réutilise ces noms ici les voyait
    /// silencieusement jetés par `Query<…>` (pas de `deny_unknown_fields`) :
    /// 200 avec la liste entière, sans aucun signal. `near` reste prioritaire
    /// si les deux sont fournis (voir `resolve_geo_filter`).
    pub lat: Option<f64>,
    pub lng: Option<f64>,
    pub place: Option<String>,
    pub radius_km: Option<f64>,
    pub bbox: Option<String>,
    pub sector: Option<String>,
    pub teleconsult: Option<bool>,
    pub pmr: Option<bool>,
    pub languages: Option<String>,
    pub accepts_new: Option<bool>,
    /// Alias de `accepts_new` (#6700) : le champ de *réponse* s'appelle
    /// `accepts_new_patients` (`ProviderItem` ci-dessous) — sans cet alias,
    /// un client qui refiltre avec le nom qu'il vient de lire en sortie
    /// voit son filtre silencieusement jeté par `Query<…>` (pas de
    /// `deny_unknown_fields`) : 200 avec la liste entière, sans aucun signal.
    pub accepts_new_patients: Option<bool>,
    pub available: Option<String>,
    /// Alias de `available=saturday` (#8810) : le champ de *réponse*
    /// `has_saturday_slot` (`ProviderItem` ci-dessous, même prédicat
    /// `EXTRACT(DOW FROM sl.starts_at) = 6`) — sans cet alias, un client qui
    /// refiltre avec le nom qu'il vient de lire en sortie voit son filtre
    /// silencieusement jeté par `Query<…>` (pas de `deny_unknown_fields`) :
    /// 200 avec la liste entière, sans aucun signal, et `=true`/`=false`
    /// indiscernables. `=false` est la négation du même prédicat. `available`
    /// reste prioritaire si les deux sont fournis.
    pub has_saturday_slot: Option<bool>,
    pub tiers_payant: Option<bool>,
    /// #8855 : `city` est le nom de filtre le plus naturel pour un annuaire —
    /// l'annuaire jumeau `/v1/pharmacies` (`SearchPharmaciesQuery::city`) le
    /// publie déjà sous ce nom dans sa propre réponse (`address.city`). Sans
    /// ce champ, un client qui réutilise ce nom ici le voyait silencieusement
    /// jeté par `Query<…>` (pas de `deny_unknown_fields`) : 200 avec
    /// l'annuaire national entier, sans aucun signal — alors que `place`
    /// (géocodage + rayon) donnait le bon résultat pour la même requête.
    /// Distinct de `near`/`place`/`bbox` : égalité stricte sur le nom de
    /// ville (colonne `establishment.address->>'ville'`), pas une résolution
    /// géographique.
    pub city: Option<String>,
    pub sort: Option<String>,
    pub page: Option<i64>,
    pub per_page: Option<i64>,
    /// `/search/slots` uniquement (#3885) : restreint à un praticien précis.
    /// `Option<String>` (pas `Option<Uuid>`) et validé manuellement dans le
    /// handler, comme `near`/`bbox` ci-dessus — un `Option<Uuid>` typé ferait
    /// échouer la désérialisation Query AVANT le handler, avec le rejet 400
    /// par défaut d'axum au lieu du `422 validation_error` attendu ici.
    pub provider_id: Option<String>,
    /// `/search/slots` uniquement (#3885) : restreint aux créneaux d'une
    /// journée précise, format `YYYY-MM-DD`.
    pub date: Option<String>,
    /// `/search/slots` uniquement (#6824) : bornes RFC3339 de la fenêtre
    /// temporelle, mêmes noms et sémantiques que son endpoint frère
    /// `GET /providers/:id/availability` (`AvailabilityQuery` plus bas —
    /// `from` inclusif, `to` exclusif). Sans eux, un client qui réutilise
    /// ces noms ici (les seuls documentés pour une plage) les voit
    /// silencieusement jetés par `Query<…>` (pas de `deny_unknown_fields`) :
    /// 200 avec l'horizon entier, sans aucun signal. `Option<String>` et
    /// parsées manuellement dans le handler, comme `date`/`provider_id`
    /// ci-dessus — un `Option<DateTime<Utc>>` typé ferait échouer la
    /// désérialisation Query AVANT le handler (400 au lieu du `422
    /// validation_error` attendu ici, et avant l'endpoint frère rejette
    /// déjà en 422 un format court qu'il ne sait pas traiter).
    pub from: Option<String>,
    pub to: Option<String>,
    /// `/search/providers` uniquement (#8948) : capté pour rejeter
    /// explicitement `?limit` — `limit` est le nom canonique de pagination
    /// partout ailleurs dans cette API (`cabinet/appointments`,
    /// `cabinet/patients`, …), mais cet annuaire pagine par `page`/`per_page`
    /// ; sans ce champ, `?limit` était silencieusement jeté par `Query<…>`
    /// (pas de `deny_unknown_fields`) : 200 avec l'annuaire entier.
    pub limit: Option<String>,
    /// Idem pour `?offset` (#8948).
    pub offset: Option<String>,
    /// Idem pour `?cursor` (#8948).
    pub cursor: Option<String>,
    /// Idem pour `?perPage` (#8948).
    #[serde(rename = "perPage")]
    pub per_page_camel: Option<String>,
    /// Idem pour `?pageSize` (#8948).
    #[serde(rename = "pageSize")]
    pub page_size: Option<String>,
}

#[derive(Serialize)]
pub struct ProviderItem {
    pub provider_id: Uuid,
    pub display_name: String,
    pub specialty: Option<String>,
    pub sector: Option<String>,
    pub distance_m: Option<f64>,
    pub next_slot_at: Option<String>,
    pub rating_avg: Option<f64>,
    pub geo: Option<serde_json::Value>,
    pub is_listed: bool,
    /// #5359 : filtres patient avec compteur (panneau `.aside` web) — le
    /// compteur a besoin de connaître, pour CE résultat, s'il matche chaque
    /// filtre. Colonnes déjà existantes sur `provider`, jamais exposées au
    /// grain liste jusqu'ici (seulement sur `GET /providers/:id`).
    pub tiers_payant: Option<bool>,
    pub pmr: Option<bool>,
    pub accepts_new_patients: Option<bool>,
    pub teleconsult: Option<bool>,
    /// Adresse du cabinet (#7658) : la carte résultat du tunnel SSR
    /// (`web_tunnel::search_page::render_card`) affiche « adresse · distance »
    /// (maquette) — même forme jsonb (`rue`/`cp`/`ville`) que
    /// `ProviderProfile::address`.
    pub address: Option<serde_json::Value>,
    /// #8640 : la facette « Samedi » du rail (`web_tunnel::search_page`)
    /// comptait les praticiens dont le PROCHAIN créneau (`next_slot_at`)
    /// tombait un samedi — faux dès que le prochain créneau d'un praticien
    /// qui a bien un samedi disponible est un autre jour. Colonne dédiée,
    /// vraie existence d'un créneau samedi (même filtre qu'`available=saturday`),
    /// pour que le compteur de la facette teste la même chose que son `href`.
    pub has_saturday_slot: bool,
}

#[derive(Serialize)]
pub struct FacetItem {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub id: Option<Uuid>,
    pub value: String,
    pub count: i64,
}

#[derive(Serialize)]
pub struct SearchFacets {
    pub specialty: Vec<FacetItem>,
    pub sector: Vec<FacetItem>,
}

#[derive(Serialize)]
pub struct SearchPageInfo {
    pub page: i64,
    pub per_page: i64,
    pub total: i64,
}

#[derive(Serialize)]
pub struct SearchProvidersResponse {
    pub data: Vec<ProviderItem>,
    pub facets: SearchFacets,
    pub page: SearchPageInfo,
}

// ── Slot search ──────────────────────────────────────────────────────────────

#[derive(Serialize)]
pub struct SlotRef {
    pub slot_id: Uuid,
    pub starts_at: String,
}

#[derive(Serialize)]
pub struct SlotProviderItem {
    pub provider_id: Uuid,
    pub display_name: String,
    pub distance_m: Option<f64>,
    pub first_slot_at: String,
    pub slots: Vec<SlotRef>,
}

#[derive(Serialize)]
pub struct SearchSlotsResponse {
    pub data: Vec<SlotProviderItem>,
    pub page: SearchPageInfo,
}

/// Vocabulaire fermé de `?available=`, miroir des bras de
/// `available_time_clause` ci-dessous. Toute valeur hors de cette liste doit
/// être refusée en `400 invalid_available_filter` (#8655) — avant, elle
/// tombait dans le bras `_ => ""` de `available_time_clause` et désactivait
/// silencieusement le filtre, rendant l'annuaire entier non filtré.
pub const VALID_AVAILABLE_VALUES: &[&str] = &[
    "today",
    "tomorrow",
    "week",
    "this_week",
    "48h",
    "monday",
    "tuesday",
    "wednesday",
    "thursday",
    "friday",
    "saturday",
    "sunday",
];

/// Vocabulaire fermé de `?sector=` (secteur conventionnel, cf. `p.sector`).
/// Même doctrine que `VALID_AVAILABLE_VALUES` (#8655) : toute valeur hors de
/// cette liste, y compris la chaîne vide, doit être refusée en
/// `400 invalid_sector_filter` (#8675) — avant, seule `reject_nul_byte`
/// gardait `sector`, et toute autre valeur passait telle quelle dans
/// `WHERE p.sector = $n`, ne matchait jamais rien, et rendait silencieusement
/// une liste vide indiscernable d'un annuaire légitimement vide.
pub const VALID_SECTORS: &[&str] = &["1", "2"];

/// Vocabulaire fermé de `?sort=` (doc `12` §12.1 : `relevance|distance|next_slot|rating`),
/// partagé par `search_providers` et `search_slots` (même `SearchProvidersQuery`).
/// Même doctrine que `VALID_SECTORS`/`VALID_AVAILABLE_VALUES` (#8655/#8675) :
/// toute valeur hors de cette liste doit être refusée en `400 invalid_sort_filter`
/// (#8698) — avant, le bras `_` attrape-tout des `match params.sort.as_deref()`
/// ci-dessous absorbait `prix`, `RATING` (casse), `''` et retombait
/// silencieusement sur le tri par défaut, sans aucun signal que le tri demandé
/// n'avait pas été appliqué. `relevance` et `next_slot` sont des valeurs
/// légitimes qui coïncident avec le tri par défaut (pas de scoring de
/// pertinence distinct implémenté) : elles ne doivent donc pas être rejetées.
pub const VALID_SORT_VALUES: &[&str] = &["relevance", "distance", "next_slot", "rating"];

/// Vocabulaire fermé de `?languages=` (liste ISO 639-1 séparée par virgules),
/// partagé par `search_providers` et `search_slots` (même `SearchProvidersQuery`).
/// `provider.languages` est un `text[]` libre (migration 0009, pas de `CHECK`) ;
/// cette liste reprend les codes effectivement peuplés (`db/seed/seed_paris_providers.sql`,
/// `db/seed/seed.sql`) plutôt que d'inventer une norme non appliquée ailleurs.
/// Même doctrine que `VALID_SECTORS`/`VALID_SORT_VALUES` (#8675/#8698) : toute
/// valeur hors de cette liste doit être refusée en `400 invalid_languages_filter`
/// (#8758) — avant, seule `reject_nul_byte` (#5694) gardait `languages`, et
/// toute autre valeur passait telle quelle dans le chevauchement de tableaux
/// `p.languages && $n`, ne matchait jamais rien, et rendait silencieusement
/// une liste vide indiscernable d'un annuaire légitimement vide.
pub const VALID_LANGUAGES: &[&str] = &["fr", "en", "es", "de", "it", "pt", "ar", "vi"];

/// Fragment SQL du filtre `available` sur `sl.starts_at` (constantes hardcodées,
/// jamais de données utilisateur interpolées). Vocabulaire aligné sur celui émis
/// par `detect_available` (`/search/parse`) : `today`, `tomorrow`, `week`/`this_week`,
/// et les noms de jours anglais (`monday`…`sunday`). `48h` (#8076) : facette
/// « Sous 48 h » du rail de filtres du tunnel SSR (`web_tunnel::search_page`)
/// — fenêtre glissante depuis `now()`, pas calendaire comme `today`/`tomorrow`.
/// Toute valeur hors de `VALID_AVAILABLE_VALUES` doit être rejetée par
/// l'appelant (#8655) avant d'arriver ici ; le bras `_ => ""` ne reste que
/// pour `None` (filtre absent, comportement normal — pas de 400).
fn available_time_clause(available: Option<&str>) -> &'static str {
    match available {
        Some("today") => {
            " AND sl.starts_at >= date_trunc('day', now()) \
              AND sl.starts_at < date_trunc('day', now()) + interval '1 day'"
        }
        Some("48h") => " AND sl.starts_at < now() + interval '48 hours'",
        Some("week") | Some("this_week") => " AND sl.starts_at < now() + interval '7 days'",
        Some("tomorrow") => {
            " AND sl.starts_at >= date_trunc('day', now()) + interval '1 day' \
              AND sl.starts_at < date_trunc('day', now()) + interval '2 days'"
        }
        Some("monday") => " AND EXTRACT(DOW FROM sl.starts_at) = 1",
        Some("tuesday") => " AND EXTRACT(DOW FROM sl.starts_at) = 2",
        Some("wednesday") => " AND EXTRACT(DOW FROM sl.starts_at) = 3",
        Some("thursday") => " AND EXTRACT(DOW FROM sl.starts_at) = 4",
        Some("friday") => " AND EXTRACT(DOW FROM sl.starts_at) = 5",
        Some("saturday") => " AND EXTRACT(DOW FROM sl.starts_at) = 6",
        Some("sunday") => " AND EXTRACT(DOW FROM sl.starts_at) = 0",
        _ => "",
    }
}

/// Fragment SQL de `?has_saturday_slot=true` (#8810), alias de
/// `available=saturday` réservé au cas où `available` n'est pas fourni
/// (priorité à `available` — voir l'appelant). Réutilise exactement le bras
/// `saturday` de `available_time_clause` ci-dessus. `=false` ne passe PAS par
/// ici : voir `saturday_slot_absent_clause` ci-dessous (#8814).
fn saturday_slot_clause(has_saturday_slot: Option<bool>) -> &'static str {
    match has_saturday_slot {
        Some(true) => " AND EXTRACT(DOW FROM sl.starts_at) = 6",
        _ => "",
    }
}

/// Clause complète de `?has_saturday_slot=false` (#8814 — correctif de #8810
/// incomplet). `=false` doit être l'exacte négation du champ de réponse
/// `has_saturday_slot` (`EXISTS(… EXTRACT(DOW FROM sl.starts_at) = 6 …)`, voir
/// le SELECT de `search_providers` plus bas), donc `NOT EXISTS(… DOW = 6 …)`.
/// L'ancien code poussait la négation SOUS le `EXISTS` (`EXTRACT(DOW…) != 6`
/// greffé sur un filtre par LIGNE de créneau) : ça calcule « a au moins un
/// créneau non-samedi », qui n'est pas le complément de « a un créneau
/// samedi » — un praticien avec 161 créneaux non-samedi et 1 samedi matchait
/// les deux bras (faux positif sur `=false`), et un praticien sans AUCUN
/// créneau ne matchait ni l'un ni l'autre (faux négatif sur `=false`).
/// Alias dédié `sl2` (plutôt que les constantes `*_EXCLUSION_CLAUSE`, qui
/// codent en dur l'alias `sl`) : `provider_id_expr` doit pouvoir corréler sur
/// un `sl.provider_id` déjà pris par la requête englobante (`search_slots`)
/// sans que l'alias interne ne le masque.
fn saturday_slot_absent_clause(provider_id_expr: &str) -> String {
    format!(
        " AND NOT EXISTS ( \
            SELECT 1 FROM availability_slot sl2 \
            WHERE sl2.provider_id = {provider_id_expr} \
                AND (sl2.status = 'open' OR (sl2.status = 'held' AND slot_hold_expired(sl2.id))) \
                AND sl2.deleted_at IS NULL AND sl2.online_booking = true \
                AND sl2.starts_at > now() AND EXTRACT(DOW FROM sl2.starts_at) = 6 \
                AND NOT provider_unavailable_at(sl2.provider_id, sl2.starts_at, sl2.ends_at) \
                AND NOT provider_on_leave_at(sl2.provider_id, sl2.starts_at, sl2.ends_at) \
                AND NOT practitioner_has_active_appointment_at(sl2.practitioner_id, sl2.starts_at, sl2.ends_at) \
        )"
    )
}

/// Fragment SQL exclurant les créneaux (`sl`, alias `availability_slot`) qui
/// tombent dans une plage `provider_unavailability` du praticien (migration
/// 0116 : vacances/formation/congés) — jusqu'ici jamais consultée, la table
/// restait orpheline et la recherche proposait des créneaux pendant l'absence
/// déclarée du praticien (#4647).
///
/// Passe par la fonction `SECURITY DEFINER` `provider_unavailable_at`
/// (migration 0220) plutôt qu'un `NOT EXISTS` direct sur
/// `provider_unavailability` : cette table est sous `FORCE ROW LEVEL
/// SECURITY` avec une policy qui exige `app.current_cabinet_id` (0116), or
/// `/search/slots` et `/search/providers` sont des routes PUBLIQUES sans JWT
/// qui ne posent jamais ce GUC — un `NOT EXISTS` direct ne voit donc AUCUNE
/// ligne (RLS bloque tout) et l'exclusion devient un no-op silencieux : un
/// créneau couvert par une indisponibilité déclarée restait annoncé
/// disponible dans l'annuaire public alors que la réservation réelle le
/// refusait en 409 (#4655).
const UNAVAILABILITY_EXCLUSION_CLAUSE: &str =
    " AND NOT provider_unavailable_at(sl.provider_id, sl.starts_at, sl.ends_at)";

/// Fragment SQL analogue à `UNAVAILABILITY_EXCLUSION_CLAUSE` mais pour les
/// congés (`leave_request`, migration 0300) : `staff_leave.rs` affirme qu'un
/// `status = 'approved'` EST l'indisponibilité du praticien, mais jusqu'ici
/// aucune requête ne consultait la table (#7632) — un congé validé restait
/// réservable en ligne chaque jour. Passe par `provider_on_leave_at`
/// (migration 0301), même `SECURITY DEFINER`/`row_security = off` que
/// `provider_unavailable_at` : ces routes publiques ne posent jamais le GUC
/// `app.current_cabinet_id` qu'exige la policy RLS de `leave_request`.
const LEAVE_EXCLUSION_CLAUSE: &str =
    " AND NOT provider_on_leave_at(sl.provider_id, sl.starts_at, sl.ends_at)";

/// #8543 : même doctrine que la garde posée à la CRÉATION d'un créneau
/// (scheduling.rs:3338-3356, #6237 — refuse un créneau qui chevauche un
/// rendez-vous actif du même praticien), mais jusqu'ici jamais appliquée à
/// la LECTURE (`/search/slots`) : un créneau pouvait rester annoncé
/// `is_available:true` alors qu'un rendez-vous actif occupait déjà cet
/// horaire, la réservation réelle se heurtant alors systématiquement à la
/// contrainte d'exclusion DB `appointment_no_overlap` → 409 slot_taken,
/// créneau qui ne redevenait jamais réservable (« créneau fantôme »).
/// Même contrainte RLS que `UNAVAILABILITY_EXCLUSION_CLAUSE`/
/// `LEAVE_EXCLUSION_CLAUSE` ci-dessus : `appointment` est sous FORCE ROW
/// LEVEL SECURITY scopée cabinet (0011), or ces routes publiques ne posent
/// jamais le GUC — passe par `practitioner_has_active_appointment_at`
/// (migration 0326), même `SECURITY DEFINER`/`row_security = off`.
/// `availability_slot.practitioner_id` est une colonne directe de `sl` (pas
/// besoin de jointure).
const APPOINTMENT_OVERLAP_EXCLUSION_CLAUSE: &str =
    " AND NOT practitioner_has_active_appointment_at(sl.practitioner_id, sl.starts_at, sl.ends_at)";

/// Prédicat « créneau réservable » des listings publics (alias `sl`) : `open`,
/// OU `held` dont le hold est expiré (#6992/#6840). Avant, `sl.status = 'open'`
/// seul : un hold abandonné (tunnel fermé, retour arrière, hésitation > 10 min)
/// laissait le créneau `held` à vie — la seule libération existante
/// (`claim_and_hold_slot`, 0141) est paresseuse et n'est atteinte que par un
/// nouveau `POST /v1/slots/:id/hold` sur ce créneau précis, or il n'était plus
/// listé nulle part, donc plus jamais candidat. Le stock de créneaux en ligne
/// fondait silencieusement à chaque abandon. `slot_hold_expired` (SECURITY
/// DEFINER, migration 0272 — `slot_holds` est sous FORCE RLS scopée cabinet,
/// même contrainte que `provider_unavailable_at` ci-dessus) + policy RLS
/// `slot_public_read_expired_hold` : le filtre `expires_at` est évalué DANS
/// LA REQUÊTE, correct dès la première seconde après expiration, sans dépendre
/// du passage du reaper périodique (`slot_hold_expiry.rs`), qui remet ensuite
/// l'état en base au propre (`status='open'`, hold purgé).
const SLOT_BOOKABLE_CLAUSE: &str =
    "(sl.status = 'open' OR (sl.status = 'held' AND slot_hold_expired(sl.id)))";

/// Lookup géo statique (#3753) : `place` (nom de ville) était parsé par
/// `/search/parse` et par les query params `search_providers`/`search_slots`,
/// mais totalement ignoré par le SQL — un vrai géocodage externe reste hors
/// scope MVP (docs/12), mais laisser `place` silencieusement sans effet
/// produisait des résultats nationaux pour une recherche nommant une ville
/// (« dentiste à Paris » renvoyait des praticiens de Lyon). Couvre les
/// grandes villes françaises (dont celles du jeu de seed) ; toute ville hors
/// liste reste ignorée — comportement historique inchangé pour ces cas-là.
const KNOWN_CITY_COORDS: &[(&str, f64, f64)] = &[
    ("paris", 48.8566, 2.3522),
    ("lyon", 45.7640, 4.8357),
    ("marseille", 43.2965, 5.3698),
    ("toulouse", 43.6047, 1.4442),
    ("nice", 43.7102, 7.2620),
    ("nantes", 47.2184, -1.5536),
    ("strasbourg", 48.5734, 7.7521),
    ("montpellier", 43.6108, 3.8767),
    ("bordeaux", 44.8378, -0.5792),
    ("lille", 50.6292, 3.0573),
    ("rennes", 48.1173, -1.6778),
];

/// Rayon (km) appliqué par défaut à un filtre géo (`near` ou `place` résolu)
/// quand aucun `radius_km` explicite n'est fourni par l'appelant. Sans lui,
/// `ST_DWithin` (search_providers) est court-circuité par `radius IS NULL`
/// → annuaire national renvoyé, filtre de proximité silencieusement ignoré
/// (#4387 : n'était appliqué qu'à `place`, pas à `near`).
const GEO_DEFAULT_RADIUS_KM: f64 = 20.0;

fn resolve_place_coords(place: &str) -> Option<(f64, f64)> {
    let needle = place.trim().to_lowercase();
    KNOWN_CITY_COORDS
        .iter()
        .find(|(name, _, _)| *name == needle)
        .map(|(_, lat, lng)| (*lat, *lng))
        // Code postal à 5 chiffres (#8277) : `detect_place` en émet un
        // (#6799/#8267), mais `KNOWN_CITY_COORDS` ne connaît que des noms de
        // ville — sans ce fallback, tout `place` postal produit par
        // `/search/parse` était rejeté en 422 par `resolve_geo_filter`.
        .or_else(|| crate::nurse::address_geo::department_centroid(&needle))
}

/// Vrai si `place` est une ville du lookup géo statique (#7224). L'API
/// publique (`GET /search/providers?place=xxx`) peut se permettre d'ignorer
/// silencieusement un `place` inconnu (le client sait ce qu'il a demandé),
/// mais le tunnel SSR (`web_tunnel::search_page`) publie une page par slug de
/// ville : sans cette distinction, un slug inventé désactivait le filtre géo
/// et servait l'annuaire national sous un titre de ville fabriqué, indexable
/// et canonique — voir `web_tunnel/search_page.rs`.
pub(crate) fn is_known_place(place: &str) -> bool {
    resolve_place_coords(place).is_some()
}

/// Mots vides retirés de `q` avant tokenisation (#8598, étendu par #8600).
/// La conjonction SQL introduite par #8597 (chaque mot doit matcher l'un des
/// 3 libellés interrogés) rendait zéro résultat dès qu'un seul mot de
/// civilité ou de liaison (« docteur », « cabinet », « le », « de »…) ne
/// matchait aucun champ — même quand un autre mot de la même requête
/// désignait sans ambiguïté un praticien existant (« cabinet lefevre »,
/// « docteur marin »). #8600 : la première liste ne couvrait que les mots
/// cités dans l'issue d'origine et oubliait les classes grammaticales
/// voisines (articles contractés, prépositions, possessifs) — « clinique
/// dubois » ou « chez dubois » rendaient toujours zéro. Ici on couvre les
/// classes FERMÉES (articles/prépositions/possessifs/civilités : un
/// inventaire fini et exhaustif), jamais un mot de contenu ouvert (adjectif,
/// nom de spécialité…) qui, lui, doit continuer à compter dans la
/// conjonction. Même doctrine que `PARSE_STOPWORDS` (ligne 1728), liste
/// disjointe car le contexte diffère (ici des titres/articles, là de la
/// localisation et la disponibilité).
const SEARCH_Q_STOPWORDS: &[&str] = &[
    // Civilités / titres
    "dr",
    "docteur",
    "docteure",
    "professeur",
    "pr",
    "monsieur",
    "madame",
    "mademoiselle",
    "mr",
    "mme",
    "mlle",
    // Lieu d'exercice générique (#8600 : seul « cabinet » était couvert)
    "cabinet",
    "clinique",
    "centre",
    // Articles définis/indéfinis/contractés/partitifs
    "le",
    "la",
    "l",
    "les",
    "un",
    "une",
    "des",
    "de",
    "du",
    "au",
    "aux",
    // Prépositions courantes (#8600 : « chez », « avec », « pour », « sur »)
    "chez",
    "avec",
    "pour",
    "sur",
    "dans",
    "par",
    "en",
    // Possessifs (#8600 : « mon », « ma »)
    "mon",
    "ma",
    "mes",
    "ton",
    "ta",
    "tes",
    "son",
    "sa",
    "ses",
    "notre",
    "nos",
    "votre",
    "vos",
    "leur",
    "leurs",
];

/// Singularise grossièrement `w` (retire un unique « s » final) pour que
/// « des dentistes » matche le libellé de profession singulier
/// « Chirurgien-dentiste » (#8600). Comme le match reste un `LIKE`
/// sous-chaîne, retirer le dernier caractère d'un mot ne peut QUE l'élargir
/// (toute occurrence de `w` contient aussi `w` privé de son dernier
/// caractère) — jamais faire disparaître un match qui existait déjà, y
/// compris pour un mot qui finit par « s » sans être un pluriel (« dubois »).
fn singularize(w: &str) -> String {
    if w.len() > 4 && w.ends_with('s') {
        w[..w.len() - 1].to_string()
    } else {
        w.to_string()
    }
}

/// Tokenise `q` pour la clause SQL de `search_slots`/`search_providers` :
/// un mot par élément, singularisé ([`singularize`]), retire les mots vides
/// de [`SEARCH_Q_STOPWORDS`] (#8598) pour que seuls les mots réellement
/// discriminants entrent dans la conjonction. Si la requête n'est composée
/// QUE de mots vides, ils sont conservés tels quels (pas de filtre vide qui
/// rendrait tout l'annuaire).
fn tokenize_search_q(q: Option<&str>) -> Option<Vec<String>> {
    q.map(|s| s.trim().to_lowercase())
        .map(|s| {
            s.split_whitespace()
                .map(|w| w.to_string())
                .collect::<Vec<_>>()
        })
        .filter(|v| !v.is_empty())
        .map(|tokens| {
            let filtered: Vec<String> = tokens
                .iter()
                .filter(|w| !SEARCH_Q_STOPWORDS.contains(&w.as_str()))
                .map(|w| singularize(w))
                .collect();
            if filtered.is_empty() {
                tokens
            } else {
                filtered
            }
        })
        // #8886 : échappement des métacaractères LIKE (`%`/`_`) — en dernier,
        // une fois le mot stabilisé (stopwords/singularize opèrent sur le mot
        // « propre », pas sur sa forme échappée).
        .map(|tokens| {
            tokens
                .iter()
                .map(|w| crate::text_validation::escape_like_pattern(w))
                .collect()
        })
}

#[cfg(test)]
mod search_q_stopwords_tests {
    use super::tokenize_search_q;

    /// #8600 : les prépositions/articles contractés/possessifs manquants de
    /// la première liste (#8598) ne doivent plus laisser un mot discriminant
    /// seul dans la conjonction. Le nom propre reste un sous-ensemble valide
    /// de lui-même après singularisation ([`singularize`]) — toute occurrence
    /// de « dubois » dans un champ contient aussi « duboi ».
    #[test]
    fn drops_prepositions_articles_and_possessives_not_the_name() {
        for q in [
            "chez dubois",
            "clinique dubois",
            "centre dubois",
            "des dubois",
            "les dubois",
            "au dubois",
            "aux dubois",
            "avec dubois",
            "pour dubois",
            "mon dubois",
        ] {
            let tokens = tokenize_search_q(Some(q)).unwrap();
            assert_eq!(tokens.len(), 1, "q={q:?} doit ne garder qu'un seul mot");
            assert!(
                "dubois".contains(tokens[0].as_str()),
                "q={q:?} → token {:?} doit matcher « dubois »",
                tokens[0]
            );
        }
    }

    /// #8600 : un pluriel simple (« dentistes ») doit matcher le libellé
    /// singulier (« Chirurgien-dentiste ») une fois « des » retiré.
    #[test]
    fn singularizes_plural_content_word() {
        let tokens = tokenize_search_q(Some("des dentistes")).unwrap();
        assert_eq!(tokens.len(), 1);
        assert!("chirurgien-dentiste".contains(tokens[0].as_str()));
    }
}

/// `(lat, lng, radius_km)` résolus par [`resolve_geo_filter`].
type GeoFilter = (Option<f64>, Option<f64>, Option<f64>);

/// Résout le filtre géo `near`/`lat`+`lng`/`place` en `(lat, lng, radius_km
/// effectif)`. `near` (coordonnées explicites) est toujours prioritaire sur
/// `lat`/`lng`, lui-même prioritaire sur `place`, si plusieurs sont fournis.
/// `place` résolu via `KNOWN_CITY_COORDS` (#3753) ou, pour un code postal à
/// 5 chiffres, via le centroïde de département de `nurse::address_geo`
/// (#8277 : `detect_place` en émet un, cf. `resolve_place_coords`).
/// Rayon par défaut `GEO_DEFAULT_RADIUS_KM` appliqué à TOUTES les branches
/// quand `radius_km` est omis (#4387 : `near` seul l'ignorait, annuaire
/// national renvoyé au lieu d'un rayon de proximité).
/// `422` si `lat`/`lng` sont fournis l'un sans l'autre, si `lat`/`lng`
/// sortent de leur plage géométrique (`[-90,90]`/`[-180,180]`, `NaN`/`inf`
/// exclus) ou si `radius_km` n'est pas strictement positif et fini (#7773 :
/// ces valeurs sont géométriquement impossibles, pas des filtres légitimes
/// qui ne matchent rien — jusqu'ici elles retombaient silencieusement sur
/// une réponse `200` vide sur les 4 annuaires), si `radius_km` est
/// fourni sans le moindre point d'ancrage (`near`/`lat`+`lng`/`place`), ou si
/// `place` ne résout à aucune entrée connue (#6997) — un
/// filtre géo n'a que deux issues acceptables : appliqué, ou refusé (#7718,
/// même doctrine que `SearchPharmaciesQuery::search_pharmacies`).
pub(crate) fn resolve_geo_filter(
    near: Option<&str>,
    lat: Option<f64>,
    lng: Option<f64>,
    place: Option<&str>,
    radius_km: Option<f64>,
) -> Result<GeoFilter, AppError> {
    if lat.is_some() != lng.is_some() {
        return Err(AppError::ValidationError);
    }
    if let Some(r) = radius_km {
        if !r.is_finite() || r <= 0.0 {
            return Err(AppError::ValidationError);
        }
    }
    if let Some(s) = near {
        let mut parts = s.splitn(2, ',');
        let lat = parts
            .next()
            .and_then(|v| v.trim().parse::<f64>().ok())
            .ok_or(AppError::ValidationError)?;
        let lng = parts
            .next()
            .and_then(|v| v.trim().parse::<f64>().ok())
            .ok_or(AppError::ValidationError)?;
        if !lat.is_finite() || !(-90.0..=90.0).contains(&lat) {
            return Err(AppError::ValidationError);
        }
        if !lng.is_finite() || !(-180.0..=180.0).contains(&lng) {
            return Err(AppError::ValidationError);
        }
        return Ok((
            Some(lat),
            Some(lng),
            Some(radius_km.unwrap_or(GEO_DEFAULT_RADIUS_KM)),
        ));
    }
    if let (Some(lat), Some(lng)) = (lat, lng) {
        if !lat.is_finite() || !(-90.0..=90.0).contains(&lat) {
            return Err(AppError::ValidationError);
        }
        if !lng.is_finite() || !(-180.0..=180.0).contains(&lng) {
            return Err(AppError::ValidationError);
        }
        return Ok((
            Some(lat),
            Some(lng),
            Some(radius_km.unwrap_or(GEO_DEFAULT_RADIUS_KM)),
        ));
    }
    if let Some(p) = place {
        if let Some((lat, lng)) = resolve_place_coords(p) {
            return Ok((
                Some(lat),
                Some(lng),
                Some(radius_km.unwrap_or(GEO_DEFAULT_RADIUS_KM)),
            ));
        }
        // #6997 : un `place` non résolu par le lookup statique n'est pas un
        // point d'ancrage valide — le laisser silencieusement retomber sur
        // « aucun filtre géo » rendait l'annuaire national complet pour
        // n'importe quelle ville hors des `KNOWN_CITY_COORDS` (91 entrées sur
        // ~35000 communes), sans le moindre indicateur dans la réponse. Même
        // doctrine que #7732/#7718 (`radius_km` sans ancrage) et que
        // `search_slots` sur un `provider_id`/`date` malformé (#3885) : un
        // filtre demandé mais inapplicable doit être refusé, pas ignoré.
        tracing::warn!(place = %p, "place inconnu du lookup géo statique, requête rejetée");
        return Err(AppError::ValidationError);
    }
    if radius_km.is_some() {
        return Err(AppError::ValidationError);
    }
    Ok((None, None, None))
}

/// `GET /v1/search/slots` — prochains créneaux disponibles par praticien (docs/12 §12.1).
///
/// Route publique, pas de JWT. Mêmes filtres que `/v1/search/providers`, PLUS
/// `provider_id` (restreint à un praticien) et `date` (format `YYYY-MM-DD`,
/// restreint aux créneaux de ce jour) — #3885, valeur syntaxiquement invalide
/// → `422 validation_error`. `page`/`per_page`/`sort` désormais appliqués
/// (#3871) : pagination au grain PRATICIEN (pas au grain créneau — une page
/// de 20 praticiens peut contenir un nombre variable de créneaux chacun),
/// même sémantique `sort` que `/search/providers` (`distance`, `rating`,
/// `next_slot`, défaut chronologique).
/// Retourne uniquement les créneaux `status='open'` et `online_booking=true`
/// (RLS `slot_public_read`) ; au sein d'un praticien, les créneaux restent
/// triés par `starts_at` ascendant.
pub async fn search_slots(
    State(state): State<AppState>,
    Query(params): Query<SearchProvidersQuery>,
) -> Result<Json<SearchSlotsResponse>, AppError> {
    // #3796 : repli d'accents, même schéma que suggest_search.
    // #4394 : NUL byte non filtré → 500 au bind (même défaut que suggest_search).
    // #5694 : idem pour sector/languages, jusque-là liés bruts.
    if let Some(q) = params.q.as_deref() {
        crate::text_validation::reject_nul_byte(q)?;
    }
    if let Some(sector) = params.sector.as_deref() {
        crate::text_validation::reject_nul_byte(sector)?;
        // #8675 : symétrique à InvalidAvailableFilter (#8655) — une valeur
        // hors de VALID_SECTORS (y compris la chaîne vide) ne matchait jamais
        // `p.sector` et rendait silencieusement une liste vide.
        if !VALID_SECTORS.contains(&sector) {
            return Err(AppError::InvalidSectorFilter);
        }
    }
    if let Some(languages) = params.languages.as_deref() {
        crate::text_validation::reject_nul_byte(languages)?;
        // #8758 : symétrique à InvalidSectorFilter/InvalidSortFilter — une
        // valeur hors de VALID_LANGUAGES ne matchait jamais `p.languages` et
        // rendait silencieusement une liste vide.
        for lang in languages
            .split(',')
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
        {
            if !VALID_LANGUAGES.contains(&lang) {
                return Err(AppError::InvalidLanguagesFilter);
            }
        }
    }
    if let Some(city) = params.city.as_deref() {
        crate::text_validation::reject_nul_byte(city)?;
    }
    // #8655 : symétrique à InvalidQuoteStatusFilter/InvalidCategoryFilter —
    // une valeur hors de VALID_AVAILABLE_VALUES tombait dans le bras `_ => ""`
    // d'available_time_clause et désactivait silencieusement le filtre.
    if let Some(available) = params.available.as_deref() {
        if !VALID_AVAILABLE_VALUES.contains(&available) {
            return Err(AppError::InvalidAvailableFilter);
        }
    }
    // #8596/#8597 : tokenisé (un mot par élément) plutôt qu'une seule chaîne
    // — la clause SQL ci-dessous exige que CHAQUE mot matche au moins un des
    // 3 champs, indépendamment de l'ordre, plutôt qu'un LIKE contigu sur la
    // phrase entière (qui ne matchait jamais « dr dubois » ou un ordre de
    // mots inversé, cf. issue). #8598 : mots vides retirés par
    // `tokenize_search_q` pour qu'un seul mot de civilité/liaison non apparié
    // n'annule plus toute la recherche.
    let q_tokens: Option<Vec<String>> = tokenize_search_q(params.q.as_deref());
    // #6700 : `accepts_new` (nom attendu, cf. docs/12) et `accepts_new_patients`
    // (nom du champ de réponse) filtrent tous les deux la même colonne.
    let effective_accepts_new = params.accepts_new.or(params.accepts_new_patients);
    // #8184 : `specialty` (nom historique) et `specialty_id` (alias aligné
    // sur `/v1/acts` et `/v1/specialties`) filtrent tous les deux la même
    // colonne.
    let effective_specialty = params.specialty.or(params.specialty_id);
    // #8855 : même normalisation que `q` — pli casse en Rust, pli accents en
    // SQL via translate() ; comparaison stricte (pas LIKE), `city` est un nom
    // de ville, pas un motif.
    let city_filter = params
        .city
        .as_deref()
        .map(|s| s.trim().to_lowercase())
        .filter(|c| !c.is_empty());
    let (near_lat, near_lng, radius_km) = resolve_geo_filter(
        params.near.as_deref(),
        params.lat,
        params.lng,
        params.place.as_deref(),
        params.radius_km,
    )?;
    // #8698 : symétrique à InvalidSectorFilter/InvalidAvailableFilter — une
    // valeur de `sort` hors de VALID_SORT_VALUES tombait dans le bras `_`
    // attrape-tout du match ci-dessous et retombait silencieusement sur le
    // tri par défaut.
    if let Some(sort) = params.sort.as_deref() {
        if !VALID_SORT_VALUES.contains(&sort) {
            return Err(AppError::InvalidSortFilter);
        }
    }
    // #7718 : `sort=distance` sans point d'ancrage résolu triait silencieusement
    // par ordre alphabétique (repli par défaut du match ci-dessous) — un tri
    // demandé mais inapplicable doit être refusé, pas rendu muettement.
    if params.sort.as_deref() == Some("distance") && near_lat.is_none() {
        return Err(AppError::ValidationError);
    }

    let (bbox_min_lng, bbox_min_lat, bbox_max_lng, bbox_max_lat): (
        Option<f64>,
        Option<f64>,
        Option<f64>,
        Option<f64>,
    ) = match params.bbox.as_deref() {
        Some(s) => {
            let parts: Vec<&str> = s.splitn(4, ',').collect();
            if parts.len() != 4 {
                return Err(AppError::ValidationError);
            }
            let min_lng = parts[0]
                .trim()
                .parse::<f64>()
                .map_err(|_| AppError::ValidationError)?;
            let min_lat = parts[1]
                .trim()
                .parse::<f64>()
                .map_err(|_| AppError::ValidationError)?;
            let max_lng = parts[2]
                .trim()
                .parse::<f64>()
                .map_err(|_| AppError::ValidationError)?;
            let max_lat = parts[3]
                .trim()
                .parse::<f64>()
                .map_err(|_| AppError::ValidationError)?;
            (Some(min_lng), Some(min_lat), Some(max_lng), Some(max_lat))
        }
        None => (None, None, None, None),
    };

    let radius_m: Option<f64> = radius_km.map(|r| r * 1000.0);

    let lang_filter: Option<Vec<String>> = params
        .languages
        .as_ref()
        .map(|l| {
            l.split(',')
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
        })
        .filter(|v| !v.is_empty());

    // #8814 : `=false` ne peut pas être un filtre par LIGNE de créneau (ce
    // JOIN en voit une par créneau) — voir `saturday_slot_absent_clause`.
    let available_clause: String =
        if params.has_saturday_slot == Some(false) && params.available.is_none() {
            saturday_slot_absent_clause("sl.provider_id")
        } else if params.available.is_some() {
            available_time_clause(params.available.as_deref()).to_string()
        } else {
            saturday_slot_clause(params.has_saturday_slot).to_string()
        };

    // provider_id/date (#3885) : acceptés par la query string mais jusque-là
    // jamais appliqués au SQL (aucune colonne de filtre correspondante) —
    // silencieusement ignorés, 200 même sur une valeur syntaxiquement invalide.
    // Parsés manuellement (comme near/bbox ci-dessus) plutôt que typés
    // Option<Uuid>/Option<NaiveDate> sur la query struct : un champ typé
    // ferait échouer la désérialisation Query AVANT le handler, avec le rejet
    // 400 par défaut d'axum au lieu du 422 validation_error attendu ici.
    let provider_id_filter: Option<Uuid> = params
        .provider_id
        .as_deref()
        .map(Uuid::parse_str)
        .transpose()
        .map_err(|_| AppError::ValidationError)?;
    let date_filter: Option<chrono::NaiveDate> = params
        .date
        .as_deref()
        .map(|s| chrono::NaiveDate::parse_from_str(s, "%Y-%m-%d"))
        .transpose()
        .map_err(|_| AppError::ValidationError)?;
    // #6824 : même parsing strict RFC3339 que `AvailabilityQuery::from`/`to`
    // (endpoint frère) — un format court comme `2026-09-15` y est déjà
    // rejeté en 422, `/search/slots` doit se comporter pareil plutôt que
    // de jeter silencieusement un filtre qu'il ne sait pas honorer.
    let from_filter: Option<chrono::DateTime<chrono::Utc>> = params
        .from
        .as_deref()
        .map(|s| s.parse::<chrono::DateTime<chrono::Utc>>())
        .transpose()
        .map_err(|_| AppError::ValidationError)?;
    let to_filter: Option<chrono::DateTime<chrono::Utc>> = params
        .to
        .as_deref()
        .map(|s| s.parse::<chrono::DateTime<chrono::Utc>>())
        .transpose()
        .map_err(|_| AppError::ValidationError)?;

    let page = params.page.unwrap_or(1).max(1);
    let per_page = params.per_page.unwrap_or(20).clamp(1, 100);
    let offset = (page - 1).saturating_mul(per_page);

    // Sort clause — mêmes clés que /search/providers, alias du SELECT ci-dessous
    // (functional dependency sur p.id, clé primaire de provider — autorise de
    // sélectionner p.display_name/p.geo sans les mettre dans GROUP BY).
    let sort_clause = match params.sort.as_deref() {
        Some("distance") if near_lat.is_some() => "distance_m ASC NULLS LAST, p.display_name ASC",
        Some("rating") => "rating_avg DESC NULLS LAST, p.display_name ASC",
        _ => "next_slot_at ASC NULLS LAST, p.display_name ASC",
    };

    // from_where_clause partagé entre le COUNT, la page de praticiens et la
    // requête de créneaux (#3871) : `page`/`per_page`/`sort` étaient acceptés
    // par la query string mais jamais appliqués — aucun LIMIT/OFFSET, tri
    // `sl.starts_at ASC` codé en dur — 2800 créneaux renvoyés d'un bloc quel
    // que soit `page`. Pagination au grain PRATICIEN (comme /search/providers) :
    // une page de résultats regroupe tous les créneaux des praticiens de cette
    // page, pas un simple LIMIT sur les lignes créneau (qui couperait un
    // praticien au milieu de sa liste de créneaux).
    //
    // $1=near_lat  $2=near_lng  $3=radius_m  $4=q  $5=specialty_id
    // $6=sector    $7=teleconsult  $8=pmr     $9=accepts_new(+alias accepts_new_patients)  $10=languages
    // $11=bbox_min_lng  $12=bbox_min_lat  $13=bbox_max_lng  $14=bbox_max_lat
    // $15=tiers_payant  $16=city  $17=provider_id  $18=date  $19=from  $20=to
    let from_where_clause = format!(
        "FROM availability_slot sl \
         JOIN provider p ON p.id = sl.provider_id \
         LEFT JOIN specialty s ON s.id = p.specialty_id \
         LEFT JOIN profession pr ON pr.id = s.profession_id \
         LEFT JOIN establishment e ON e.id = p.establishment_id \
         WHERE p.is_listed = true \
             AND {SLOT_BOOKABLE_CLAUSE} \
             AND sl.deleted_at IS NULL \
             AND sl.online_booking = true \
             AND sl.starts_at > now() \
             {UNAVAILABILITY_EXCLUSION_CLAUSE}{LEAVE_EXCLUSION_CLAUSE}{APPOINTMENT_OVERLAP_EXCLUSION_CLAUSE} \
             AND ($4::text[] IS NULL \
                  OR NOT EXISTS ( \
                      SELECT 1 FROM unnest($4::text[]) AS tok \
                      WHERE NOT COALESCE( \
                          translate(lower(p.display_name), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                               LIKE '%' || translate(tok, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') || '%' ESCAPE '\\' \
                          OR translate(lower(s.label), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                               LIKE '%' || translate(tok, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') || '%' ESCAPE '\\' \
                          OR translate(lower(pr.label), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                               LIKE '%' || translate(tok, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') || '%' ESCAPE '\\', \
                          false \
                      ) \
                  )) \
             AND ($5::uuid IS NULL OR p.specialty_id = $5) \
             AND ($6::text IS NULL OR p.sector = $6) \
             AND ($7::boolean IS NULL OR p.teleconsult = $7) \
             AND ($8::boolean IS NULL OR p.pmr = $8) \
             AND ($9::boolean IS NULL OR p.accepts_new_patients = $9) \
             AND ($10::text[] IS NULL \
                  OR (p.languages IS NOT NULL AND p.languages && $10)) \
             AND ($3::double precision IS NULL OR $1::double precision IS NULL \
                  OR (p.geo IS NOT NULL \
                      AND ST_DWithin(p.geo, ST_SetSRID(ST_MakePoint($2, $1), 4326)::geography, $3))) \
             AND ($11::double precision IS NULL \
                  OR (p.geo IS NOT NULL \
                      AND ST_Within(p.geo::geometry, \
                          ST_MakeEnvelope($11, $12, $13, $14, 4326)))) \
             AND ($15::boolean IS NULL OR p.tiers_payant = $15) \
             AND ($16::text IS NULL \
                  OR translate(lower(e.address->>'ville'), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                       = translate($16, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn')) \
             AND ($17::uuid IS NULL OR p.id = $17) \
             AND ($18::date IS NULL OR sl.starts_at::date = $18) \
             AND ($19::timestamptz IS NULL OR sl.starts_at >= $19) \
             AND ($20::timestamptz IS NULL OR sl.starts_at < $20) \
             {available_clause}"
    );

    let count_sql = format!("SELECT COUNT(DISTINCT p.id) AS total_count {from_where_clause}");

    let providers_sql = format!(
        "SELECT p.id AS provider_id, p.display_name, \
             CASE WHEN $1::double precision IS NOT NULL AND $2::double precision IS NOT NULL \
                  THEN ST_Distance(p.geo, ST_SetSRID(ST_MakePoint($2, $1), 4326)::geography) \
                  ELSE NULL END AS distance_m, \
             MIN(sl.starts_at) AS next_slot_at, \
             (SELECT round(avg(rating)::numeric, 1)::double precision FROM review \
              WHERE provider_id = p.id AND status = 'published') AS rating_avg \
         {from_where_clause} \
         GROUP BY p.id \
         ORDER BY {sort_clause} \
         LIMIT $21 OFFSET $22"
    );

    let total: i64 = sqlx::query(&count_sql)
        .bind(near_lat) // $1
        .bind(near_lng) // $2
        .bind(radius_m) // $3
        .bind(q_tokens.clone()) // $4
        .bind(effective_specialty) // $5
        .bind(params.sector.as_deref()) // $6
        .bind(params.teleconsult) // $7
        .bind(params.pmr) // $8
        .bind(effective_accepts_new) // $9
        .bind(lang_filter.clone()) // $10
        .bind(bbox_min_lng) // $11
        .bind(bbox_min_lat) // $12
        .bind(bbox_max_lng) // $13
        .bind(bbox_max_lat) // $14
        .bind(params.tiers_payant) // $15
        .bind(city_filter.as_deref()) // $16
        .bind(provider_id_filter) // $17
        .bind(date_filter) // $18
        .bind(from_filter) // $19
        .bind(to_filter) // $20
        .fetch_one(&state.db)
        .await
        .map_err(|_| AppError::Internal)?
        .try_get("total_count")
        .map_err(|_| AppError::Internal)?;

    let provider_rows = sqlx::query(&providers_sql)
        .bind(near_lat) // $1
        .bind(near_lng) // $2
        .bind(radius_m) // $3
        .bind(q_tokens) // $4
        .bind(effective_specialty) // $5
        .bind(params.sector.as_deref()) // $6
        .bind(params.teleconsult) // $7
        .bind(params.pmr) // $8
        .bind(effective_accepts_new) // $9
        .bind(lang_filter) // $10
        .bind(bbox_min_lng) // $11
        .bind(bbox_min_lat) // $12
        .bind(bbox_max_lng) // $13
        .bind(bbox_max_lat) // $14
        .bind(params.tiers_payant) // $15
        .bind(city_filter.as_deref()) // $16
        .bind(provider_id_filter) // $17
        .bind(date_filter) // $18
        .bind(from_filter) // $19
        .bind(to_filter) // $20
        .bind(per_page) // $21
        .bind(offset) // $22
        .fetch_all(&state.db)
        .await
        .map_err(|_| AppError::Internal)?;

    let mut data: Vec<SlotProviderItem> = Vec::with_capacity(provider_rows.len());
    let mut provider_ids: Vec<Uuid> = Vec::with_capacity(provider_rows.len());
    for row in &provider_rows {
        let provider_id: Uuid = row.try_get("provider_id").map_err(|_| AppError::Internal)?;
        let next_slot_at: chrono::DateTime<chrono::Utc> = row
            .try_get("next_slot_at")
            .map_err(|_| AppError::Internal)?;
        provider_ids.push(provider_id);
        data.push(SlotProviderItem {
            provider_id,
            display_name: row
                .try_get("display_name")
                .map_err(|_| AppError::Internal)?,
            distance_m: row.try_get("distance_m").unwrap_or(None),
            first_slot_at: next_slot_at.to_rfc3339(),
            slots: Vec::new(),
        });
    }

    // Créneaux des praticiens de CETTE page uniquement — mêmes filtres au
    // grain créneau que from_where_clause (déjà appliqués côté praticien,
    // mais status/deleted_at/online_booking/starts_at/available_clause/date/
    // from/to restent nécessaires ici pour ne récupérer que les créneaux
    // éligibles : un provider peut passer le filtre via un autre créneau que
    // ceux listés ici, donc ces filtres doivent être réappliqués au grain
    // créneau (#3885, #6824).
    if !provider_ids.is_empty() {
        let slots_sql = format!(
            "SELECT sl.id AS slot_id, sl.provider_id, sl.starts_at \
             FROM availability_slot sl \
             WHERE sl.provider_id = ANY($1) \
                 AND {SLOT_BOOKABLE_CLAUSE} \
                 AND sl.deleted_at IS NULL \
                 AND sl.online_booking = true \
                 AND sl.starts_at > now() \
                 AND ($2::date IS NULL OR sl.starts_at::date = $2) \
                 AND ($3::timestamptz IS NULL OR sl.starts_at >= $3) \
                 AND ($4::timestamptz IS NULL OR sl.starts_at < $4) \
                 {available_clause} \
                 {UNAVAILABILITY_EXCLUSION_CLAUSE}{LEAVE_EXCLUSION_CLAUSE}{APPOINTMENT_OVERLAP_EXCLUSION_CLAUSE} \
             ORDER BY sl.starts_at ASC"
        );
        let slot_rows = sqlx::query(&slots_sql)
            .bind(&provider_ids)
            .bind(date_filter)
            .bind(from_filter)
            .bind(to_filter)
            .fetch_all(&state.db)
            .await
            .map_err(|_| AppError::Internal)?;

        for row in &slot_rows {
            let provider_id: Uuid = row.try_get("provider_id").map_err(|_| AppError::Internal)?;
            let starts_at: chrono::DateTime<chrono::Utc> =
                row.try_get("starts_at").map_err(|_| AppError::Internal)?;
            if let Some(entry) = data.iter_mut().find(|e| e.provider_id == provider_id) {
                entry.slots.push(SlotRef {
                    slot_id: row.try_get("slot_id").map_err(|_| AppError::Internal)?,
                    starts_at: starts_at.to_rfc3339(),
                });
            }
        }
    }

    Ok(Json(SearchSlotsResponse {
        data,
        page: SearchPageInfo {
            page,
            per_page,
            total,
        },
    }))
}

/// `GET /v1/search/providers` — annuaire public de praticiens (docs/12 §12.1).
///
/// Route publique, pas de JWT. Seuls les providers `is_listed=true` sont exposés
/// (RLS `provider_public_read` + clause WHERE explicite). `place` résolu via
/// le lookup géo statique `KNOWN_CITY_COORDS` (#3753, vrai géocodage externe
/// hors scope MVP). Distance via PostGIS si `near`, `lat`+`lng` (#7718) ou
/// `place` fourni ; voir [`resolve_geo_filter`] pour les cas de rejet 422.
pub async fn search_providers(
    State(state): State<AppState>,
    Query(params): Query<SearchProvidersQuery>,
) -> Result<Json<SearchProvidersResponse>, AppError> {
    // #8948 : jetés en silence jusqu'ici par `Query<…>` (pas de
    // `deny_unknown_fields`) — refusés explicitement plutôt que swallowed.
    if params.limit.is_some() {
        return Err(AppError::UnsupportedPaginationParam("limit"));
    }
    if params.offset.is_some() {
        return Err(AppError::UnsupportedPaginationParam("offset"));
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

    // #3796 : repli d'accents, même schéma que suggest_search/search_slots.
    // #4394 : NUL byte non filtré → 500 au bind.
    // #5694 : idem pour sector/languages, jusque-là liés bruts.
    if let Some(q) = params.q.as_deref() {
        crate::text_validation::reject_nul_byte(q)?;
    }
    if let Some(sector) = params.sector.as_deref() {
        crate::text_validation::reject_nul_byte(sector)?;
        // #8675 : symétrique à InvalidAvailableFilter (#8655) — une valeur
        // hors de VALID_SECTORS (y compris la chaîne vide) ne matchait jamais
        // `p.sector` et rendait silencieusement une liste vide.
        if !VALID_SECTORS.contains(&sector) {
            return Err(AppError::InvalidSectorFilter);
        }
    }
    if let Some(languages) = params.languages.as_deref() {
        crate::text_validation::reject_nul_byte(languages)?;
        // #8758 : symétrique à InvalidSectorFilter/InvalidSortFilter — une
        // valeur hors de VALID_LANGUAGES ne matchait jamais `p.languages` et
        // rendait silencieusement une liste vide.
        for lang in languages
            .split(',')
            .map(|s| s.trim())
            .filter(|s| !s.is_empty())
        {
            if !VALID_LANGUAGES.contains(&lang) {
                return Err(AppError::InvalidLanguagesFilter);
            }
        }
    }
    if let Some(city) = params.city.as_deref() {
        crate::text_validation::reject_nul_byte(city)?;
    }
    // #8655 : symétrique à InvalidQuoteStatusFilter/InvalidCategoryFilter —
    // une valeur hors de VALID_AVAILABLE_VALUES tombait dans le bras `_ => ""`
    // d'available_time_clause et désactivait silencieusement le filtre.
    if let Some(available) = params.available.as_deref() {
        if !VALID_AVAILABLE_VALUES.contains(&available) {
            return Err(AppError::InvalidAvailableFilter);
        }
    }
    // #8596/#8597 : tokenisé (un mot par élément) plutôt qu'une seule chaîne
    // — la clause SQL ci-dessous exige que CHAQUE mot matche au moins un des
    // 3 champs, indépendamment de l'ordre, plutôt qu'un LIKE contigu sur la
    // phrase entière (qui ne matchait jamais « dr dubois » ou un ordre de
    // mots inversé, cf. issue). #8598 : mots vides retirés par
    // `tokenize_search_q` pour qu'un seul mot de civilité/liaison non apparié
    // n'annule plus toute la recherche.
    let q_tokens: Option<Vec<String>> = tokenize_search_q(params.q.as_deref());
    // #6700 : `accepts_new` (nom attendu, cf. docs/12) et `accepts_new_patients`
    // (nom du champ de réponse) filtrent tous les deux la même colonne.
    let effective_accepts_new = params.accepts_new.or(params.accepts_new_patients);
    // #8184 : `specialty` (nom historique) et `specialty_id` (alias aligné
    // sur `/v1/acts` et `/v1/specialties`) filtrent tous les deux la même
    // colonne.
    let effective_specialty = params.specialty.or(params.specialty_id);
    // #8855 : même normalisation que `q` — pli casse en Rust, pli accents en
    // SQL via translate() ; comparaison stricte (pas LIKE), `city` est un nom
    // de ville, pas un motif.
    let city_filter = params
        .city
        .as_deref()
        .map(|s| s.trim().to_lowercase())
        .filter(|c| !c.is_empty());
    let (near_lat, near_lng, radius_km) = resolve_geo_filter(
        params.near.as_deref(),
        params.lat,
        params.lng,
        params.place.as_deref(),
        params.radius_km,
    )?;
    // #8698 : symétrique à InvalidSectorFilter/InvalidAvailableFilter — une
    // valeur de `sort` hors de VALID_SORT_VALUES tombait dans le bras `_`
    // attrape-tout du match ci-dessous et retombait silencieusement sur le
    // tri par défaut.
    if let Some(sort) = params.sort.as_deref() {
        if !VALID_SORT_VALUES.contains(&sort) {
            return Err(AppError::InvalidSortFilter);
        }
    }
    // #7718 : `sort=distance` sans point d'ancrage résolu triait silencieusement
    // par ordre alphabétique (repli par défaut du match ci-dessous) — un tri
    // demandé mais inapplicable doit être refusé, pas rendu muettement.
    if params.sort.as_deref() == Some("distance") && near_lat.is_none() {
        return Err(AppError::ValidationError);
    }

    // Parse `bbox=minLng,minLat,maxLng,maxLat` (GeoJSON convention)
    let (bbox_min_lng, bbox_min_lat, bbox_max_lng, bbox_max_lat): (
        Option<f64>,
        Option<f64>,
        Option<f64>,
        Option<f64>,
    ) = match params.bbox.as_deref() {
        Some(s) => {
            let parts: Vec<&str> = s.splitn(4, ',').collect();
            if parts.len() != 4 {
                return Err(AppError::ValidationError);
            }
            let min_lng = parts[0]
                .trim()
                .parse::<f64>()
                .map_err(|_| AppError::ValidationError)?;
            let min_lat = parts[1]
                .trim()
                .parse::<f64>()
                .map_err(|_| AppError::ValidationError)?;
            let max_lng = parts[2]
                .trim()
                .parse::<f64>()
                .map_err(|_| AppError::ValidationError)?;
            let max_lat = parts[3]
                .trim()
                .parse::<f64>()
                .map_err(|_| AppError::ValidationError)?;
            (Some(min_lng), Some(min_lat), Some(max_lng), Some(max_lat))
        }
        None => (None, None, None, None),
    };

    let page = params.page.unwrap_or(1).max(1);
    let per_page = params.per_page.unwrap_or(20).clamp(1, 100);
    let offset = (page - 1).saturating_mul(per_page);
    let radius_m: Option<f64> = radius_km.map(|r| r * 1000.0);

    // Languages: comma-separated → vec for `&&` array overlap filter
    let lang_filter: Option<Vec<String>> = params
        .languages
        .as_ref()
        .map(|l| {
            l.split(',')
                .map(|s| s.trim().to_string())
                .filter(|s| !s.is_empty())
                .collect::<Vec<_>>()
        })
        .filter(|v| !v.is_empty());

    // Sort clause — only whitelisted constants, never user data
    let sort_clause = match params.sort.as_deref() {
        Some("distance") if near_lat.is_some() => {
            "ST_Distance(p.geo, ST_SetSRID(ST_MakePoint($2, $1), 4326)::geography) ASC NULLS LAST, \
             p.display_name ASC"
        }
        Some("rating") => "rating_avg DESC NULLS LAST, p.display_name ASC",
        Some("next_slot") => "next_slot_at ASC NULLS LAST, p.display_name ASC",
        _ => "p.display_name ASC",
    };

    // Available filter — hardcoded constants, never user data
    // #8814 : `=false` ne peut pas être exprimé en poussant la négation dans
    // `available_time` (greffée SOUS le `EXISTS` ci-dessous, ça calcule « a
    // un créneau non-samedi » au lieu de « n'a pas de créneau samedi ») —
    // voir `saturday_slot_absent_clause`.
    let available_clause = if params.has_saturday_slot == Some(false) && params.available.is_none()
    {
        saturday_slot_absent_clause("p.id")
    } else {
        let available_time = if params.available.is_some() {
            available_time_clause(params.available.as_deref())
        } else {
            saturday_slot_clause(params.has_saturday_slot)
        };
        if available_time.is_empty() {
            String::new()
        } else {
            format!(
                " AND EXISTS (\
                  SELECT 1 FROM availability_slot sl \
                  WHERE sl.provider_id = p.id AND {SLOT_BOOKABLE_CLAUSE} \
                  AND sl.deleted_at IS NULL AND sl.online_booking = true{available_time} \
                  {UNAVAILABILITY_EXCLUSION_CLAUSE}{LEAVE_EXCLUSION_CLAUSE}{APPOINTMENT_OVERLAP_EXCLUSION_CLAUSE})"
            )
        }
    };

    // $1=near_lat  $2=near_lng  $3=radius_m  $4=q  $5=specialty_id
    // $6=sector    $7=teleconsult  $8=pmr     $9=accepts_new(+alias accepts_new_patients)  $10=languages
    // $11=bbox_min_lng  $12=bbox_min_lat  $13=bbox_max_lng  $14=bbox_max_lat
    // $15=tiers_payant  $16=city  $17=per_page  $18=offset
    //
    // from_where_clause est partagé entre la requête paginée et le COUNT
    // dédié ci-dessous (#3840) : COUNT(*) OVER() portait le total par les
    // LIGNES PAGINÉES elles-mêmes — une page hors plage (OFFSET > nb de
    // résultats) renvoie 0 ligne, donc total retombait à 0 au lieu du vrai
    // total, indépendamment de la page demandée.
    let from_where_clause = format!(
        "FROM provider p \
         LEFT JOIN specialty s ON s.id = p.specialty_id \
         LEFT JOIN profession pr ON pr.id = s.profession_id \
         LEFT JOIN establishment e ON e.id = p.establishment_id \
         WHERE p.is_listed = true \
             AND ($4::text[] IS NULL \
                  OR NOT EXISTS ( \
                      SELECT 1 FROM unnest($4::text[]) AS tok \
                      WHERE NOT COALESCE( \
                          translate(lower(p.display_name), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                               LIKE '%' || translate(tok, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') || '%' ESCAPE '\\' \
                          OR translate(lower(s.label), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                               LIKE '%' || translate(tok, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') || '%' ESCAPE '\\' \
                          OR translate(lower(pr.label), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                               LIKE '%' || translate(tok, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') || '%' ESCAPE '\\', \
                          false \
                      ) \
                  )) \
             AND ($5::uuid IS NULL OR p.specialty_id = $5) \
             AND ($6::text IS NULL OR p.sector = $6) \
             AND ($7::boolean IS NULL OR p.teleconsult = $7) \
             AND ($8::boolean IS NULL OR p.pmr = $8) \
             AND ($9::boolean IS NULL OR p.accepts_new_patients = $9) \
             AND ($10::text[] IS NULL \
                  OR (p.languages IS NOT NULL AND p.languages && $10)) \
             AND ($3::double precision IS NULL OR $1::double precision IS NULL \
                  OR (p.geo IS NOT NULL \
                      AND ST_DWithin(p.geo, ST_SetSRID(ST_MakePoint($2, $1), 4326)::geography, $3))) \
             AND ($11::double precision IS NULL \
                  OR (p.geo IS NOT NULL \
                      AND ST_Within(p.geo::geometry, \
                          ST_MakeEnvelope($11, $12, $13, $14, 4326)))) \
             AND ($15::boolean IS NULL OR p.tiers_payant = $15) \
             AND ($16::text IS NULL \
                  OR translate(lower(e.address->>'ville'), 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn') \
                       = translate($16, 'àâäéèêëïîôöùûüçñ', 'aaaeeeeiioouuucn')) \
             {available_clause}"
    );

    let sql = format!(
        "SELECT \
             p.id AS provider_id, \
             p.display_name, \
             s.label AS specialty, \
             p.sector, \
             CASE WHEN $1::double precision IS NOT NULL AND $2::double precision IS NOT NULL \
                  THEN ST_Distance(p.geo, ST_SetSRID(ST_MakePoint($2, $1), 4326)::geography) \
                  ELSE NULL END AS distance_m, \
             (SELECT min(sl.starts_at) FROM availability_slot sl \
              WHERE sl.provider_id = p.id AND {SLOT_BOOKABLE_CLAUSE} \
              AND sl.deleted_at IS NULL AND sl.online_booking = true \
              AND sl.starts_at > now() \
              {UNAVAILABILITY_EXCLUSION_CLAUSE}{LEAVE_EXCLUSION_CLAUSE}{APPOINTMENT_OVERLAP_EXCLUSION_CLAUSE}) AS next_slot_at, \
             EXISTS ( \
                 SELECT 1 FROM availability_slot sl \
                 WHERE sl.provider_id = p.id AND {SLOT_BOOKABLE_CLAUSE} \
                 AND sl.deleted_at IS NULL AND sl.online_booking = true \
                 AND sl.starts_at > now() AND EXTRACT(DOW FROM sl.starts_at) = 6 \
                 {UNAVAILABILITY_EXCLUSION_CLAUSE}{LEAVE_EXCLUSION_CLAUSE}{APPOINTMENT_OVERLAP_EXCLUSION_CLAUSE} \
             ) AS has_saturday_slot, \
             (SELECT round(avg(rating)::numeric, 1)::double precision FROM review \
              WHERE provider_id = p.id AND status = 'published') AS rating_avg, \
             ST_Y(p.geo::geometry) AS geo_lat, \
             ST_X(p.geo::geometry) AS geo_lng, \
             p.is_listed, \
             p.tiers_payant, \
             p.pmr, \
             p.accepts_new_patients, \
             p.teleconsult, \
             e.address \
         {from_where_clause} \
         ORDER BY {sort_clause} \
         LIMIT $17 OFFSET $18"
    );

    let count_sql = format!("SELECT COUNT(*) AS total_count {from_where_clause}");

    let total: i64 = sqlx::query(&count_sql)
        .bind(near_lat) // $1
        .bind(near_lng) // $2
        .bind(radius_m) // $3
        .bind(q_tokens.clone()) // $4
        .bind(effective_specialty) // $5
        .bind(params.sector.as_deref()) // $6
        .bind(params.teleconsult) // $7
        .bind(params.pmr) // $8
        .bind(effective_accepts_new) // $9
        .bind(lang_filter.clone()) // $10
        .bind(bbox_min_lng) // $11
        .bind(bbox_min_lat) // $12
        .bind(bbox_max_lng) // $13
        .bind(bbox_max_lat) // $14
        .bind(params.tiers_payant) // $15
        .bind(city_filter.as_deref()) // $16
        .fetch_one(&state.db)
        .await
        .map_err(|_| AppError::Internal)?
        .try_get("total_count")
        .map_err(|_| AppError::Internal)?;

    let rows = sqlx::query(&sql)
        .bind(near_lat) // $1
        .bind(near_lng) // $2
        .bind(radius_m) // $3
        .bind(q_tokens) // $4
        .bind(effective_specialty) // $5
        .bind(params.sector.as_deref()) // $6
        .bind(params.teleconsult) // $7
        .bind(params.pmr) // $8
        .bind(effective_accepts_new) // $9
        .bind(lang_filter) // $10
        .bind(bbox_min_lng) // $11
        .bind(bbox_min_lat) // $12
        .bind(bbox_max_lng) // $13
        .bind(bbox_max_lat) // $14
        .bind(params.tiers_payant) // $15
        .bind(city_filter.as_deref()) // $16
        .bind(per_page) // $17
        .bind(offset) // $18
        .fetch_all(&state.db)
        .await
        .map_err(|_| AppError::Internal)?;

    let mut data: Vec<ProviderItem> = Vec::with_capacity(rows.len());

    for row in &rows {
        let geo_lat: Option<f64> = row.try_get("geo_lat").unwrap_or(None);
        let geo_lng: Option<f64> = row.try_get("geo_lng").unwrap_or(None);
        let geo = match (geo_lat, geo_lng) {
            (Some(lat), Some(lng)) => Some(serde_json::json!({"lat": lat, "lng": lng})),
            _ => None,
        };
        data.push(ProviderItem {
            provider_id: row.try_get("provider_id").map_err(|_| AppError::Internal)?,
            display_name: row
                .try_get("display_name")
                .map_err(|_| AppError::Internal)?,
            specialty: row.try_get("specialty").unwrap_or(None),
            sector: row.try_get("sector").unwrap_or(None),
            distance_m: row.try_get("distance_m").unwrap_or(None),
            next_slot_at: row
                .try_get::<Option<chrono::DateTime<chrono::Utc>>, _>("next_slot_at")
                .unwrap_or(None)
                .map(|dt| dt.to_rfc3339()),
            rating_avg: row.try_get("rating_avg").unwrap_or(None),
            geo,
            is_listed: row.try_get("is_listed").map_err(|_| AppError::Internal)?,
            tiers_payant: row.try_get("tiers_payant").unwrap_or(None),
            pmr: row.try_get("pmr").unwrap_or(None),
            accepts_new_patients: row.try_get("accepts_new_patients").unwrap_or(None),
            teleconsult: row.try_get("teleconsult").unwrap_or(None),
            address: row.try_get("address").unwrap_or(None),
            has_saturday_slot: row.try_get("has_saturday_slot").unwrap_or(false),
        });
    }

    // Facets: global counts for listed providers (filter-independent at MVP)
    let specialty_rows = sqlx::query(
        "SELECT s.id AS id, s.label AS value, COUNT(p.id)::bigint AS count \
         FROM provider p \
         LEFT JOIN specialty s ON s.id = p.specialty_id \
         WHERE p.is_listed = true AND s.label IS NOT NULL \
         GROUP BY s.id, s.label \
         ORDER BY count DESC \
         LIMIT 20",
    )
    .fetch_all(&state.db)
    .await
    .map_err(|_| AppError::Internal)?;

    let sector_rows = sqlx::query(
        "SELECT sector AS value, COUNT(*)::bigint AS count \
         FROM provider \
         WHERE is_listed = true AND sector IS NOT NULL \
         GROUP BY sector \
         ORDER BY count DESC",
    )
    .fetch_all(&state.db)
    .await
    .map_err(|_| AppError::Internal)?;

    let specialty_facets = specialty_rows
        .iter()
        .map(|r| {
            Ok(FacetItem {
                id: r.try_get("id").map_err(|_| AppError::Internal)?,
                value: r.try_get("value").map_err(|_| AppError::Internal)?,
                count: r.try_get("count").map_err(|_| AppError::Internal)?,
            })
        })
        .collect::<Result<Vec<_>, AppError>>()?;

    let sector_facets = sector_rows
        .iter()
        .map(|r| {
            Ok(FacetItem {
                id: None,
                value: r.try_get("value").map_err(|_| AppError::Internal)?,
                count: r.try_get("count").map_err(|_| AppError::Internal)?,
            })
        })
        .collect::<Result<Vec<_>, AppError>>()?;

    Ok(Json(SearchProvidersResponse {
        data,
        facets: SearchFacets {
            specialty: specialty_facets,
            sector: sector_facets,
        },
        page: SearchPageInfo {
            page,
            per_page,
            total,
        },
    }))
}

// ── Provider profile ──────────────────────────────────────────────────────────

/// Réponse de `GET /v1/providers/:id` (docs/12 §12.2).
#[derive(Serialize)]
pub struct ProviderProfile {
    pub provider_id: Uuid,
    pub display_name: String,
    pub specialty: Option<String>,
    pub profession: Option<String>,
    pub sector: Option<String>,
    pub rpps_verified: bool,
    pub is_listed: bool,
    pub bio: Option<String>,
    pub languages: Option<Vec<String>>,
    pub address: Option<serde_json::Value>,
    pub geo: Option<serde_json::Value>,
    pub tiers_payant: Option<bool>,
    pub teleconsult: Option<bool>,
    pub pmr: Option<bool>,
    pub accepts_new_patients: Option<bool>,
    pub establishment_id: Option<Uuid>,
    pub establishment_name: Option<String>,
    pub rating_avg: Option<f64>,
    pub review_count: i64,
}

/// `GET /v1/providers/:id` — profil public complet d'un praticien (docs/12 §12.2).
///
/// Route publique, pas de JWT. Provider `is_listed=false` ou inexistant → `404`
/// (masquer l'existence pour ne pas divulguer les profils non listés).
pub async fn get_provider(
    State(state): State<AppState>,
    Path(provider_id): Path<Uuid>,
) -> Result<Json<ProviderProfile>, AppError> {
    let row = sqlx::query(
        "SELECT \
             p.id AS provider_id, \
             p.display_name, \
             s.label AS specialty, \
             pr.label AS profession, \
             p.sector, \
             p.rpps_verified, \
             p.is_listed, \
             p.bio, \
             p.languages, \
             e.address, \
             e.name AS establishment_name, \
             ST_Y(p.geo::geometry) AS geo_lat, \
             ST_X(p.geo::geometry) AS geo_lng, \
             p.tiers_payant, \
             p.teleconsult, \
             p.pmr, \
             p.accepts_new_patients, \
             p.establishment_id, \
             (SELECT round(avg(rating)::numeric, 1)::double precision FROM review \
              WHERE provider_id = p.id AND status = 'published') AS rating_avg, \
             (SELECT count(*) FROM review \
              WHERE provider_id = p.id AND status = 'published') AS rating_count \
         FROM provider p \
         LEFT JOIN specialty s  ON s.id  = p.specialty_id \
         LEFT JOIN profession pr ON pr.id = s.profession_id \
         LEFT JOIN establishment e ON e.id = p.establishment_id \
         WHERE p.id = $1 AND p.is_listed = true",
    )
    .bind(provider_id)
    .fetch_optional(&state.db)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let geo_lat: Option<f64> = row.try_get("geo_lat").unwrap_or(None);
    let geo_lng: Option<f64> = row.try_get("geo_lng").unwrap_or(None);
    let geo = match (geo_lat, geo_lng) {
        (Some(lat), Some(lng)) => Some(serde_json::json!({"lat": lat, "lng": lng})),
        _ => None,
    };

    // count(*) renvoie bigint (i64), pas int — auparavant p.rating_count (int)
    // rendait i32 correct ; le sous-select ci-dessus exige i64.
    let review_count: i64 = row.try_get("rating_count").unwrap_or(0);

    Ok(Json(ProviderProfile {
        provider_id: row.try_get("provider_id").map_err(|_| AppError::Internal)?,
        display_name: row
            .try_get("display_name")
            .map_err(|_| AppError::Internal)?,
        specialty: row.try_get("specialty").unwrap_or(None),
        profession: row.try_get("profession").unwrap_or(None),
        sector: row.try_get("sector").unwrap_or(None),
        rpps_verified: row
            .try_get("rpps_verified")
            .map_err(|_| AppError::Internal)?,
        is_listed: row.try_get("is_listed").map_err(|_| AppError::Internal)?,
        bio: row.try_get("bio").unwrap_or(None),
        languages: row.try_get("languages").unwrap_or(None),
        address: row.try_get("address").unwrap_or(None),
        geo,
        tiers_payant: row.try_get("tiers_payant").unwrap_or(None),
        teleconsult: row.try_get("teleconsult").unwrap_or(None),
        pmr: row.try_get("pmr").unwrap_or(None),
        accepts_new_patients: row.try_get("accepts_new_patients").unwrap_or(None),
        establishment_id: row.try_get("establishment_id").unwrap_or(None),
        establishment_name: row.try_get("establishment_name").unwrap_or(None),
        rating_avg: row.try_get("rating_avg").unwrap_or(None),
        review_count,
    }))
}

// ── Provider availability ─────────────────────────────────────────────────────

#[derive(Serialize)]
pub struct AvailabilitySlotItem {
    pub slot_id: Uuid,
    pub starts_at: String,
    pub ends_at: String,
    pub motif: Option<String>,
}

#[derive(Serialize)]
pub struct ProviderAvailabilityResponse {
    pub data: Vec<AvailabilitySlotItem>,
}

struct AvailabilitySlotRow {
    slot_id: Uuid,
    starts_at: chrono::DateTime<chrono::Utc>,
    ends_at: chrono::DateTime<chrono::Utc>,
    motif: Option<String>,
}

#[derive(Deserialize)]
pub struct AvailabilityQuery {
    pub from: Option<String>,
    pub to: Option<String>,
    pub motif: Option<String>,
}

/// `GET /v1/providers/:id/availability` — 50 prochains créneaux ouverts (docs/12 §12.2).
///
/// Route publique, pas de JWT. Provider inexistant ou `is_listed=false` → `404`.
/// Créneaux filtrés `status='open'` + `online_booking=true` + `starts_at > now()`,
/// bornables par `?from=&to=` (RFC3339) et `?motif=`, triés ASC, limite 50.
///
/// Exclut les créneaux couverts par une `provider_unavailability` active via
/// `provider_unavailable_at()` (migration 0220), un congé via
/// `provider_on_leave_at()` (migration 0301), ou un RDV actif chevauchant via
/// `practitioner_has_active_appointment_at()` (migration 0326) — même
/// mécanisme que `/search/slots`/`/search/providers` (#4655/#4656, #7632,
/// #8543) : ces routes sont publiques (RLS bloque un `NOT EXISTS` direct sur
/// ces tables sans `app.current_cabinet_id`), d'où les fonctions `SECURITY
/// DEFINER`. Avant #8551, cette route n'avait reçu que la première de ces
/// trois exclusions : un créneau en congé ou chevauchant un RDV actif restait
/// annoncé disponible ici alors que `POST /v1/appointments` le refusait déjà
/// en 409 `slot_taken` (« créneau fantôme »).
pub async fn get_provider_availability(
    State(state): State<AppState>,
    Path(provider_id): Path<Uuid>,
    Query(params): Query<AvailabilityQuery>,
) -> Result<Json<ProviderAvailabilityResponse>, AppError> {
    sqlx::query!(
        "SELECT id FROM provider WHERE id = $1 AND is_listed = true",
        provider_id
    )
    .fetch_optional(&state.db)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let from = params
        .from
        .as_deref()
        .map(|s| s.parse::<chrono::DateTime<chrono::Utc>>())
        .transpose()
        .map_err(|_| AppError::ValidationError)?;
    let to = params
        .to
        .as_deref()
        .map(|s| s.parse::<chrono::DateTime<chrono::Utc>>())
        .transpose()
        .map_err(|_| AppError::ValidationError)?;

    // Même prédicat que `SLOT_BOOKABLE_CLAUSE` (#6992/#6840), recopié en
    // littéral : la macro `query_as!` exige une chaîne SQL constante. #8551 :
    // `search_slots`/`search_providers` ont reçu `LEAVE_EXCLUSION_CLAUSE`
    // (#7632) et `APPOINTMENT_OVERLAP_EXCLUSION_CLAUSE` (#8543) sans que
    // cette copie littérale soit mise à jour — recopiés ici aussi.
    let rows = sqlx::query_as!(
        AvailabilitySlotRow,
        r#"SELECT id AS "slot_id!", starts_at, ends_at, motif
           FROM availability_slot sl
           WHERE provider_id = $1
             AND (sl.status = 'open' OR (sl.status = 'held' AND slot_hold_expired(sl.id)))
             AND deleted_at IS NULL
             AND online_booking = true
             AND starts_at > now()
             AND ($2::timestamptz IS NULL OR starts_at >= $2)
             AND ($3::timestamptz IS NULL OR starts_at < $3)
             AND ($4::text IS NULL OR motif = $4)
             AND NOT provider_unavailable_at(sl.provider_id, sl.starts_at, sl.ends_at)
             AND NOT provider_on_leave_at(sl.provider_id, sl.starts_at, sl.ends_at)
             AND NOT practitioner_has_active_appointment_at(sl.practitioner_id, sl.starts_at, sl.ends_at)
           ORDER BY starts_at ASC
           LIMIT 50"#,
        provider_id,
        from,
        to,
        params.motif,
    )
    .fetch_all(&state.db)
    .await
    .map_err(|_| AppError::Internal)?;

    let data = rows
        .into_iter()
        .map(|r| AvailabilitySlotItem {
            slot_id: r.slot_id,
            starts_at: r.starts_at.to_rfc3339(),
            ends_at: r.ends_at.to_rfc3339(),
            motif: r.motif,
        })
        .collect();

    Ok(Json(ProviderAvailabilityResponse { data }))
}

// ── Slot hold ─────────────────────────────────────────────────────────────────

/// Réponse de `POST /v1/slots/:id/hold`.
#[derive(Serialize)]
pub struct SlotHoldResponse {
    pub hold_token: String,
    pub expires_at: String,
}

/// Détecte une violation de contrainte FOREIGN KEY Postgres (SQLSTATE `23503`).
/// Utilisé par `hold_slot` : un JWT leurre anti-énumération (#4436,
/// `decoy_register_response`) porte un `sub` qui ne correspond à aucune ligne
/// `app_user`, donc l'INSERT dans `slot_holds` (FK `user_id → app_user(id)`,
/// migration 0095) échoue — ce n'est pas une panne serveur mais un jeton
/// invalide, à distinguer d'une vraie erreur DB (→ 500) pour répondre `401`
/// plutôt que `500 internal_error` (#5629).
fn is_foreign_key_violation(e: &sqlx::Error) -> bool {
    matches!(
        e,
        sqlx::Error::Database(db_err) if db_err.code().as_deref() == Some("23503")
    )
}

/// `POST /v1/slots/:id/hold` — bloque un créneau 10 min (marketplace, issue
/// #1659 ; durée alignée sur la maquette design-v2 par #5363).
///
/// JWT patient requis. Génère un `hold_token` UUID aléatoire, INSERT dans
/// `slot_holds`, passe le slot en `status='held'`. Contrainte UNIQUE sur
/// `slot_id` → `409 slot_taken` si déjà held par un autre patient.
/// Slot inexistant → `404`. Slot `held` ou `booked` → `409 slot_taken`.
/// JWT dont le `sub` ne correspond à aucun `app_user` (leurre anti-énum
/// #4436) → `401 unauthorized` plutôt qu'un `500` (#5629).
pub async fn hold_slot(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Path(slot_id): Path<Uuid>,
) -> Result<(StatusCode, Json<SlotHoldResponse>), AppError> {
    let hold_token = Uuid::new_v4().to_string();

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    // Claim + INSERT atomiques via claim_and_hold_slot() SECURITY DEFINER
    // (cf. migration 0120). La fonction contourne la RLS `slot_holds` (policy
    // slot_hold_cabinet_isolation, migration 0110) qui exige app.current_cabinet_id
    // — GUC jamais posé dans le parcours patient, d'où l'ancien 500 (#3259).
    // Retour : NULL → 404 ; 'claimed' → 200 ; autre ('taken'/statut) → 409.
    let row =
        sqlx::query("SELECT claim_result, hold_expires_at FROM claim_and_hold_slot($1, $2, $3)")
            .bind(slot_id)
            .bind(claims.sub)
            .bind(&hold_token)
            .fetch_one(&mut *tx)
            .await
            .map_err(|e| {
                if is_foreign_key_violation(&e) {
                    AppError::Unauthorized
                } else {
                    AppError::Internal
                }
            })?;

    let claim_result: Option<String> = row
        .try_get("claim_result")
        .map_err(|_| AppError::Internal)?;
    match claim_result.as_deref() {
        None => return Err(AppError::NotFound),
        Some("claimed") => {} // claim + hold réussis
        Some(_) => return Err(AppError::SlotTaken),
    };

    let expires_at: chrono::DateTime<chrono::Utc> = row
        .try_get("hold_expires_at")
        .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    Ok((
        StatusCode::OK,
        Json(SlotHoldResponse {
            hold_token,
            expires_at: expires_at.to_rfc3339(),
        }),
    ))
}

// ── Recherche en langage naturel (parse) ─────────────────────────────────────

/// Corps de `POST /v1/search/parse`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ParseSearchBody {
    pub q: String,
}

/// Filtres structurés — reprend les query params de `GET /v1/search/providers`
/// (voir [`SearchProvidersQuery`]). Les champs absents sont sérialisés en `null`.
#[derive(Serialize)]
pub struct ParsedQuery {
    pub q: Option<String>,
    pub specialty: Option<Uuid>,
    pub place: Option<String>,
    pub near: Option<String>,
    pub sector: Option<String>,
    pub available: Option<String>,
    pub teleconsult: Option<bool>,
    pub pmr: Option<bool>,
    pub accepts_new_patients: Option<bool>,
}

#[derive(Serialize)]
pub struct ParseSearchResponse {
    pub query: ParsedQuery,
    pub interpretation: String,
    /// `"keywords"` (passe mots-clés gratuite) ou `"llm"` (secours Claude).
    pub source: String,
}

/// `POST /v1/search/parse` — traduit une requête en langage naturel en filtres
/// structurés (docs/12 §12.1). Route publique, pas de JWT.
///
/// Mode **hybride** : passe 1 par mots-clés (toujours, gratuite), puis passe 2
/// via Claude en secours si la requête reste ambiguë ET que `ANTHROPIC_API_KEY`
/// est présente. Sans clé, l'endpoint fonctionne en mode dégradé (`source:"keywords"`).
///
/// `q` < 2 caractères → 422 (comme `suggest_search`).
pub async fn parse_search(
    State(state): State<AppState>,
    Json(body): Json<ParseSearchBody>,
) -> Result<Json<ParseSearchResponse>, AppError> {
    let raw = body.q.trim().to_string();
    if raw.chars().count() < 2 {
        return Err(AppError::ValidationError);
    }

    // ── Passe 1 : mots-clés (toujours, gratuite) ──
    let (mut query, mut interpretation) = keyword_parse(&state.db, &raw).await;
    let mut source = "keywords".to_string();

    // Ambiguïté : aucune spécialité résolue OU phrase longue (> 6 mots).
    let word_count = raw.split_whitespace().count();
    let ambiguous = query.specialty.is_none() || word_count > 6;

    // ── Passe 2 : LLM en secours (dégradation propre sans clé) ──
    if ambiguous {
        if let Ok(key) = std::env::var("ANTHROPIC_API_KEY") {
            if !key.trim().is_empty() {
                if let Some((llm_query, llm_interp)) = llm_parse(&state.db, &raw, &key).await {
                    query = llm_query;
                    interpretation = llm_interp;
                    source = "llm".to_string();
                }
            }
        }
    }

    // #8610 : régression de #8602 — `query.place` doit, par construction,
    // rester consommable par `search_providers`/`search_slots`, qui (#6997)
    // rejettent désormais en 422 tout `place` hors `KNOWN_CITY_COORDS`/code
    // postal au lieu de l'ignorer silencieusement comme avant #6997. Sans ce
    // filtre, tout quartier/lieu-dit (« Bastille », « Montmartre »…) détecté
    // par `detect_place`/le LLM — hors scope géo du MVP, cf. `build_interpretation`
    // qui le signale déjà par un phrasé neutre — se traduisait par un 422
    // déterministe et un écran d'erreur plein cadre côté front. `interpretation`
    // garde le lieu-dit en texte libre ; seul le `place` structuré est retiré.
    if query.place.as_deref().is_some_and(|p| !is_known_place(p)) {
        query.place = None;
    }

    Ok(Json(ParseSearchResponse {
        query,
        interpretation,
        source,
    }))
}

/// Mots vides ignorés lors de la résolution de spécialité (évite les faux positifs
/// ILIKE sur « pas », « pour », « secteur »…).
const PARSE_STOPWORDS: &[&str] = &[
    "pres",
    "près",
    "proche",
    "autour",
    "alentours",
    // #8615 : prépositions consommées par `detect_place` (« à X », « près de
    // X »…) — doivent sortir de `q` au même titre que "près"/"autour" ci-
    // dessus, sinon elles restent collées au texte libre et se cumulent avec
    // le « près de »/« à » reconstruit par `build_interpretation`.
    "à",
    "a",
    "de",
    "du",
    "d",
    "dispo",
    "disponible",
    "cette",
    "semaine",
    "soir",
    "aujourd",
    "aujourdhui",
    "pour",
    "avec",
    "dans",
    "sur",
    "les",
    "des",
    "une",
    "chez",
    "secteur",
    "conventionne",
    "conventionné",
    "conventionnee",
    "cher",
    "pas",
    "distance",
    "visio",
    "teleconsultation",
    "téléconsultation",
    "rendez",
    "vous",
    "lundi",
    "mardi",
    "mercredi",
    "jeudi",
    "vendredi",
    "samedi",
    "dimanche",
    // #8612 : mots temporels extraits par `detect_available` — doivent être
    // retirés de `q` au même titre que "soir"/"cette"/"semaine"/les jours de
    // semaine ci-dessus, sinon ils restent dans `q` (tokenisé en ET, #8596)
    // en plus d'être dupliqués dans `available`, ce qui annule la recherche.
    "demain",
    "matin",
    "après-demain",
    "apres-demain",
    "surlendemain",
    "après",
    "apres",
    // #8788 : famille lexicale PMR/nouveaux patients extraite par
    // `detect_pmr`/`detect_accepts_new_patients` ci-dessous — doivent sortir
    // de `q` comme "teleconsultation"/les jours ci-dessus, sinon elles
    // polluent le texte libre de `/search/providers` (#8596/#8598/#8600/
    // #8612/#8615/#8622).
    "pmr",
    "accessible",
    "fauteuil",
    "roulant",
    "accès",
    "acces",
    "handicap",
    "handicapé",
    "handicape",
    "nouveaux",
    "patients",
];

/// Passe mots-clés : heuristiques FR + résolution de spécialité en base.
async fn keyword_parse(db: &sqlx::PgPool, raw: &str) -> (ParsedQuery, String) {
    let lower = raw.to_lowercase();

    let sector = if lower.contains("pas cher")
        || lower.contains("conventionné")
        || lower.contains("conventionnee")
        || lower.contains("secteur 1")
    {
        Some("1".to_string())
    } else {
        None
    };

    let available = detect_available(&lower);

    let teleconsult = if lower.contains("téléconsult")
        || lower.contains("teleconsult")
        || lower.contains("visio")
        || lower.contains("à distance")
        || lower.contains("a distance")
    {
        Some(true)
    } else {
        None
    };

    let pmr = detect_pmr(&lower);
    let accepts_new_patients = detect_accepts_new_patients(&lower);

    let place = detect_place(raw);

    let (specialty, specialty_label, clean_q) = resolve_specialty(db, raw).await;
    // #8596 : si `clean_q` retombe sur le texte brut (aucune spécialité/acte/
    // profession reconnu, cf. résolution de `resolve_specialty` ci-dessous),
    // le mot déjà capturé par `place` ne doit pas rester dans `q` — sinon il
    // pollue le filtre texte libre de `/search/providers` (`q` tokenisé en
    // ET, cf. #8596) avec un mot qui n'apparaît dans aucun des champs
    // recherchés (nom, spécialité, profession).
    let clean_q = match (&clean_q, &place) {
        (Some(q), Some(p)) => {
            let p_lower = p.to_lowercase();
            let filtered = q
                .split_whitespace()
                .filter(|w| *w != p_lower)
                .collect::<Vec<_>>()
                .join(" ");
            if filtered.is_empty() {
                None
            } else {
                Some(filtered)
            }
        }
        _ => clean_q,
    };

    let query = ParsedQuery {
        q: clean_q,
        specialty,
        place,
        near: None,
        sector,
        available,
        teleconsult,
        pmr,
        accepts_new_patients,
    };

    let interpretation = build_interpretation(&query, specialty_label.as_deref());
    (query, interpretation)
}

/// Détecte un besoin d'accès PMR (#8788) : « pmr », « accessible », « fauteuil
/// roulant », « accès handicapé ».
fn detect_pmr(lower: &str) -> Option<bool> {
    if lower.contains("pmr")
        || lower.contains("accessible")
        || lower.contains("fauteuil roulant")
        || lower.contains("handicap")
    {
        Some(true)
    } else {
        None
    }
}

/// Détecte une demande de praticien acceptant de nouveaux patients (#8788).
fn detect_accepts_new_patients(lower: &str) -> Option<bool> {
    if lower.contains("nouveaux patients") || lower.contains("nouveau patient") {
        Some(true)
    } else {
        None
    }
}

/// Détecte une disponibilité (« ce soir », « demain », « cette semaine », un jour de semaine…).
fn detect_available(lower: &str) -> Option<String> {
    if lower.contains("ce soir") || lower.contains("aujourd'hui") || lower.contains("aujourdhui") {
        return Some("today".to_string());
    }
    if lower.contains("après-demain")
        || lower.contains("apres-demain")
        || lower.contains("apres demain")
        || lower.contains("après demain")
        || lower.contains("surlendemain")
    {
        return None;
    }
    if lower.contains("demain") {
        return Some("tomorrow".to_string());
    }
    if lower.contains("cette semaine") {
        return Some("this_week".to_string());
    }
    let days = [
        ("lundi", "monday"),
        ("mardi", "tuesday"),
        ("mercredi", "wednesday"),
        ("jeudi", "thursday"),
        ("vendredi", "friday"),
        ("samedi", "saturday"),
        ("dimanche", "sunday"),
    ];
    for (fr, en) in days {
        if lower.contains(fr) {
            return Some(en.to_string());
        }
    }
    None
}

/// Extrait un lieu depuis « près de X », « autour de X », « à X », la
/// simple juxtaposition « <mot-clé> <ville> » (ex. « dentiste paris »), ou
/// un code postal isolé (ex. « dentiste 75002 », #6799).
fn detect_place(raw: &str) -> Option<String> {
    let words: Vec<&str> = raw.split_whitespace().collect();
    let lower: Vec<String> = words.iter().map(|w| w.to_lowercase()).collect();
    let n = words.len();

    for i in 0..n {
        // « près de X », « autour de X », « proche de X »
        if matches!(
            lower[i].as_str(),
            "près" | "pres" | "autour" | "proche" | "alentours"
        ) && i + 2 < n
            && matches!(lower[i + 1].as_str(), "de" | "du" | "des" | "d'")
        {
            if let Some(p) = clean_place_word(words[i + 2]) {
                return Some(p);
            }
        }

        // « à X » : on écarte seulement « à distance ». Casse indifférente
        // (#7042 — un clavier mobile ne capitalise pas après « à », et
        // « près de » accepte déjà les minuscules).
        if (lower[i] == "à" || lower[i] == "a") && i + 1 < n && lower[i + 1] != "distance" {
            if let Some(p) = clean_place_word(words[i + 1]) {
                return Some(p);
            }
        }
    }

    // Juxtaposition simple sans préposition (« dentiste paris », « dentiste
    // 75002 ») : deviner n'importe quel dernier mot ferait trop de faux
    // positifs (« dentiste demain », « dentiste secteur 1 »…), donc on ne
    // reconnaît que les villes déjà résolues par KNOWN_CITY_COORDS (#7042)
    // ou un code postal à 5 chiffres (#6799).
    for (i, word) in lower.iter().enumerate() {
        if let Some(p) = clean_place_word(words[i]) {
            let is_postal_code = p.chars().count() == 5 && p.chars().all(|c| c.is_ascii_digit());
            if is_postal_code || resolve_place_coords(word).is_some() {
                return Some(p);
            }
        }
    }
    None
}

/// Nettoie un mot-lieu (retire la ponctuation de bord). `None` si vide.
fn clean_place_word(w: &str) -> Option<String> {
    let cleaned = w.trim_matches(|c: char| !c.is_alphanumeric());
    if cleaned.is_empty() {
        None
    } else {
        Some(cleaned.to_string())
    }
}

/// Variante morphologique praticien <-> discipline pour les spécialités en
/// `-logie` (cardiologie, dermatologie, implantologie…) : en français, le nom
/// du praticien correspondant se forme en `-logue` (cardiologue,
/// dermatologue, implantologue…). C'est une règle générale, pas une
/// synonymie ponctuelle — #8659 : « implantologue » restait bloqué par la
/// même cause que résoudrait n'importe quel autre « -logue » faute de cette
/// variante (« orthodontiste » marchait par coïncidence via la table
/// `profession`, ce qui a masqué la classe du bug lors de #8596/#8598/#8600).
fn specialty_term_variant(term: &str) -> Option<String> {
    let lower = term.to_lowercase();
    if let Some(stem) = lower.strip_suffix("logue") {
        Some(format!("{stem}logie"))
    } else {
        lower
            .strip_suffix("logie")
            .map(|stem| format!("{stem}logue"))
    }
}

/// Résout une spécialité (uuid + label + `q` nettoyé) via ILIKE sur
/// `specialty.label`, `medical_act.label`/`motifs`, puis `profession.label`.
/// Retourne au premier mot significatif qui matche.
async fn resolve_specialty(
    db: &sqlx::PgPool,
    raw: &str,
) -> (Option<Uuid>, Option<String>, Option<String>) {
    let words: Vec<&str> = raw.split_whitespace().collect();

    // #8996 : la boucle mot-à-mot ci-dessous ne teste jamais plus d'un mot à
    // la fois contre le champ entier (`^...$`, posé par #8989 pour éviter le
    // faux positif #8989 sur « dent », mot entier du motif multi-mots « dent
    // manquante ») — toute entrée multi-mots du catalogue `medical_act`
    // (libellé comme « Pose d'implant », motif comme « dent manquante »)
    // était donc structurellement inatteignable, y compris en tapant le
    // libellé exact d'un acte. On essaie donc d'abord les fenêtres de mots
    // contigus de `raw` (de la plus longue à la plus courte, >= 2 mots)
    // contre ce même champ entier, avant la boucle mot-à-mot (laissée
    // inchangée : elle reste seule responsable des motifs/libellés d'un seul
    // mot et des branches spécialité/profession).
    let cleaned_words: Vec<String> = words
        .iter()
        .map(|w| {
            w.trim_matches(|c: char| !c.is_alphanumeric())
                .to_lowercase()
        })
        .collect();
    for window_len in (2..=cleaned_words.len()).rev() {
        for start in 0..=(cleaned_words.len() - window_len) {
            let span = &cleaned_words[start..start + window_len];
            if span.iter().any(|w| w.is_empty()) {
                continue;
            }
            let phrase = span.join(" ");
            let regex_term = crate::text_validation::escape_regex_pattern(&phrase);
            let sql = "SELECT s.id AS id, s.label AS label \
                       FROM medical_act m JOIN specialty s ON s.id = m.specialty_id \
                       WHERE m.label ~* ('^' || $1 || '$') \
                          OR EXISTS (SELECT 1 FROM unnest(m.motifs) AS mo WHERE mo ~* ('^' || $1 || '$')) \
                       ORDER BY s.label LIMIT 1";
            if let Ok(Some(row)) = sqlx::query(sql).bind(&regex_term).fetch_optional(db).await {
                if let Ok(id) = row.try_get::<Uuid, _>("id") {
                    let label = row.try_get::<String, _>("label").unwrap_or_default();
                    // Les mots hors fenêtre survivent dans `q`, comme pour le
                    // reste de la fonction (#8666).
                    let other_words: String = cleaned_words
                        .iter()
                        .enumerate()
                        .filter(|&(i, _)| i < start || i >= start + window_len)
                        .map(|(_, w)| w.as_str())
                        .filter(|w| w.chars().count() >= 3 && !PARSE_STOPWORDS.contains(w))
                        .collect::<Vec<_>>()
                        .join(" ");
                    let clean_q = if other_words.is_empty() {
                        Some(phrase)
                    } else {
                        Some(format!("{phrase} {other_words}"))
                    };
                    return (Some(id), Some(label), clean_q);
                }
            }
        }
    }

    for (idx, word) in words.iter().enumerate() {
        let term = word.trim_matches(|c: char| !c.is_alphanumeric());
        if term.chars().count() < 3 {
            continue;
        }
        if PARSE_STOPWORDS.contains(&term.to_lowercase().as_str()) {
            continue;
        }
        // #8659 : on essaie d'abord le mot tel que tapé (comportement
        // existant, `clean_q` = ce mot — il est alors littéralement un
        // sous-texte du libellé matché, donc le garder dans `q` ne casse rien
        // en aval dans `search_providers`, qui retokenise `q` indépendamment).
        // Si seule la variante -logue/-logie matche, le mot tapé, lui,
        // n'apparaît littéralement dans AUCUN champ (ni nom de praticien, ni
        // libellé de spécialité/profession) : le laisser dans `q` referait
        // échouer `search_providers` une fois `specialty` résolu, exactement
        // comme ici. On met donc `clean_q` à `None` dans ce cas.
        let variant = specialty_term_variant(term);
        let mut attempts: Vec<(&str, Option<String>)> = vec![(term, Some(term.to_lowercase()))];
        if let Some(variant) = &variant {
            attempts.push((variant.as_str(), None));
        }

        // #8666 : seul CE mot est consommé par le match — les autres mots
        // significatifs de `raw` (nom de praticien, de cabinet…) doivent
        // survivre dans `q`, pas disparaître avec lui. `search_providers`
        // retokenise `q` et exige que chaque mot matche (ET), donc les
        // réintégrer ici ne casse rien.
        let other_words: String = words
            .iter()
            .enumerate()
            .filter(|&(i, _)| i != idx)
            .filter_map(|(_, w)| {
                let cleaned = w
                    .trim_matches(|c: char| !c.is_alphanumeric())
                    .to_lowercase();
                if cleaned.chars().count() < 3 || PARSE_STOPWORDS.contains(&cleaned.as_str()) {
                    None
                } else {
                    Some(cleaned)
                }
            })
            .collect::<Vec<_>>()
            .join(" ");

        for (bind_term, matched_clean_q) in attempts {
            let clean_q = match (matched_clean_q, other_words.is_empty()) {
                (Some(m), false) => Some(format!("{m} {other_words}")),
                (Some(m), true) => Some(m),
                (None, false) => Some(other_words.clone()),
                (None, true) => None,
            };
            // #8886 : échappement des métacaractères LIKE (`%`/`_`) — `bind_term`
            // est un mot issu du texte libre tapé par l'utilisateur (`raw`), pas
            // un motif ; seuls les caractères en bord de mot sont filtrés par le
            // `trim_matches` ci-dessus, pas ceux au milieu (ex. « Mar_n »).
            // #8985/#8989 : la requête 2) ci-dessous matche sur le champ
            // entier (ancres `^...$`), donc son terme est échappé séparément
            // pour la syntaxe regex, pas pour celle de LIKE.
            let regex_term = crate::text_validation::escape_regex_pattern(bind_term);
            let bind_term = crate::text_validation::escape_like_pattern(bind_term);

            // 1) Spécialité par label.
            let sql = "SELECT id, label FROM specialty \
                       WHERE label ILIKE '%' || $1 || '%' ESCAPE '\\' ORDER BY label LIMIT 1";
            if let Ok(Some(row)) = sqlx::query(sql).bind(&bind_term).fetch_optional(db).await {
                if let Ok(id) = row.try_get::<Uuid, _>("id") {
                    let label = row.try_get::<String, _>("label").unwrap_or_default();
                    return (Some(id), Some(label), clean_q);
                }
            }

            // 2) Acte médical (label ou motif) → sa spécialité. Match sur le
            // champ entier (`^...$`), pas sur un mot qui le compose : un
            // `\y`-match (frontière de mot) matchait `dent` comme simple mot
            // du motif multi-mots `dent manquante`, résolvant à tort
            // Implantologie pour n'importe quelle douleur dentaire (#8989).
            // Un motif/libellé d'un seul mot (« implant », « malocclusion »…)
            // continue de matcher puisqu'il est alors, par définition, égal
            // en entier au terme tapé.
            let sql = "SELECT s.id AS id, s.label AS label \
                       FROM medical_act m JOIN specialty s ON s.id = m.specialty_id \
                       WHERE m.label ~* ('^' || $1 || '$') \
                          OR EXISTS (SELECT 1 FROM unnest(m.motifs) AS mo WHERE mo ~* ('^' || $1 || '$')) \
                       ORDER BY s.label LIMIT 1";
            if let Ok(Some(row)) = sqlx::query(sql).bind(&regex_term).fetch_optional(db).await {
                if let Ok(id) = row.try_get::<Uuid, _>("id") {
                    let label = row.try_get::<String, _>("label").unwrap_or_default();
                    return (Some(id), Some(label), clean_q);
                }
            }

            // 3) Profession (ex. « dentiste » → « Chirurgien-dentiste »).
            // Une profession avec une seule spécialité peut être résolue précisément ;
            // sinon (ex. Chirurgien-dentiste = Omnipratique + Implantologie…) on NE
            // collapse PAS sur une spécialité arbitraire : specialty reste `None` et
            // la recherche reste à l'échelle de la profession via `q` (cf. #3618).
            let sql = "SELECT pr.label AS profession_label, s.id AS specialty_id, \
                              s.label AS specialty_label \
                       FROM profession pr JOIN specialty s ON s.profession_id = pr.id \
                       WHERE pr.label ILIKE '%' || $1 || '%' ESCAPE '\\' ORDER BY s.label";
            if let Ok(rows) = sqlx::query(sql).bind(&bind_term).fetch_all(db).await {
                if rows.len() == 1 {
                    if let Ok(id) = rows[0].try_get::<Uuid, _>("specialty_id") {
                        let label = rows[0]
                            .try_get::<String, _>("specialty_label")
                            .unwrap_or_default();
                        return (Some(id), Some(label), clean_q);
                    }
                } else if let Some(row) = rows.first() {
                    let label = row
                        .try_get::<String, _>("profession_label")
                        .unwrap_or_default();
                    return (None, Some(label), clean_q);
                }
            }
        }
    }

    // #8596 : aucun mot n'a résolu de spécialité/acte/profession — jusqu'ici
    // le terme tapé était silencieusement jeté (`q: null`), alors qu'il peut
    // porter une recherche libre légitime (nom de praticien, nom de cabinet…).
    // On le préserve donc dans `q` plutôt que de le faire disparaître, moins
    // les mots vides de `PARSE_STOPWORDS` (mêmes faux positifs qu'au-dessus).
    let leftover = raw
        .split_whitespace()
        .filter(|w| {
            let cleaned = w
                .trim_matches(|c: char| !c.is_alphanumeric())
                .to_lowercase();
            !cleaned.is_empty() && !PARSE_STOPWORDS.contains(&cleaned.as_str())
        })
        .map(|w| {
            w.trim_matches(|c: char| !c.is_alphanumeric())
                .to_lowercase()
        })
        .collect::<Vec<_>>()
        .join(" ");
    if leftover.is_empty() {
        (None, None, None)
    } else {
        (None, None, Some(leftover))
    }
}

/// Construit une interprétation lisible en français. `place` n'est annoncé
/// « près de {place} » que s'il résout dans `KNOWN_CITY_COORDS` (#4484) —
/// sinon le filtre géo est silencieusement ignoré par search_providers/
/// search_slots, et promettre une proximité non appliquée serait trompeur.
/// #8970 : « à {place} » (sans « près de ») restait lui aussi trompeur — rien
/// ne distingue alors une ville filtrée d'une ville non reconnue, et l'écran
/// affiche la ville au-dessus de l'annuaire national entier comme si le
/// filtre avait été appliqué. Une ville non résolue doit donc être annoncée
/// explicitement comme telle (même doctrine que le refus du tunnel SSR,
/// `web_tunnel::search_page`, mais sans écran d'erreur plein cadre — cf.
/// #8610 ci-dessus sur le choix de ne pas rejeter `/search/parse` en 422).
fn build_interpretation(query: &ParsedQuery, specialty_label: Option<&str>) -> String {
    let mut parts: Vec<String> = Vec::new();

    if let Some(label) = specialty_label {
        parts.push(capitalize(label));
    } else if let Some(q) = &query.q {
        parts.push(capitalize(q));
    } else {
        parts.push("Recherche".to_string());
    }

    if query.sector.as_deref() == Some("1") {
        parts.push("secteur 1".to_string());
    }
    if query.teleconsult == Some(true) {
        parts.push("en téléconsultation".to_string());
    }
    if query.pmr == Some(true) {
        parts.push("accès PMR".to_string());
    }
    if query.accepts_new_patients == Some(true) {
        parts.push("nouveaux patients".to_string());
    }
    if let Some(place) = &query.place {
        // #4484 : « près de {place} » promet un filtrage géographique que
        // search_providers/search_slots n'appliquent que pour les villes de
        // KNOWN_CITY_COORDS (géocodage externe hors scope MVP) — pour toute
        // autre ville, l'annuaire national était renvoyé sans que
        // l'interprétation ne le laisse deviner.
        // #8970 : un simple « à {place} » (sans « près de ») se lit encore
        // comme un filtre appliqué — l'écran affichait la ville au-dessus de
        // l'annuaire national entier. Phrasé explicite pour les villes non
        // résolues : dit que la ville n'est pas reconnue et que les
        // résultats ne sont pas filtrés, plutôt que de la nommer comme si
        // elle l'était.
        if resolve_place_coords(place).is_some() {
            parts.push(format!("près de {place}"));
        } else {
            parts.push(format!(
                "— {place} : ville non reconnue, résultats non filtrés"
            ));
        }
    }

    let mut interp = parts.join(" ");
    if let Some(avail) = &query.available {
        interp.push_str(&format!(", {}", available_fr(avail)));
    }
    interp
}

/// Rend une disponibilité lisible en français.
fn available_fr(a: &str) -> String {
    let day = match a {
        "today" => "aujourd'hui",
        "tomorrow" => "demain",
        "this_week" => "cette semaine",
        "monday" => "lundi",
        "tuesday" => "mardi",
        "wednesday" => "mercredi",
        "thursday" => "jeudi",
        "friday" => "vendredi",
        "saturday" => "samedi",
        "sunday" => "dimanche",
        other => other,
    };
    format!("disponible {day}")
}

/// Met la première lettre en majuscule.
fn capitalize(s: &str) -> String {
    let mut chars = s.chars();
    match chars.next() {
        Some(f) => f.to_uppercase().collect::<String>() + chars.as_str(),
        None => String::new(),
    }
}

/// Passe 2 : appelle Claude (`claude-haiku-4-5-20251001`) pour extraire le JSON
/// structuré. Client async, timeout court (~4 s). Toute erreur réseau/parse →
/// `None` (fallback silencieux sur le résultat mots-clés — jamais de 500).
async fn llm_parse(db: &sqlx::PgPool, raw: &str, api_key: &str) -> Option<(ParsedQuery, String)> {
    let client = reqwest::Client::builder()
        .timeout(std::time::Duration::from_secs(4))
        .build()
        .ok()?;

    let prompt = format!(
        "Tu es un assistant qui traduit une requête patient d'annuaire médical en filtres de recherche.\n\
         Requête : \"{raw}\".\n\
         Réponds UNIQUEMENT avec un objet JSON valide (aucun texte autour), avec exactement ces clés :\n\
         - q : chaîne (spécialité ou motif principal) ou null\n\
         - place : quartier/ville mentionné ou null\n\
         - near : null\n\
         - sector : \"1\" si le patient veut du conventionné / pas cher / secteur 1, sinon null\n\
         - available : \"today\", \"tomorrow\", \"this_week\", ou un jour (\"monday\"..\"sunday\") ou null\n\
         - teleconsult : true si téléconsultation/visio/à distance, sinon null\n\
         - pmr : true si accès PMR/fauteuil roulant/accessibilité handicap demandé, sinon null\n\
         - accepts_new_patients : true si le patient veut un praticien acceptant de nouveaux patients, sinon null\n\
         - interpretation : phrase courte en français résumant la demande"
    );

    let body = serde_json::json!({
        "model": "claude-haiku-4-5-20251001",
        "max_tokens": 512,
        "messages": [{ "role": "user", "content": prompt }],
    });

    let resp = client
        .post("https://api.anthropic.com/v1/messages")
        .header("x-api-key", api_key)
        .header("anthropic-version", "2023-06-01")
        .header("content-type", "application/json")
        .json(&body)
        .send()
        .await
        .ok()?;

    if !resp.status().is_success() {
        return None;
    }

    let payload: serde_json::Value = resp.json().await.ok()?;
    let text = payload.get("content")?.as_array()?.iter().find_map(|b| {
        if b.get("type").and_then(serde_json::Value::as_str) == Some("text") {
            b.get("text").and_then(serde_json::Value::as_str)
        } else {
            None
        }
    })?;

    let json_str = extract_json_object(text)?;
    let parsed: serde_json::Value = serde_json::from_str(&json_str).ok()?;

    let q = parsed
        .get("q")
        .and_then(serde_json::Value::as_str)
        .map(str::to_string);

    // La spécialité (uuid) reste résolue en base à partir du `q` extrait par le LLM.
    let specialty = match &q {
        Some(term) => resolve_specialty(db, term).await.0,
        None => None,
    };

    let query = ParsedQuery {
        q,
        specialty,
        place: parsed
            .get("place")
            .and_then(serde_json::Value::as_str)
            .map(str::to_string),
        near: parsed
            .get("near")
            .and_then(serde_json::Value::as_str)
            .map(str::to_string),
        sector: parsed
            .get("sector")
            .and_then(serde_json::Value::as_str)
            .map(str::to_string),
        available: parsed
            .get("available")
            .and_then(serde_json::Value::as_str)
            .map(str::to_string),
        teleconsult: parsed
            .get("teleconsult")
            .and_then(serde_json::Value::as_bool),
        pmr: parsed.get("pmr").and_then(serde_json::Value::as_bool),
        accepts_new_patients: parsed
            .get("accepts_new_patients")
            .and_then(serde_json::Value::as_bool),
    };

    let interpretation = parsed
        .get("interpretation")
        .and_then(serde_json::Value::as_str)
        .map(str::to_string)
        .unwrap_or_else(|| raw.to_string());

    Some((query, interpretation))
}

/// Extrait le premier objet JSON `{ … }` d'une chaîne (le modèle peut l'entourer
/// de texte malgré la consigne).
fn extract_json_object(text: &str) -> Option<String> {
    let start = text.find('{')?;
    let end = text.rfind('}')?;
    if end > start {
        Some(text[start..=end].to_string())
    } else {
        None
    }
}
