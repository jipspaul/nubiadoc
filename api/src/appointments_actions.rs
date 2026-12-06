//! Handlers d'action patient sur un RDV existant — `patch` (reprogrammation/
//! motif) et `cancel` — extrait de `appointments.rs` (refactor pur, aucun
//! changement de comportement, issue #4329) : `appointments.rs` dépassait
//! largement le plafond absolu de 700 lignes fixé par CLAUDE.md.
//!
//! `checkin`/`callback-request` vivent dans `appointments_checkin.rs`
//! (même famille d'actions patient, séparées uniquement pour rester sous
//! le plafond de taille — regrouper les 4 actions dans un seul fichier
//! comme suggéré par l'issue aurait produit ~724 lignes, au-delà du
//! plafond absolu). Les structs de réponse partagées avec
//! `appointments_read.rs`/`appointments_create.rs` (`AppointmentDetail`,
//! `ProviderDetail`, `CabinetInfo`) et les helpers de fetch/violation
//! vivent dans `appointments_response.rs`.

use axum::{
    body::Bytes,
    extract::{Extension, Path, State},
    Json,
};
use serde::{Deserialize, Serialize};
use sqlx::{Acquire, Row};
use uuid::Uuid;

use crate::{
    appointments_response::{
        fetch_beneficiary_for_response, fetch_cabinet_for_response, fetch_provider_for_response,
        is_exclusion_violation, AppointmentDetail, CabinetInfo, ProviderDetail,
    },
    auth::{AppError, PatientAccountClaims},
    notify, AppState, JobDispatcher,
};

/// Rôles cabinet notifiés à l'annulation d'un RDV par le patient (#6932) :
/// praticien + secrétariat, même périmètre que `QUOTE_SIGNED_NOTIFY_ROLES`
/// (billing.rs) / `MESSAGE_RECEIVED_NOTIFY_ROLES` (messaging.rs) — contrairement
/// à `APPOINTMENT_REQUESTED_NOTIFY_ROLES` (secrétariat seul), le praticien doit
/// aussi savoir que son planning vient de se libérer.
const APPOINTMENT_CANCELLED_BY_PATIENT_NOTIFY_ROLES: [&str; 2] = ["practitioner", "secretary"];

/// Rôles cabinet notifiés à la reprogrammation d'un RDV par le patient
/// (#8041) : même périmètre que `APPOINTMENT_CANCELLED_BY_PATIENT_NOTIFY_ROLES`
/// ci-dessus — le praticien voit son planning changer au même titre que pour
/// une annulation, pas seulement le secrétariat.
const APPOINTMENT_RESCHEDULED_BY_PATIENT_NOTIFY_ROLES: [&str; 2] = ["practitioner", "secretary"];

// ── Patch ────────────────────────────────────────────────────────────────────

/// Borne haute du motif de RDV, alignée sur `waiting_list.rs::MAX_MOTIF_LEN` (#7548).
const MAX_MOTIF_LEN: usize = 2_000;

/// Corps de la requête `PATCH /v1/appointments/:id`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PatchAppointmentBody {
    pub starts_at: Option<String>,
    pub motif: Option<String>,
}

