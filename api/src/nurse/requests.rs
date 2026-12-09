//! Demandes de visite côté PATIENT : créer (+ fan-out géo aux infirmières
//! proches en ligne), lister, détail, annuler.
//!
//! Quoi/Quand : le patient pose une demande géolocalisée (`POST
//! /v1/account/visit-requests`) ; le handler sélectionne les infirmières en
//! ligne dans leur rayon d'intervention (`ST_DWithin`) et fan-out des offres via
//! `offer_visit_to_nurses` (SECURITY DEFINER). La première qui accepte gagne
//! (`claim_visit`, cf. `visits.rs`).
//! Pourquoi cette approche : clone 1:1 du cycle `pharmacy_order` (0124) + du
//! matching de proximité `pharmacy/directory`, sans réinventer de primitive.
//! Modes d'échec : lat/lng manquants ou acte inconnu → 422 ; demande active déjà
//! en cours (index unique partiel 0234) → 409.

use std::sync::Arc;

use axum::{
    extract::{Extension, Path, Query, State},
    http::StatusCode,
    Json,
};
use serde::{Deserialize, Serialize};
use sqlx::postgres::PgRow;
use sqlx::Row;
use uuid::Uuid;

use crate::auth::{AppError, PatientAccountClaims};
use crate::nurse::pricing;
use crate::{notify, realtime::WsHub, AppState, JobDispatcher};

/// Actes de soin proposables en v1 (liste courte en dur ; un catalogue viendra
/// plus tard). Toute valeur hors liste → 422.
pub(crate) const ALLOWED_ACTS: &[&str] = &[
    "prise_de_sang",
    "pansement",
    "injection",
    "perfusion",
    "toilette",
    "surveillance",
];

/// Nombre max d'infirmières sollicitées par demande (fan-out).
const MAX_OFFER_NURSES: i64 = 10;

/// Valide `requested_acts` (vocabulaire fermé `ALLOWED_ACTS`) et renvoie la
/// liste dédupliquée (ordre de première occurrence conservé) — utilisée aussi
/// bien pour l'estimation (`pricing::estimate_visit_price`) que pour la
/// création. Avant #9085, chaque appelant revalidait la liste **brute** (donc
/// la borne de taille portait sur les doublons, pas sur les actes distincts)
/// alors que la tarification dédupliquait déjà en silence : un acte répété
/// passait la validation, était facturé une fois, mais stocké et affiché à
/// l'infirmière tel quel. Dédupliquer ICI, avant stockage, aligne les trois
/// vues (estimation, demande, offre) sur le même vocabulaire d'ensemble.
pub(crate) fn validate_and_dedupe_acts(requested_acts: &[String]) -> Result<Vec<String>, AppError> {
    let mut seen = std::collections::HashSet::new();
    let mut deduped = Vec::new();
    for act in requested_acts {
        if !ALLOWED_ACTS.contains(&act.as_str()) {
            return Err(AppError::ValidationError);
        }
        if seen.insert(act.as_str()) {
            deduped.push(act.clone());
        }
    }
    if deduped.is_empty() || deduped.len() > ALLOWED_ACTS.len() {
        return Err(AppError::ValidationError);
    }
    Ok(deduped)
}

/// Vocabulaire fermé de `?status=` sur `GET /v1/account/visit-requests` —
/// même énumération que le `CHECK` de `visit_request.status` (migration
/// 0234). Toute valeur hors liste → 422 (#8884).
const VALID_STATUSES: [&str; 8] = [
    "requested",
    "offered",
    "accepted",
    "en_route",
    "arrived",
    "done",
    "cancelled",
    "expired",
];

/// Borne de `notes` (#7663) : même doctrine que les autres champs libres
/// patient→pro (`MAX_MOTIF_LEN` de `appointments_create.rs`, `bookings.rs`…) —
/// un mot de contexte pour l'infirmière, pas un roman.
const MAX_NOTES_LEN: usize = 2_000;

// ── DTO commun (patient + infirmière) ──────────────────────────────────────────

