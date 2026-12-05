//! Handlers bons de travaux prothétiques (#4148), sur `lab_work_order`
//! (migration 0193, #4147) :
//! - `GET/POST /v1/cabinet/lab-work-orders`
//! - `GET /v1/cabinet/lab-work-orders/today` (#7208)
//! - `PATCH /v1/cabinet/lab-work-orders/:id`
//! - `POST /v1/cabinet/lab-work-orders/:id/relaunch` (#8694)
//!
//! `ProPractitionerClaims` (pas `ProSecretaryPlusClaims`) : le suivi
//! prothétique engage le praticien (choix du laboratoire, validation de
//! l'essayage/pose), même pattern que `prescriptions.rs`.

use axum::{
    extract::{Path, Query, State},
    http::StatusCode,
    Json,
};
use serde::{Deserialize, Serialize};
use sqlx::Row;
use uuid::Uuid;

use crate::{
    auth::{AppError, ProPractitionerClaims},
    notify, AppState,
};

/// Vérifie que le praticien appelant a eu au moins un `appointment` avec le
/// patient dans ce cabinet (403 sinon). Même garde §14 que
/// `prescriptions.rs`/`treatment_plans.rs`/`treatment_phases.rs` (#4414 :
/// absente ici malgré l'en-tête de module revendiquant le pattern de
/// `prescriptions.rs` — bons de travaux prothétiques accessibles/modifiables
/// pour tout praticien du cabinet même sans relation de soin avec le
/// patient). Appelant responsable du 404 patient/bon-inexistant en amont.
async fn ensure_care_relationship(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    patient_id: Uuid,
    cabinet_id: Uuid,
    user_id: Uuid,
) -> Result<(), AppError> {
    let has_appointment = sqlx::query(
        "SELECT 1 FROM appointment a \
         JOIN practitioner p ON p.id = a.practitioner_id \
         WHERE a.patient_id = $1 AND a.cabinet_id = $2 \
           AND p.user_id = $3 AND a.deleted_at IS NULL",
    )
    .bind(patient_id)
    .bind(cabinet_id)
    .bind(user_id)
    .fetch_optional(&mut **tx)
    .await
    .map_err(|_| AppError::Internal)?;

    if has_appointment.is_none() {
        return Err(AppError::Forbidden);
    }

    Ok(())
}

/// Ordre de progression légal — une transition n'est autorisée que vers un
/// statut de rang STRICTEMENT supérieur (retour arrière interdit, cf. #4148 :
/// `sent → returned` autorisé (saute `try_in`), `fitted → sent` refusé).
///
/// `in_progress`/`shipped`/`received` (migration 0274, #7209) s'intercalent
/// AVANT `try_in` : ce sont les étapes de fabrication/transit chez le
/// laboratoire, toutes antérieures à l'arrivée physique de la prothèse au
/// cabinet. `returned`/`fitted` restent de rang supérieur à `received` — un
/// bon suivant l'ancien cycle (`sent → returned` direct, sans passer par
/// `shipped`/`received`) est donc traité comme « déjà arrivé », ce qui est
/// cohérent avec la notification #4165 déclenchée sur `returned`. Utilisé par
/// `patient_alerts::prosthesis_not_received_alert` (#7208) pour décider si
/// une prothèse est « non reçue » à J-1 du RDV de pose.
pub(crate) const STATUS_ORDER: [&str; 7] = [
    "sent",
    "in_progress",
    "shipped",
    "received",
    "try_in",
    "returned",
    "fitted",
];

pub(crate) fn is_forward_transition(current: &str, target: &str) -> bool {
    let (Some(from), Some(to)) = (
        STATUS_ORDER.iter().position(|s| *s == current),
        STATUS_ORDER.iter().position(|s| *s == target),
    ) else {
        return false;
    };
    to > from
}

/// Rang d'un statut dans [`STATUS_ORDER`] — `None` si inconnu. Utilisé par
/// `patient_alerts::get_patient_alerts` (#7208) pour comparer un statut à
/// `received` sans dupliquer l'énumération.
pub(crate) fn status_rank(status: &str) -> Option<usize> {
    STATUS_ORDER.iter().position(|s| *s == status)
}

