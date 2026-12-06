//! Handler pour le parcours de soins patient :
//! GET /v1/treatment-plans — liste paginée des plans de traitement.

use axum::extract::{Path, Query, State};
use axum::http::StatusCode;
use axum::Json;
use serde::{Deserialize, Serialize};
use sqlx::Row;
use uuid::Uuid;

use crate::{
    auth::{AppError, PatientAccountClaims, ProPractitionerClaims},
    scheduling::format_paris_date,
    AppState,
};

/// Vérifie que le praticien appelant a eu au moins un `appointment` avec le
/// patient dans ce cabinet (403 sinon). Même garde §14 que
/// `dental_chart.rs`/`orthodontics.rs`/`periodontal_chart.rs`/`medical_record.rs`
/// (#4400 : absente ici, plans de traitement accessibles à tout praticien du
/// cabinet même sans relation de soin avec le patient). Appelant responsable
/// du 404 patient-inexistant en amont.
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

#[derive(Deserialize)]
pub struct ListTreatmentPlansQuery {
    pub limit: Option<i64>,
    pub cursor: Option<String>,
}

#[derive(Serialize)]
pub struct TreatmentPlanItem {
    pub id: Uuid,
    pub title: String,
    pub status: String,
    pub created_at: String,
    pub step_count: i64,
    pub current_phase_title: Option<String>,
    pub current_step: i64,
    pub total_cost_cents: i64,
    pub remaining_cents: i64,
    /// Devis envoyé et non signé qui porte sur une phase de ce plan, s'il y en
    /// a un — fait sortir le plan de « EN COURS » vers la section « À VOTRE
    /// DÉCISION » côté front (#6503 : le détail (`get_treatment_plan`, #6485)
    /// exposait déjà ces champs mais la liste ne les a jamais portés, rendant
    /// la section structurellement inatteignable puisque le front la peuple
    /// depuis `plan.pendingQuoteId` de la liste, pas du détail).
    pub pending_quote_id: Option<Uuid>,
    pub pending_quote_label: Option<String>,
    pub pending_quote_received_at: Option<String>,
    pub pending_quote_patient_share_cents: Option<i64>,
    /// Praticien auteur du plan et date de proposition (#7740) — alimentent
    /// le sous-titre « Dr <praticien> · proposé le <date> » de la carte de
    /// liste (`PlanCard`, front déjà prêt depuis #5288 mais jamais alimenté).
    /// `practitioner_name` est le nom SANS titre (`practitioner_person_name`,
    /// migration 0304) — le front préfixe lui-même « Dr ». `proposed_at` =
    /// `treatment_plan.created_at` : pas de colonne dédiée, la création du
    /// plan par le praticien EST la proposition au patient.
    pub practitioner_name: Option<String>,
    pub proposed_at: String,
    /// Rendez-vous programmé pour la phase courante de ce plan, s'il y en a
    /// un — rangée « Prochaine séance … Voir » de la carte de liste (#7740,
    /// note ⑤ de la maquette design-v2 : relier plans/RDV/devis). Même
    /// source que `appointment_id`/`appointment_at` du détail (#7715) —
    /// `treatment_session_act` (migration 0288) — mais restreinte à la seule
    /// phase courante (celle que `current_phase_title` désigne), pas
    /// n'importe quelle phase du plan.
    pub next_appointment_id: Option<Uuid>,
    pub next_appointment_at: Option<String>,
}

#[derive(Serialize)]
pub struct PageInfo {
    pub next_cursor: Option<String>,
    pub limit: i64,
}

#[derive(Serialize)]
pub struct ListTreatmentPlansResponse {
    pub data: Vec<TreatmentPlanItem>,
    pub page: PageInfo,
}

fn encode_cursor(created_at: chrono::DateTime<chrono::Utc>, id: Uuid) -> String {
    format!("{}|{}", created_at.timestamp_micros(), id)
}

fn decode_cursor(s: &str) -> Option<(chrono::DateTime<chrono::Utc>, Uuid)> {
    let (micros_str, id_str) = s.split_once('|')?;
    let micros: i64 = micros_str.parse().ok()?;
    let dt = chrono::DateTime::from_timestamp_micros(micros)?;
    let id = Uuid::parse_str(id_str).ok()?;
    Some((dt, id))
}