/// Colonnes projetées d'une `visit_request` dans les réponses API.
pub(crate) const VISIT_COLUMNS: &str = "id, nurse_id, status, requested_acts, address, \
     patient_display_name, notes, estimated_price_cents, requested_at, offered_at, \
     accepted_at, en_route_at, arrived_at, done_at, cancelled_at";

/// Mêmes colonnes, pour les endpoints PATIENT (#6506) : ajoute le nom affiché
/// de l'infirmière assignée via `visit_nurse_display_name` (SECURITY DEFINER,
/// 0253), qui contourne le filtre `is_listed` de la RLS `nurse` — le patient
/// doit voir qui vient chez lui même si l'infirmière n'est pas dans
/// l'annuaire public. Constante séparée de `VISIT_COLUMNS` (repris tel quel
/// par `nurse/visits.rs`, qui préfixe chaque colonne par `vr.` pour sa
/// jointure — un appel de fonction ne se préfixe pas de cette façon).
pub(crate) const VISIT_COLUMNS_FOR_PATIENT: &str = "id, nurse_id, \
     visit_nurse_display_name(nurse_id) AS nurse_display_name, status, requested_acts, address, \
     patient_display_name, notes, estimated_price_cents, requested_at, offered_at, \
     accepted_at, en_route_at, arrived_at, done_at, cancelled_at";

/// Une demande de visite dans les réponses API.
#[derive(Serialize)]
pub struct VisitDto {
    pub id: Uuid,
    pub nurse_id: Option<Uuid>,
    /// #6506 : nom affiché de l'infirmière assignée, dès qu'elle a accepté
    /// (symétrique de `patient_display_name`, déjà vu côté infirmière).
    pub nurse_display_name: Option<String>,
    pub status: String,
    pub requested_acts: Vec<String>,
    pub address: serde_json::Value,
    pub patient_display_name: String,
    pub notes: Option<String>,
    /// Prix estimé à la création (#6117), figé même si le barème change ensuite.
    pub estimated_price_cents: i32,
    pub requested_at: String,
    pub offered_at: Option<String>,
    pub accepted_at: Option<String>,
    pub en_route_at: Option<String>,
    pub arrived_at: Option<String>,
    pub done_at: Option<String>,
    pub cancelled_at: Option<String>,
}

fn opt_rfc3339(v: Option<chrono::DateTime<chrono::Utc>>) -> Option<String> {
    v.map(|d| d.to_rfc3339())
}

pub(crate) fn visit_from_row(row: &PgRow) -> Result<VisitDto, AppError> {
    Ok(VisitDto {
        id: row.try_get("id").map_err(|_| AppError::Internal)?,
        nurse_id: row.try_get("nurse_id").map_err(|_| AppError::Internal)?,
        // Absente des requêtes côté infirmière (`VISIT_COLUMNS`, sans le join
        // patient) : `unwrap_or(None)` plutôt que `?` pour rester compatible
        // avec les deux constantes de colonnes.
        nurse_display_name: row.try_get("nurse_display_name").unwrap_or(None),
        status: row.try_get("status").map_err(|_| AppError::Internal)?,
        requested_acts: row
            .try_get("requested_acts")
            .map_err(|_| AppError::Internal)?,
        address: row.try_get("address").map_err(|_| AppError::Internal)?,
        patient_display_name: row
            .try_get("patient_display_name")
            .map_err(|_| AppError::Internal)?,
        notes: row.try_get("notes").map_err(|_| AppError::Internal)?,
        estimated_price_cents: row
            .try_get("estimated_price_cents")
            .map_err(|_| AppError::Internal)?,
        requested_at: row
            .try_get::<chrono::DateTime<chrono::Utc>, _>("requested_at")
            .map_err(|_| AppError::Internal)?
            .to_rfc3339(),
        offered_at: opt_rfc3339(row.try_get("offered_at").map_err(|_| AppError::Internal)?),
        accepted_at: opt_rfc3339(row.try_get("accepted_at").map_err(|_| AppError::Internal)?),
        en_route_at: opt_rfc3339(row.try_get("en_route_at").map_err(|_| AppError::Internal)?),
        arrived_at: opt_rfc3339(row.try_get("arrived_at").map_err(|_| AppError::Internal)?),
        done_at: opt_rfc3339(row.try_get("done_at").map_err(|_| AppError::Internal)?),
        cancelled_at: opt_rfc3339(
            row.try_get("cancelled_at")
                .map_err(|_| AppError::Internal)?,
        ),
    })
}