// ── GET/POST /v1/cabinet/lab-work-orders ─────────────────────────────────────

/// Un bon de travail prothétique.
#[derive(Serialize)]
pub struct LabWorkOrderDto {
    pub id: Uuid,
    pub patient_id: Uuid,
    /// `patient.first_name || ' ' || patient.last_name` (#5058, point 1 de la
    /// maquette design-v2 : titre de carte, remplace `lab_name`).
    pub patient_display_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub quote_item_id: Option<Uuid>,
    /// `quote_item.tooth` (#5058) — absent si le bon n'est pas rattaché à une
    /// ligne de devis.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tooth_fdi: Option<String>,
    /// `quote_item.label` (#5058) — absent si le bon n'est pas rattaché à une
    /// ligne de devis.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub work_nature: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub appointment_id: Option<Uuid>,
    pub lab_name: String,
    pub purchase_price_cents: i32,
    pub status: String,
    pub sent_at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expected_return_at: Option<String>,
    /// Date de pose (transition vers `fitted`, migration 0314, #6878) —
    /// absente pour un bon pas encore posé. Permet au front de bornir le
    /// compteur de la colonne "Posé" aux 30 derniers jours et d'afficher
    /// « Posé le … » plutôt que la date d'envoi (`sent_at`).
    #[serde(skip_serializing_if = "Option::is_none")]
    pub fitted_at: Option<String>,
    /// Dernière relance manuelle du labo (migration 0327, #8694) — absente
    /// si le bon n'a jamais été relancé.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub relaunched_at: Option<String>,
}

/// Paramètres de `GET /v1/cabinet/lab-work-orders`.
#[derive(Deserialize)]
pub struct ListLabWorkOrdersQuery {
    /// `?status=` (#8884) : valeur hors de [`STATUS_ORDER`] → 422, pas
    /// silencieusement ignorée — avant ce fix, le handler n'avait même pas
    /// d'extracteur `Query` et toute valeur passait inaperçue.
    pub status: Option<String>,
    /// `limit` (défaut 200, max 500) et `offset` bornent le résultat (#8908 :
    /// avant, l'endpoint renvoyait tous les bons du cabinet en tableau nu,
    /// sans aucune borne). Même doctrine que
    /// `cabinet_quotes::ListCabinetQuotesQuery` (#3521).
    pub limit: Option<i64>,
    pub offset: Option<i64>,
    /// Capté uniquement pour rejeter explicitement `?page` (#8908 : pagine
    /// via `limit`/`offset`, pas `page` — jumeau de la garde posée sur
    /// `cabinet_quotes`/`cabinet/appointments`, #8816/#8822/#8830).
    pub page: Option<String>,
    /// Idem pour `?per_page` (#8908).
    pub per_page: Option<String>,
    /// Idem pour `?perPage` (#8908).
    #[serde(rename = "perPage")]
    pub per_page_camel: Option<String>,
    /// Idem pour `?pageSize` (#8908).
    #[serde(rename = "pageSize")]
    pub page_size: Option<String>,
}