/// `GET /v1/treatment-plans` — parcours de soins patient : liste paginée des plans de traitement.
///
/// Token `kind:"patient"` requis. RLS via `app.patient_account_id` (migration 0038),
/// étendue à la branche tutelle (migration 0222, #4596).
/// Tri par `created_at DESC`. Pagination cursor-based (`limit` + `cursor`).
/// Aucun plan → `{ data: [], page: { limit } }`.
/// Un plan `draft` (non finalisé par le praticien) n'est jamais exposé ici — filtrage à la
/// source, pas côté libellé front (#5294).
pub async fn list_treatment_plans(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Query(params): Query<ListTreatmentPlansQuery>,
) -> Result<Json<ListTreatmentPlansResponse>, AppError> {
    let limit: i64 = params.limit.unwrap_or(20).clamp(1, 100);
    let fetch_limit = limit + 1;

    let cursor = match params.cursor.as_deref() {
        Some(s) => Some(decode_cursor(s).ok_or(AppError::ValidationError)?),
        None => None,
    };

    let cursor_clause = if cursor.is_some() {
        " AND (tp.created_at < $2 OR (tp.created_at = $2 AND tp.id < $3))"
    } else {
        ""
    };

    let sql = format!(
        "SELECT tp.id, tp.cabinet_id, tp.title, tp.status, tp.created_at, \
                practitioner_person_name(tp.practitioner_id) AS practitioner_name \
         FROM treatment_plan tp \
         WHERE tp.deleted_at IS NULL AND tp.status <> 'draft'\
         {cursor_clause} \
         ORDER BY tp.created_at DESC, tp.id DESC \
         LIMIT $1"
    );

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    // Scope patient — RLS treatment_plan_patient_read (migration 0038).
    sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Requis pour la branche tutelle de treatment_plan_patient_read
    // (migration 0222, account_guardianship RLS) — cf. appointment_patient_read (0196).
    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let rows = match cursor {
        Some((cursor_at, cursor_id)) => sqlx::query(&sql)
            .bind(fetch_limit)
            .bind(cursor_at)
            .bind(cursor_id)
            .fetch_all(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?,
        None => sqlx::query(&sql)
            .bind(fetch_limit)
            .fetch_all(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?,
    };

    let has_more = rows.len() > limit as usize;
    let visible = if has_more {
        &rows[..limit as usize]
    } else {
        &rows[..]
    };

    let mut data: Vec<TreatmentPlanItem> = Vec::with_capacity(visible.len());
    let mut last_created_at: Option<chrono::DateTime<chrono::Utc>> = None;
    let mut last_id: Option<Uuid> = None;

    for row in visible {
        let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
        let cabinet_id: Uuid = row.try_get("cabinet_id").map_err(|_| AppError::Internal)?;
        let title: String = row.try_get("title").map_err(|_| AppError::Internal)?;
        let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
        let created_at: chrono::DateTime<chrono::Utc> =
            row.try_get("created_at").map_err(|_| AppError::Internal)?;
        let practitioner_name: Option<String> = row
            .try_get("practitioner_name")
            .map_err(|_| AppError::Internal)?;

        last_created_at = Some(created_at);
        last_id = Some(id);

        // Progression (n / N étapes + prochaine phase) : même convention que
        // `sync_plan_status_from_phases` (treatment_phases.rs) et
        // `PatientCurrentPlanSection` (app_practicien) — "étape" = `treatment_phase`,
        // la phase courante est la première non `done` par `position` (#6209).
        // `current_step` = le RANG (1-based, `row_number()` sur `position ASC, id ASC`)
        // de cette phase courante parmi les phases du plan — pas sa `position` brute,
        // qui n'est qu'une clé de tri (ni 1-based, ni contiguë, parfois dupliquée) et
        // pouvait dépasser `step_count` ou valoir 0 (#6268). `row_number()` clamp
        // naturellement le résultat à `[1, step_count]` et départage les positions
        // dupliquées par `id`. Clamp à `step_count` si toutes les phases sont `done`
        // (#6233).
        // Scope cabinet — RLS treatment_phase utilise app.current_cabinet_id.
        sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
            .bind(cabinet_id.to_string())
            .execute(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;

        let phase_progress = sqlx::query(
            "SELECT count(*) AS step_count, \
                    (SELECT title FROM treatment_phase \
                     WHERE plan_id = $1 AND status <> 'done' \
                     ORDER BY position ASC, id ASC LIMIT 1) AS current_phase_title, \
                    COALESCE( \
                        (SELECT rn FROM ( \
                            SELECT id, status, \
                                   row_number() OVER (ORDER BY position ASC, id ASC) AS rn \
                            FROM treatment_phase WHERE plan_id = $1 \
                         ) ranked \
                         WHERE ranked.status <> 'done' \
                         ORDER BY rn ASC LIMIT 1), \
                        count(*) \
                    ) AS current_step \
             FROM treatment_phase WHERE plan_id = $1",
        )
        .bind(id)
        .fetch_one(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

        let step_count: i64 = phase_progress
            .try_get("step_count")
            .map_err(|_| AppError::Internal)?;
        let current_phase_title: Option<String> = phase_progress
            .try_get("current_phase_title")
            .map_err(|_| AppError::Internal)?;
        let current_step: i64 = phase_progress
            .try_get("current_step")
            .map_err(|_| AppError::Internal)?;

        // Prochaine séance programmée pour ce plan (#7740/#7779, note ⑤ de la
        // maquette design-v2 : relier plans/RDV/devis) — même chemin que le
        // détail (#5299/#7715) : `quote_item` d'une phase du plan ->
        // `treatment_session_act` (migration 0288) -> `treatment_session` ->
        // `appointment`. Portée sur TOUT le plan, pas la seule
        // `current_phase_id` (#7779) : `current_phase_id` est un heuristique
        // de position (première phase non `done`, #6209) qui ne coïncide pas
        // toujours avec la phase réellement `in_progress` porteuse du
        // rendez-vous (positions dupliquées/non contiguës) — le détail ne
        // restreint déjà à aucune phase en particulier (`appointment_by_phase`
        // couvre tout `plan_id`), la liste ne doit pas être plus stricte.
        let next_appointment = sqlx::query(
            "SELECT a.id AS appointment_id, a.starts_at \
             FROM quote_item qi \
             JOIN treatment_phase tp4 ON tp4.id = qi.phase_id \
             JOIN treatment_session_act tsa ON tsa.quote_item_id = qi.id \
             JOIN treatment_session ts ON ts.id = tsa.session_id \
             JOIN appointment a ON a.id = ts.appointment_id \
             WHERE tp4.plan_id = $1 AND a.deleted_at IS NULL \
               AND a.status NOT IN ('cancelled', 'done', 'no_show') \
               AND a.starts_at >= now() \
             ORDER BY a.starts_at ASC \
             LIMIT 1",
        )
        .bind(id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

        let (next_appointment_id, next_appointment_at) = match next_appointment {
            Some(row) => {
                let appointment_id: Uuid = row
                    .try_get("appointment_id")
                    .map_err(|_| AppError::Internal)?;
                let starts_at: chrono::DateTime<chrono::Utc> =
                    row.try_get("starts_at").map_err(|_| AppError::Internal)?;
                (Some(appointment_id), Some(starts_at.to_rfc3339()))
            }
            None => (None, None),
        };

        // Montant du plan (#6242) : la liste affichait « 0 € » sur 100 % des
        // plans faute d'exposer ce total, alors que le détail (get_treatment_plan
        // ci-dessous) le calcule déjà. Même agrégat que le détail : somme des
        // `quote_item` rattachés aux phases du plan.
        let cost_totals = sqlx::query(
            "SELECT COALESCE(SUM((qi.unit_amount * 100)::bigint), 0)::bigint AS total_cost_cents, \
                    COALESCE(SUM(COALESCE((qi.amo_part * 100)::bigint, 0)), 0)::bigint AS total_amo_cents, \
                    COALESCE(SUM(COALESCE((qi.amc_part * 100)::bigint, 0)), 0)::bigint AS total_amc_cents \
             FROM quote_item qi \
             JOIN treatment_phase tp3 ON tp3.id = qi.phase_id \
             WHERE tp3.plan_id = $1",
        )
        .bind(id)
        .fetch_one(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

        let total_cost_cents: i64 = cost_totals
            .try_get("total_cost_cents")
            .map_err(|_| AppError::Internal)?;
        let total_amo_cents: i64 = cost_totals
            .try_get("total_amo_cents")
            .map_err(|_| AppError::Internal)?;
        let total_amc_cents: i64 = cost_totals
            .try_get("total_amc_cents")
            .map_err(|_| AppError::Internal)?;
        let remaining_cents = total_cost_cents - total_amo_cents - total_amc_cents;

        // Devis en attente (#6503) : même condition que le détail
        // (`get_treatment_plan` ci-dessous, #6485) — un devis `sent` non
        // signé couvrant une phase du plan — mais agrégé au niveau du plan
        // (un seul, le plus anciennement envoyé) plutôt que par phase, la
        // liste n'affichant qu'une carte par plan (#5291).
        let pending_quote_row = sqlx::query(
            "SELECT q.id AS quote_id, q.sent_at, \
                    (SELECT qi2.label FROM quote_item qi2 \
                     WHERE qi2.quote_id = q.id ORDER BY qi2.id LIMIT 1) AS label, \
                    (COALESCE(SUM((qi.unit_amount * 100)::bigint), 0) \
                        - COALESCE(SUM(COALESCE((qi.amo_part * 100)::bigint, 0)), 0) \
                        - COALESCE(SUM(COALESCE((qi.amc_part * 100)::bigint, 0)), 0))::bigint \
                        AS patient_share_cents \
             FROM quote_item qi \
             JOIN quote q ON q.id = qi.quote_id \
             JOIN treatment_phase tp3 ON tp3.id = qi.phase_id \
             WHERE tp3.plan_id = $1 AND q.status = 'sent' AND q.deleted_at IS NULL \
             GROUP BY q.id, q.sent_at \
             ORDER BY q.sent_at ASC NULLS LAST \
             LIMIT 1",
        )
        .bind(id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

        let (
            pending_quote_id,
            pending_quote_label,
            pending_quote_received_at,
            pending_quote_patient_share_cents,
        ) = match pending_quote_row {
            Some(prow) => {
                let quote_id: Uuid = prow.try_get("quote_id").map_err(|_| AppError::Internal)?;
                let sent_at: Option<chrono::DateTime<chrono::Utc>> =
                    prow.try_get("sent_at").map_err(|_| AppError::Internal)?;
                let label: Option<String> =
                    prow.try_get("label").map_err(|_| AppError::Internal)?;
                let patient_share_cents: i64 = prow
                    .try_get("patient_share_cents")
                    .map_err(|_| AppError::Internal)?;
                (
                    Some(quote_id),
                    label,
                    sent_at.map(|dt| dt.to_rfc3339()),
                    Some(patient_share_cents),
                )
            }
            None => (None, None, None, None),
        };

        data.push(TreatmentPlanItem {
            id,
            title,
            status,
            created_at: created_at.to_rfc3339(),
            step_count,
            current_phase_title,
            current_step,
            total_cost_cents,
            remaining_cents,
            pending_quote_id,
            pending_quote_label,
            pending_quote_received_at,
            pending_quote_patient_share_cents,
            practitioner_name,
            proposed_at: created_at.to_rfc3339(),
            next_appointment_id,
            next_appointment_at,
        });
    }

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let next_cursor = if has_more {
        last_created_at
            .zip(last_id)
            .map(|(dt, id)| encode_cursor(dt, id))
    } else {
        None
    };

    tracing::info!(
        account_id = %claims.account_id,
        count = data.len(),
        has_more,
        "treatment plans listed"
    );

    Ok(Json(ListTreatmentPlansResponse {
        data,
        page: PageInfo { next_cursor, limit },
    }))
}

// ---------------------------------------------------------------------------
// GET /v1/treatment-plans/:id
// ---------------------------------------------------------------------------

#[derive(Serialize)]
pub struct TreatmentPlanDetailItem {
    pub label: String,
    pub ccam_code: Option<String>,
    pub unit_amount_cents: i64,
    pub amo_part_cents: i64,
    pub amc_part_cents: i64,
}

#[derive(Serialize)]
pub struct TreatmentPlanPhase {
    pub id: Uuid,
    pub position: i32,
    pub title: String,
    pub status: String,
    pub items: Vec<TreatmentPlanDetailItem>,
    /// Phrase en langue claire qui traduit la nomenclature de la phase pour
    /// le patient, fournie par le praticien (`treatment_phase.description`,
    /// migration 0303, #5297/#7715). `null` si le praticien ne l'a pas
    /// renseignée.
    pub description: Option<String>,
    /// Devis envoyé et non signé qui couvre cette phase, s'il y en a un —
    /// alimente le bandeau + CTA « Consulter et signer le devis » côté
    /// front (`_PendingQuoteBanner`, #6485 : le front les affichait déjà
    /// depuis #5300 mais l'API ne renvoyait jamais ces champs, laissant le
    /// patient sans aucun moyen d'accéder au devis qui bloque son étape).
    pub pending_quote_id: Option<Uuid>,
    pub pending_quote_sent_at: Option<String>,
    /// Rendez-vous programmé pour cette phase, s'il y en a un — ligne de
    /// date (« Réalisée le… »/« Séance aujourd'hui à… ») + CTA « Voir mon
    /// rendez-vous » côté front (#5299/#7715 : le front les affichait déjà
    /// mais l'API ne renvoyait jamais ces champs). Dérivé de
    /// `treatment_session`/`appointment` (migration 0288) via les
    /// `quote_item` de la phase — `null` si aucune séance de cette phase
    /// n'a de RDV programmé.
    pub appointment_id: Option<Uuid>,
    pub appointment_at: Option<String>,
}

#[derive(Serialize)]
pub struct TreatmentPlanDetailResponse {
    pub id: Uuid,
    pub title: String,
    pub status: String,
    pub total_cost_cents: i64,
    pub remaining_cents: i64,
    pub amo_part_cents: i64,
    pub amc_part_cents: i64,
    pub phases: Vec<TreatmentPlanPhase>,
}

/// `GET /v1/treatment-plans/:id` — détail d'un plan de traitement avec phases et actes.
///
/// Token `kind:"patient"` requis. RLS via `app.patient_account_id` (migration 0038),
/// étendue à la branche tutelle (migration 0222, #4596).
/// Vérifie que le plan appartient au patient (via policy RLS + `patient_account_id`).
/// `404 not_found` si l'id est inexistant ou hors patient.
pub async fn get_treatment_plan(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Path(id): Path<Uuid>,
) -> Result<Json<TreatmentPlanDetailResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    // Scope patient — RLS treatment_plan_patient_read (migration 0038).
    sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Requis pour la branche tutelle de treatment_plan_patient_read
    // (migration 0222, account_guardianship RLS) — cf. appointment_patient_read (0196).
    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Fetch the plan header (RLS ensures it belongs to this patient or returns nothing).
    // Un plan `draft` (non finalisé par le praticien) n'est jamais exposé au patient,
    // ici comme dans `list_treatment_plans` — filtrage à la source, pas côté libellé
    // front (#5294, #7737).
    let plan_row = sqlx::query(
        "SELECT tp.id, tp.cabinet_id, tp.title, tp.status \
         FROM treatment_plan tp \
         WHERE tp.id = $1 AND tp.deleted_at IS NULL AND tp.status <> 'draft'",
    )
    .bind(id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let plan_id: Uuid = plan_row.try_get("id").map_err(|_| AppError::Internal)?;
    let cabinet_id: Uuid = plan_row
        .try_get("cabinet_id")
        .map_err(|_| AppError::Internal)?;
    let plan_title: String = plan_row.try_get("title").map_err(|_| AppError::Internal)?;
    let plan_status: String = plan_row.try_get("status").map_err(|_| AppError::Internal)?;

    // Scope cabinet — RLS treatment_phase / quote_item uses app.current_cabinet_id.
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Fetch phases ordered by position.
    let phase_rows = sqlx::query(
        "SELECT tp2.id, tp2.position, tp2.title, tp2.status, tp2.description \
         FROM treatment_phase tp2 \
         WHERE tp2.plan_id = $1 \
         ORDER BY tp2.position ASC",
    )
    .bind(plan_id)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Fetch all quote_items linked to phases of this plan in one query.
    let item_rows = sqlx::query(
        "SELECT qi.phase_id, qi.label, qi.ccam_code, \
                (qi.unit_amount * 100)::bigint AS unit_amount_cents, \
                COALESCE((qi.amo_part * 100)::bigint, 0) AS amo_part_cents, \
                COALESCE((qi.amc_part * 100)::bigint, 0) AS amc_part_cents \
         FROM quote_item qi \
         JOIN treatment_phase tp3 ON tp3.id = qi.phase_id \
         WHERE tp3.plan_id = $1",
    )
    .bind(plan_id)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Devis (`quote`) envoyés et non signés couvrant une phase de ce plan —
    // un seul par phase (le plus ancien envoyé) même si plusieurs quote_item
    // de la phase appartiennent à des devis distincts (#6485). Pas de fuite
    // inter-patient : la jointure part de `treatment_phase` restreinte à
    // `plan_id`, dont l'appartenance au patient courant est déjà garantie
    // par la RLS `treatment_plan_patient_read` appliquée plus haut ;
    // `quote`/`quote_item` sont eux lisibles via `tenant_isolation` (RLS
    // générique `cabinet_id`, migration 0011) une fois `app.current_cabinet_id`
    // posé ci-dessus.
    let pending_quote_rows = sqlx::query(
        "SELECT DISTINCT ON (qi.phase_id) qi.phase_id, q.id AS quote_id, q.sent_at \
         FROM quote_item qi \
         JOIN quote q ON q.id = qi.quote_id \
         JOIN treatment_phase tp3 ON tp3.id = qi.phase_id \
         WHERE tp3.plan_id = $1 AND q.status = 'sent' AND q.deleted_at IS NULL \
         ORDER BY qi.phase_id, q.sent_at ASC NULLS LAST",
    )
    .bind(plan_id)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Rendez-vous programmé pour une phase de ce plan (#5299/#7715) — une
    // phase n'a pas de FK directe vers `appointment` : le lien passe par les
    // `quote_item` de la phase, rattachés à une séance via
    // `treatment_session_act` (migration 0288, #7174), elle-même rattachée à
    // un `appointment` une fois programmée. Un seul RDV par phase (le plus
    // proche, RDV annulés exclus) même si plusieurs séances/quote_item de la
    // phase existent. RLS `appointment_patient_read` (migration 0196)
    // s'applique déjà via `app.patient_account_id`/`app.current_account_id`
    // posés plus haut — aucune fuite inter-patient possible.
    let appointment_rows = sqlx::query(
        "SELECT DISTINCT ON (qi.phase_id) qi.phase_id, a.id AS appointment_id, a.starts_at \
         FROM quote_item qi \
         JOIN treatment_phase tp3 ON tp3.id = qi.phase_id \
         JOIN treatment_session_act tsa ON tsa.quote_item_id = qi.id \
         JOIN treatment_session ts ON ts.id = tsa.session_id \
         JOIN appointment a ON a.id = ts.appointment_id \
         WHERE tp3.plan_id = $1 AND a.deleted_at IS NULL AND a.status <> 'cancelled' \
         ORDER BY qi.phase_id, a.starts_at ASC",
    )
    .bind(plan_id)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let mut pending_quote_by_phase: std::collections::HashMap<
        Uuid,
        (Uuid, Option<chrono::DateTime<chrono::Utc>>),
    > = std::collections::HashMap::new();
    for row in &pending_quote_rows {
        let phase_id: Uuid = row.try_get("phase_id").map_err(|_| AppError::Internal)?;
        let quote_id: Uuid = row.try_get("quote_id").map_err(|_| AppError::Internal)?;
        let sent_at: Option<chrono::DateTime<chrono::Utc>> =
            row.try_get("sent_at").map_err(|_| AppError::Internal)?;
        pending_quote_by_phase.insert(phase_id, (quote_id, sent_at));
    }

    let mut appointment_by_phase: std::collections::HashMap<
        Uuid,
        (Uuid, chrono::DateTime<chrono::Utc>),
    > = std::collections::HashMap::new();
    for row in &appointment_rows {
        let phase_id: Uuid = row.try_get("phase_id").map_err(|_| AppError::Internal)?;
        let appointment_id: Uuid = row
            .try_get("appointment_id")
            .map_err(|_| AppError::Internal)?;
        let starts_at: chrono::DateTime<chrono::Utc> =
            row.try_get("starts_at").map_err(|_| AppError::Internal)?;
        appointment_by_phase.insert(phase_id, (appointment_id, starts_at));
    }

    // Group items by phase_id.
    let mut items_by_phase: std::collections::HashMap<Uuid, Vec<TreatmentPlanDetailItem>> =
        std::collections::HashMap::new();

    let mut total_cost_cents: i64 = 0;
    let mut total_amo_cents: i64 = 0;
    let mut total_amc_cents: i64 = 0;

    for row in &item_rows {
        let phase_id: Uuid = row.try_get("phase_id").map_err(|_| AppError::Internal)?;
        let label: String = row.try_get("label").map_err(|_| AppError::Internal)?;
        let ccam_code: Option<String> = row.try_get("ccam_code").map_err(|_| AppError::Internal)?;
        let unit_amount_cents: i64 = row
            .try_get("unit_amount_cents")
            .map_err(|_| AppError::Internal)?;
        let amo_part_cents: i64 = row
            .try_get("amo_part_cents")
            .map_err(|_| AppError::Internal)?;
        let amc_part_cents: i64 = row
            .try_get("amc_part_cents")
            .map_err(|_| AppError::Internal)?;

        total_cost_cents += unit_amount_cents;
        total_amo_cents += amo_part_cents;
        total_amc_cents += amc_part_cents;

        items_by_phase
            .entry(phase_id)
            .or_default()
            .push(TreatmentPlanDetailItem {
                label,
                ccam_code,
                unit_amount_cents,
                amo_part_cents,
                amc_part_cents,
            });
    }

    let remaining_cents = total_cost_cents - total_amo_cents - total_amc_cents;

    let phases = phase_rows
        .into_iter()
        .map(|row| {
            let phase_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
            let position: i32 = row.try_get("position").map_err(|_| AppError::Internal)?;
            let title: String = row.try_get("title").map_err(|_| AppError::Internal)?;
            let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
            let description: Option<String> =
                row.try_get("description").map_err(|_| AppError::Internal)?;
            let items = items_by_phase.remove(&phase_id).unwrap_or_default();
            let (pending_quote_id, pending_quote_sent_at) = match pending_quote_by_phase
                .remove(&phase_id)
            {
                Some((quote_id, sent_at)) => (Some(quote_id), sent_at.map(|dt| dt.to_rfc3339())),
                None => (None, None),
            };
            let (appointment_id, appointment_at) = match appointment_by_phase.remove(&phase_id) {
                Some((appointment_id, starts_at)) => {
                    (Some(appointment_id), Some(starts_at.to_rfc3339()))
                }
                None => (None, None),
            };
            Ok(TreatmentPlanPhase {
                id: phase_id,
                position,
                title,
                status,
                items,
                description,
                pending_quote_id,
                pending_quote_sent_at,
                appointment_id,
                appointment_at,
            })
        })
        .collect::<Result<Vec<_>, AppError>>()?;

    tracing::info!(
        account_id = %claims.account_id,
        plan_id = %plan_id,
        "treatment plan detail fetched"
    );

    Ok(Json(TreatmentPlanDetailResponse {
        id: plan_id,
        title: plan_title,
        status: plan_status,
        total_cost_cents,
        remaining_cents,
        amo_part_cents: total_amo_cents,
        amc_part_cents: total_amc_cents,
        phases,
    }))
}

// ---------------------------------------------------------------------------
// POST /v1/cabinet/treatment-plans
// ---------------------------------------------------------------------------

/// Borne haute de `title` (#8580 : seul le vide était rejeté jusqu'ici,
/// aucune garde sur la longueur — même classe que #7226/#7745/#8538).
/// Même ordre de grandeur que `prescriptions::MAX_PRESCRIPTION_LABEL_LEN`.
pub(crate) const MAX_TREATMENT_PLAN_TITLE_LEN: usize = 300;

/// Corps de `POST /v1/cabinet/treatment-plans`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreateTreatmentPlanBody {
    pub patient_id: Uuid,
    pub title: String,
}

/// Réponse de `POST /v1/cabinet/treatment-plans`.
#[derive(Serialize)]
pub struct CreateTreatmentPlanResponse {
    pub plan_id: Uuid,
}

/// `POST /v1/cabinet/treatment-plans` — création d'un plan de traitement (§4.1).
///
/// Praticien uniquement (via `ProPractitionerClaims`). `cabinet_id` extrait du
/// JWT, jamais du body (invariant tenancy) — mêmes garanties que `dental_chart.rs`.
/// Patient inexistant ou hors tenant → 404. `title` vide ou plus long que
/// `MAX_TREATMENT_PLAN_TITLE_LEN` → 422.
/// `practitioner_id` résolu depuis le JWT (`user_id` → ligne `practitioner` du
/// cabinet) ; laissé `NULL` si le praticien n'a pas de ligne `practitioner`
/// (ex. compte migré) — cohérent avec la colonne nullable en base.
/// Statut initial : `draft`. Réponse `201 { plan_id }`.
pub async fn create_treatment_plan(
    State(state): State<AppState>,
    claims: ProPractitionerClaims,
    Json(body): Json<CreateTreatmentPlanBody>,
) -> Result<(StatusCode, Json<CreateTreatmentPlanResponse>), AppError> {
    let title = body.title.trim().to_string();
    if title.is_empty() {
        return Err(AppError::ValidationError);
    }
    crate::text_validation::reject_nul_byte(&title)?;
    crate::text_validation::validate_max_len(&title, MAX_TREATMENT_PLAN_TITLE_LEN)?;

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Vérifie que le patient appartient au cabinet (RLS garantit le cloisonnement).
    let patient_exists = sqlx::query(
        "SELECT 1 FROM patient WHERE id = $1 AND cabinet_id = $2 AND deleted_at IS NULL",
    )
    .bind(body.patient_id)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    if patient_exists.is_none() {
        return Err(AppError::NotFound);
    }

    // #4400 : garde §14 (relation de soin), absente jusqu'ici sur les plans
    // de traitement alors que dossier/dental-chart/perio/ortho l'exigent.
    ensure_care_relationship(&mut tx, body.patient_id, claims.cabinet_id, claims.sub).await?;

    let practitioner_id: Option<Uuid> =
        sqlx::query("SELECT id FROM practitioner WHERE user_id = $1 AND cabinet_id = $2")
            .bind(claims.sub)
            .bind(claims.cabinet_id)
            .fetch_optional(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?
            .map(|r| r.try_get("id"))
            .transpose()
            .map_err(|_| AppError::Internal)?;

    let plan_id: Uuid = sqlx::query(
        "INSERT INTO treatment_plan (cabinet_id, patient_id, practitioner_id, title, status) \
         VALUES ($1, $2, $3, $4, 'draft') RETURNING id",
    )
    .bind(claims.cabinet_id)
    .bind(body.patient_id)
    .bind(practitioner_id)
    .bind(&title)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .try_get("id")
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        patient_id = %body.patient_id,
        plan_id = %plan_id,
        "treatment plan created"
    );

    Ok((
        StatusCode::CREATED,
        Json(CreateTreatmentPlanResponse { plan_id }),
    ))
}

// ---------------------------------------------------------------------------
// GET /v1/cabinet/patients/:id/treatment-plans
// ---------------------------------------------------------------------------

/// Sous-titre d'un acte (#6825) selon le statut de la `treatment_session`
/// qui le porte, et la date de son rendez-vous lié si programmé. Vocabulaire
/// aligné sur `treatment_status_style.dart::_sessionStatusLabels` côté
/// front (`planned`/`scheduled`/`in_progress`/`done`/`cancelled`) — un
/// statut non reconnu ou une séance `cancelled`/`planned` retombe sur « À
/// programmer » (appelant : pas de séance du tout, même défaut).
fn act_subtitle_for_session(
    status: &str,
    appointment_starts_at: Option<chrono::DateTime<chrono::Utc>>,
) -> String {
    match (status, appointment_starts_at) {
        ("done", Some(starts_at)) => format!("Réalisé le {}", format_paris_date(starts_at)),
        ("done", None) => "Réalisé".to_string(),
        ("in_progress", Some(starts_at)) => {
            format!("Séance du {} · en cours", format_paris_date(starts_at))
        }
        ("in_progress", None) => "En cours".to_string(),
        ("scheduled", Some(starts_at)) => format!("Séance du {}", format_paris_date(starts_at)),
        _ => "À programmer".to_string(),
    }
}

/// Acte rattaché à une phase (§4.1, écran praticien #4051, maquette
/// design-v2 point 2) — mêmes champs que `TreatmentPlanDetailItem` (détail
/// patient) : label, code CCAM, dent et montant en centimes.
///
/// `subtitle` (#6825) : sous-titre d'état lu par le front
/// (`phase_acts_list.dart`, « Réalisé le … », « Séance du … · en cours »,
/// « À programmer ») — dérivé de la séance (`treatment_session`, migration
/// 0288) à laquelle l'acte est rattaché, s'il y en a une. Sans séance
/// rattachée, l'acte n'est pas encore programmé.
#[derive(Serialize)]
pub struct CabinetTreatmentPhaseAct {
    pub id: Uuid,
    pub label: String,
    pub ccam_code: Option<String>,
    pub tooth: Option<String>,
    pub amount_cents: i64,
    pub subtitle: String,
}

/// Phase imbriquée dans `CabinetTreatmentPlanItem` (§4.1, écran praticien #4051).
#[derive(Serialize)]
pub struct CabinetTreatmentPhaseItem {
    pub id: Uuid,
    pub position: i32,
    pub title: String,
    pub status: String,
    pub acts: Vec<CabinetTreatmentPhaseAct>,
}

/// Séance imbriquée dans `CabinetTreatmentPlanItem` (`treatment_session`,
/// migration `0288`, #7174/#7173). Rendue au même niveau que `phases` — sans
/// ça, les séances persistées par `POST .../sessions/propose` n'étaient
/// jamais relisibles (#7477) : cet écran est la seule surface qui recharge
/// l'état d'un plan.
#[derive(Serialize)]
pub struct CabinetTreatmentSessionItem {
    pub id: Uuid,
    pub position: i32,
    pub duration_min: i32,
    pub status: String,
    pub appointment_id: Option<Uuid>,
    pub quote_item_ids: Vec<Uuid>,
}

/// Plan de traitement d'un patient, avec ses phases (écran praticien #4051).
#[derive(Serialize)]
pub struct CabinetTreatmentPlanItem {
    pub id: Uuid,
    pub title: String,
    pub status: String,
    pub created_at: String,
    pub phases: Vec<CabinetTreatmentPhaseItem>,
    pub sessions: Vec<CabinetTreatmentSessionItem>,
}

/// Réponse de `GET /v1/cabinet/patients/:id/treatment-plans`.
#[derive(Serialize)]
pub struct ListCabinetTreatmentPlansResponse {
    pub data: Vec<CabinetTreatmentPlanItem>,
}

/// Query de `GET /v1/cabinet/patients/:id/treatment-plans`.
#[derive(Deserialize)]
pub struct CabinetTreatmentPlansQuery {
    /// `limit` (défaut 200, max 500) et `offset` bornent le résultat (#9014 :
    /// avant, l'endpoint renvoyait tous les plans de traitement du patient,
    /// sans aucune borne — 95 éléments/257 Ko sur le cabinet de démo). Même
    /// doctrine que `cabinet_correspondents::ListCorrespondentsQuery` (#8930).
    pub limit: Option<i64>,
    pub offset: Option<i64>,
    /// Capté uniquement pour rejeter explicitement `?page` (#9014).
    pub page: Option<String>,
    /// Idem pour `?per_page` (#9014).
    pub per_page: Option<String>,
    /// Idem pour `?perPage` (#9014).
    #[serde(rename = "perPage")]
    pub per_page_camel: Option<String>,
    /// Idem pour `?pageSize` (#9014).
    #[serde(rename = "pageSize")]
    pub page_size: Option<String>,
}

/// `GET /v1/cabinet/patients/:id/treatment-plans` — plans de traitement d'un
/// patient, avec leurs phases (écran praticien #4051 : liste + création).
///
/// Praticien uniquement (via `ProPractitionerClaims`). `cabinet_id` extrait du
/// JWT, jamais du path (invariant tenancy). Patient inexistant ou hors tenant
/// → 404. Tri des plans par `created_at DESC`, des phases par `position ASC`.
///
/// `limit`/`offset` bornent le résultat ; `?page`/`?per_page`/`?perPage`/
/// `?pageSize` sont refusés explicitement (`400 unsupported_pagination_param`,
/// #9014 : avant, aucun extracteur de pagination n'existait et l'endpoint
/// rendait systématiquement tous les plans du patient, quels que soient les
/// paramètres fournis).
pub async fn list_cabinet_treatment_plans(
    State(state): State<AppState>,
    claims: ProPractitionerClaims,
    Path(patient_id): Path<Uuid>,
    Query(params): Query<CabinetTreatmentPlansQuery>,
) -> Result<Json<ListCabinetTreatmentPlansResponse>, AppError> {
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
    let limit: i64 = params.limit.unwrap_or(200).clamp(1, 500);
    let offset: i64 = params.offset.unwrap_or(0).max(0);

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Vérifie que le patient appartient au cabinet (RLS garantit le cloisonnement).
    let patient_exists = sqlx::query(
        "SELECT 1 FROM patient WHERE id = $1 AND cabinet_id = $2 AND deleted_at IS NULL",
    )
    .bind(patient_id)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    if patient_exists.is_none() {
        return Err(AppError::NotFound);
    }

    // #4400 : garde §14 (relation de soin), absente jusqu'ici sur les plans
    // de traitement alors que dossier/dental-chart/perio/ortho l'exigent.
    ensure_care_relationship(&mut tx, patient_id, claims.cabinet_id, claims.sub).await?;

    let plan_rows = sqlx::query(
        "SELECT id, title, status, created_at FROM treatment_plan \
         WHERE patient_id = $1 AND cabinet_id = $2 AND deleted_at IS NULL \
         ORDER BY created_at DESC \
         LIMIT $3 OFFSET $4",
    )
    .bind(patient_id)
    .bind(claims.cabinet_id)
    .bind(limit)
    .bind(offset)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let phase_rows = sqlx::query(
        "SELECT tph.id, tph.plan_id, tph.position, tph.title, tph.status \
         FROM treatment_phase tph \
         JOIN treatment_plan tp ON tp.id = tph.plan_id \
         WHERE tp.patient_id = $1 AND tp.cabinet_id = $2 AND tp.deleted_at IS NULL \
         ORDER BY tph.position ASC",
    )
    .bind(patient_id)
    .bind(claims.cabinet_id)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Montants (#6347) : la liste ne servait que 4 champs par phase, sans
    // aucun acte ni montant — tous les agrégats calculés côté front
    // (`TreatmentPlan.totalCents`/`realizedCents`, #5012/#5013) valaient donc
    // toujours 0. Même agrégat que `get_treatment_plan` (détail patient) :
    // les `quote_item` rattachés aux phases de ce patient, dans ce cabinet.
    let act_rows = sqlx::query(
        "SELECT qi.id, qi.phase_id, qi.label, qi.ccam_code, qi.tooth, \
                (qi.unit_amount * 100)::bigint AS amount_cents \
         FROM quote_item qi \
         JOIN treatment_phase tph ON tph.id = qi.phase_id \
         JOIN treatment_plan tp ON tp.id = tph.plan_id \
         WHERE tp.patient_id = $1 AND tp.cabinet_id = $2 AND tp.deleted_at IS NULL",
    )
    .bind(patient_id)
    .bind(claims.cabinet_id)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Séances déjà découpées (#7477) : sans cette lecture, `treatment_session`
    // est écriture seule et les séances persistées par
    // `treatment_sessions::propose_treatment_sessions` deviennent
    // irrécupérables dès que l'écran recharge le plan.
    let session_rows = sqlx::query(
        "SELECT ts.id, ts.plan_id, ts.position, ts.duration_min, ts.status, ts.appointment_id, \
                a.starts_at AS appointment_starts_at \
         FROM treatment_session ts \
         JOIN treatment_plan tp ON tp.id = ts.plan_id \
         LEFT JOIN appointment a ON a.id = ts.appointment_id \
         WHERE tp.patient_id = $1 AND tp.cabinet_id = $2 AND tp.deleted_at IS NULL \
         ORDER BY ts.position ASC",
    )
    .bind(patient_id)
    .bind(claims.cabinet_id)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let session_act_rows = sqlx::query(
        "SELECT tsa.session_id, tsa.quote_item_id \
         FROM treatment_session_act tsa \
         JOIN treatment_session ts ON ts.id = tsa.session_id \
         JOIN treatment_plan tp ON tp.id = ts.plan_id \
         WHERE tp.patient_id = $1 AND tp.cabinet_id = $2 AND tp.deleted_at IS NULL \
           AND tsa.quote_item_id IS NOT NULL",
    )
    .bind(patient_id)
    .bind(claims.cabinet_id)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let mut quote_item_ids_by_session: std::collections::HashMap<Uuid, Vec<Uuid>> =
        std::collections::HashMap::new();
    for row in &session_act_rows {
        let session_id: Uuid = row.try_get("session_id").map_err(|_| AppError::Internal)?;
        let quote_item_id: Uuid = row
            .try_get("quote_item_id")
            .map_err(|_| AppError::Internal)?;
        quote_item_ids_by_session
            .entry(session_id)
            .or_default()
            .push(quote_item_id);
    }

    // État de séance par acte (#6825) : un acte (`quote_item`) rattaché à une
    // `treatment_session` emprunte le statut et la date de rendez-vous de
    // cette séance pour son sous-titre (« Réalisé le … », « Séance du … ·
    // en cours »). Construit avant `sessions_by_plan` ci-dessous, qui
    // consomme `quote_item_ids_by_session` par `remove`.
    let mut session_status_by_id: std::collections::HashMap<
        Uuid,
        (String, Option<chrono::DateTime<chrono::Utc>>),
    > = std::collections::HashMap::new();
    for row in &session_rows {
        let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
        let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
        let appointment_starts_at: Option<chrono::DateTime<chrono::Utc>> = row
            .try_get("appointment_starts_at")
            .map_err(|_| AppError::Internal)?;
        session_status_by_id.insert(id, (status, appointment_starts_at));
    }

    let mut act_subtitle_by_item: std::collections::HashMap<Uuid, String> =
        std::collections::HashMap::new();
    for row in &session_act_rows {
        let session_id: Uuid = row.try_get("session_id").map_err(|_| AppError::Internal)?;
        let quote_item_id: Uuid = row
            .try_get("quote_item_id")
            .map_err(|_| AppError::Internal)?;
        if let Some((status, appointment_starts_at)) = session_status_by_id.get(&session_id) {
            act_subtitle_by_item.insert(
                quote_item_id,
                act_subtitle_for_session(status, *appointment_starts_at),
            );
        }
    }

    let mut sessions_by_plan: std::collections::HashMap<Uuid, Vec<CabinetTreatmentSessionItem>> =
        std::collections::HashMap::new();
    for row in &session_rows {
        let plan_id: Uuid = row.try_get("plan_id").map_err(|_| AppError::Internal)?;
        let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
        let position: i32 = row.try_get("position").map_err(|_| AppError::Internal)?;
        let duration_min: i32 = row
            .try_get("duration_min")
            .map_err(|_| AppError::Internal)?;
        let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
        let appointment_id: Option<Uuid> = row
            .try_get("appointment_id")
            .map_err(|_| AppError::Internal)?;
        let quote_item_ids = quote_item_ids_by_session.remove(&id).unwrap_or_default();
        sessions_by_plan
            .entry(plan_id)
            .or_default()
            .push(CabinetTreatmentSessionItem {
                id,
                position,
                duration_min,
                status,
                appointment_id,
                quote_item_ids,
            });
    }

    let mut acts_by_phase: std::collections::HashMap<Uuid, Vec<CabinetTreatmentPhaseAct>> =
        std::collections::HashMap::new();
    for row in &act_rows {
        let phase_id: Uuid = row.try_get("phase_id").map_err(|_| AppError::Internal)?;
        let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
        let label: String = row.try_get("label").map_err(|_| AppError::Internal)?;
        let ccam_code: Option<String> = row.try_get("ccam_code").map_err(|_| AppError::Internal)?;
        let tooth: Option<String> = row.try_get("tooth").map_err(|_| AppError::Internal)?;
        let amount_cents: i64 = row
            .try_get("amount_cents")
            .map_err(|_| AppError::Internal)?;
        let subtitle = act_subtitle_by_item
            .remove(&id)
            .unwrap_or_else(|| "À programmer".to_string());
        acts_by_phase
            .entry(phase_id)
            .or_default()
            .push(CabinetTreatmentPhaseAct {
                id,
                label,
                ccam_code,
                tooth,
                amount_cents,
                subtitle,
            });
    }

    let mut phases_by_plan: std::collections::HashMap<Uuid, Vec<CabinetTreatmentPhaseItem>> =
        std::collections::HashMap::new();
    for row in &phase_rows {
        let plan_id: Uuid = row.try_get("plan_id").map_err(|_| AppError::Internal)?;
        let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
        let position: i32 = row.try_get("position").map_err(|_| AppError::Internal)?;
        let title: String = row.try_get("title").map_err(|_| AppError::Internal)?;
        let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
        let acts = acts_by_phase.remove(&id).unwrap_or_default();
        phases_by_plan
            .entry(plan_id)
            .or_default()
            .push(CabinetTreatmentPhaseItem {
                id,
                position,
                title,
                status,
                acts,
            });
    }

    let mut data = Vec::with_capacity(plan_rows.len());
    for row in &plan_rows {
        let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
        let title: String = row.try_get("title").map_err(|_| AppError::Internal)?;
        let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
        let created_at: chrono::DateTime<chrono::Utc> =
            row.try_get("created_at").map_err(|_| AppError::Internal)?;
        data.push(CabinetTreatmentPlanItem {
            phases: phases_by_plan.remove(&id).unwrap_or_default(),
            sessions: sessions_by_plan.remove(&id).unwrap_or_default(),
            id,
            title,
            status,
            created_at: created_at.to_rfc3339(),
        });
    }

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        patient_id = %patient_id,
        count = data.len(),
        "cabinet treatment plans listed"
    );

    Ok(Json(ListCabinetTreatmentPlansResponse { data }))
}