// ── Créer une demande (+ fan-out) ──────────────────────────────────────────────

/// Corps de `POST /v1/account/visit-requests`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreateVisitBody {
    pub lat: f64,
    pub lng: f64,
    pub address: serde_json::Value,
    pub requested_acts: Vec<String>,
    /// #8029 : conservé pour compat avec les apps déjà en prod qui postent
    /// encore ce champ, mais ignoré — un champ client n'est jamais une
    /// garantie de confidentialité (#6883 ne protégeait que l'app officielle).
    /// Le nom affiché est recalculé côté serveur, cf. `patient_account_minimized_name`.
    #[serde(default)]
    #[allow(dead_code)] // reçu puis ignoré, cf. commentaire ci-dessus (#8029)
    pub patient_display_name: Option<String>,
    pub notes: Option<String>,
}

/// `POST /v1/account/visit-requests` — crée une demande géolocalisée puis
/// fan-out les offres aux infirmières proches en ligne. 201 + la demande.
pub async fn create_visit_request(
    State(state): State<AppState>,
    Extension(hub): Extension<Arc<WsHub>>,
    Extension(dispatcher): Extension<Arc<dyn JobDispatcher>>,
    claims: PatientAccountClaims,
    Json(body): Json<CreateVisitBody>,
) -> Result<(StatusCode, Json<VisitDto>), AppError> {
    // Validation : au moins un acte, tous connus, et pas plus que le
    // catalogue n'en compte DISTINCTS (#7663 : 200 entrées passaient en 201 ;
    // #9085 : un doublon passait aussi la validation et était stocké tel
    // quel alors que la tarification le dédupliquait déjà en silence).
    let requested_acts = validate_and_dedupe_acts(&body.requested_acts)?;
    // #7027 : `address` doit être un objet JSON (les apps le parsent en
    // `Map<String, dynamic>`) — un scalaire/tableau accepté ici serait
    // re-servi tel quel par les GET et ferait planter le cast côté client.
    if !body.address.is_object() {
        return Err(AppError::ValidationError);
    }
    // #8768 : `address` est un `Value` libre persisté en JSONB — `is_object`
    // ne couvre pas le contenu imbriqué (#4809), un octet NUL dans n'importe
    // quelle clé ne faisait échouer que le `bind()` Postgres plus bas → 500.
    crate::text_validation::reject_nul_byte_in_json(&body.address)?;
    // #6839 : un objet vide (ou aux champs vides) passait le simple
    // `is_object` ci-dessus et partait tel quel en fan-out — l'infirmière
    // acceptait une visite sans destination exploitable. `line1` identifie
    // la porte à trouver ; `city`/`postal_code` la localisent — l'un des deux
    // suffit (même doctrine que `address_geo::extract_postal_code`, qui ne
    // s'appuie que sur `postal_code`).
    let has_non_empty = |field: &str| {
        body.address
            .get(field)
            .and_then(serde_json::Value::as_str)
            .is_some_and(|s| !s.trim().is_empty())
    };
    if !has_non_empty("line1") || !(has_non_empty("city") || has_non_empty("postal_code")) {
        return Err(AppError::ValidationError);
    }
    // #7228 : coordonnées géographiquement impossibles (hors [-90,90] / [-180,180])
    // acceptées telle quelles → aucun fan-out ne trouve jamais de candidat.
    if !(-90.0..=90.0).contains(&body.lat) || !(-180.0..=180.0).contains(&body.lng) {
        return Err(AppError::ValidationError);
    }
    // #7430 : le fan-out ne matche que sur `lat`/`lng` (GPS de l'appareil) alors
    // que l'infirmière ne voit que `address` (saisie patient) — un couple
    // manifestement incohérent (ex. GPS à Lyon, adresse à Paris) enverrait une
    // infirmière à des centaines de km de la vraie visite.
    if super::address_geo::is_manifestly_inconsistent(body.lat, body.lng, &body.address) {
        return Err(AppError::ValidationError);
    }
    // #8200 : sans GPS réel (repli (0,0) de l'app, géolocalisation refusée),
    // stocker/matcher sur l'adresse plutôt que sur un point au large du golfe
    // de Guinée — sinon le fan-out ci-dessous ne trouve jamais aucune
    // infirmière (la demande reste muette en "requested").
    let (geo_lat, geo_lng) =
        super::address_geo::resolve_visit_geo(body.lat, body.lng, &body.address);
    // #7663 : `notes` n'avait pas de borne haute — un patient pouvait
    // ensevelir l'écran « Offres » de l'infirmière (et son bouton
    // « Accepter ») sous des dizaines de milliers de caractères reservis tels
    // quels par `GET /v1/nurse/offers`.
    if let Some(notes) = &body.notes {
        crate::text_validation::reject_nul_byte(notes)?;
        crate::text_validation::validate_max_len(notes, MAX_NOTES_LEN)?;
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;
    sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Prix affiché au patient (#6117) : même barème qu'à l'estimation
    // (`pricing::estimate_price_cents`), figé sur la demande dès la création.
    let estimated_price_cents = pricing::estimate_price_cents(&requested_acts);

    // Insert 'requested' (RLS visit_request_patient_insert). Doublon actif → 409.
    // #8029 : `patient_display_name` n'est PLUS pris du client (champ libre,
    // défait n'importe quel minimiseur appliqué côté app — #6883 ne protégeait
    // que l'app officielle) — recalculé ici via `patient_account_minimized_name`
    // (SECURITY DEFINER, migration 0310), même fonction que #6891 pour la
    // messagerie pharmacie. `COALESCE(..., 'Patient')` : filet si le profil
    // n'a pas encore de prénom renseigné (même repli que `list_pharmacy_conversations`).
    let row = sqlx::query(&format!(
        "INSERT INTO visit_request \
         (patient_account_id, visit_geo, address, requested_acts, patient_display_name, notes, \
          estimated_price_cents) \
         VALUES ($1, ST_SetSRID(ST_MakePoint($3, $2), 4326)::geography, $4, $5, \
                 COALESCE(patient_account_minimized_name($1), 'Patient'), $6, $7) \
         RETURNING {VISIT_COLUMNS_FOR_PATIENT}",
    ))
    .bind(claims.account_id) // $1
    .bind(geo_lat) // $2
    .bind(geo_lng) // $3
    .bind(&body.address) // $4
    .bind(&requested_acts) // $5
    .bind(&body.notes) // $6
    .bind(estimated_price_cents) // $7
    .fetch_one(&mut *tx)
    .await
    .map_err(|e| match &e {
        // #5724 : violation de l'index unique partiel 0234 (une seule
        // demande active à la fois) — pas AppError::Conflict, dont le JSON
        // est câblé en dur sur "verification_pending" (même piège que
        // #3828, corrigé côté cabinet_secretariats.rs).
        sqlx::Error::Database(db) if db.code().as_deref() == Some("23505") => {
            AppError::VisitRequestAlreadyActive
        }
        _ => AppError::Internal,
    })?;
    let visit = visit_from_row(&row)?;
    let request_id = visit.id;

    // Matching : infirmières en ligne dont le rayon couvre le point de visite,
    // triées par proximité (annuaire public lisible sous GUC patient).
    let nurse_rows = sqlx::query(
        "SELECT id FROM nurse \
         WHERE is_online AND is_listed AND deleted_at IS NULL AND geo IS NOT NULL \
           AND ST_DWithin(geo, ST_SetSRID(ST_MakePoint($2, $1), 4326)::geography, service_radius_m) \
         ORDER BY ST_Distance(geo, ST_SetSRID(ST_MakePoint($2, $1), 4326)::geography) ASC \
         LIMIT $3",
    )
    .bind(geo_lat) // $1
    .bind(geo_lng) // $2
    .bind(MAX_OFFER_NURSES) // $3
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    let nurse_ids: Vec<Uuid> = nurse_rows
        .iter()
        .map(|r| r.try_get("id").map_err(|_| AppError::Internal))
        .collect::<Result<_, _>>()?;

    // Fan-out (SECURITY DEFINER : insère les offres + passe la demande à 'offered').
    let mut nurse_notifs: Vec<(Uuid, Uuid)> = Vec::new();
    if !nurse_ids.is_empty() {
        sqlx::query("SELECT offer_visit_to_nurses($1, $2, interval '5 minutes')")
            .bind(request_id)
            .bind(&nurse_ids)
            .execute(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;
        for nurse_id in &nurse_ids {
            let staff = notify::notify_nurse_staff(
                &mut tx,
                *nurse_id,
                "visit_offer",
                "Nouvelle demande de visite proche",
                serde_json::json!({ "visit_request_id": request_id }),
            )
            .await?;
            nurse_notifs.extend(staff);
        }
    }

    // Re-lit la ligne réellement persistée : `offer_visit_to_nurses` (SECURITY
    // DEFINER) pose `status` ET `offered_at` côté SQL, donc `visit` (issu du
    // RETURNING de l'INSERT, avant fan-out) est périmé sur ces deux colonnes.
    let out = if nurse_ids.is_empty() {
        visit
    } else {
        let row = sqlx::query(&format!(
            "SELECT {VISIT_COLUMNS_FOR_PATIENT} FROM visit_request WHERE id = $1",
        ))
        .bind(request_id)
        .fetch_one(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
        visit_from_row(&row)?
    };

    tx.commit().await.map_err(|_| AppError::Internal)?;

    // Push + WS après commit (fire-and-forget).
    for (app_user_id, notification_id) in nurse_notifs {
        dispatcher.enqueue_push_notification(app_user_id, notification_id);
    }
    for nurse_id in &nurse_ids {
        hub.publish_named(
            &format!("nurse_offers:{nurse_id}"),
            notify::order_event(&format!("nurse_offers:{nurse_id}"), request_id, "offered"),
        );
    }

    tracing::info!(visit_request_id = %request_id, offers = nurse_ids.len(), "visit request created");
    Ok((StatusCode::CREATED, Json(out)))
}

// ── Lister / détail / annuler (patient) ────────────────────────────────────────

/// Pagination cursor de `page.next_cursor` (même schéma que
/// `list_account_prescriptions`, `api/src/prescriptions.rs`) : encode
/// `(requested_at, id)`.
#[derive(Serialize)]
pub struct AccountVisitRequestsPageInfo {
    pub next_cursor: Option<String>,
    pub limit: i64,
}

/// Réponse de `GET /v1/account/visit-requests`.
#[derive(Serialize)]
pub struct AccountVisitRequestsResponse {
    pub data: Vec<VisitDto>,
    pub page: AccountVisitRequestsPageInfo,
}

#[derive(Deserialize)]
pub struct ListAccountVisitRequestsQuery {
    pub limit: Option<i64>,
    pub cursor: Option<String>,
    pub status: Option<String>,
}

fn encode_visit_requests_cursor(requested_at: chrono::DateTime<chrono::Utc>, id: Uuid) -> String {
    format!("{}|{}", requested_at.timestamp_micros(), id)
}

fn decode_visit_requests_cursor(s: &str) -> Option<(chrono::DateTime<chrono::Utc>, Uuid)> {
    let (micros_str, id_str) = s.split_once('|')?;
    let micros: i64 = micros_str.parse().ok()?;
    let dt = chrono::DateTime::from_timestamp_micros(micros)?;
    let id = Uuid::parse_str(id_str).ok()?;
    Some((dt, id))
}

/// `GET /v1/account/visit-requests` — demandes du patient courant (récentes
/// d'abord). Paginée par curseur (`limit`/`cursor`, même schéma que
/// `list_account_prescriptions`, #6855) : avant, `LIMIT 50` était figé en dur
/// et `limit` accepté sans effet, rendant l'historique au-delà du 50e
/// définitivement inatteignable par l'API.
pub async fn list_account_visit_requests(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Query(params): Query<ListAccountVisitRequestsQuery>,
) -> Result<Json<AccountVisitRequestsResponse>, AppError> {
    // Défaut à 50 (comportement historique du `LIMIT 50` en dur) pour ne pas
    // régresser les clients existants qui n'envoient pas `limit` — la
    // pagination par curseur permet désormais d'aller au-delà.
    let limit: i64 = params.limit.unwrap_or(50).clamp(1, 100);
    let cursor = match params.cursor.as_deref() {
        Some(s) => Some(decode_visit_requests_cursor(s).ok_or(AppError::ValidationError)?),
        None => None,
    };
    // `?status=` (#8884) : valeur hors de `VALID_STATUSES` → 422, pas
    // silencieusement ignorée — avant ce fix, le champ n'existait même pas
    // sur `ListAccountVisitRequestsQuery` et toute valeur passait inaperçue.
    if let Some(ref status) = params.status {
        if !VALID_STATUSES.contains(&status.as_str()) {
            return Err(AppError::ValidationError);
        }
    }
    let fetch_limit = limit + 1;

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;
    sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let cursor_clause = if cursor.is_some() {
        " AND (requested_at < $4 OR (requested_at = $4 AND id < $5))"
    } else {
        ""
    };

    let sql = format!(
        "SELECT {VISIT_COLUMNS_FOR_PATIENT} FROM visit_request \
         WHERE patient_account_id = $1 AND ($3::text IS NULL OR status = $3)\
         {cursor_clause} \
         ORDER BY requested_at DESC, id DESC LIMIT $2",
    );

    let rows = match cursor {
        Some((cursor_at, cursor_id)) => sqlx::query(&sql)
            .bind(claims.account_id)
            .bind(fetch_limit)
            .bind(params.status.as_deref())
            .bind(cursor_at)
            .bind(cursor_id)
            .fetch_all(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?,
        None => sqlx::query(&sql)
            .bind(claims.account_id)
            .bind(fetch_limit)
            .bind(params.status.as_deref())
            .fetch_all(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?,
    };
    tx.commit().await.map_err(|_| AppError::Internal)?;

    let has_more = rows.len() > limit as usize;
    let visible = if has_more {
        &rows[..limit as usize]
    } else {
        &rows[..]
    };

    let next_cursor = match visible.last() {
        Some(row) if has_more => {
            let requested_at: chrono::DateTime<chrono::Utc> = row
                .try_get("requested_at")
                .map_err(|_| AppError::Internal)?;
            let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
            Some(encode_visit_requests_cursor(requested_at, id))
        }
        _ => None,
    };

    let data = visible
        .iter()
        .map(visit_from_row)
        .collect::<Result<Vec<_>, _>>()?;
    Ok(Json(AccountVisitRequestsResponse {
        data,
        page: AccountVisitRequestsPageInfo { next_cursor, limit },
    }))
}

/// `GET /v1/account/visit-requests/:id` — détail d'une demande du patient.
pub async fn get_account_visit_request(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Path(id): Path<Uuid>,
) -> Result<Json<VisitDto>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;
    sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(&format!(
        "SELECT {VISIT_COLUMNS_FOR_PATIENT} FROM visit_request WHERE id = $1",
    ))
    .bind(id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    tx.commit().await.map_err(|_| AppError::Internal)?;

    Ok(Json(visit_from_row(&row.ok_or(AppError::NotFound)?)?))
}

/// `POST /v1/account/visit-requests/:id/cancel` — le patient annule sa demande
/// (RLS `visit_request_patient_cancel` : interdit d'annuler un état terminal).
///
/// #7734 : `arrived` est exclu des statuts annulables. Une fois l'infirmière
/// sur place, la seule sortie légitime est `done` côté infirmière — l'annuler
/// à ce stade la privait de tout moyen de clôturer la visite qu'elle venait de
/// réaliser (`done` → 409, visite absente de `GET /v1/nurse/visits`).
///
/// #8502 : si l'infirmière ne poste jamais `done` (oubli, app fermée,
/// batterie vide...), `arrived` n'avait alors plus AUCUNE sortie — ni
/// annulation patient (exclue ci-dessus), ni balai serveur. Couvert par
/// `expire_stale_arrived_visits` (migration 0325, appelé depuis le même
/// worker périodique que `expire_stale_visit_offers`/
/// `expire_stale_visit_requests`, `api/src/visit_offer_expiry.rs`) : clôture
/// automatiquement la visite passé un délai depuis `arrived_at`.
pub async fn cancel_account_visit_request(
    State(state): State<AppState>,
    Extension(hub): Extension<Arc<WsHub>>,
    Extension(dispatcher): Extension<Arc<dyn JobDispatcher>>,
    claims: PatientAccountClaims,
    Path(id): Path<Uuid>,
) -> Result<Json<VisitDto>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;
    sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(&format!(
        "UPDATE visit_request \
         SET status = 'cancelled', cancelled_at = now(), updated_at = now() \
         WHERE id = $1 AND status IN ('requested','offered','accepted','en_route') \
         RETURNING {VISIT_COLUMNS_FOR_PATIENT}",
    ))
    .bind(id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let Some(row) = row else {
        let exists = sqlx::query("SELECT 1 FROM visit_request WHERE id = $1")
            .bind(id)
            .fetch_optional(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;
        tx.rollback().await.ok();
        return Err(if exists.is_none() {
            AppError::NotFound
        } else {
            AppError::InvalidStatus
        });
    };
    let visit = visit_from_row(&row)?;

    // Prévient l'infirmière assignée (le cas échéant) : elle est peut-être déjà
    // en route, l'annulation est l'événement le plus critique du cycle côté
    // infirmière (#7025, doublon #6974 — symétrique de `notify_nurse_staff` dans
    // `create_visit_request` / `visit_offer_expiry::apply_settlement`).
    let mut nurse_notifs: Vec<(Uuid, Uuid)> = Vec::new();
    if let Some(nurse_id) = visit.nurse_id {
        nurse_notifs = notify::notify_nurse_staff(
            &mut tx,
            nurse_id,
            "visit_cancelled",
            "Visite annulée par le patient",
            serde_json::json!({ "visit_request_id": visit.id }),
        )
        .await?;
    }
    tx.commit().await.map_err(|_| AppError::Internal)?;

    // Push + WS après commit (fire-and-forget).
    for (app_user_id, notification_id) in nurse_notifs {
        dispatcher.enqueue_push_notification(app_user_id, notification_id);
    }
    if let Some(nurse_id) = visit.nurse_id {
        hub.publish_named(
            &format!("nurse_visits:{nurse_id}"),
            notify::order_event(&format!("nurse_visits:{nurse_id}"), visit.id, "cancelled"),
        );
    }
    Ok(Json(visit))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_empty_acts() {
        assert!(validate_and_dedupe_acts(&[]).is_err());
    }

    #[test]
    fn rejects_unknown_act() {
        let acts = vec!["acte_inconnu".to_string()];
        assert!(validate_and_dedupe_acts(&acts).is_err());
    }

    #[test]
    fn dedupes_while_preserving_first_occurrence_order() {
        let acts = vec![
            "injection".to_string(),
            "pansement".to_string(),
            "injection".to_string(),
        ];
        assert_eq!(
            validate_and_dedupe_acts(&acts).unwrap(),
            vec!["injection".to_string(), "pansement".to_string()]
        );
    }

    /// #9085 : 6 copies du même acte connu ne doivent plus passer la
    /// validation comme 6 actes distincts — la borne de taille porte
    /// désormais sur les valeurs dédupliquées.
    #[test]
    fn six_copies_of_the_same_act_dedupe_to_one() {
        let acts = vec!["injection".to_string(); 6];
        assert_eq!(
            validate_and_dedupe_acts(&acts).unwrap(),
            vec!["injection".to_string()]
        );
    }

    #[test]
    fn accepts_all_distinct_known_acts() {
        let acts: Vec<String> = ALLOWED_ACTS.iter().map(|a| a.to_string()).collect();
        assert_eq!(validate_and_dedupe_acts(&acts).unwrap(), acts);
    }
}