/// `GET /v1/cabinet/lab-work-orders[?status=][?limit=][?offset=]` — liste les
/// bons du cabinet, du plus récent au plus ancien.
///
/// `?page`/`?per_page`/`?perPage`/`?pageSize` sont refusés explicitement
/// (`400 unsupported_pagination_param`, #8908 : avant, ces cinq paramètres de
/// pagination (`limit`/`page`/`offset` compris) étaient tous avalés en
/// silence et l'endpoint rendait systématiquement la liste entière).
pub async fn list_lab_work_orders(
    State(state): State<AppState>,
    claims: ProPractitionerClaims,
    Query(params): Query<ListLabWorkOrdersQuery>,
) -> Result<Json<Vec<LabWorkOrderDto>>, AppError> {
    if params.page.is_some() {
        return Err(AppError::UnsupportedPageParam("page", "offset"));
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
    if let Some(ref status) = params.status {
        if !STATUS_ORDER.contains(&status.as_str()) {
            return Err(AppError::ValidationError);
        }
    }
    let limit: i64 = params.limit.unwrap_or(200).clamp(1, 500);
    let offset: i64 = params.offset.unwrap_or(0).max(0);

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // #6673 : le correctif #4414 n'avait ajouté la garde §14 que sur le PATCH
    // (via `ensure_care_relationship`) — la liste remontait les bons de tout
    // le cabinet sans filtrer sur la relation de soin du praticien appelant.
    let rows = sqlx::query(
        "SELECT lwo.id, lwo.patient_id, \
         p.first_name || ' ' || p.last_name AS patient_display_name, \
         lwo.quote_item_id, qi.tooth AS tooth_fdi, qi.label AS work_nature, \
         lwo.appointment_id, lwo.lab_name, \
         lwo.purchase_price_cents, lwo.status, lwo.sent_at, lwo.expected_return_at, \
         lwo.fitted_at, lwo.relaunched_at \
         FROM lab_work_order lwo \
         JOIN patient p ON p.id = lwo.patient_id \
         LEFT JOIN quote_item qi ON qi.id = lwo.quote_item_id \
         WHERE lwo.cabinet_id = $1 \
           AND ($3::text IS NULL OR lwo.status = $3) \
           AND EXISTS ( \
             SELECT 1 FROM appointment a \
             JOIN practitioner pr ON pr.id = a.practitioner_id \
             WHERE a.patient_id = lwo.patient_id AND a.cabinet_id = $1 \
               AND pr.user_id = $2 AND a.deleted_at IS NULL \
           ) \
         ORDER BY lwo.sent_at DESC \
         LIMIT $4 OFFSET $5",
    )
    .bind(claims.cabinet_id)
    .bind(claims.sub)
    .bind(params.status.as_deref())
    .bind(limit)
    .bind(offset)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let mut orders = Vec::with_capacity(rows.len());
    for row in &rows {
        let sent_at: chrono::DateTime<chrono::Utc> =
            row.try_get("sent_at").map_err(|_| AppError::Internal)?;
        let expected_return_at: Option<chrono::DateTime<chrono::Utc>> = row
            .try_get("expected_return_at")
            .map_err(|_| AppError::Internal)?;
        let fitted_at: Option<chrono::DateTime<chrono::Utc>> =
            row.try_get("fitted_at").map_err(|_| AppError::Internal)?;
        let relaunched_at: Option<chrono::DateTime<chrono::Utc>> = row
            .try_get("relaunched_at")
            .map_err(|_| AppError::Internal)?;
        orders.push(LabWorkOrderDto {
            id: row.try_get("id").map_err(|_| AppError::Internal)?,
            patient_id: row.try_get("patient_id").map_err(|_| AppError::Internal)?,
            patient_display_name: row
                .try_get("patient_display_name")
                .map_err(|_| AppError::Internal)?,
            quote_item_id: row
                .try_get("quote_item_id")
                .map_err(|_| AppError::Internal)?,
            tooth_fdi: row.try_get("tooth_fdi").map_err(|_| AppError::Internal)?,
            work_nature: row.try_get("work_nature").map_err(|_| AppError::Internal)?,
            appointment_id: row
                .try_get("appointment_id")
                .map_err(|_| AppError::Internal)?,
            lab_name: row.try_get("lab_name").map_err(|_| AppError::Internal)?,
            purchase_price_cents: row
                .try_get("purchase_price_cents")
                .map_err(|_| AppError::Internal)?,
            status: row.try_get("status").map_err(|_| AppError::Internal)?,
            sent_at: sent_at.to_rfc3339(),
            expected_return_at: expected_return_at.map(|d| d.to_rfc3339()),
            fitted_at: fitted_at.map(|d| d.to_rfc3339()),
            relaunched_at: relaunched_at.map(|d| d.to_rfc3339()),
        });
    }

    Ok(Json(orders))
}

/// Body de `POST /v1/cabinet/lab-work-orders`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreateLabWorkOrderBody {
    pub patient_id: Uuid,
    pub quote_item_id: Option<Uuid>,
    pub appointment_id: Option<Uuid>,
    pub lab_name: String,
    pub purchase_price_cents: i32,
    /// Ligne de `lab_price_list` (#7165) utilisée pour pré-remplir
    /// `purchase_price_cents` côté client (#7164, DP-F19.b) — le prix reste
    /// saisi explicitement dans `purchase_price_cents` (modifiable avant
    /// envoi, ex. tarif négocié ponctuel), ce champ ne sert qu'à tracer la
    /// ligne de grille utilisée pour la valorisation auto/marge
    /// (`cabinet_stats::get_cabinet_lab_stats`).
    #[serde(default)]
    pub price_list_item_id: Option<Uuid>,
    /// Date attendue de retour du labo (RFC3339), affichée/triée par le
    /// front (`expectedReturnAt`) et seule donnée permettant de distinguer
    /// un bon en retard d'un bon à venir (#6911 — absente du body jusqu'ici,
    /// 422 systématique si un client tentait de la fournir).
    #[serde(default)]
    pub expected_return_at: Option<String>,
}