/// `PATCH /v1/appointments/:id` — patient modifie son RDV (créneau ou motif),
/// y compris un RDV de dépendant (tutelle, `app.current_account_id` — #4388).
///
/// Token `kind:"patient"` requis. RLS ownership via `app.patient_account_id` (policy 0029) → 404.
/// Reprogrammation (`starts_at` fourni) hors délai (≥ 24 h avant le starts_at
/// source ET avant la destination) → `409 too_late` (#4574). Un PATCH `motif`
/// seul (sans `starts_at`) ne déplace rien : aucun préavis ne s'applique, il
/// reste accepté même à < 24 h du starts_at courant.
/// Conflit créneau (contrainte PG `23P01`) → `409 slot_taken`.
/// Audité (`update_appointment`) dans `audit_log`.
pub async fn patch_appointment(
    State(state): State<AppState>,
    Extension(dispatcher): Extension<std::sync::Arc<dyn JobDispatcher>>,
    claims: PatientAccountClaims,
    Path(appt_id): Path<Uuid>,
    Json(body): Json<PatchAppointmentBody>,
) -> Result<Json<AppointmentDetail>, AppError> {
    let new_starts_at: Option<chrono::DateTime<chrono::Utc>> = body
        .starts_at
        .as_deref()
        .map(|s| s.parse::<chrono::DateTime<chrono::Utc>>())
        .transpose()
        .map_err(|_| AppError::ValidationError)?;

    if let Some(motif) = body.motif.as_deref() {
        crate::text_validation::reject_nul_byte(motif)?;
        crate::text_validation::validate_max_len(motif, MAX_MOTIF_LEN)?;
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    // Scope patient — appointment_patient_read (policy 0029) → 404 si autre patient.
    sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Cf. get_appointment/cancel_appointment (#4388) : requis pour la branche
    // tutelle de appointment_patient_read (migration 0196, account_guardianship
    // RLS) — sans lui, un RDV de dépendant renvoie 404 alors que GET/cancel/
    // queue/directions le voient déjà tous.
    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(
        "SELECT id, starts_at, status, cabinet_id, slot_id, practitioner_id \
         FROM appointment \
         WHERE id = $1 AND deleted_at IS NULL",
    )
    .bind(appt_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let starts_at: chrono::DateTime<chrono::Utc> =
        row.try_get("starts_at").map_err(|_| AppError::Internal)?;
    let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
    let cabinet_id: Uuid = row.try_get("cabinet_id").map_err(|_| AppError::Internal)?;
    let slot_id: Option<Uuid> = row.try_get("slot_id").map_err(|_| AppError::Internal)?;
    let practitioner_id: Uuid = row
        .try_get("practitioner_id")
        .map_err(|_| AppError::Internal)?;

    if status != "requested" && status != "confirmed" {
        return Err(AppError::InvalidStatus);
    }

    // Scope cabinet — requis dès ici (avant la résolution du créneau
    // destination) car la policy RLS provider_unavailability_cabinet_isolation
    // (FORCE ROW LEVEL SECURITY, migration 0116) filtre sur app.current_cabinet_id :
    // sans ce set_config avant la requête NOT EXISTS provider_unavailability
    // ci-dessous, la sous-requête ne verrait aucune ligne et le garde-fou
    // #5481 serait un no-op silencieux.
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Reprogrammation : le nouveau créneau doit être validé côté serveur, comme
    // la réservation initiale (POST /v1/bookings exige un availability_slot réel).
    // Sinon un patient pouvait déplacer son RDV vers une date passée ou une heure
    // sans ouverture (03h17…) — RDV fantôme "requested" polluant la liste cabinet
    // (#3558). Le nouveau starts_at doit être (a) dans le futur ET (b) correspondre
    // à un créneau `open` du praticien. Les créneaux ouverts sont publiquement
    // lisibles (policy availability_slot_patient_read, 0117 — aucun GUC requis).
    let mut new_slot_id: Option<Uuid> = None;
    let mut new_slot_ends_at: Option<chrono::DateTime<chrono::Utc>> = None;
    if let Some(new_ts) = new_starts_at {
        if new_ts <= chrono::Utc::now() {
            return Err(AppError::SlotUnavailable);
        }
        // Préavis 24 h sur la SOURCE : ne s'applique qu'à un vrai changement de
        // créneau (reschedule), pas à un PATCH motif seul qui ne déplace rien
        // (#4574) — un RDV à < 24 h reste figé côté horaire mais son motif
        // demeure éditable. Le préavis destination est vérifié en plus ci-dessous.
        if chrono::Utc::now() >= starts_at - chrono::Duration::hours(24) {
            return Err(AppError::TooLate);
        }
        // Préavis 24 h évalué sur la DESTINATION, pas seulement la source (:80) :
        // sans ce contrôle, un RDV source >24h pouvait être déplacé vers un créneau
        // <24h (préavis contourné) et se retrouvait ensuite piégé — toute nouvelle
        // reprogrammation lit alors le nouveau starts_at <24h → 409 too_late à vie
        // (#3891, cul-de-sac one-way).
        if chrono::Utc::now() >= new_ts - chrono::Duration::hours(24) {
            return Err(AppError::TooLate);
        }
        let dest_slot = sqlx::query(
            "SELECT s.id, s.ends_at, EXISTS ( \
                 SELECT 1 FROM provider_unavailability pu \
                 WHERE pu.provider_id = s.provider_id \
                   AND pu.starts_at < s.ends_at \
                   AND pu.ends_at > s.starts_at \
             ) AS unavailable \
               FROM availability_slot s \
               JOIN provider p ON p.id = s.provider_id \
               WHERE p.practitioner_id = $1 \
                 AND s.starts_at = $2 \
                 AND s.status = 'open' \
                 AND s.online_booking = true \
                 AND s.deleted_at IS NULL",
        )
        .bind(practitioner_id)
        .bind(new_ts)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?
        .ok_or(AppError::SlotUnavailable)?;
        // provider_unavailability (#5481) : même garde que create_appointment
        // (appointments_create.rs:265-271/303-309) — sans elle, une
        // reprogrammation pouvait déplacer un RDV vers un créneau couvert par
        // une absence déclarée du praticien, alors que toutes les voies de
        // création l'excluent déjà. `slot_taken` (pas `slot_unavailable`) pour
        // rester cohérent avec le contrôle A du repro #5481 (création directe
        // dans l'absence → 409 slot_taken).
        if dest_slot
            .try_get::<bool, _>("unavailable")
            .map_err(|_| AppError::Internal)?
        {
            return Err(AppError::SlotTaken);
        }
        new_slot_id = Some(dest_slot.try_get("id").map_err(|_| AppError::Internal)?);
        new_slot_ends_at = Some(dest_slot.try_get("ends_at").map_err(|_| AppError::Internal)?);
    }

    // Scope cabinet déjà positionné ci-dessus (avant la résolution du
    // créneau destination, requis par la RLS provider_unavailability) —
    // réutilisé ici pour l'UPDATE (tenant_isolation) et l'audit.

    // Aligne la fenêtre sur le créneau de destination, pas sur la durée
    // source (#9026) : `dest_slot` ci-dessus est déjà résolu/vérifié et porte
    // la fenêtre `[starts_at, ends_at]` que `POST /v1/cabinet/appointments`
    // applique à la création — un RDV reprogrammé doit adopter cette même
    // fenêtre. Conserver la durée source laissait le RDV déborder du créneau
    // cible et recouvrir le créneau voisin, qui restait pourtant annoncé
    // `is_available:true` ("créneau fantôme", 409 slot_taken à la réservation).
    // 23P01 → slot_taken.
    // Un starts_at différent délie le RDV de son créneau d'origine et le
    // rattache au nouveau créneau de destination (slot_id = new_slot_id),
    // symétrique de create_appointment. Un changement de créneau repasse
    // aussi le RDV en 'requested' : le cabinet n'a confirmé que l'horaire
    // d'origine, pas le nouveau (symétrique de create_appointment qui naît
    // toujours 'requested') — sinon le patient s'auto-confirme un créneau
    // que le cabinet n'a jamais approuvé.
    let result = sqlx::query(
        "UPDATE appointment \
         SET \
           starts_at  = COALESCE($1, starts_at), \
           ends_at    = CASE WHEN $1 IS NOT NULL THEN $5 ELSE ends_at END, \
           motif      = COALESCE($2, motif), \
           slot_id    = CASE WHEN $1 IS NOT NULL THEN $4 ELSE slot_id END, \
           status     = CASE WHEN $1 IS NOT NULL THEN 'requested' ELSE status END, \
           updated_at = now() \
         WHERE id = $3 \
         RETURNING id, starts_at, ends_at, status, motif, practitioner_id, patient_id",
    )
    .bind(new_starts_at)
    .bind(body.motif.as_deref())
    .bind(id)
    .bind(new_slot_id)
    .bind(new_slot_ends_at)
    .fetch_one(&mut *tx)
    .await;

    let updated = match result {
        Ok(row) => row,
        Err(e) if is_exclusion_violation(&e) => return Err(AppError::SlotTaken),
        Err(_) => return Err(AppError::Internal),
    };

    // Libère l'ancien créneau (comme cancel_appointment) puisqu'il n'est plus occupé.
    // Best-effort : un AUTRE créneau `open` du même praticien peut déjà
    // chevaucher cette plage et faire violer `slot_practitioner_no_overlap`
    // (23P01) ici. La reprogrammation est l'opération primaire demandée : ce
    // conflit ne doit jamais la faire échouer (#5698, symétrique de
    // cancel_appointment #5392/#5393). On isole donc cette UPDATE dans un
    // savepoint pour pouvoir l'abandonner sans annuler le reste de la tx.
    if new_starts_at.is_some() {
        if let Some(sid) = slot_id {
            let mut savepoint = tx.begin().await.map_err(|_| AppError::Internal)?;
            let release = sqlx::query("UPDATE availability_slot SET status = 'open' WHERE id = $1")
                .bind(sid)
                .execute(&mut *savepoint)
                .await;
            match release {
                Ok(_) => savepoint.commit().await.map_err(|_| AppError::Internal)?,
                Err(e) if is_exclusion_violation(&e) => {
                    savepoint.rollback().await.map_err(|_| AppError::Internal)?
                }
                Err(_) => return Err(AppError::Internal),
            }
        }

        // Consomme le créneau de destination (symétrique de create_appointment,
        // l.1791-1801) : sinon il reste 'open' et apparaît comme réservable
        // dans la recherche publique alors qu'il est déjà occupé (#3707).
        if let Some(sid) = new_slot_id {
            sqlx::query(
                "UPDATE availability_slot SET status = 'booked', updated_at = now() \
                 WHERE id = $1",
            )
            .bind(sid)
            .execute(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;
        }
    }

    // Capturé avant le shadowing de `new_starts_at` ci-dessous (Option de la
    // requête → DateTime non-optionnel issu de la ligne `updated`).
    let rescheduled = new_starts_at.is_some();

    let appointment_id: Uuid = updated.try_get("id").map_err(|_| AppError::Internal)?;
    let new_starts_at: chrono::DateTime<chrono::Utc> = updated
        .try_get("starts_at")
        .map_err(|_| AppError::Internal)?;
    let new_ends_at: chrono::DateTime<chrono::Utc> =
        updated.try_get("ends_at").map_err(|_| AppError::Internal)?;
    let new_status: String = updated.try_get("status").map_err(|_| AppError::Internal)?;
    let new_motif: Option<String> = updated.try_get("motif").map_err(|_| AppError::Internal)?;
    let practitioner_id: Uuid = updated
        .try_get("practitioner_id")
        .map_err(|_| AppError::Internal)?;
    let patient_id: Uuid = updated
        .try_get("patient_id")
        .map_err(|_| AppError::Internal)?;

    sqlx::query(
        "INSERT INTO audit_log \
         (cabinet_id, actor_id, actor_role, action, entity, entity_id) \
         VALUES ($1, $2, 'patient', 'update_appointment', 'appointment', $3)",
    )
    .bind(cabinet_id)
    .bind(claims.sub)
    .bind(id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let (provider_id, provider_display_name, provider_specialty) =
        fetch_provider_for_response(&mut tx, practitioner_id).await?;
    let (cabinet_name, cabinet_address, cabinet_phone) =
        fetch_cabinet_for_response(&mut tx, cabinet_id, practitioner_id).await?;
    let beneficiary =
        fetch_beneficiary_for_response(&mut tx, patient_id, claims.account_id).await?;

    // Notifie le cabinet de la reprogrammation (#8041) : jumeau manquant de
    // `appointment_requested` (appointments_create.rs), `patient_checked_in`/
    // `callback_requested` (appointments_checkin.rs) et
    // `appointment_cancelled_by_patient` (ci-dessus) — seul événement
    // patient → cabinet qui ne prévenait personne. Uniquement sur un vrai
    // déplacement (`new_starts_at` posé) : un PATCH motif seul ne bouge rien
    // côté agenda.
    let push_targets = if rescheduled {
        notify::notify_cabinet_staff(
            &mut tx,
            cabinet_id,
            &APPOINTMENT_RESCHEDULED_BY_PATIENT_NOTIFY_ROLES,
            "appointment_rescheduled_by_patient",
            "Rendez-vous reprogrammé par le patient",
            serde_json::json!({ "appointment_id": id }),
        )
        .await?
    } else {
        Vec::new()
    };

    tx.commit().await.map_err(|_| AppError::Internal)?;

    // Push temps réel/mobile APRÈS commit (pattern pharmacy/orders.rs, #6329).
    for (app_user_id, notification_id) in push_targets {
        dispatcher.enqueue_push_notification(app_user_id, notification_id);
    }

    tracing::info!(
        account_id = %claims.account_id,
        appointment_id = %id,
        "appointment patched"
    );

    Ok(Json(AppointmentDetail {
        id: appointment_id,
        starts_at: new_starts_at.to_rfc3339(),
        ends_at: new_ends_at.to_rfc3339(),
        status: new_status,
        motif: new_motif,
        provider: ProviderDetail {
            id: provider_id,
            display_name: provider_display_name,
            specialty: provider_specialty,
        },
        cabinet: CabinetInfo {
            id: cabinet_id,
            name: cabinet_name,
            address: cabinet_address,
            phone: cabinet_phone,
        },
        beneficiary,
        // Non lu/reporté ici (retiming ne touche pas callback_requested_at) —
        // GET /appointments/:id reste la source de vérité pour ce champ.
        callback_requested_at: None,
        // patch_appointment ne mène jamais à `cancelled` (reschedule only).
        cancel_reason: None,
    }))
}

// ── Cancel ──────────────────────────────────────────────────────────────────

/// Corps optionnel de `POST /v1/appointments/:id/cancel`.
#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
pub struct CancelBody {
    pub reason: Option<String>,
}

/// Réponse de `POST /v1/appointments/:id/cancel`.
#[derive(Serialize)]
pub struct CancelResponse {
    pub appointment_id: Uuid,
    pub status: String,
}

/// `POST /v1/appointments/:id/cancel` — patient annule son RDV, libère le créneau.
/// Si le RDV est `checked_in`, permet de sortir de la file d'attente (→ `no_show`).
///
/// Token `kind:"patient"` requis. RLS ownership via `app.patient_account_id` (policy 0029) → 404.
/// Vérifie status IN ('requested','confirmed','checked_in') → sinon `409 {"error":"invalid_status"}`.
/// Vérifie starts_at > now() + 2h → sinon `409 {"error":"too_late"}` — sauf si déjà `checked_in`,
/// si starts_at est déjà dans le passé (#3811, évite le cul-de-sac des RDV périmés), ou si le
/// RDV est encore `requested` (#3862, le cabinet n'a rien confirmé/engagé sur un booking <2h).
pub async fn cancel_appointment(
    State(state): State<AppState>,
    Extension(dispatcher): Extension<std::sync::Arc<dyn JobDispatcher>>,
    claims: PatientAccountClaims,
    Path(appt_id): Path<Uuid>,
    body: Bytes,
) -> Result<Json<CancelResponse>, AppError> {
    let body: CancelBody = crate::optional_json_body::parse_optional_json_body(&body)?;
    let reason = body.reason;
    if let Some(reason) = reason.as_deref() {
        crate::text_validation::reject_nul_byte(reason)?;
    }
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    // Scope patient — appointment_patient_read (policy 0029) → 404 si autre patient.
    sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // La branche tutelle de appointment_patient_read (migration 0196) lit
    // account_guardianship, dont la policy `guardianship_owner_select` exige
    // app.current_account_id (pas app.patient_account_id) — même GUC que
    // create_appointment pose déjà pour vérifier la tutelle à la création.
    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // `FOR UPDATE` engage aussi les policies RLS `ALL` (tenant_isolation,
    // appointment_completion), pas seulement `appointment_patient_read`
    // (SELECT) — contrairement à un simple SELECT, elles ne s'effacent plus
    // derrière l'OR de policies permissives dès qu'une clause de verrou est
    // présente. Sans `app.current_cabinet_id` posé en amont, ces policies
    // exigent un GUC qu'on ne connaît pas encore (le patient n'a que son
    // compte, pas le cabinet) : le verrou ne voit alors plus aucune ligne —
    // 404 au lieu de 200/409. On résout donc cabinet_id via un lookup
    // ownership non verrouillé (`appointment_patient_read` suffit, lui ne
    // dépend pas de app.current_cabinet_id) avant de poser le verrou.
    let cabinet_id: Uuid = sqlx::query_scalar(
        "SELECT cabinet_id FROM appointment WHERE id = $1 AND deleted_at IS NULL",
    )
    .bind(appt_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Le SELECT de statut est posé sous verrou FOR UPDATE (#8812, même
    // pattern que cancel_cabinet_appointment_tx/start_consultation/
    // no_show_appointment, #8735/#8742/#8743) : sans lui, N annulations
    // concurrentes lisaient toutes un statut annulable, passaient toutes la
    // garde ci-dessous (évaluée en mémoire sur la valeur lue), et
    // dupliquaient chacune l'UPDATE, l'audit_log et la notification cabinet.
    let row = sqlx::query(
        "SELECT id, starts_at, status, slot_id \
         FROM appointment a \
         WHERE id = $1 AND deleted_at IS NULL \
         FOR UPDATE OF a",
    )
    .bind(appt_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let starts_at: chrono::DateTime<chrono::Utc> =
        row.try_get("starts_at").map_err(|_| AppError::Internal)?;
    let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
    let slot_id: Option<Uuid> = row.try_get("slot_id").map_err(|_| AppError::Internal)?;

    if status != "requested" && status != "confirmed" && status != "checked_in" {
        return Err(AppError::InvalidStatus);
    }

    // Annulation refusée si le RDV démarre dans moins de 2 heures — sauf pour un
    // patient déjà checked_in, qui doit pouvoir sortir de la file à tout moment,
    // et sauf si starts_at est déjà dans le passé : la fenêtre des 2h est alors
    // déjà révolue et bloquer indéfiniment créerait un cul-de-sac (#3811) pour
    // les RDV résiduels créés avant le déploiement des gardes amont (#3750).
    //
    // Sauf aussi `requested` (#3862) : create_appointment n'applique aucune
    // borne de délai amont quand un slot_id est fourni (booking direct) — un
    // créneau réservable jusqu'à sa dernière minute produit un `requested`
    // immédiatement dans la fenêtre des 2h, donc ni annulable (too_late) ni
    // reprogrammable (garde 24h de patch_appointment) ni check-in (exige
    // confirmed). Le cabinet n'a encore rien confirmé/engagé sur un
    // `requested` : le patient doit pouvoir le retirer à tout moment.
    let now = chrono::Utc::now();
    if status != "checked_in"
        && status != "requested"
        && now < starts_at
        && now >= starts_at - chrono::Duration::hours(2)
    {
        return Err(AppError::TooLate);
    }

    // Un checked_in qui quitte la file est un no_show (il n'a pas été vu) ; sinon annulation classique.
    let new_status = if status == "checked_in" {
        "no_show"
    } else {
        "cancelled"
    };

    // app.current_cabinet_id (tenant_isolation, UPDATE + audit) est déjà posé
    // plus haut, avant le SELECT FOR UPDATE — même GUC, même transaction.
    sqlx::query(
        "UPDATE appointment \
         SET status = $2, cancelled_at = now(), cancel_reason = $3, updated_at = now() \
         WHERE id = $1",
    )
    .bind(id)
    .bind(new_status)
    .bind(reason.as_deref())
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Libération du créneau d'origine : best-effort. Un AUTRE créneau `open`
    // du même praticien peut déjà chevaucher cette plage (#5392) et faire
    // violer `slot_practitioner_no_overlap` (23P01) ici. L'annulation du RDV
    // est l'opération primaire demandée par le patient (#5393) : ce conflit
    // ne doit jamais la faire échouer. On isole donc cette UPDATE dans un
    // savepoint pour pouvoir l'abandonner sans annuler le reste de la tx.
    if let Some(sid) = slot_id {
        let mut savepoint = tx.begin().await.map_err(|_| AppError::Internal)?;
        let release = sqlx::query("UPDATE availability_slot SET status = 'open' WHERE id = $1")
            .bind(sid)
            .execute(&mut *savepoint)
            .await;
        match release {
            Ok(_) => savepoint.commit().await.map_err(|_| AppError::Internal)?,
            Err(e) if is_exclusion_violation(&e) => {
                savepoint.rollback().await.map_err(|_| AppError::Internal)?
            }
            Err(_) => return Err(AppError::Internal),
        }
    }

    sqlx::query(
        "INSERT INTO audit_log \
         (cabinet_id, actor_id, actor_role, action, entity, entity_id) \
         VALUES ($1, $2, 'patient', 'cancel_appointment', 'appointment', $3)",
    )
    .bind(cabinet_id)
    .bind(claims.sub)
    .bind(id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Notifie le cabinet de l'annulation (#6932) : jusqu'ici seul l'état
    // serveur changeait, le créneau libéré ne remontait jamais côté
    // secrétariat/praticien — jumeau manquant de `appointment_requested`
    // (appointments_create.rs) et `patient_checked_in` (appointments_checkin.rs),
    // les deux autres événements patient → cabinet du même parcours. Seule
    // une vraie annulation est notifiée (pas un `checked_in` qui quitte la
    // file en `no_show` : le RDV a eu lieu au sens créneau).
    let push_targets = if new_status == "cancelled" {
        notify::notify_cabinet_staff(
            &mut tx,
            cabinet_id,
            &APPOINTMENT_CANCELLED_BY_PATIENT_NOTIFY_ROLES,
            "appointment_cancelled_by_patient",
            "Rendez-vous annulé par le patient",
            serde_json::json!({ "appointment_id": id, "reason": reason }),
        )
        .await?
    } else {
        Vec::new()
    };

    tx.commit().await.map_err(|_| AppError::Internal)?;

    // Push temps réel/mobile APRÈS commit (pattern pharmacy/orders.rs, #6329).
    for (app_user_id, notification_id) in push_targets {
        dispatcher.enqueue_push_notification(app_user_id, notification_id);
    }

    tracing::info!(
        account_id = %claims.account_id,
        appointment_id = %id,
        "appointment cancelled"
    );

    Ok(Json(CancelResponse {
        appointment_id: id,
        status: new_status.to_string(),
    }))
}