/// Réponse de `POST /v1/cabinet/lab-work-orders`.
#[derive(Serialize)]
pub struct CreateLabWorkOrderResponse {
    pub order_id: Uuid,
}

/// Borne haute de `lab_name` (#8776 — aucune borne jusqu'ici, 200 008
/// caractères acceptés et re-servis tels quels). Même ordre de grandeur que
/// `compliance::MAX_LAB_NAME_LEN`/`MAX_LABEL_LEN`.
const MAX_LAB_NAME_LEN: usize = 200;

/// `POST /v1/cabinet/lab-work-orders` — crée un bon de travail (statut
/// `sent` par défaut).
///
/// `lab_name` non vide et ≤ [`MAX_LAB_NAME_LEN`], `0 <= purchase_price_cents
/// <= lab_price_list::MAX_ITEM_PRICE_CENTS` → 422 sinon (déclaration du prix
/// d'achat obligatoire, #4147 ; borne haute #8495, même doctrine que la
/// grille tarifaire labo qui pré-remplit ce champ). `patient_id` (et
/// `quote_item_id`/`appointment_id` si fournis) doivent exister dans ce cabinet → 404 sinon
/// (FK composite (id, cabinet_id), migration 0193 — pré-vérifié pour ne pas
/// laisser remonter la contrainte en 500, cf. précédent `sterilization.rs`).
/// `quote_item_id`/`appointment_id` doivent en plus appartenir au **même**
/// `patient_id` que le bon → 404 sinon (#4353 — seul `cabinet_id` était
/// contrôlé, un RDV/devis d'un AUTRE patient du cabinet était accepté et
/// corrompait la traçabilité patient↔prothèse).
pub async fn create_lab_work_order(
    State(state): State<AppState>,
    claims: ProPractitionerClaims,
    Json(body): Json<CreateLabWorkOrderBody>,
) -> Result<(StatusCode, Json<CreateLabWorkOrderResponse>), AppError> {
    if body.lab_name.trim().is_empty()
        || body.purchase_price_cents < 0
        || body.purchase_price_cents > crate::lab_price_list::MAX_ITEM_PRICE_CENTS
    {
        return Err(AppError::ValidationError);
    }
    // #4600 : NUL byte non filtré → bind Postgres échoue, masqué en 500.
    crate::text_validation::reject_nul_byte(&body.lab_name)?;
    // #8776 : aucune borne haute → 200 008 caractères persistés et re-servis
    // tels quels à l'écran « Travaux labo ».
    crate::text_validation::validate_max_len(&body.lab_name, MAX_LAB_NAME_LEN)?;

    let expected_return_at: Option<chrono::DateTime<chrono::Utc>> =
        match body.expected_return_at.as_deref() {
            Some(s) => Some(
                chrono::DateTime::parse_from_rfc3339(s)
                    .map_err(|_| AppError::ValidationError)?
                    .with_timezone(&chrono::Utc),
            ),
            None => None,
        };
    // #8529 corrigeait la borne basse (0001) via `validate_due_date`, mais
    // celle-ci ne borne que le *format* (1900-9999) : l'an 9999 la
    // traversait toujours (#8572). `expected_return_at` est un horizon
    // métier (retour labo attendu), pas un horizon de format — on utilise
    // `validate_task_due_date`, deja branchee sur `cabinet_tasks.rs`.
    if let Some(expected_return_at) = expected_return_at {
        crate::text_validation::validate_task_due_date(expected_return_at.date_naive())?;
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let patient_exists = sqlx::query("SELECT 1 FROM patient WHERE id = $1 AND cabinet_id = $2")
        .bind(body.patient_id)
        .bind(claims.cabinet_id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
    if patient_exists.is_none() {
        return Err(AppError::NotFound);
    }

    // #4414 : garde §14 (relation de soin), absente jusqu'ici sur les bons
    // de travaux prothétiques alors que prescriptions.rs l'exige.
    ensure_care_relationship(&mut tx, body.patient_id, claims.cabinet_id, claims.sub).await?;

    // #4353 : quote_item n'a pas de patient_id direct (lien via quote_id ->
    // quote.patient_id) - jointure pour verifier que le devis appartient bien
    // au patient du bon, pas seulement au cabinet.
    if let Some(quote_item_id) = body.quote_item_id {
        let exists = sqlx::query(
            "SELECT 1 FROM quote_item qi \
             JOIN quote q ON q.id = qi.quote_id \
             WHERE qi.id = $1 AND qi.cabinet_id = $2 AND q.patient_id = $3",
        )
        .bind(quote_item_id)
        .bind(claims.cabinet_id)
        .bind(body.patient_id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
        if exists.is_none() {
            return Err(AppError::NotFound);
        }
    }

    // #4353 : un appointment_id d'un AUTRE patient du meme cabinet passait la
    // pre-verification (seul cabinet_id etait controle) - le bon persistait
    // avec un couple (patient A, RDV de B) incoherent, sans erreur.
    if let Some(appointment_id) = body.appointment_id {
        let exists = sqlx::query(
            "SELECT 1 FROM appointment WHERE id = $1 AND cabinet_id = $2 AND patient_id = $3",
        )
        .bind(appointment_id)
        .bind(claims.cabinet_id)
        .bind(body.patient_id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
        if exists.is_none() {
            return Err(AppError::NotFound);
        }
    }

    // #7164 : `price_list_item_id` (grille tarifaire, #7165) doit appartenir
    // à ce cabinet — même garde que `quote_item_id`/`appointment_id`
    // ci-dessus, sinon un id d'un autre cabinet passerait la FK composite
    // (id, cabinet_id) en 500 plutôt qu'en 404.
    if let Some(price_list_item_id) = body.price_list_item_id {
        let exists = sqlx::query("SELECT 1 FROM lab_price_list WHERE id = $1 AND cabinet_id = $2")
            .bind(price_list_item_id)
            .bind(claims.cabinet_id)
            .fetch_optional(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;
        if exists.is_none() {
            return Err(AppError::NotFound);
        }
    }

    let row = sqlx::query(
        "INSERT INTO lab_work_order \
         (cabinet_id, patient_id, quote_item_id, appointment_id, lab_name, \
          purchase_price_cents, price_list_item_id, expected_return_at) \
         VALUES ($1, $2, $3, $4, $5, $6, $7, $8) \
         RETURNING id",
    )
    .bind(claims.cabinet_id)
    .bind(body.patient_id)
    .bind(body.quote_item_id)
    .bind(body.appointment_id)
    .bind(body.lab_name.trim())
    .bind(body.purchase_price_cents)
    .bind(body.price_list_item_id)
    .bind(expected_return_at)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let order_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        order_id = %order_id,
        "lab work order created"
    );

    Ok((
        StatusCode::CREATED,
        Json(CreateLabWorkOrderResponse { order_id }),
    ))
}

// ── GET /v1/cabinet/lab-work-orders/today ────────────────────────────────────

/// Un bon de travail dont le RDV de pose (`lab_work_order.appointment_id`)
/// tombe aujourd'hui ou demain.
#[derive(Serialize)]
pub struct TodayLabWorkOrderDto {
    pub id: Uuid,
    pub patient_id: Uuid,
    pub patient_display_name: String,
    pub appointment_id: Uuid,
    pub appointment_starts_at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tooth_fdi: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub work_nature: Option<String>,
    pub lab_name: String,
    pub status: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub shipped_at: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub received_at: Option<String>,
}

/// `GET /v1/cabinet/lab-work-orders/today` — bons de travail dont le RDV de
/// pose est prévu aujourd'hui ou demain, triés par heure de RDV (#7208).
///
/// Sert la vue « prothèses du jour » du praticien et alimente le même besoin
/// que l'alerte `prosthesis_not_received` (`patient_alerts.rs`) : repérer
/// avant le RDV les bons dont la prothèse n'est pas encore arrivée. Même
/// garde §14 (relation de soin, #4414/#6673) que `list_lab_work_orders`.
/// Route statique enregistrée avant `/:id` (`routes/cr_prescriptions.rs`) —
/// priorité segment statique de `matchit`/axum, pas d'ordre à respecter.
pub async fn list_today_lab_work_orders(
    State(state): State<AppState>,
    claims: ProPractitionerClaims,
) -> Result<Json<Vec<TodayLabWorkOrderDto>>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let rows = sqlx::query(
        "SELECT lwo.id, lwo.patient_id, \
         p.first_name || ' ' || p.last_name AS patient_display_name, \
         lwo.appointment_id, a.starts_at AS appointment_starts_at, \
         qi.tooth AS tooth_fdi, qi.label AS work_nature, \
         lwo.lab_name, lwo.status, lwo.shipped_at, lwo.received_at \
         FROM lab_work_order lwo \
         JOIN appointment a ON a.id = lwo.appointment_id \
         JOIN patient p ON p.id = lwo.patient_id \
         LEFT JOIN quote_item qi ON qi.id = lwo.quote_item_id \
         WHERE lwo.cabinet_id = $1 \
           AND a.deleted_at IS NULL \
           AND a.status NOT IN ('cancelled', 'no_show') \
           AND a.starts_at >= date_trunc('day', now()) \
           AND a.starts_at <  date_trunc('day', now()) + interval '2 days' \
           AND EXISTS ( \
             SELECT 1 FROM appointment a2 \
             JOIN practitioner pr ON pr.id = a2.practitioner_id \
             WHERE a2.patient_id = lwo.patient_id AND a2.cabinet_id = $1 \
               AND pr.user_id = $2 AND a2.deleted_at IS NULL \
           ) \
         ORDER BY a.starts_at ASC",
    )
    .bind(claims.cabinet_id)
    .bind(claims.sub)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let mut orders = Vec::with_capacity(rows.len());
    for row in &rows {
        let appointment_starts_at: chrono::DateTime<chrono::Utc> = row
            .try_get("appointment_starts_at")
            .map_err(|_| AppError::Internal)?;
        let shipped_at: Option<chrono::DateTime<chrono::Utc>> =
            row.try_get("shipped_at").map_err(|_| AppError::Internal)?;
        let received_at: Option<chrono::DateTime<chrono::Utc>> =
            row.try_get("received_at").map_err(|_| AppError::Internal)?;
        orders.push(TodayLabWorkOrderDto {
            id: row.try_get("id").map_err(|_| AppError::Internal)?,
            patient_id: row.try_get("patient_id").map_err(|_| AppError::Internal)?,
            patient_display_name: row
                .try_get("patient_display_name")
                .map_err(|_| AppError::Internal)?,
            appointment_id: row
                .try_get("appointment_id")
                .map_err(|_| AppError::Internal)?,
            appointment_starts_at: appointment_starts_at.to_rfc3339(),
            tooth_fdi: row.try_get("tooth_fdi").map_err(|_| AppError::Internal)?,
            work_nature: row.try_get("work_nature").map_err(|_| AppError::Internal)?,
            lab_name: row.try_get("lab_name").map_err(|_| AppError::Internal)?,
            status: row.try_get("status").map_err(|_| AppError::Internal)?,
            shipped_at: shipped_at.map(|d| d.to_rfc3339()),
            received_at: received_at.map(|d| d.to_rfc3339()),
        });
    }

    Ok(Json(orders))
}

// ── PATCH /v1/cabinet/lab-work-orders/:id ─────────────────────────────────────

/// Body de `PATCH /v1/cabinet/lab-work-orders/:id`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PatchLabWorkOrderBody {
    pub status: String,
    /// Date attendue de retour du labo (RFC3339) — optionnelle, posée/
    /// corrigée en même temps qu'une transition de statut (#6911 : jusqu'ici
    /// aucune route ne permettait de l'écrire, les tuiles « en retard »/
    /// « attendus cette semaine » du front restaient donc figées à 0).
    #[serde(default)]
    pub expected_return_at: Option<String>,
}

/// Réponse de `PATCH /v1/cabinet/lab-work-orders/:id`.
#[derive(Serialize)]
pub struct PatchLabWorkOrderResponse {
    pub status: String,
}

/// `PATCH /v1/cabinet/lab-work-orders/:id` — fait progresser le statut.
///
/// Bon inexistant/hors tenant → 404. Transition vers un statut de rang
/// inférieur ou égal (retour arrière, statut inconnu) →
/// `409 invalid_status` — la progression n'a pas besoin d'être séquentielle
/// (`sent → returned` saute `try_in`), seulement croissante (#4148).
///
/// Passage à `returned` (#4165) : notification in-app au patient concerné
/// ("votre prothèse est arrivée"), via `app_user_id` direct sinon via le
/// compte patient rattaché — même pattern dual-path que
/// `consultations.rs::complete_consultation` (#4152). Patient sans compte →
/// silencieusement aucune notification, pas une erreur.
pub async fn patch_lab_work_order(
    State(state): State<AppState>,
    claims: ProPractitionerClaims,
    Path(id): Path<Uuid>,
    Json(body): Json<PatchLabWorkOrderBody>,
) -> Result<Json<PatchLabWorkOrderResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(
        "SELECT status, patient_id FROM lab_work_order WHERE id = $1 AND cabinet_id = $2",
    )
    .bind(id)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;
    let current_status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
    let patient_id: Uuid = row.try_get("patient_id").map_err(|_| AppError::Internal)?;

    // #4414 : garde §14 (relation de soin), absente jusqu'ici sur les bons
    // de travaux prothétiques alors que prescriptions.rs l'exige.
    ensure_care_relationship(&mut tx, patient_id, claims.cabinet_id, claims.sub).await?;

    if !is_forward_transition(&current_status, &body.status) {
        return Err(AppError::InvalidStatus);
    }

    // #6911 : posée/corrigée en même temps qu'une transition de statut —
    // `COALESCE` ci-dessous laisse la colonne inchangée si absente du body.
    let expected_return_at: Option<chrono::DateTime<chrono::Utc>> =
        match body.expected_return_at.as_deref() {
            Some(s) => Some(
                chrono::DateTime::parse_from_rfc3339(s)
                    .map_err(|_| AppError::ValidationError)?
                    .with_timezone(&chrono::Utc),
            ),
            None => None,
        };
    // #8572 : meme garde que le chemin creation ci-dessus — sans elle, un
    // PATCH pouvait reposer l'an 9999 sur un bon existant.
    if let Some(expected_return_at) = expected_return_at {
        crate::text_validation::validate_task_due_date(expected_return_at.date_naive())?;
    }

    // `shipped`/`received` (migration 0274, #7209) : horodatage de transit
    // laboratoire → cabinet, posé une seule fois au moment de la transition
    // (#7208).
    match body.status.as_str() {
        "shipped" => {
            sqlx::query(
                "UPDATE lab_work_order SET status = $1, shipped_at = now(), \
                 expected_return_at = COALESCE($4, expected_return_at) \
                 WHERE id = $2 AND cabinet_id = $3",
            )
            .bind(&body.status)
            .bind(id)
            .bind(claims.cabinet_id)
            .bind(expected_return_at)
            .execute(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;
        }
        "received" => {
            sqlx::query(
                "UPDATE lab_work_order SET status = $1, received_at = now(), \
                 expected_return_at = COALESCE($4, expected_return_at) \
                 WHERE id = $2 AND cabinet_id = $3",
            )
            .bind(&body.status)
            .bind(id)
            .bind(claims.cabinet_id)
            .bind(expected_return_at)
            .execute(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;
        }
        // #6878 : date de pose, posée une seule fois au moment de la
        // transition — même pattern que `shipped_at`/`received_at`
        // ci-dessus (migration 0274, #7209).
        "fitted" => {
            sqlx::query(
                "UPDATE lab_work_order SET status = $1, fitted_at = now(), \
                 expected_return_at = COALESCE($4, expected_return_at) \
                 WHERE id = $2 AND cabinet_id = $3",
            )
            .bind(&body.status)
            .bind(id)
            .bind(claims.cabinet_id)
            .bind(expected_return_at)
            .execute(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;
        }
        _ => {
            sqlx::query(
                "UPDATE lab_work_order SET status = $1, \
                 expected_return_at = COALESCE($4, expected_return_at) \
                 WHERE id = $2 AND cabinet_id = $3",
            )
            .bind(&body.status)
            .bind(id)
            .bind(claims.cabinet_id)
            .bind(expected_return_at)
            .execute(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;
        }
    }

    if body.status == "returned" {
        let patient_row =
            sqlx::query("SELECT app_user_id, patient_account_id FROM patient WHERE id = $1")
                .bind(patient_id)
                .fetch_optional(&mut *tx)
                .await
                .map_err(|_| AppError::Internal)?;
        if let Some(patient_row) = patient_row {
            let patient_app_user_id: Option<Uuid> = patient_row
                .try_get("app_user_id")
                .map_err(|_| AppError::Internal)?;
            let patient_account_id: Option<Uuid> = patient_row
                .try_get("patient_account_id")
                .map_err(|_| AppError::Internal)?;
            let title = "Votre prothèse est arrivée au cabinet.";
            let data = serde_json::json!({ "order_id": id });
            if let Some(uid) = patient_app_user_id {
                notify::notify_user(&mut tx, uid, "lab_work_returned", title, data).await?;
            } else if let Some(account_id) = patient_account_id {
                notify::notify_patient_account(
                    &mut tx,
                    account_id,
                    "lab_work_returned",
                    title,
                    data,
                )
                .await?;
            }
        }
    }

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        order_id = %id,
        from = %current_status,
        to = %body.status,
        "lab work order status updated"
    );

    Ok(Json(PatchLabWorkOrderResponse {
        status: body.status,
    }))
}

// ── POST /v1/cabinet/lab-work-orders/:id/relaunch ───────────────────────────

/// Réponse de `POST /v1/cabinet/lab-work-orders/:id/relaunch`.
#[derive(Serialize)]
pub struct RelaunchLabWorkOrderResponse {
    pub relaunched_at: String,
}

/// `POST /v1/cabinet/lab-work-orders/:id/relaunch` — relance manuelle du labo
/// (#8694) : jusqu'ici le bouton "Relancer le labo" du front n'appelait aucun
/// endpoint (stub local), la snackbar de succès s'affichait sans trace ni
/// requête. Horodate `relaunched_at`, sans changer de statut — même doctrine
/// que `resend_stock_request` (`pharmacy/stock.rs`) : la relance n'avance pas
/// le bon, elle ne fait que tracer le geste.
///
/// Bon inexistant/hors tenant → 404. Bon déjà `fitted` (prothèse posée, plus
/// rien à relancer) → 409 `invalid_status`.
pub async fn relaunch_lab_work_order(
    State(state): State<AppState>,
    claims: ProPractitionerClaims,
    Path(id): Path<Uuid>,
) -> Result<Json<RelaunchLabWorkOrderResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(
        "SELECT status, patient_id FROM lab_work_order WHERE id = $1 AND cabinet_id = $2",
    )
    .bind(id)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;
    let current_status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
    let patient_id: Uuid = row.try_get("patient_id").map_err(|_| AppError::Internal)?;

    ensure_care_relationship(&mut tx, patient_id, claims.cabinet_id, claims.sub).await?;

    if current_status == "fitted" {
        return Err(AppError::InvalidStatus);
    }

    let row = sqlx::query(
        "UPDATE lab_work_order SET relaunched_at = now() \
         WHERE id = $1 AND cabinet_id = $2 \
         RETURNING relaunched_at",
    )
    .bind(id)
    .bind(claims.cabinet_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    let relaunched_at: chrono::DateTime<chrono::Utc> = row
        .try_get("relaunched_at")
        .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        order_id = %id,
        "lab work order relaunched"
    );

    Ok(Json(RelaunchLabWorkOrderResponse {
        relaunched_at: relaunched_at.to_rfc3339(),
    }))
}
