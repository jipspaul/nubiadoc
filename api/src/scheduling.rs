//! Handler `GET /v1/cabinet/agenda` — agenda du cabinet pour le secrétariat et le praticien.

use std::sync::Arc;

use axum::{
    body::Bytes,
    extract::{rejection::JsonRejection, Extension, Path, Query, State},
    http::StatusCode,
    Json,
};
use chrono::{Datelike, TimeZone};
use serde::{Deserialize, Serialize};
use serde_json::json;
use sqlx::{Acquire, Row};
use uuid::Uuid;

use crate::{
    auth::{AppError, ProPractitionerClaims, ProSecretaryPlusClaims},
    notify, patient_guardianship, AppState, JobDispatcher,
};

/// Borne UTC de minuit local pour une date cabinet (#6577) : le marché
/// nubiadoc est mono-fuseau (`Europe/Paris`), donc pas de dépendance
/// `chrono-tz` — juste la règle UE de passage heure d'été/hiver (dernier
/// dimanche de mars/octobre à 01:00 UTC).
fn paris_midnight_utc(date: chrono::NaiveDate) -> Result<chrono::DateTime<chrono::Utc>, AppError> {
    let ndt = date.and_hms_opt(0, 0, 0).ok_or(AppError::ValidationError)?;
    let offset_hours = paris_utc_offset_hours(date);
    Ok(chrono::Utc.from_utc_datetime(&ndt) - chrono::Duration::hours(offset_hours))
}

/// Décalage `Europe/Paris` (heures) applicable à minuit local de `date` :
/// +2 (CEST) entre le dernier dimanche de mars et le dernier dimanche
/// d'octobre, +1 (CET) sinon.
pub(crate) fn paris_utc_offset_hours(date: chrono::NaiveDate) -> i64 {
    let year = date.year();
    let dst_start = last_sunday_of_month(year, 3);
    let dst_end = last_sunday_of_month(year, 10);
    if date >= dst_start && date < dst_end {
        2
    } else {
        1
    }
}

/// Date lisible `jj/mm/aaaa` en heure locale `Europe/Paris` d'un instant UTC
/// (#7134) : les documents remis au patient/pharmacien (ordonnance, devis)
/// doivent afficher une date humaine en heure locale, pas un horodatage
/// machine RFC 3339 en UTC à la microseconde — sinon la date affichée peut
/// être fausse d'un jour pour une signature en soirée en heure d'été.
pub(crate) fn format_paris_date(dt: chrono::DateTime<chrono::Utc>) -> String {
    let offset_hours = paris_utc_offset_hours(dt.date_naive());
    let paris_dt = dt + chrono::Duration::hours(offset_hours);
    paris_dt.format("%d/%m/%Y").to_string()
}

/// Heure locale Paris `HH:MM` d'un instant UTC — pendant de
/// [`format_paris_date`] pour les courriers types (`{{rdv.heure}}`, #7197).
pub(crate) fn format_paris_time(dt: chrono::DateTime<chrono::Utc>) -> String {
    let offset_hours = paris_utc_offset_hours(dt.date_naive());
    let paris_dt = dt + chrono::Duration::hours(offset_hours);
    paris_dt.format("%H:%M").to_string()
}

fn last_sunday_of_month(year: i32, month: u32) -> chrono::NaiveDate {
    let first_of_next = if month == 12 {
        chrono::NaiveDate::from_ymd_opt(year + 1, 1, 1)
    } else {
        chrono::NaiveDate::from_ymd_opt(year, month + 1, 1)
    }
    .expect("mois valide");
    let last_of_month = first_of_next - chrono::Duration::days(1);
    let days_since_sunday = last_of_month.weekday().num_days_from_sunday();
    last_of_month - chrono::Duration::days(days_since_sunday as i64)
}

/// Date locale « aujourd'hui » `Europe/Paris` à l'instant courant (#7421) —
/// à utiliser comme défaut partout où le "jour" du cabinet doit suivre
/// l'horloge locale plutôt que le calendrier UTC. `Utc::now().date_naive()`
/// reste sur la date UTC de la veille jusqu'à 22h (CEST) / 23h (CET), alors
/// qu'il est déjà le lendemain à Paris : utiliser ce calendrier-là comme
/// défaut fait paraître vide la fenêtre "aujourd'hui"
/// ([`cabinet_local_days_utc_range`]) pour le reste de la soirée.
pub(crate) fn paris_today() -> chrono::NaiveDate {
    let now = chrono::Utc::now();
    let offset_hours = paris_utc_offset_hours(now.date_naive());
    (now + chrono::Duration::hours(offset_hours)).date_naive()
}

/// Fenêtre `[début, fin[` en UTC pour `days` jours locaux cabinet à partir de
/// `base_date` (#6577) : la journée du cabinet se découpe sur minuit local,
/// pas minuit UTC.
///
/// `pub(crate)` : réutilisée par `cabinet_briefs.rs` (#7192) pour les mêmes
/// fenêtres jour/semaine que l'agenda, plutôt que de dupliquer la logique
/// DST `Europe/Paris`.
pub(crate) fn cabinet_local_days_utc_range(
    base_date: chrono::NaiveDate,
    days: i64,
) -> Result<(chrono::DateTime<chrono::Utc>, chrono::DateTime<chrono::Utc>), AppError> {
    let end_date = base_date + chrono::Duration::days(days);
    Ok((
        paris_midnight_utc(base_date)?,
        paris_midnight_utc(end_date)?,
    ))
}

const VALID_AGENDA_VIEWS: [&str; 2] = ["day", "week"];

#[derive(Deserialize)]
pub struct AgendaQuery {
    /// "day" (défaut) ou "week".
    pub view: Option<String>,
    /// Filtre optionnel sur un praticien.
    pub practitioner_id: Option<Uuid>,
    /// Date ISO 8601 "YYYY-MM-DD" (défaut : aujourd'hui UTC).
    pub date: Option<String>,
}

#[derive(Serialize)]
pub struct PractitionerItem {
    pub id: Uuid,
    pub display_name: Option<String>,
    pub specialite: Option<String>,
}

#[derive(Serialize)]
pub struct AgendaSlot {
    pub id: Uuid,
    pub practitioner_id: Uuid,
    pub starts_at: String,
    pub ends_at: String,
    pub status: String,
    /// Motif administratif (R.4127-72 : visible secrétariat+).
    pub motif_admin: Option<String>,
    /// Motif d'annulation (`appointment.cancel_reason`, #8605) — `None` hors
    /// `cancelled`/`no_show`. Jusqu'ici écrit par `cancel_appointment`/
    /// `cancel_cabinet_appointment`/`patch_cabinet_appointment` mais jamais relu :
    /// le cabinet voyait le statut `cancelled` sans jamais savoir pourquoi.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cancel_reason: Option<String>,
    /// Nom du patient (donnée administrative, visible secrétariat+) —
    /// sans lui l'agenda titrait par le motif technique (#3371).
    pub patient_name: Option<String>,
    /// Id du patient — permet au volet de détail de charger sa fiche
    /// (téléphone, couverture, cf. #7048/#7063).
    pub patient_id: Option<Uuid>,
    /// Date de création du RDV (`appointment.created_at`) — alimente le
    /// « Créé le » du volet de détail (#6697).
    pub created_at: String,
}

#[derive(Serialize)]
pub struct AgendaResponse {
    pub practitioners: Vec<PractitionerItem>,
    pub slots: Vec<AgendaSlot>,
}

/// `GET /v1/cabinet/agenda` — agenda du cabinet (praticiens + créneaux).
///
/// Token pro requis (secretary, practitioner, admin) — patient → 403.
/// `cabinet_id` extrait du JWT, jamais du query string (invariant tenancy).
/// RLS scopé via `app.current_cabinet_id`. Secrétariat : `motif_admin` uniquement (R.4127-72).
/// Query params : `view=day|week`, `practitioner_id=<uuid>`, `date=YYYY-MM-DD`.
pub async fn get_cabinet_agenda(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Query(params): Query<AgendaQuery>,
) -> Result<Json<AgendaResponse>, AppError> {
    let base_date = match params.date.as_deref() {
        Some(s) => chrono::NaiveDate::parse_from_str(s, "%Y-%m-%d")
            .map_err(|_| AppError::ValidationError)?,
        None => chrono::Utc::now().date_naive(),
    };

    let days: i64 = match params.view.as_deref() {
        None => 1,
        Some(v) if VALID_AGENDA_VIEWS.contains(&v.to_lowercase().as_str()) => {
            if v.eq_ignore_ascii_case("week") {
                7
            } else {
                1
            }
        }
        Some(_) => return Err(AppError::ValidationError),
    };
    let (range_start, range_end) = cabinet_local_days_utc_range(base_date, days)?;

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // R10 : secrétaires scopées au secrétariat actif — praticiens assignés uniquement.
    // Praticiens du cabinet (tous rôles) ou filtrés par secrétariat (role=secretary).
    let pract_rows = if claims.role == "secretary" {
        if let Some(sid) = claims.secretariat_id {
            sqlx::query(
                "SELECT p.id, pr.display_name, p.specialite \
                 FROM practitioner p \
                 LEFT JOIN provider pr ON pr.practitioner_id = p.id \
                 WHERE p.cabinet_id = $1 \
                   AND EXISTS ( \
                       SELECT 1 FROM provider_secretariat ps \
                       WHERE ps.provider_id = pr.id \
                         AND ps.secretariat_id = $2 \
                         AND ps.active = true \
                   ) \
                 ORDER BY pr.display_name NULLS LAST, p.id",
            )
            .bind(claims.cabinet_id)
            .bind(sid)
            .fetch_all(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?
        } else {
            // Secrétaire sans secrétariat actif : aucun praticien visible.
            vec![]
        }
    } else {
        sqlx::query(
            "SELECT p.id, pr.display_name, p.specialite \
             FROM practitioner p \
             LEFT JOIN provider pr ON pr.practitioner_id = p.id \
             WHERE p.cabinet_id = $1 \
             ORDER BY pr.display_name NULLS LAST, p.id",
        )
        .bind(claims.cabinet_id)
        .fetch_all(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?
    };

    let practitioners = pract_rows
        .into_iter()
        .map(|row| {
            let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
            let display_name: Option<String> = row
                .try_get("display_name")
                .map_err(|_| AppError::Internal)?;
            let specialite: Option<String> =
                row.try_get("specialite").map_err(|_| AppError::Internal)?;
            Ok(PractitionerItem {
                id,
                display_name,
                specialite,
            })
        })
        .collect::<Result<Vec<_>, AppError>>()?;

    // Créneaux dans la plage, filtrés optionnellement par praticien.
    // R10 : secrétaires scopées au secrétariat actif via provider_secretariat.
    let slot_rows = if let Some(pid) = params.practitioner_id {
        if claims.role == "secretary" {
            if let Some(sid) = claims.secretariat_id {
                sqlx::query(
                    "SELECT a.id, a.practitioner_id, a.starts_at, a.ends_at, a.status, a.motif, a.cancel_reason, a.created_at, \
                            NULLIF(TRIM(COALESCE(p.first_name,'') || ' ' || COALESCE(p.last_name,'')), '') AS patient_name, \
                            p.id AS patient_id \
                     FROM appointment a \
                     LEFT JOIN patient p ON p.id = a.patient_id AND p.deleted_at IS NULL \
                     WHERE a.deleted_at IS NULL \
                       AND a.starts_at >= $1 AND a.starts_at < $2 \
                       AND a.practitioner_id = $3 \
                       AND EXISTS ( \
                           SELECT 1 FROM provider pr \
                           JOIN provider_secretariat ps ON ps.provider_id = pr.id \
                           WHERE pr.practitioner_id = a.practitioner_id \
                             AND ps.secretariat_id = $4 \
                             AND ps.active = true \
                       ) \
                     ORDER BY a.starts_at",
                )
                .bind(range_start)
                .bind(range_end)
                .bind(pid)
                .bind(sid)
                .fetch_all(&mut *tx)
                .await
                .map_err(|_| AppError::Internal)?
            } else {
                vec![]
            }
        } else {
            sqlx::query(
                "SELECT a.id, a.practitioner_id, a.starts_at, a.ends_at, a.status, a.motif, a.cancel_reason, a.created_at, \
                        NULLIF(TRIM(COALESCE(p.first_name,'') || ' ' || COALESCE(p.last_name,'')), '') AS patient_name, \
                        p.id AS patient_id \
                 FROM appointment a \
                 LEFT JOIN patient p ON p.id = a.patient_id AND p.deleted_at IS NULL \
                 WHERE a.deleted_at IS NULL \
                   AND a.starts_at >= $1 AND a.starts_at < $2 \
                   AND a.practitioner_id = $3 \
                 ORDER BY a.starts_at",
            )
            .bind(range_start)
            .bind(range_end)
            .bind(pid)
            .fetch_all(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?
        }
    } else if claims.role == "secretary" {
        if let Some(sid) = claims.secretariat_id {
            sqlx::query(
                "SELECT a.id, a.practitioner_id, a.starts_at, a.ends_at, a.status, a.motif, a.cancel_reason, a.created_at, \
                        NULLIF(TRIM(COALESCE(p.first_name,'') || ' ' || COALESCE(p.last_name,'')), '') AS patient_name, \
                        p.id AS patient_id \
                 FROM appointment a \
                 LEFT JOIN patient p ON p.id = a.patient_id AND p.deleted_at IS NULL \
                 WHERE a.deleted_at IS NULL \
                   AND a.starts_at >= $1 AND a.starts_at < $2 \
                   AND EXISTS ( \
                       SELECT 1 FROM provider pr \
                       JOIN provider_secretariat ps ON ps.provider_id = pr.id \
                       WHERE pr.practitioner_id = a.practitioner_id \
                         AND ps.secretariat_id = $3 \
                         AND ps.active = true \
                   ) \
                 ORDER BY a.starts_at",
            )
            .bind(range_start)
            .bind(range_end)
            .bind(sid)
            .fetch_all(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?
        } else {
            vec![]
        }
    } else {
        sqlx::query(
            "SELECT a.id, a.practitioner_id, a.starts_at, a.ends_at, a.status, a.motif, a.cancel_reason, a.created_at, \
                    NULLIF(TRIM(COALESCE(p.first_name,'') || ' ' || COALESCE(p.last_name,'')), '') AS patient_name, \
                    p.id AS patient_id \
             FROM appointment a \
             LEFT JOIN patient p ON p.id = a.patient_id AND p.deleted_at IS NULL \
             WHERE a.deleted_at IS NULL \
               AND a.starts_at >= $1 AND a.starts_at < $2 \
             ORDER BY a.starts_at",
        )
        .bind(range_start)
        .bind(range_end)
        .fetch_all(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?
    };

    tx.commit().await.map_err(|_| AppError::Internal)?;

    // Cloisonnement R.4127-72 : le secrétariat voit le motif admin uniquement.
    // Lorsque motif_clinique sera ajouté au schéma, l'exclure si role == "secretary".
    let _show_clinical = claims.role != "secretary";

    let slots = slot_rows
        .into_iter()
        .map(|row| {
            let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
            let practitioner_id: Uuid = row
                .try_get("practitioner_id")
                .map_err(|_| AppError::Internal)?;
            let starts_at: chrono::DateTime<chrono::Utc> =
                row.try_get("starts_at").map_err(|_| AppError::Internal)?;
            let ends_at: chrono::DateTime<chrono::Utc> =
                row.try_get("ends_at").map_err(|_| AppError::Internal)?;
            let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
            let motif_admin: Option<String> =
                row.try_get("motif").map_err(|_| AppError::Internal)?;
            let cancel_reason: Option<String> = row
                .try_get("cancel_reason")
                .map_err(|_| AppError::Internal)?;
            let patient_name: Option<String> = row
                .try_get("patient_name")
                .map_err(|_| AppError::Internal)?;
            let patient_id: Option<Uuid> =
                row.try_get("patient_id").map_err(|_| AppError::Internal)?;
            let created_at: chrono::DateTime<chrono::Utc> =
                row.try_get("created_at").map_err(|_| AppError::Internal)?;
            Ok(AgendaSlot {
                id,
                practitioner_id,
                starts_at: starts_at.to_rfc3339(),
                ends_at: ends_at.to_rfc3339(),
                status,
                motif_admin,
                cancel_reason,
                patient_name,
                patient_id,
                created_at: created_at.to_rfc3339(),
            })
        })
        .collect::<Result<Vec<_>, AppError>>()?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        role = %claims.role,
        date = %base_date,
        slot_count = slots.len(),
        "cabinet agenda queried"
    );

    Ok(Json(AgendaResponse {
        practitioners,
        slots,
    }))
}

#[derive(Serialize)]
pub struct CallNextResponse {
    pub called: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub appointment_id: Option<Uuid>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub patient_display_name: Option<String>,
}

/// `POST /v1/cabinet/waiting-room/call-next` — appelle le prochain patient checked-in.
///
/// Token pro secretary+ requis (`ProSecretaryPlusClaims` — secretary, practitioner,
/// admin ; patient → 403). Poste comptoir secrétariat, maquette design-v2 (#6214) :
/// l'action primaire de l'écran salle d'attente doit rester utilisable par le
/// secrétariat, au même périmètre R10 que `get_waiting_room` (scope secretariat_id).
/// RLS scopé via `app.current_cabinet_id`. Passe le statut `checked_in` → `in_progress`.
/// Aucun patient en file (ou secrétaire sans secretariat_id actif) → `{ called: false }`.
/// Un praticien n'a jamais plus d'un rendez-vous `in_progress` à la fois (#8881) :
/// le praticien qui a déjà un patient en consultation reçoit `409 invalid_status` ;
/// côté secrétariat/admin, qui appellent à travers plusieurs praticiens, les
/// praticiens déjà occupés sont simplement sautés au profit du prochain patient
/// d'un praticien libre.
/// Notification stub (NUB-T3).
pub async fn call_next_patient(
    State(state): State<AppState>,
    Extension(hub): Extension<Arc<crate::realtime::WsHub>>,
    Extension(dispatcher): Extension<std::sync::Arc<dyn JobDispatcher>>,
    claims: ProSecretaryPlusClaims,
) -> Result<Json<CallNextResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Un praticien n'appelle que ses propres patients — l'admin voit tout le cabinet.
    let practitioner_filter: Option<Uuid> = if claims.role == "practitioner" {
        let prac_row =
            sqlx::query("SELECT id FROM practitioner WHERE cabinet_id = $1 AND user_id = $2")
                .bind(claims.cabinet_id)
                .bind(claims.sub)
                .fetch_optional(&mut *tx)
                .await
                .map_err(|_| AppError::Internal)?
                .ok_or(AppError::Forbidden)?;
        Some(prac_row.try_get("id").map_err(|_| AppError::Internal)?)
    } else {
        None
    };

    // Garde #8881 : un praticien ne reçoit qu'un patient à la fois. Sans
    // cette vérification, plusieurs `call-next` d'affilée faisaient toutes
    // passer `checked_in` → `in_progress`, basculant plusieurs patients du
    // MÊME praticien « en consultation » simultanément (chacun recevait
    // « C'est votre tour » et perdait sa position/estimation d'attente).
    // Bornée à la même fenêtre glissante (now ± 1 jour) que `get_waiting_room`
    // (#8899) : sans borne, un `in_progress` zombie jamais clôturé (seed, ronde
    // passée) bloquait `call-next` pour ce praticien À VIE, alors même que
    // `get_waiting_room` ne l'affiche déjà plus (hors fenêtre).
    if let Some(practitioner_id) = practitioner_filter {
        let already_in_progress = sqlx::query(
            "SELECT 1 FROM appointment \
             WHERE practitioner_id = $1 AND status = 'in_progress' AND deleted_at IS NULL \
               AND starts_at >= now() - interval '1 day' \
               AND starts_at < now() + interval '1 day' \
             LIMIT 1",
        )
        .bind(practitioner_id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?
        .is_some();
        if already_in_progress {
            return Err(AppError::InvalidStatus);
        }
    }

    // Prochain rendez-vous checked_in (FIFO sur checkin_at).
    // FOR UPDATE SKIP LOCKED évite les doubles appels concurrents.
    // Fenêtre GLISSANTE (now ± 1 jour), PAS `date_trunc('day', now())` : un patient
    // qui a check-in juste avant minuit et attend encore doit rester appelable après
    // minuit. Même fenêtre que `get_waiting_room` (#4869) : les deux endpoints doivent
    // partager le même périmètre pour rester cohérents (test call_next_practitioner_happy_path).
    let maybe_apt = if let Some(practitioner_id) = practitioner_filter {
        sqlx::query(
            "SELECT id, patient_id FROM appointment \
             WHERE status = 'checked_in' AND deleted_at IS NULL AND practitioner_id = $1 \
               AND starts_at >= now() - interval '1 day' \
               AND starts_at < now() + interval '1 day' \
             ORDER BY checkin_at ASC NULLS LAST, starts_at ASC \
             LIMIT 1 \
             FOR UPDATE SKIP LOCKED",
        )
        .bind(practitioner_id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?
    } else if claims.role == "secretary" {
        // R10 : secrétaire scopée au secrétariat actif — ne peut appeler que les
        // patients des praticiens assignés (même EXISTS que `get_waiting_room`).
        let Some(secretariat_id) = claims.secretariat_id else {
            tx.commit().await.map_err(|_| AppError::Internal)?;
            return Ok(Json(CallNextResponse {
                called: false,
                appointment_id: None,
                patient_display_name: None,
            }));
        };
        sqlx::query(
            "SELECT a.id, a.patient_id FROM appointment a \
             WHERE a.status = 'checked_in' AND a.deleted_at IS NULL \
               AND a.starts_at >= now() - interval '1 day' \
               AND a.starts_at < now() + interval '1 day' \
               AND EXISTS ( \
                   SELECT 1 FROM provider pr \
                   JOIN provider_secretariat ps ON ps.provider_id = pr.id \
                   WHERE pr.practitioner_id = a.practitioner_id \
                     AND ps.secretariat_id = $1 \
                     AND ps.active = true \
               ) \
               AND NOT EXISTS ( \
                   SELECT 1 FROM appointment ip \
                   WHERE ip.practitioner_id = a.practitioner_id \
                     AND ip.status = 'in_progress' AND ip.deleted_at IS NULL \
                     AND ip.starts_at >= now() - interval '1 day' \
                     AND ip.starts_at < now() + interval '1 day' \
               ) \
             ORDER BY a.checkin_at ASC NULLS LAST, a.starts_at ASC \
             LIMIT 1 \
             FOR UPDATE SKIP LOCKED",
        )
        .bind(secretariat_id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?
    } else {
        sqlx::query(
            "SELECT a.id, a.patient_id FROM appointment a \
             WHERE a.status = 'checked_in' AND a.deleted_at IS NULL \
               AND a.starts_at >= now() - interval '1 day' \
               AND a.starts_at < now() + interval '1 day' \
               AND NOT EXISTS ( \
                   SELECT 1 FROM appointment ip \
                   WHERE ip.practitioner_id = a.practitioner_id \
                     AND ip.status = 'in_progress' AND ip.deleted_at IS NULL \
                     AND ip.starts_at >= now() - interval '1 day' \
                     AND ip.starts_at < now() + interval '1 day' \
               ) \
             ORDER BY a.checkin_at ASC NULLS LAST, a.starts_at ASC \
             LIMIT 1 \
             FOR UPDATE SKIP LOCKED",
        )
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?
    };

    let Some(apt_row) = maybe_apt else {
        tx.commit().await.map_err(|_| AppError::Internal)?;
        return Ok(Json(CallNextResponse {
            called: false,
            appointment_id: None,
            patient_display_name: None,
        }));
    };

    let appointment_id: Uuid = apt_row.try_get("id").map_err(|_| AppError::Internal)?;
    let patient_id: Uuid = apt_row
        .try_get("patient_id")
        .map_err(|_| AppError::Internal)?;

    sqlx::query(
        "UPDATE appointment SET status = 'in_progress', called_at = now(), updated_at = now() \
         WHERE id = $1",
    )
    .bind(appointment_id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let pat_row = sqlx::query(
        "SELECT first_name, last_name, app_user_id, patient_account_id FROM patient WHERE id = $1 AND deleted_at IS NULL",
    )
    .bind(patient_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let (patient_display_name, patient_app_user_id, patient_account_id) = if let Some(row) = pat_row
    {
        let first: String = row.try_get("first_name").map_err(|_| AppError::Internal)?;
        let last: String = row.try_get("last_name").map_err(|_| AppError::Internal)?;
        let uid: Option<Uuid> = row.try_get("app_user_id").map_err(|_| AppError::Internal)?;
        let account_id: Option<Uuid> = row
            .try_get("patient_account_id")
            .map_err(|_| AppError::Internal)?;
        (format!("{first} {last}"), uid, account_id)
    } else {
        (String::new(), None, None)
    };

    // Notification in-app au patient (via app_user_id direct, sinon via le
    // compte patient rattaché — cas des patients liés par patient_account_id, #3480).
    let mut push_target: Option<(Uuid, Uuid)> = None;
    if let Some(uid) = patient_app_user_id {
        sqlx::query("SELECT set_config('app.current_user_id', $1, true)")
            .bind(uid.to_string())
            .execute(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;
        sqlx::query(
            "INSERT INTO notification \
             (app_user_id, kind, title, body_ciphertext, body_key_ref, data) \
             VALUES ($1, 'waiting_room_called', 'C''est votre tour', '\\x00'::bytea, 'stub', $2)",
        )
        .bind(uid)
        .bind(serde_json::json!({ "appointment_id": appointment_id }))
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
    } else if let Some(account_id) = patient_account_id {
        push_target = notify::notify_patient_account(
            &mut tx,
            account_id,
            "waiting_room_called",
            "C'est votre tour",
            serde_json::json!({ "appointment_id": appointment_id }),
        )
        .await?;
    }

    tx.commit().await.map_err(|_| AppError::Internal)?;

    // Push temps réel/mobile APRÈS commit (#8074 : notify::* insère seulement,
    // c'est à l'appelant d'enfiler le push via JobDispatcher, cf. notify.rs:5).
    if let Some((app_user_id, notification_id)) = push_target {
        dispatcher.enqueue_push_notification(app_user_id, notification_id);
    }

    // Temps réel : « c'est votre tour » vers le patient abonné + salle d'attente — #3238.
    let queue_channel = format!("patient_queue:{appointment_id}");
    hub.publish_named(
        &queue_channel,
        serde_json::json!({
            "channel": queue_channel,
            "event": "your_turn",
            "data": { "appointment_id": appointment_id }
        })
        .to_string(),
    );
    hub.publish(
        claims.cabinet_id,
        serde_json::json!({
            "channel": "waiting_room",
            "event": "queue_updated",
            "data": { "appointment_id": appointment_id, "status": "in_progress" }
        })
        .to_string(),
    );

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        appointment_id = %appointment_id,
        "waiting room: called next patient"
    );

    Ok(Json(CallNextResponse {
        called: true,
        appointment_id: Some(appointment_id),
        patient_display_name: Some(patient_display_name),
    }))
}

#[derive(Serialize)]
pub struct NotifyWaitingRoomPractitionerResponse {
    pub notified: bool,
}

/// `POST /v1/cabinet/appointments/:id/notify-practitioner` — prévient le
/// praticien d'un patient qui attend au-delà du seuil critique (#6696) :
/// jusqu'ici, le CTA du bandeau d'escalade (#5170) n'émettait aucune requête,
/// laissant croire au secrétariat que le praticien avait été prévenu.
///
/// Même périmètre R10 que `get_waiting_room`/`call_next_patient` (secretary
/// scopé `secretariat_id`, practitioner/admin tout le cabinet). `id` est
/// l'identifiant du rendez-vous (= id de l'entrée de salle d'attente côté
/// front, cf. `WaitingRoomEntryDto`). 404 si le rendez-vous n'existe pas, est
/// supprimé, n'est plus `checked_in`/`in_progress`, ou hors du périmètre
/// secrétariat.
pub async fn notify_waiting_room_practitioner(
    State(state): State<AppState>,
    Extension(dispatcher): Extension<std::sync::Arc<dyn JobDispatcher>>,
    claims: ProSecretaryPlusClaims,
    Path(id): Path<Uuid>,
) -> Result<Json<NotifyWaitingRoomPractitionerResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = if claims.role == "secretary" {
        let Some(secretariat_id) = claims.secretariat_id else {
            tx.commit().await.map_err(|_| AppError::Internal)?;
            return Err(AppError::NotFound);
        };
        sqlx::query(
            "SELECT a.id, pr.user_id AS practitioner_user_id \
             FROM appointment a \
             JOIN practitioner pr ON pr.id = a.practitioner_id \
             WHERE a.id = $1 AND a.deleted_at IS NULL \
               AND a.status IN ('checked_in', 'in_progress') \
               AND EXISTS ( \
                   SELECT 1 FROM provider prov \
                   JOIN provider_secretariat ps ON ps.provider_id = prov.id \
                   WHERE prov.practitioner_id = a.practitioner_id \
                     AND ps.secretariat_id = $2 \
                     AND ps.active = true \
               )",
        )
        .bind(id)
        .bind(secretariat_id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?
    } else {
        sqlx::query(
            "SELECT a.id, pr.user_id AS practitioner_user_id \
             FROM appointment a \
             JOIN practitioner pr ON pr.id = a.practitioner_id \
             WHERE a.id = $1 AND a.deleted_at IS NULL \
               AND a.status IN ('checked_in', 'in_progress') \
               AND pr.cabinet_id = $2",
        )
        .bind(id)
        .bind(claims.cabinet_id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?
    };

    let Some(row) = row else {
        tx.commit().await.map_err(|_| AppError::Internal)?;
        return Err(AppError::NotFound);
    };

    let appointment_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let practitioner_user_id: Uuid = row
        .try_get("practitioner_user_id")
        .map_err(|_| AppError::Internal)?;

    // Titre générique, sans donnée patient (payload push sans PII, cf. notify.rs:5).
    let push_target = notify::notify_user(
        &mut tx,
        practitioner_user_id,
        "waiting_room_overdue",
        "Un patient attend au-delà du seuil critique",
        serde_json::json!({ "appointment_id": appointment_id }),
    )
    .await?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    if let Some(notification_id) = push_target {
        dispatcher.enqueue_push_notification(practitioner_user_id, notification_id);
    }

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        appointment_id = %appointment_id,
        "waiting room: notified practitioner of overdue patient"
    );

    Ok(Json(NotifyWaitingRoomPractitionerResponse {
        notified: true,
    }))
}

// ── Waiting room ───────────────────────────────────────────────────────────

/// Un poste dans la file d'attente temps-réel (patients checked_in ou in_consultation).
#[derive(Serialize)]
pub struct WaitingRoomEntry {
    pub appointment_id: Uuid,
    /// Identifiant du patient — indispensable pour que le hero « Patient
    /// suivant » (front) puisse cibler `/patients/<id>` au lieu de l'annuaire
    /// complet (#6241, #6549 : absent ici, le repli du DTO front neutralisait
    /// la garde et renvoyait vers la liste).
    pub patient_id: Uuid,
    /// Nom complet du patient — pour le héros « patient suivant », les lignes de
    /// la file et le libellé du bouton d'appel (« Appeler Marc Dubois »), les
    /// initiales n'étant que la pastille avatar. Prescrit par les deux maquettes
    /// design-v2 (praticien ET secrétariat) — #6611.
    pub patient_name: String,
    /// Initiales du patient (pastille avatar `NubiaInitials`), pour TOUT rôle
    /// (#3893).
    pub patient_name_initials: String,
    pub checkin_at: Option<String>,
    /// Horodatage du passage en file via `call-next` (#8182) — distinct de
    /// `checkin_at` (arrivée en salle). Alimente « Retard sur le planning »
    /// (`starts_at` vs `called_at`) ; absent si le RDV a été démarré sans
    /// passer par call-next (cf. `start_consultation`).
    pub called_at: Option<String>,
    pub wait_minutes: i64,
    pub status: String,
    /// Motif admin du RDV (`appointment.motif`, cf. AgendaSlot.motif_admin) — pas de
    /// motif clinique ici, cloisonnement R.4127-72 inchangé (#5172).
    pub motif: Option<String>,
    pub starts_at: String,
    pub practitioner_id: Uuid,
    /// `provider.display_name` — même source que l'agenda (#5168), absent si le
    /// praticien n'a pas de fiche `provider` (`LEFT JOIN`).
    pub practitioner_name: Option<String>,
}

/// Réponse de `GET /v1/cabinet/waiting-room`.
#[derive(Serialize)]
pub struct WaitingRoomResponse {
    pub data: Vec<WaitingRoomEntry>,
}

/// `GET /v1/cabinet/waiting-room` — file d'attente temps-réel du cabinet (§E.2).
///
/// Retourne les RDV `checked_in` (arrivé, en attente) et `in_progress`
/// (consultation en cours, exposé comme `in_consultation`), triés FIFO.
/// Fenêtre GLISSANTE (now ± 1 jour), identique à `call_next_patient` : un patient
/// qui a check-in juste avant minuit et attend encore reste visible après minuit
/// (les deux endpoints doivent partager le même périmètre — #4869).
/// Token pro requis (secretary, practitioner, admin) — patient → 403.
/// `cabinet_id` extrait du JWT. RLS via `app.current_cabinet_id`.
/// Nom complet du patient exposé à tout rôle pro (`patient_name`) ; les initiales
/// (`patient_name_initials`) restent un champ séparé, réservé à l'avatar (#6611).
/// R10 : secrétaires scopées au secrétariat JWT (`secretariat_id`).
pub async fn get_waiting_room(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
) -> Result<Json<WaitingRoomResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // R10 : secrétaires scopées au secrétariat actif — seulement les RDV des praticiens assignés.
    let rows = if claims.role == "secretary" {
        if let Some(sid) = claims.secretariat_id {
            sqlx::query(
                "SELECT a.id, a.status, a.checkin_at, a.called_at, a.motif, a.starts_at, a.patient_id, \
                        a.practitioner_id, prov.display_name AS practitioner_name, \
                        p.first_name, p.last_name, \
                        GREATEST(0, EXTRACT(EPOCH FROM (now() - a.checkin_at))::bigint / 60) AS wait_minutes \
                 FROM appointment a \
                 LEFT JOIN patient p ON p.id = a.patient_id AND p.deleted_at IS NULL \
                 LEFT JOIN provider prov ON prov.practitioner_id = a.practitioner_id \
                 WHERE a.deleted_at IS NULL \
                   AND a.checkin_at IS NOT NULL \
                   AND a.status IN ('checked_in', 'in_progress') \
                   AND a.starts_at >= now() - interval '1 day' \
                   AND a.starts_at < now() + interval '1 day' \
                   AND EXISTS ( \
                       SELECT 1 FROM provider pr \
                       JOIN provider_secretariat ps ON ps.provider_id = pr.id \
                       WHERE pr.practitioner_id = a.practitioner_id \
                         AND ps.secretariat_id = $1 \
                         AND ps.active = true \
                   ) \
                 ORDER BY a.checkin_at ASC NULLS LAST, a.starts_at ASC",
            )
            .bind(sid)
            .fetch_all(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?
        } else {
            vec![]
        }
    } else if claims.role == "practitioner" {
        // Un praticien voit toute la file d'attente de son cabinet (RDV de ses
        // confrères inclus), pas seulement ses propres RDV — comme le secrétariat,
        // aucune donnée clinique n'est exposée ici (motif admin uniquement,
        // cf. WaitingRoomEntry::motif). #7097.
        sqlx::query(
            "SELECT a.id, a.status, a.checkin_at, a.called_at, a.motif, a.starts_at, a.patient_id, \
                    a.practitioner_id, prov.display_name AS practitioner_name, \
                    p.first_name, p.last_name, \
                    GREATEST(0, EXTRACT(EPOCH FROM (now() - a.checkin_at))::bigint / 60) AS wait_minutes \
             FROM appointment a \
             LEFT JOIN patient p ON p.id = a.patient_id AND p.deleted_at IS NULL \
             JOIN practitioner pr ON pr.id = a.practitioner_id \
             LEFT JOIN provider prov ON prov.practitioner_id = a.practitioner_id \
             WHERE a.deleted_at IS NULL \
               AND a.checkin_at IS NOT NULL \
               AND a.status IN ('checked_in', 'in_progress') \
               AND a.starts_at >= now() - interval '1 day' \
               AND a.starts_at < now() + interval '1 day' \
               AND pr.cabinet_id = $1 \
             ORDER BY a.checkin_at ASC NULLS LAST, a.starts_at ASC",
        )
        .bind(claims.cabinet_id)
        .fetch_all(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?
    } else {
        sqlx::query(
            "SELECT a.id, a.status, a.checkin_at, a.called_at, a.motif, a.starts_at, a.patient_id, \
                    a.practitioner_id, prov.display_name AS practitioner_name, \
                    p.first_name, p.last_name, \
                    GREATEST(0, EXTRACT(EPOCH FROM (now() - a.checkin_at))::bigint / 60) AS wait_minutes \
             FROM appointment a \
             LEFT JOIN patient p ON p.id = a.patient_id AND p.deleted_at IS NULL \
             LEFT JOIN provider prov ON prov.practitioner_id = a.practitioner_id \
             WHERE a.deleted_at IS NULL \
               AND a.checkin_at IS NOT NULL \
               AND a.status IN ('checked_in', 'in_progress') \
               AND a.starts_at >= now() - interval '1 day' \
               AND a.starts_at < now() + interval '1 day' \
             ORDER BY a.checkin_at ASC NULLS LAST, a.starts_at ASC",
        )
        .fetch_all(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?
    };

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let data = rows
        .into_iter()
        .map(|row| -> Result<WaitingRoomEntry, AppError> {
            let appointment_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
            let patient_id: Uuid = row.try_get("patient_id").map_err(|_| AppError::Internal)?;
            let db_status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
            let checkin_at: Option<chrono::DateTime<chrono::Utc>> =
                row.try_get("checkin_at").map_err(|_| AppError::Internal)?;
            let called_at: Option<chrono::DateTime<chrono::Utc>> =
                row.try_get("called_at").map_err(|_| AppError::Internal)?;
            let wait_minutes: i64 = row
                .try_get("wait_minutes")
                .map_err(|_| AppError::Internal)?;
            let first: Option<String> =
                row.try_get("first_name").map_err(|_| AppError::Internal)?;
            let last: Option<String> = row.try_get("last_name").map_err(|_| AppError::Internal)?;
            let motif: Option<String> = row.try_get("motif").map_err(|_| AppError::Internal)?;
            let starts_at: chrono::DateTime<chrono::Utc> =
                row.try_get("starts_at").map_err(|_| AppError::Internal)?;
            let practitioner_id: Uuid = row
                .try_get("practitioner_id")
                .map_err(|_| AppError::Internal)?;
            let practitioner_name: Option<String> = row
                .try_get("practitioner_name")
                .map_err(|_| AppError::Internal)?;

            // Un champ nommé `patient_name_initials` contient des initiales pour
            // TOUT rôle — avant, seule la branche secretary minimisait, praticien/
            // admin/owner recevaient le nom complet dans le même champ (#3893).
            let patient_name_initials = match (first.as_deref(), last.as_deref()) {
                (Some(f), Some(l)) => format!(
                    "{}{}",
                    f.chars().next().unwrap_or('?'),
                    l.chars().next().unwrap_or('?')
                ),
                _ => String::new(),
            };
            // Nom complet séparé de la pastille avatar — #6611 : les maquettes
            // design-v2 veulent le nom complet dans le héros/la file/le bouton
            // d'appel pour TOUT rôle, les initiales restant confinées à l'avatar.
            let patient_name = match (first.as_deref(), last.as_deref()) {
                (Some(f), Some(l)) => format!("{f} {l}"),
                (Some(f), None) => f.to_string(),
                (None, Some(l)) => l.to_string(),
                (None, None) => String::new(),
            };

            let status = if db_status == "in_progress" {
                "in_consultation".to_string()
            } else {
                db_status
            };

            Ok(WaitingRoomEntry {
                appointment_id,
                patient_id,
                patient_name,
                patient_name_initials,
                checkin_at: checkin_at.map(|dt| dt.to_rfc3339()),
                called_at: called_at.map(|dt| dt.to_rfc3339()),
                wait_minutes,
                status,
                motif,
                starts_at: starts_at.to_rfc3339(),
                practitioner_id,
                practitioner_name,
            })
        })
        .collect::<Result<Vec<_>, AppError>>()?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        count = data.len(),
        "waiting room queried"
    );

    Ok(Json(WaitingRoomResponse { data }))
}

// ── Waiting list (liste d'attente) ────────────────────────────────────────────

/// Entrée de liste d'attente (waiting_list_entry) exposée au secrétariat+.
#[derive(Serialize)]
pub struct WaitingListItem {
    pub id: Uuid,
    pub patient_id: Uuid,
    /// Nom du patient (non-clinique) — sans lui la liste est inexploitable
    /// par la secrétaire (#3364). Vide si le patient a été supprimé.
    pub patient_name: String,
    /// Fenêtre souhaitée (JSON libre — desired_window).
    pub desired_window: serde_json::Value,
    pub score: f64,
    pub status: String,
    pub created_at: String,
}

/// Réponse de `GET /v1/cabinet/waiting-list`.
#[derive(Serialize)]
pub struct WaitingListResponse {
    pub data: Vec<WaitingListItem>,
}

/// `GET /v1/cabinet/waiting-list` — liste d'attente du cabinet (§13).
///
/// Retourne les entrées actives (`status = 'active'`) triées par score DESC puis created_at ASC.
/// RBAC : `secretary+` (`ProSecretaryPlusClaims`) — praticien seul → pas de restriction
/// supplémentaire (both roles are covered by ProSecretaryPlusClaims).
/// `cabinet_id` extrait du JWT. RLS via `app.current_cabinet_id`.
pub async fn get_waiting_list(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
) -> Result<Json<WaitingListResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let rows = sqlx::query(
        "SELECT w.id, w.patient_id, w.desired_window, w.score::float8 AS score, \
                w.status, w.created_at, \
                COALESCE(TRIM(p.first_name || ' ' || p.last_name), '') AS patient_name \
         FROM waiting_list_entry w \
         LEFT JOIN patient p ON p.id = w.patient_id AND p.deleted_at IS NULL \
         WHERE w.status = 'active' \
         ORDER BY w.score DESC, w.created_at ASC",
    )
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let data = rows
        .into_iter()
        .map(|row| -> Result<WaitingListItem, AppError> {
            let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
            let patient_id: Uuid = row.try_get("patient_id").map_err(|_| AppError::Internal)?;
            let desired_window: serde_json::Value = row
                .try_get("desired_window")
                .map_err(|_| AppError::Internal)?;
            let score: f64 = row.try_get("score").map_err(|_| AppError::Internal)?;
            let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
            let created_at: chrono::DateTime<chrono::Utc> =
                row.try_get("created_at").map_err(|_| AppError::Internal)?;
            let patient_name: String = row
                .try_get("patient_name")
                .map_err(|_| AppError::Internal)?;
            Ok(WaitingListItem {
                id,
                patient_id,
                patient_name,
                desired_window,
                score,
                status,
                created_at: created_at.to_rfc3339(),
            })
        })
        .collect::<Result<Vec<_>, AppError>>()?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        count = data.len(),
        "waiting list queried"
    );

    Ok(Json(WaitingListResponse { data }))
}

// ── Offer (proposer un créneau libéré) ───────────────────────────────────────

/// Corps de `POST /v1/cabinet/waiting-list/:id/offer`.
#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
pub struct OfferSlotBody {
    /// Créneau proposé (ISO 8601 UTC). Optionnel (#4536) : si absent, le
    /// back sélectionne lui-même le prochain `availability_slot` `open` du
    /// provider de l'entrée — le front ne connaît pas (et n'a pas à
    /// connaître) les créneaux réels, seul le back peut les valider.
    pub proposed_at: Option<String>,
}

/// Réponse de `POST /v1/cabinet/waiting-list/:id/offer`.
#[derive(Serialize)]
pub struct OfferSlotResponse {
    pub waiting_list_entry_id: Uuid,
    pub notified: bool,
}

/// `POST /v1/cabinet/waiting-list/:id/offer` — propose un créneau libéré (§13).
///
/// Vérifie que l'entrée est `active` et appartient au cabinet (RLS fail-closed).
/// Notifie réellement le patient (via `app_user_id` direct ou `patient_account_id`,
/// même mécanisme que `call_next`, #3480). L'entrée reste `active` : l'envoi de
/// l'offer n'est qu'une notification, pas une réservation — elle ne passe en
/// `fulfilled` que lorsqu'un RDV est effectivement créé pour ce patient (#3759,
/// correctif du passage prématuré introduit par #3577). `notified` dans la
/// réponse reflète l'envoi effectif (`false` si le patient n'a aucun compte
/// applicatif rattaché). `proposed_at` (optionnel, #4536) doit correspondre à
/// un `availability_slot` `open` réel du provider de l'entrée, sinon
/// `409 slot_unavailable` (#3726/#3758 : avant, tout datetime futur était
/// accepté et notifiait un créneau fantôme) ; s'il est absent, le back
/// sélectionne lui-même le prochain créneau `open` du provider (le front ne
/// connaît pas les créneaux réels — avant #4536 il envoyait un horodatage
/// fabriqué `now()+15min` qui ne correspondait presque jamais à un vrai
/// créneau, d'où un 409 quasi systématique malgré des créneaux disponibles).
/// RBAC : `secretary+`. `cabinet_id` extrait du JWT.
pub async fn offer_waiting_list_slot(
    State(state): State<AppState>,
    Extension(dispatcher): Extension<std::sync::Arc<dyn JobDispatcher>>,
    claims: ProSecretaryPlusClaims,
    axum::extract::Path(entry_id): axum::extract::Path<Uuid>,
    Json(body): Json<OfferSlotBody>,
) -> Result<Json<OfferSlotResponse>, AppError> {
    // Si fourni, valide le format et que la date est bien dans le futur
    // (même règle que la création de RDV, `appointments.rs::create_appointment`).
    let explicit_proposed_at = body
        .proposed_at
        .as_deref()
        .map(|s| s.parse::<chrono::DateTime<chrono::Utc>>())
        .transpose()
        .map_err(|_| AppError::ValidationError)?;
    if let Some(ts) = explicit_proposed_at {
        if ts <= chrono::Utc::now() + chrono::Duration::minutes(5) {
            return Err(AppError::ValidationError);
        }
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Vérifie existence + statut actif (RLS garantit l'appartenance au cabinet).
    let row = sqlx::query(
        "SELECT id, patient_id, provider_id, status FROM waiting_list_entry WHERE id = $1",
    )
    .bind(entry_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
    if status != "active" {
        return Err(AppError::InvalidStatus);
    }
    let patient_id: Uuid = row.try_get("patient_id").map_err(|_| AppError::Internal)?;
    let provider_id: Option<Uuid> = row.try_get("provider_id").map_err(|_| AppError::Internal)?;

    // Le docstring de cette fonction promet « même règle que create_appointment »,
    // mais seule la date était validée (#3577 incomplet) : n'importe quel datetime
    // futur — hors horaires, sans slot réel — était accepté, notifiait le patient
    // d'un créneau fantôme (#3726/#3758). Exige désormais un availability_slot
    // `open` du même provider, comme create_appointment.
    let provider_id = provider_id.ok_or(AppError::ValidationError)?;
    let proposed_at = match explicit_proposed_at {
        // Créneau explicite : doit correspondre exactement à un slot ouvert.
        Some(ts) => {
            // #4660 : même garde provider_unavailability que create_appointment
            // (appointments_create.rs:265-271) — un slot 'open' pendant une
            // indisponibilité déclarée ne doit pas être proposé au patient.
            // NB: retrigger CI (ICE rustc transitoire sur interop_oauth_token,
            // sans lien avec ce diff).
            // #9181 : même garde `leave_request` `approved` que ci-dessus
            // (create_cabinet_appointment) — un congé validé ne doit pas
            // non plus être proposé en offer de liste d'attente.
            let real_slot = sqlx::query(
                "SELECT 1 FROM availability_slot \
                 WHERE provider_id = $1 AND starts_at = $2 AND status = 'open' \
                   AND deleted_at IS NULL \
                   AND NOT EXISTS ( \
                       SELECT 1 FROM provider_unavailability pu \
                       WHERE pu.provider_id = availability_slot.provider_id \
                         AND pu.starts_at < availability_slot.ends_at \
                         AND pu.ends_at > availability_slot.starts_at \
                   ) \
                   AND NOT EXISTS ( \
                       SELECT 1 FROM leave_request lr \
                       JOIN practitioner pr ON pr.user_id = lr.user_id \
                       JOIN provider p ON p.practitioner_id = pr.id \
                       WHERE p.id = availability_slot.provider_id \
                         AND lr.status = 'approved' \
                         AND lr.starts_at < availability_slot.ends_at \
                         AND lr.ends_at > availability_slot.starts_at \
                   )",
            )
            .bind(provider_id)
            .bind(ts)
            .fetch_optional(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;
            if real_slot.is_none() {
                return Err(AppError::SlotUnavailable);
            }
            ts
        }
        // #4536 : pas de créneau fourni par l'appelant → le back choisit le
        // prochain slot ouvert du provider (au-delà du même délai de 5 min).
        // #4660 : exclut aussi les slots chevauchant une indisponibilité.
        None => {
            // #9181 : même garde `leave_request` que ci-dessus (branche proposed_at explicite).
            let next: Option<chrono::DateTime<chrono::Utc>> = sqlx::query_scalar(
                "SELECT starts_at FROM availability_slot \
                 WHERE provider_id = $1 AND status = 'open' AND deleted_at IS NULL \
                   AND starts_at > $2 \
                   AND NOT EXISTS ( \
                       SELECT 1 FROM provider_unavailability pu \
                       WHERE pu.provider_id = availability_slot.provider_id \
                         AND pu.starts_at < availability_slot.ends_at \
                         AND pu.ends_at > availability_slot.starts_at \
                   ) \
                   AND NOT EXISTS ( \
                       SELECT 1 FROM leave_request lr \
                       JOIN practitioner pr ON pr.user_id = lr.user_id \
                       JOIN provider p ON p.practitioner_id = pr.id \
                       WHERE p.id = availability_slot.provider_id \
                         AND lr.status = 'approved' \
                         AND lr.starts_at < availability_slot.ends_at \
                         AND lr.ends_at > availability_slot.starts_at \
                   ) \
                 ORDER BY starts_at ASC LIMIT 1",
            )
            .bind(provider_id)
            .bind(chrono::Utc::now() + chrono::Duration::minutes(5))
            .fetch_optional(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;
            next.ok_or(AppError::SlotUnavailable)?
        }
    };

    let pat_row = sqlx::query(
        "SELECT app_user_id, patient_account_id FROM patient WHERE id = $1 AND deleted_at IS NULL",
    )
    .bind(patient_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let (patient_app_user_id, patient_account_id) = if let Some(row) = pat_row {
        let uid: Option<Uuid> = row.try_get("app_user_id").map_err(|_| AppError::Internal)?;
        let account_id: Option<Uuid> = row
            .try_get("patient_account_id")
            .map_err(|_| AppError::Internal)?;
        (uid, account_id)
    } else {
        (None, None)
    };

    let notify_data = serde_json::json!({
        "waiting_list_entry_id": entry_id,
        // Le créneau RÉEL retenu (explicite ou auto-sélectionné, #4536) —
        // pas `body.proposed_at` qui peut être absent.
        "proposed_at": proposed_at.to_rfc3339(),
        // #7231 : nécessaire à `derive_deep_link` pour construire
        // `/appointments?providerId=…` — sans page de détail patient pour une
        // entrée de liste d'attente (#3863), c'est le tunnel de réservation
        // du praticien concerné qui permet au patient d'agir sur l'offre.
        "provider_id": provider_id,
    });
    let mut push_target: Option<(Uuid, Uuid)> = None;
    let notified = if let Some(uid) = patient_app_user_id {
        let notification_id = notify::notify_user(
            &mut tx,
            uid,
            "waiting_list_slot_offered",
            "Un créneau vous est proposé",
            notify_data,
        )
        .await?;
        if let Some(notification_id) = notification_id {
            push_target = Some((uid, notification_id));
        }
        true
    } else if let Some(account_id) = patient_account_id {
        push_target = notify::notify_patient_account(
            &mut tx,
            account_id,
            "waiting_list_slot_offered",
            "Un créneau vous est proposé",
            notify_data,
        )
        .await?;
        push_target.is_some()
    } else {
        false
    };

    // Ne PAS passer l'entrée en `fulfilled` ici : l'offer n'est qu'une
    // notification, pas une réservation. L'entrée reste `active` tant qu'aucun
    // RDV réel n'a été créé pour ce patient (cf. commentaire de fonction, #3759).
    tx.commit().await.map_err(|_| AppError::Internal)?;

    // Push temps réel/mobile APRÈS commit (#8074 : notify::* insère seulement,
    // c'est à l'appelant d'enfiler le push via JobDispatcher, cf. notify.rs:5).
    if let Some((app_user_id, notification_id)) = push_target {
        dispatcher.enqueue_push_notification(app_user_id, notification_id);
    }

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        entry_id = %entry_id,
        notified,
        "waiting list: slot offered"
    );

    Ok(Json(OfferSlotResponse {
        waiting_list_entry_id: entry_id,
        notified,
    }))
}

// ── Create appointment (secrétariat) ─────────────────────────────────────────

/// Borne haute du motif de RDV, alignée sur `waiting_list.rs::MAX_MOTIF_LEN` (#7548).
const MAX_MOTIF_LEN: usize = 2_000;

/// Corps de la requête `POST /v1/cabinet/appointments`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreateCabinetAppointmentBody {
    /// Dossier patient dans le cabinet (FK `patient.id`).
    pub patient_id: Uuid,
    /// Créneau à réserver (`availability_slot.id`). Obligatoire pour l'instant.
    pub slot_id: Uuid,
    /// Note administrative optionnelle (motif visible secrétariat+).
    pub notes: Option<String>,
}

/// Réponse de `POST /v1/cabinet/appointments`.
#[derive(Serialize)]
pub struct CreateCabinetAppointmentResponse {
    pub appointment_id: Uuid,
    pub status: String,
}

/// `POST /v1/cabinet/appointments` — création d'un RDV par le secrétariat.
///
/// Token pro requis (secretary, practitioner, admin) — patient → 403.
/// `cabinet_id` extrait du JWT, jamais du body.
/// RLS scopé via `app.current_cabinet_id` : vérifie que le patient appartient
/// au cabinet (404 sinon). Le créneau est résolu depuis `availability_slot` :
/// absence (jamais existé, autre cabinet, supprimé) → `404 not_found` ;
/// existant mais non réservable (`status <> 'open'` ou indispo praticien)
/// → `409 slot_taken`.
/// Contrainte d'exclusion DB (23P01) → `409 slot_taken`.
/// Statut initial : `"requested"`.
pub async fn create_cabinet_appointment(
    State(state): State<AppState>,
    Extension(hub): Extension<Arc<crate::realtime::WsHub>>,
    claims: ProSecretaryPlusClaims,
    Json(body): Json<CreateCabinetAppointmentBody>,
) -> Result<(StatusCode, Json<CreateCabinetAppointmentResponse>), AppError> {
    if let Some(notes) = body.notes.as_deref() {
        crate::text_validation::reject_nul_byte(notes)?;
        crate::text_validation::validate_max_len(notes, MAX_MOTIF_LEN)?;
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Vérifie que le patient appartient au cabinet (RLS + filtre explicite).
    let patient_row = sqlx::query(
        "SELECT id FROM patient \
         WHERE id = $1 AND cabinet_id = $2 AND deleted_at IS NULL",
    )
    .bind(body.patient_id)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let patient_id: Uuid = patient_row.try_get("id").map_err(|_| AppError::Internal)?;

    // Résout le créneau pour starts_at / ends_at / practitioner_id.
    // Étape 1 : existence (id + cabinet_id + non supprimé) -> 404 si absent,
    // qu'il n'ait jamais existé ou qu'il appartienne à un autre cabinet
    // (anti-énumération, même code que le cas patient ci-dessus).
    // Étape 2 : réservabilité — status = 'open' : un créneau blocked (indispo
    // praticien) ou held (hold patient actif) ne doit pas être réservable par
    // un walk-in cabinet, au même titre que claim_and_hold_slot() côté
    // patient -> 409 slot_taken si le créneau existe mais n'est plus libre.
    sqlx::query(
        "SELECT id FROM availability_slot \
         WHERE id = $1 AND cabinet_id = $2 AND deleted_at IS NULL",
    )
    .bind(body.slot_id)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    // #9181 : même garde `leave_request` `approved` que `create_shift`
    // (staff.rs:182-190) et `/search/slots` (marketplace.rs) — jusqu'ici
    // absente de ce chemin, un congé validé n'empêchait pas le secrétariat
    // de réserver un créneau du praticien en plein congé.
    let slot_row = sqlx::query(
        "SELECT starts_at, ends_at, practitioner_id \
         FROM availability_slot \
         WHERE id = $1 AND cabinet_id = $2 AND deleted_at IS NULL AND status = 'open' \
         AND NOT EXISTS ( \
             SELECT 1 FROM provider_unavailability pu \
             JOIN provider prov ON prov.id = pu.provider_id \
             WHERE prov.practitioner_id = availability_slot.practitioner_id \
               AND pu.starts_at < availability_slot.ends_at \
               AND pu.ends_at > availability_slot.starts_at \
         ) \
         AND NOT EXISTS ( \
             SELECT 1 FROM leave_request lr \
             JOIN practitioner pr ON pr.user_id = lr.user_id \
             WHERE pr.id = availability_slot.practitioner_id \
               AND lr.status = 'approved' \
               AND lr.starts_at < availability_slot.ends_at \
               AND lr.ends_at > availability_slot.starts_at \
         )",
    )
    .bind(body.slot_id)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::SlotTaken)?;

    let starts_at: chrono::DateTime<chrono::Utc> = slot_row
        .try_get("starts_at")
        .map_err(|_| AppError::Internal)?;
    let ends_at: chrono::DateTime<chrono::Utc> = slot_row
        .try_get("ends_at")
        .map_err(|_| AppError::Internal)?;
    let practitioner_id: Uuid = slot_row
        .try_get("practitioner_id")
        .map_err(|_| AppError::Internal)?;

    // INSERT — 23P01 (appointment_no_overlap) → 409 slot_taken.
    let result = sqlx::query(
        "INSERT INTO appointment \
         (cabinet_id, patient_id, practitioner_id, slot_id, starts_at, ends_at, status, motif) \
         VALUES ($1, $2, $3, $4, $5, $6, 'requested', $7) \
         RETURNING id, status",
    )
    .bind(claims.cabinet_id)
    .bind(patient_id)
    .bind(practitioner_id)
    .bind(body.slot_id)
    .bind(starts_at)
    .bind(ends_at)
    .bind(body.notes.as_deref())
    .fetch_one(&mut *tx)
    .await;

    let row = match result {
        Ok(r) => r,
        Err(e) if is_exclusion_violation(&e) => return Err(AppError::SlotTaken),
        Err(_) => return Err(AppError::Internal),
    };

    let appointment_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;

    // Consomme le créneau pour qu'il disparaisse de la recherche de dispo
    // (`/v1/search/slots` filtre `status = 'open'`).
    sqlx::query(
        "UPDATE availability_slot SET status = 'booked', updated_at = now() \
         WHERE id = $1 AND cabinet_id = $2",
    )
    .bind(body.slot_id)
    .bind(claims.cabinet_id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    sqlx::query(
        "INSERT INTO audit_log \
         (cabinet_id, actor_id, actor_role, action, entity, entity_id) \
         VALUES ($1, $2, $3, 'create_appointment', 'appointment', $4)",
    )
    .bind(claims.cabinet_id)
    .bind(claims.sub)
    .bind(&claims.role)
    .bind(appointment_id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // #4406 : idem create_appointment (appointments.rs) — un RDV créé côté
    // cabinet (ex. secrétariat qui rappelle un patient en liste d'attente)
    // honore aussi une entrée active pour ce patient+provider. Pas de
    // provider_id direct ici : résolu via practitioner_id.
    sqlx::query(
        "UPDATE waiting_list_entry SET status = 'fulfilled' \
         WHERE patient_id = $1 AND status = 'active' \
           AND provider_id = (SELECT id FROM provider WHERE practitioner_id = $2)",
    )
    .bind(patient_id)
    .bind(practitioner_id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    hub.publish(
        claims.cabinet_id,
        serde_json::json!({
            "channel": "waiting_room",
            "event": "queue_updated",
            "data": { "appointment_id": appointment_id, "status": status }
        })
        .to_string(),
    );

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        role = %claims.role,
        appointment_id = %appointment_id,
        "cabinet appointment created"
    );

    Ok((
        StatusCode::CREATED,
        Json(CreateCabinetAppointmentResponse {
            appointment_id,
            status,
        }),
    ))
}

// ── Cabinet appointments list ────────────────────────────────────────────────

#[derive(Deserialize)]
pub struct CabinetAppointmentsQuery {
    /// Filtre optionnel sur le statut.
    pub status: Option<String>,
    /// Date ISO 8601 "YYYY-MM-DD" — restreint aux RDV de ce jour.
    pub date: Option<String>,
    /// `from_date=YYYY-MM-DD` (#8180) : restreint aux RDV à partir de minuit
    /// local ce jour-là, SANS borne de fin — contrairement à `date` (jour
    /// exact unique). Ignoré si `date` est fourni. Permet au front d'ancrer
    /// une liste sur "aujourd'hui et après" (ce qui est actionnable) sans
    /// avoir à scanner tout l'historique du cabinet pour l'atteindre —
    /// `limit`/`offset` restent la seule borne de pagination (#7223).
    pub from_date: Option<String>,
    /// `?patient_id=` : restreint aux RDV de ce patient (#5572, même pattern
    /// que `cabinet_quotes::ListCabinetQuotesQuery::patient_id` #4419/#4519).
    /// Sans ce filtre, un consommateur qui a besoin de TOUT l'historique d'un
    /// patient (ex. journal patient unifié) doit lire la liste du cabinet
    /// entière et filtrer côté client — sur un cabinet volumineux, une
    /// pagination future côté cabinet tronquerait silencieusement les RDV
    /// les plus anciens du patient avant qu'il ait pu les filtrer.
    pub patient_id: Option<Uuid>,
    /// `limit` (défaut 200, max 500) et `offset` bornent le résultat (#7223 :
    /// avant, l'endpoint renvoyait tous les RDV du cabinet sans aucune borne —
    /// 991 lignes/367 Ko par appel sur le cabinet de démo).
    pub limit: Option<i64>,
    pub offset: Option<i64>,
    /// Capté uniquement pour rejeter explicitement `?page` (non supporté ici :
    /// pagination via `limit`/`offset`, même pattern que
    /// `cabinet_quotes::ListCabinetQuotesQuery::page` #3521). Avant #7223, le
    /// front (`CabinetAppointmentsApi.list`) envoyait `?page=1` à chaque appel,
    /// silencieusement ignoré.
    pub page: Option<String>,
    /// Capté uniquement pour rejeter explicitement `?per_page` (#8816 : la
    /// garde #7223 ne couvrait que `page`, laissant `per_page` — le nom de
    /// taille de page honoré par `/v1/search/providers` dans la même API —
    /// silencieusement jeté, avec la liste entière renvoyée en retour).
    pub per_page: Option<String>,
    /// Idem pour les variantes `?perPage` et `?pageSize` (#8816).
    #[serde(rename = "perPage")]
    pub per_page_camel: Option<String>,
    #[serde(rename = "pageSize")]
    pub page_size: Option<String>,
    /// Capté uniquement pour rejeter explicitement `?cursor` (#8977 :
    /// `cursor` est honoré par `/v1/notifications` dans la même API, donc
    /// un appelant qui le réutilise ici se retrouvait avec la liste entière
    /// (les RDV les plus anciens du cabinet) jetée en silence au lieu d'un
    /// signal explicite — même doctrine que `page`/`per_page` ci-dessus,
    /// déjà appliquée à `?cursor` sur `/v1/acts` (#8963)).
    pub cursor: Option<String>,
    /// Capté uniquement pour rejeter explicitement `?from` (#8840 : `from`
    /// est honoré par l'endpoint sœur `GET /v1/cabinet/slots` du même
    /// domaine scheduling, donc un appelant qui le réutilise ici se
    /// retrouvait avec la liste entière (les RDV les plus anciens du
    /// cabinet) jetée en silence plutôt qu'un signal explicite — même
    /// doctrine que `page`/`per_page` ci-dessus, appliquée à la famille
    /// fenêtre de dates).
    pub from: Option<String>,
    /// Idem pour `?to` (#8840).
    pub to: Option<String>,
    /// Capté uniquement pour rejeter explicitement `?to_date` (#8871) :
    /// sibling le plus plausible de `from_date` (même préfixe), jamais
    /// honoré par cet endpoint — avant, il était jeté en silence par
    /// `axum::extract::Query`, laissant `from_date` seul appliquer sa
    /// fenêtre ouverte de 100 ans (`cabinet_local_days_utc_range(d, 365 *
    /// 100)` ci-dessous) au lieu de la borne de fin demandée. Même doctrine
    /// que `from`/`to` ci-dessus.
    pub to_date: Option<String>,
}

/// Valeurs valides de `appointment.status` (CHECK, migration 0005). Même
/// pattern que `cabinet_quotes::VALID_QUOTE_STATUSES` (#4066/#4420).
const VALID_APPOINTMENT_STATUSES: [&str; 7] = [
    "requested",
    "confirmed",
    "checked_in",
    "in_progress",
    "done",
    "cancelled",
    "no_show",
];

#[derive(Serialize)]
pub struct CabinetAppointmentItem {
    pub id: Uuid,
    pub practitioner_id: Uuid,
    pub patient_id: Uuid,
    pub starts_at: String,
    pub ends_at: String,
    pub status: String,
    /// Motif administratif visible par secrétariat+.
    pub motif_admin: Option<String>,
    /// Motif d'annulation (`appointment.cancel_reason`, #8605) — cf. `AgendaSlot::cancel_reason`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub cancel_reason: Option<String>,
    /// Horodatage de la demande de rappel patient (`POST .../callback-request`), si présente.
    pub callback_requested_at: Option<String>,
    pub patient_name: Option<String>,
    /// #4608 : absente jusqu'ici — le front (secrétariat) lit
    /// `practitioner_name`, clé jamais émise par cet endpoint, d'où un
    /// séparateur « · » pendant sur chaque ligne RDV (nom de praticien vide).
    pub practitioner_name: Option<String>,
}

#[derive(Serialize)]
pub struct CabinetAppointmentsResponse {
    pub data: Vec<CabinetAppointmentItem>,
}

/// `GET /v1/cabinet/appointments` — liste les RDV du cabinet (secrétariat, praticien, admin).
///
/// Token pro requis (secretary, practitioner, admin). `cabinet_id` extrait du JWT.
/// RLS scopé via `app.current_cabinet_id`. RBAC R.4127-72 : secrétariat voit `motif` uniquement
/// (pas de champ clinique distinct à ce stade — le motif unique est l'admin).
/// Query : `status=<statut>`, `date=YYYY-MM-DD` (filtre sur `starts_at` du jour),
/// `from_date=YYYY-MM-DD` (#8180 : filtre sur `starts_at >=` minuit local ce
/// jour-là, sans borne de fin — ignoré si `date` est fourni ; permet d'ancrer
/// une liste sur "aujourd'hui et après" sans scanner tout l'historique),
/// `patient_id=<uuid>` (#5572 : restreint aux RDV de ce patient — sans pagination
/// serveur sur cet endpoint, un consommateur qui a besoin de l'historique complet
/// d'un seul patient sur un gros cabinet devait auparavant lire toute la liste du
/// cabinet et filtrer côté client, risque de troncature si une limite serveur est
/// ajoutée plus tard, cf. `cabinet_quotes::ListCabinetQuotesQuery::patient_id`).
/// `limit` (défaut 200, max 500) et `offset` bornent le résultat, `?page` est
/// refusé explicitement (`400 unsupported_pagination_param`, #7223 : sans borne,
/// cet endpoint renvoyait tous les RDV du cabinet — 991 lignes/367 Ko par appel
/// sur le cabinet de démo, et le `?page` envoyé par le front était jeté).
/// `?per_page`/`?perPage`/`?pageSize` sont refusés de la même façon (#8816 :
/// `per_page` est honoré par `/v1/search/providers` dans la même API, donc un
/// appelant qui le réutilise ici se retrouvait avec la liste entière jetée en
/// silence plutôt qu'un signal explicite). `?cursor` est refusé de la même
/// façon (#8977 : `cursor` est honoré par `/v1/notifications` dans la même
/// API — avant, il était jeté en silence, laissant l'appelant croire qu'il
/// paginait alors qu'il relisait toujours la première page).
/// `?from`/`?to` sont refusés explicitement de la même façon (`400
/// unsupported_date_window_param`, #8840 : `from`/`to` sont honorés par
/// `/v1/cabinet/slots` dans le même domaine scheduling, donc un appelant qui
/// les réutilise ici se retrouvait avec la liste entière jetée en silence —
/// les RDV les plus anciens du cabinet plutôt que ceux de la fenêtre
/// demandée). `?to_date` est refusé de la même façon (#8871 : sibling le
/// plus plausible de `from_date`, jamais honoré ici — avant, il était jeté
/// en silence, laissant `from_date` seul appliquer sa fenêtre ouverte de
/// 100 ans au lieu de la borne de fin demandée).
pub async fn get_cabinet_appointments(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Query(params): Query<CabinetAppointmentsQuery>,
) -> Result<Json<CabinetAppointmentsResponse>, AppError> {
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
    if params.cursor.is_some() {
        return Err(AppError::UnsupportedPageParam("cursor", "offset"));
    }
    const APPOINTMENTS_DATE_WINDOW_HINT: &str = "utilisez `date` pour un jour précis, ou \
        `from_date` pour filtrer à partir d'une date (sans borne de fin — cet endpoint n'a pas \
        de paramètre de borne de fin).";
    if params.from.is_some() {
        return Err(AppError::UnsupportedDateWindowParam(
            "from",
            APPOINTMENTS_DATE_WINDOW_HINT,
        ));
    }
    if params.to.is_some() {
        return Err(AppError::UnsupportedDateWindowParam(
            "to",
            APPOINTMENTS_DATE_WINDOW_HINT,
        ));
    }
    if params.to_date.is_some() {
        return Err(AppError::UnsupportedDateWindowParam(
            "to_date",
            APPOINTMENTS_DATE_WINDOW_HINT,
        ));
    }
    // #4420 : symétrique à list_cabinet_quotes — un status hors énum doit
    // être refusé (400), pas renvoyer silencieusement une liste vide.
    if let Some(ref status) = params.status {
        if !VALID_APPOINTMENT_STATUSES.contains(&status.as_str()) {
            return Err(AppError::InvalidAppointmentStatusFilter);
        }
    }
    let limit: i64 = params.limit.unwrap_or(200).clamp(1, 500);
    let offset: i64 = params.offset.unwrap_or(0).max(0);

    let date_filter: Option<(chrono::DateTime<chrono::Utc>, chrono::DateTime<chrono::Utc>)> =
        if let Some(date_str) = &params.date {
            let d = chrono::NaiveDate::parse_from_str(date_str, "%Y-%m-%d")
                .map_err(|_| AppError::ValidationError)?;
            Some(cabinet_local_days_utc_range(d, 1)?)
        } else if let Some(from_date_str) = &params.from_date {
            let d = chrono::NaiveDate::parse_from_str(from_date_str, "%Y-%m-%d")
                .map_err(|_| AppError::ValidationError)?;
            // Pas de vraie borne de fin : fenêtre large (100 ans) plutôt
            // qu'un `<` absent, pour réutiliser le même gabarit de requête
            // `>= $x AND < $y` que `date` sans dupliquer les branches SQL.
            Some(cabinet_local_days_utc_range(d, 365 * 100)?)
        } else {
            None
        };

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // R10 : clause supplémentaire pour les secrétaires — filtre sur les praticiens du secrétariat.
    // Le placeholder du secrétariat dépend du nombre de binds posés par la branche
    // appelante ; la colonne du RDV doit être qualifiée (`a.`), sinon
    // `practitioner_id` se résout sur `pr` et la clause est une tautologie.
    let mk_sec_filter = |n: usize| -> String {
        if claims.role == "secretary" {
            format!(
                " AND EXISTS ( \
                     SELECT 1 FROM provider pr \
                     JOIN provider_secretariat ps ON ps.provider_id = pr.id \
                     WHERE pr.practitioner_id = a.practitioner_id \
                       AND ps.secretariat_id = ${n} \
                       AND ps.active = true \
                 )"
            )
        } else {
            String::new()
        }
    };
    // Clause `patient_id` (#5572) : même pattern que `mk_sec_filter` — le
    // placeholder dépend du nombre de binds déjà posés par la branche
    // appelante, `n` est donc calculé par la branche (base binds + 1, avant
    // celui du filtre secrétariat qui est décalé d'autant s'il est présent).
    let mk_patient_filter = |n: usize| -> String {
        if params.patient_id.is_some() {
            format!(" AND a.patient_id = ${n}")
        } else {
            String::new()
        }
    };
    // Secrétaire sans secrétariat actif : aucun résultat.
    if claims.role == "secretary" && claims.secretariat_id.is_none() {
        tx.commit().await.map_err(|_| AppError::Internal)?;
        return Ok(Json(CabinetAppointmentsResponse { data: vec![] }));
    }
    // Le bind du secrétariat ne doit exister QUE pour un secrétaire : `mk_sec_filter`
    // ne pose son placeholder (`$n`) que dans ce cas. Un admin/manager/praticien dont
    // le JWT porte un `secretariat_id` (cf. contexte multi-rôle) ajouterait sinon un
    // paramètre lié sans placeholder correspondant → « bind message supplies N
    // parameters » côté Postgres → 500 (#3405). On neutralise donc `sid` hors secrétaire.
    let sid = if claims.role == "secretary" {
        claims.secretariat_id
    } else {
        None
    };

    // Construit la requête dynamiquement selon les filtres optionnels.
    let rows = match (&params.status, &date_filter) {
        (Some(status), Some((ds, de))) => {
            let patient_idx = 5;
            let sec_idx = if params.patient_id.is_some() { 6 } else { 5 };
            let total_binds = 4 + params.patient_id.is_some() as usize + sid.is_some() as usize;
            let sql = format!(
                "SELECT a.id, a.practitioner_id, a.patient_id, a.starts_at, a.ends_at, a.status, a.motif, a.cancel_reason, a.callback_requested_at, \
                        NULLIF(TRIM(COALESCE(p.first_name,'') || ' ' || COALESCE(p.last_name,'')), '') AS patient_name, \
                        pr.display_name AS practitioner_name \
                 FROM appointment a \
                 LEFT JOIN patient p ON p.id = a.patient_id AND p.deleted_at IS NULL \
                 LEFT JOIN provider pr ON pr.practitioner_id = a.practitioner_id \
                 WHERE a.deleted_at IS NULL \
                   AND a.cabinet_id = $1 \
                   AND a.status = $2 \
                   AND a.starts_at >= $3 AND a.starts_at < $4{}{} \
                 ORDER BY a.starts_at \
                 LIMIT ${} OFFSET ${}",
                mk_patient_filter(patient_idx),
                mk_sec_filter(sec_idx),
                total_binds + 1,
                total_binds + 2,
            );
            let q = sqlx::query(&sql)
                .bind(claims.cabinet_id)
                .bind(status)
                .bind(ds)
                .bind(de);
            let q = if let Some(pid) = params.patient_id {
                q.bind(pid)
            } else {
                q
            };
            let q = if let Some(s) = sid { q.bind(s) } else { q };
            q.bind(limit)
                .bind(offset)
                .fetch_all(&mut *tx)
                .await
                .map_err(|_| AppError::Internal)?
        }

        (Some(status), None) => {
            let patient_idx = 3;
            let sec_idx = if params.patient_id.is_some() { 4 } else { 3 };
            let total_binds = 2 + params.patient_id.is_some() as usize + sid.is_some() as usize;
            let sql = format!(
                "SELECT a.id, a.practitioner_id, a.patient_id, a.starts_at, a.ends_at, a.status, a.motif, a.cancel_reason, a.callback_requested_at, \
                        NULLIF(TRIM(COALESCE(p.first_name,'') || ' ' || COALESCE(p.last_name,'')), '') AS patient_name, \
                        pr.display_name AS practitioner_name \
                 FROM appointment a \
                 LEFT JOIN patient p ON p.id = a.patient_id AND p.deleted_at IS NULL \
                 LEFT JOIN provider pr ON pr.practitioner_id = a.practitioner_id \
                 WHERE a.deleted_at IS NULL \
                   AND a.cabinet_id = $1 \
                   AND a.status = $2{}{} \
                 ORDER BY a.starts_at \
                 LIMIT ${} OFFSET ${}",
                mk_patient_filter(patient_idx),
                mk_sec_filter(sec_idx),
                total_binds + 1,
                total_binds + 2,
            );
            let q = sqlx::query(&sql).bind(claims.cabinet_id).bind(status);
            let q = if let Some(pid) = params.patient_id {
                q.bind(pid)
            } else {
                q
            };
            let q = if let Some(s) = sid { q.bind(s) } else { q };
            q.bind(limit)
                .bind(offset)
                .fetch_all(&mut *tx)
                .await
                .map_err(|_| AppError::Internal)?
        }

        (None, Some((ds, de))) => {
            let patient_idx = 4;
            let sec_idx = if params.patient_id.is_some() { 5 } else { 4 };
            let total_binds = 3 + params.patient_id.is_some() as usize + sid.is_some() as usize;
            let sql = format!(
                "SELECT a.id, a.practitioner_id, a.patient_id, a.starts_at, a.ends_at, a.status, a.motif, a.cancel_reason, a.callback_requested_at, \
                        NULLIF(TRIM(COALESCE(p.first_name,'') || ' ' || COALESCE(p.last_name,'')), '') AS patient_name, \
                        pr.display_name AS practitioner_name \
                 FROM appointment a \
                 LEFT JOIN patient p ON p.id = a.patient_id AND p.deleted_at IS NULL \
                 LEFT JOIN provider pr ON pr.practitioner_id = a.practitioner_id \
                 WHERE a.deleted_at IS NULL \
                   AND a.cabinet_id = $1 \
                   AND a.starts_at >= $2 AND a.starts_at < $3{}{} \
                 ORDER BY a.starts_at \
                 LIMIT ${} OFFSET ${}",
                mk_patient_filter(patient_idx),
                mk_sec_filter(sec_idx),
                total_binds + 1,
                total_binds + 2,
            );
            let q = sqlx::query(&sql).bind(claims.cabinet_id).bind(ds).bind(de);
            let q = if let Some(pid) = params.patient_id {
                q.bind(pid)
            } else {
                q
            };
            let q = if let Some(s) = sid { q.bind(s) } else { q };
            q.bind(limit)
                .bind(offset)
                .fetch_all(&mut *tx)
                .await
                .map_err(|_| AppError::Internal)?
        }

        (None, None) => {
            let patient_idx = 2;
            let sec_idx = if params.patient_id.is_some() { 3 } else { 2 };
            let total_binds = 1 + params.patient_id.is_some() as usize + sid.is_some() as usize;
            let sql = format!(
                "SELECT a.id, a.practitioner_id, a.patient_id, a.starts_at, a.ends_at, a.status, a.motif, a.cancel_reason, a.callback_requested_at, \
                        NULLIF(TRIM(COALESCE(p.first_name,'') || ' ' || COALESCE(p.last_name,'')), '') AS patient_name, \
                        pr.display_name AS practitioner_name \
                 FROM appointment a \
                 LEFT JOIN patient p ON p.id = a.patient_id AND p.deleted_at IS NULL \
                 LEFT JOIN provider pr ON pr.practitioner_id = a.practitioner_id \
                 WHERE a.deleted_at IS NULL \
                   AND a.cabinet_id = $1{}{} \
                 ORDER BY a.starts_at \
                 LIMIT ${} OFFSET ${}",
                mk_patient_filter(patient_idx),
                mk_sec_filter(sec_idx),
                total_binds + 1,
                total_binds + 2,
            );
            let q = sqlx::query(&sql).bind(claims.cabinet_id);
            let q = if let Some(pid) = params.patient_id {
                q.bind(pid)
            } else {
                q
            };
            let q = if let Some(s) = sid { q.bind(s) } else { q };
            q.bind(limit)
                .bind(offset)
                .fetch_all(&mut *tx)
                .await
                .map_err(|_| AppError::Internal)?
        }
    };

    tx.commit().await.map_err(|_| AppError::Internal)?;

    // RBAC R.4127-72 : secrétariat voit motif administratif uniquement.
    // Le motif unique courant est déjà le motif admin ; lorsque motif_clinique
    // sera ajouté, l'exclure si role == "secretary".
    let mut data: Vec<CabinetAppointmentItem> = Vec::with_capacity(rows.len());
    for row in &rows {
        let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
        let practitioner_id: Uuid = row
            .try_get("practitioner_id")
            .map_err(|_| AppError::Internal)?;
        let patient_id: Uuid = row.try_get("patient_id").map_err(|_| AppError::Internal)?;
        let starts_at: chrono::DateTime<chrono::Utc> =
            row.try_get("starts_at").map_err(|_| AppError::Internal)?;
        let ends_at: chrono::DateTime<chrono::Utc> =
            row.try_get("ends_at").map_err(|_| AppError::Internal)?;
        let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
        let motif_admin: Option<String> = row.try_get("motif").map_err(|_| AppError::Internal)?;
        let cancel_reason: Option<String> = row
            .try_get("cancel_reason")
            .map_err(|_| AppError::Internal)?;
        let callback_requested_at: Option<chrono::DateTime<chrono::Utc>> = row
            .try_get("callback_requested_at")
            .map_err(|_| AppError::Internal)?;
        let patient_name: Option<String> = row
            .try_get("patient_name")
            .map_err(|_| AppError::Internal)?;
        let practitioner_name: Option<String> = row
            .try_get("practitioner_name")
            .map_err(|_| AppError::Internal)?;
        data.push(CabinetAppointmentItem {
            id,
            practitioner_id,
            patient_id,
            starts_at: starts_at.to_rfc3339(),
            ends_at: ends_at.to_rfc3339(),
            status,
            motif_admin,
            cancel_reason,
            callback_requested_at: callback_requested_at.map(|ts| ts.to_rfc3339()),
            patient_name,
            practitioner_name,
        });
    }

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        role = %claims.role,
        count = data.len(),
        "cabinet appointments listed"
    );

    Ok(Json(CabinetAppointmentsResponse { data }))
}

// ── Confirm appointment ───────────────────────────────────────────────────────

#[derive(Serialize)]
pub struct ConfirmAppointmentResponse {
    pub appointment_id: Uuid,
    pub status: String,
}

/// `POST /v1/cabinet/appointments/:id/confirm` — confirme un RDV en attente (`requested → confirmed`).
///
/// Token pro requis (secretary+). `cabinet_id` extrait du JWT — jamais du body.
/// RLS scopé via `app.current_cabinet_id` : 404 si le RDV n'appartient pas au cabinet.
/// Statut attendu : `requested` → `409 invalid_status` sinon, sous verrou `FOR UPDATE`
/// sur la ligne `appointment` (#8735 : même pattern que `payment_schedules.rs::
/// create_payment_schedule`/`cabinet_payments_manual.rs::create_manual_payment` — sans lui,
/// N confirmations concurrentes lisaient toutes `requested` et passaient toutes la garde).
/// Toute confirmation est auditée dans `audit_log`.
pub async fn confirm_appointment(
    State(state): State<AppState>,
    Extension(hub): Extension<Arc<crate::realtime::WsHub>>,
    Extension(dispatcher): Extension<std::sync::Arc<dyn JobDispatcher>>,
    claims: ProSecretaryPlusClaims,
    Path(appt_id): Path<Uuid>,
) -> Result<Json<ConfirmAppointmentResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // R10 : secrétaire scopée au secrétariat actif — ne confirme que les RDV
    // de praticiens assignés à SON secrétariat (même garde que get_cabinet_agenda/
    // get_waiting_room, jusqu'ici absente ici -> confirmation cross-secrétariat).
    let secretariat_scope = if claims.role == "secretary" {
        Some(claims.secretariat_id.ok_or(AppError::NotFound)?)
    } else {
        None
    };

    let row = sqlx::query(
        "SELECT id, status, patient_id FROM appointment a \
         WHERE a.id = $1 AND a.cabinet_id = $2 AND a.deleted_at IS NULL \
           AND ($3::uuid IS NULL OR EXISTS ( \
               SELECT 1 FROM provider pr \
               JOIN provider_secretariat ps ON ps.provider_id = pr.id \
               WHERE pr.practitioner_id = a.practitioner_id \
                 AND ps.secretariat_id = $3 \
                 AND ps.active = true \
           )) \
         FOR UPDATE OF a",
    )
    .bind(appt_id)
    .bind(claims.cabinet_id)
    .bind(secretariat_scope)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
    let patient_id: Uuid = row.try_get("patient_id").map_err(|_| AppError::Internal)?;

    if status != "requested" {
        return Err(AppError::InvalidStatus);
    }

    sqlx::query("UPDATE appointment SET status = 'confirmed', updated_at = now() WHERE id = $1")
        .bind(id)
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    sqlx::query(
        "INSERT INTO audit_log \
         (cabinet_id, actor_id, actor_role, action, entity, entity_id) \
         VALUES ($1, $2, $3, 'confirm_appointment', 'appointment', $4)",
    )
    .bind(claims.cabinet_id)
    .bind(claims.sub)
    .bind(&claims.role)
    .bind(id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Notification in-app au patient (#6133) : sans elle, la confirmation
    // cabinet n'était visible que via repoll actif de GET /appointments/:id.
    // Même résolution app_user_id / patient_account_id que offer_waiting_list_slot.
    let pat_row = sqlx::query(
        "SELECT app_user_id, patient_account_id FROM patient WHERE id = $1 AND deleted_at IS NULL",
    )
    .bind(patient_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    let mut push_target: Option<(Uuid, Uuid)> = None;
    if let Some(row) = pat_row {
        let uid: Option<Uuid> = row.try_get("app_user_id").map_err(|_| AppError::Internal)?;
        let account_id: Option<Uuid> = row
            .try_get("patient_account_id")
            .map_err(|_| AppError::Internal)?;
        let notify_data = serde_json::json!({ "appointment_id": id });
        if let Some(uid) = uid {
            if let Some(notification_id) = notify::notify_user(
                &mut tx,
                uid,
                "appointment_confirmed",
                "Rendez-vous confirmé",
                notify_data,
            )
            .await?
            {
                push_target = Some((uid, notification_id));
            }
        } else if let Some(account_id) = account_id {
            push_target = notify::notify_patient_account(
                &mut tx,
                account_id,
                "appointment_confirmed",
                "Rendez-vous confirmé",
                notify_data,
            )
            .await?;
        }
    }

    tx.commit().await.map_err(|_| AppError::Internal)?;

    // Push temps réel/mobile APRÈS commit (#8074 : notify::* insère seulement,
    // c'est à l'appelant d'enfiler le push via JobDispatcher, cf. notify.rs:5).
    if let Some((app_user_id, notification_id)) = push_target {
        dispatcher.enqueue_push_notification(app_user_id, notification_id);
    }

    hub.publish(
        claims.cabinet_id,
        serde_json::json!({
            "channel": "waiting_room",
            "event": "queue_updated",
            "data": { "appointment_id": id, "status": "confirmed" }
        })
        .to_string(),
    );

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        appointment_id = %id,
        "appointment confirmed"
    );

    Ok(Json(ConfirmAppointmentResponse {
        appointment_id: id,
        status: "confirmed".to_string(),
    }))
}

// ── No-show ────────────────────────────────────────────────────────────────────

/// Corps optionnel de `POST /v1/cabinet/appointments/:id/no-show`.
#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
pub struct NoShowBody {
    pub reason: Option<String>,
}

/// Réponse de `POST /v1/cabinet/appointments/:id/no-show`.
#[derive(Serialize)]
pub struct NoShowResponse {
    pub appointment_id: Uuid,
    pub status: String,
}

/// `POST /v1/cabinet/appointments/:id/no-show` — marque explicitement un RDV
/// manqué (#4037). Route dédiée, alias RESTful de
/// `PATCH /v1/cabinet/appointments/:id {"status":"no_show"}` — même transition
/// et même périmètre de statuts sources (#3670/#3733/#3858 : `requested`,
/// `confirmed`, `checked_in`, `in_progress` couvrent « jamais vu » et « vu
/// puis parti »), pour un back-office qui veut poser cette transition sans
/// passer par le PATCH générique.
///
/// Token pro requis (secretary+). `cabinet_id` extrait du JWT — jamais du body.
/// RLS scopé via `app.current_cabinet_id` : 404 si le RDV n'appartient pas au cabinet.
/// Statut source hors `requested|confirmed|checked_in|in_progress` (ex. déjà
/// `cancelled`/`done`) → `409 invalid_status`. Pour `requested`/`confirmed`
/// (jamais présenté), RDV pas encore commencé (`now() < starts_at`) →
/// `409 too_early` (#4369). `checked_in`/`in_progress` (patient arrivé,
/// éventuellement avant `starts_at`) sont exemptés de cette garde (#4396).
/// Libère le créneau associé. Auditée (`no_show_appointment`) dans `audit_log`.
pub async fn no_show_appointment(
    State(state): State<AppState>,
    Extension(dispatcher): Extension<std::sync::Arc<dyn JobDispatcher>>,
    claims: ProSecretaryPlusClaims,
    Path(appt_id): Path<Uuid>,
    body: Bytes,
) -> Result<Json<NoShowResponse>, AppError> {
    let body: NoShowBody = crate::optional_json_body::parse_optional_json_body(&body)?;
    let reason = body.reason;

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // R10 : secrétaire scopée au secrétariat actif — même garde que
    // confirm_appointment/get_waiting_room, jusqu'ici absente ici.
    let secretariat_scope = if claims.role == "secretary" {
        Some(claims.secretariat_id.ok_or(AppError::NotFound)?)
    } else {
        None
    };

    // Le SELECT de statut est posé sous verrou FOR UPDATE (#8743, même
    // pattern que cancel_cabinet_appointment_tx/confirm_appointment) : sans
    // lui, N appels no-show concurrents lisaient tous un statut encore
    // "no-showable", passaient tous la garde, et dupliquaient chacun
    // l'UPDATE, l'audit_log et la notification patient.
    let row = sqlx::query(
        "SELECT id, status, slot_id, starts_at, patient_id FROM appointment a \
         WHERE a.id = $1 AND a.cabinet_id = $2 AND a.deleted_at IS NULL \
           AND ($3::uuid IS NULL OR EXISTS ( \
               SELECT 1 FROM provider pr \
               JOIN provider_secretariat ps ON ps.provider_id = pr.id \
               WHERE pr.practitioner_id = a.practitioner_id \
                 AND ps.secretariat_id = $3 \
                 AND ps.active = true \
           )) \
         FOR UPDATE OF a",
    )
    .bind(appt_id)
    .bind(claims.cabinet_id)
    .bind(secretariat_scope)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
    let slot_id: Option<Uuid> = row.try_get("slot_id").map_err(|_| AppError::Internal)?;
    let starts_at: chrono::DateTime<chrono::Utc> =
        row.try_get("starts_at").map_err(|_| AppError::Internal)?;
    let patient_id: Uuid = row.try_get("patient_id").map_err(|_| AppError::Internal)?;

    if status != "requested"
        && status != "confirmed"
        && status != "checked_in"
        && status != "in_progress"
    {
        return Err(AppError::InvalidStatus);
    }
    // #4396 : la garde temporelle (#4369) ne vise que « jamais présenté »
    // (requested/confirmed) — checked_in/in_progress signifient que le
    // patient est arrivé, potentiellement avant starts_at (check-in dès
    // starts_at-60min, call-next sans borne), et doivent rester clôturables.
    if (status == "requested" || status == "confirmed") && chrono::Utc::now() < starts_at {
        return Err(AppError::TooEarly);
    }
    // #4417 : `in_progress` sans consultation_session = appelé via call-next
    // mais pas encore ouvert (no-show légitime). Si une session existe déjà
    // (RDV démarré via /start, même garde que start_consultation ci-dessus),
    // la consultation est réellement en cours → 409, pas de no-show possible.
    if status == "in_progress" {
        let existing_session =
            sqlx::query("SELECT id FROM consultation_session WHERE appointment_id = $1")
                .bind(id)
                .fetch_optional(&mut *tx)
                .await
                .map_err(|_| AppError::Internal)?;
        if existing_session.is_some() {
            return Err(AppError::InvalidStatus);
        }
    }

    sqlx::query(
        "UPDATE appointment \
         SET status = 'no_show', cancelled_at = now(), \
             cancel_reason = COALESCE($2, cancel_reason), updated_at = now() \
         WHERE id = $1",
    )
    .bind(id)
    .bind(reason.as_deref())
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Best-effort : un AUTRE créneau `open` du même praticien peut déjà
    // chevaucher cette plage et faire violer `slot_practitioner_no_overlap`
    // (23P01) ici. Le no-show est l'opération primaire demandée : ce
    // conflit ne doit jamais la faire échouer (#5698, symétrique de
    // cancel_appointment #5392/#5393). On isole donc cette UPDATE dans un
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
         VALUES ($1, $2, $3, 'no_show_appointment', 'appointment', $4)",
    )
    .bind(claims.cabinet_id)
    .bind(claims.sub)
    .bind(&claims.role)
    .bind(id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Notification in-app au patient (#6907, même pattern que
    // cancel_appointment ci-dessus) : le no-show clôture le RDV à
    // l'initiative du cabinet et incrémente son no_show_count — il doit en
    // être informé comme pour toute autre transition décidée par le cabinet.
    let pat_row = sqlx::query(
        "SELECT app_user_id, patient_account_id FROM patient \
         WHERE id = $1 AND deleted_at IS NULL",
    )
    .bind(patient_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    let mut push_target: Option<(Uuid, Uuid)> = None;
    if let Some(row) = pat_row {
        let uid: Option<Uuid> = row.try_get("app_user_id").map_err(|_| AppError::Internal)?;
        let account_id: Option<Uuid> = row
            .try_get("patient_account_id")
            .map_err(|_| AppError::Internal)?;
        let notify_data = serde_json::json!({ "appointment_id": id });
        if let Some(uid) = uid {
            if let Some(notification_id) = notify::notify_user(
                &mut tx,
                uid,
                "appointment_no_show",
                "Rendez-vous marqué comme non honoré",
                notify_data,
            )
            .await?
            {
                push_target = Some((uid, notification_id));
            }
        } else if let Some(account_id) = account_id {
            let (guardians, _dependents) =
                patient_guardianship::aggregate_guardianship(&mut tx, account_id).await?;
            let notify_target = guardians
                .into_iter()
                .next()
                .map(|g| g.account_id)
                .unwrap_or(account_id);
            push_target = notify::notify_patient_account(
                &mut tx,
                notify_target,
                "appointment_no_show",
                "Rendez-vous marqué comme non honoré",
                notify_data,
            )
            .await?;
        }
    }

    tx.commit().await.map_err(|_| AppError::Internal)?;

    // Push temps réel/mobile APRÈS commit (#8074 : notify::* insère seulement,
    // c'est à l'appelant d'enfiler le push via JobDispatcher, cf. notify.rs:5).
    if let Some((app_user_id, notification_id)) = push_target {
        dispatcher.enqueue_push_notification(app_user_id, notification_id);
    }

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        appointment_id = %id,
        "appointment marked no_show"
    );

    Ok(Json(NoShowResponse {
        appointment_id: id,
        status: "no_show".to_string(),
    }))
}

// ── Cabinet cancel ─────────────────────────────────────────────────────────

/// Corps optionnel de `POST /v1/cabinet/appointments/:id/cancel`.
#[derive(Deserialize, Default)]
#[serde(deny_unknown_fields)]
pub struct CancelCabinetAppointmentBody {
    pub reason: Option<String>,
}

/// Réponse de `POST /v1/cabinet/appointments/:id/cancel`.
#[derive(Serialize)]
pub struct CancelCabinetAppointmentResponse {
    pub appointment_id: Uuid,
    pub status: String,
}

/// `POST /v1/cabinet/appointments/:id/cancel` — le secrétariat (ou le
/// praticien) annule un RDV, geste le plus courant du comptoir (#7099,
/// #6953, #7011). Jusqu'ici aucune voie cabinet n'existait pour ça : la
/// seule route d'annulation (`POST /v1/appointments/:id/cancel`) exige un
/// token patient et rejette tout token pro en 403 avant même le contrôle
/// métier ; le PATCH générique cabinet (`patch_cabinet_appointment`)
/// n'acceptait comme `status` que `no_show`. Le seul repli disponible pour le
/// cabinet posait donc un `no_show` (incrémente `no_show_count`, fiche
/// patient) à la place d'une annulation — deux faits différents.
///
/// La transition elle-même vit dans [`cancel_cabinet_appointment_tx`],
/// partagée avec `PATCH /v1/cabinet/appointments/:id {status:"cancelled"}`
/// (#6953, voie 2 du QA) : une seule règle, deux points d'entrée.
///
/// Token pro requis (secretary+). `cabinet_id` extrait du JWT — jamais du body.
/// RLS scopée via `app.current_cabinet_id` + secrétariat actif (R10, même
/// garde que `no_show_appointment`/`patch_cabinet_appointment`) : 404 si le
/// RDV n'appartient pas au cabinet / secrétariat.
/// Statut source hors `requested|confirmed|checked_in` → `409 invalid_status`
/// (un RDV `done`, `in_progress`, `cancelled` ou `no_show` n'a plus rien à
/// annuler). Pas de garde temporelle : un RDV `confirmed` dont l'heure est
/// passée sans avoir été clôturé reste annulable (symétrique du chemin
/// patient, #3811) — sinon le seul repli redeviendrait `no_show`, ce que
/// #7011 dénonce. Un `checked_in` (patient déjà arrivé) reste `cancelled`
/// comme les autres (#7932) : c'est le cabinet qui annule, pas le patient
/// qui ne se présente pas — contrairement au chemin patient
/// (`cancel_appointment`, appointments_actions.rs) où quitter la file
/// d'attente de son propre fait est bien un `no_show`. Le fait « absence »
/// reste porté exclusivement par l'endpoint dédié `.../no-show`.
/// Libère le créneau associé (best-effort, savepoint — cf. commentaire de
/// `no_show_appointment`). Notifie le patient (`appointment_cancelled`,
/// catégorie `rdv`, donc soumise à l'opt-out `inapp_rdv`) pour une vraie
/// annulation, même résolution app_user_id/tuteur que
/// `patch_cabinet_appointment`. Auditée (`cancel_appointment`) dans `audit_log`.
pub async fn cancel_cabinet_appointment(
    State(state): State<AppState>,
    Extension(dispatcher): Extension<std::sync::Arc<dyn JobDispatcher>>,
    claims: ProSecretaryPlusClaims,
    Path(appt_id): Path<Uuid>,
    body: Bytes,
) -> Result<Json<CancelCabinetAppointmentResponse>, AppError> {
    let body: CancelCabinetAppointmentBody =
        crate::optional_json_body::parse_optional_json_body(&body)?;
    let reason = body.reason;
    if let Some(reason) = reason.as_deref() {
        crate::text_validation::reject_nul_byte(reason)?;
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let (id, new_status, push_target) =
        cancel_cabinet_appointment_tx(&mut tx, &claims, appt_id, reason.as_deref()).await?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    // Push temps réel/mobile APRÈS commit (#8074 : notify::* insère seulement,
    // c'est à l'appelant d'enfiler le push via JobDispatcher, cf. notify.rs:5).
    if let Some((app_user_id, notification_id)) = push_target {
        dispatcher.enqueue_push_notification(app_user_id, notification_id);
    }

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        appointment_id = %id,
        "cabinet appointment cancelled"
    );

    Ok(Json(CancelCabinetAppointmentResponse {
        appointment_id: id,
        status: new_status.to_string(),
    }))
}

/// Transition d'annulation cabinet, dans la transaction de l'appelant
/// (`app.current_cabinet_id` déjà posé). Retourne `(appointment_id, statut
/// final, cible du push temps réel)` — toujours `cancelled`, y compris pour
/// un `checked_in` : c'est une annulation à l'initiative du cabinet, pas une
/// absence du patient (#7932 — cette distinction métier appartient à
/// l'endpoint dédié `no_show_appointment`, pas à `cancel`). Règles et effets :
/// cf. [`cancel_cabinet_appointment`].
///
/// Le `SELECT` de statut est posé sous verrou `FOR UPDATE` (#8735, même
/// pattern que `confirm_appointment` ci-dessus) : sans lui, N annulations
/// concurrentes lisaient toutes un statut annulable, passaient toutes la
/// garde, et dupliquaient chacune l'`UPDATE`, l'`audit_log` et la
/// notification patient.
///
/// Le push (`(app_user_id, notification_id)`) est renvoyé plutôt qu'enfilé
/// ici (#8074) : `notify::*` insère seulement dans la transaction de
/// l'appelant (notify.rs:5) — c'est à l'appelant d'enfiler le push via
/// `JobDispatcher::enqueue_push_notification` une fois la transaction
/// commitée, et cette fonction est partagée par deux appelants
/// (`cancel_cabinet_appointment` et `patch_cabinet_appointment`).
async fn cancel_cabinet_appointment_tx(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    claims: &ProSecretaryPlusClaims,
    appt_id: Uuid,
    reason: Option<&str>,
) -> Result<(Uuid, &'static str, Option<(Uuid, Uuid)>), AppError> {
    let secretariat_scope = if claims.role == "secretary" {
        Some(claims.secretariat_id.ok_or(AppError::NotFound)?)
    } else {
        None
    };

    let row = sqlx::query(
        "SELECT id, status, slot_id, patient_id FROM appointment a \
         WHERE a.id = $1 AND a.cabinet_id = $2 AND a.deleted_at IS NULL \
           AND ($3::uuid IS NULL OR EXISTS ( \
               SELECT 1 FROM provider pr \
               JOIN provider_secretariat ps ON ps.provider_id = pr.id \
               WHERE pr.practitioner_id = a.practitioner_id \
                 AND ps.secretariat_id = $3 \
                 AND ps.active = true \
           )) \
         FOR UPDATE OF a",
    )
    .bind(appt_id)
    .bind(claims.cabinet_id)
    .bind(secretariat_scope)
    .fetch_optional(&mut **tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
    let slot_id: Option<Uuid> = row.try_get("slot_id").map_err(|_| AppError::Internal)?;
    let patient_id: Uuid = row.try_get("patient_id").map_err(|_| AppError::Internal)?;

    if status != "requested" && status != "confirmed" && status != "checked_in" {
        return Err(AppError::InvalidStatus);
    }

    // #7932 : une annulation PAR LE CABINET reste `cancelled` quel que soit
    // le statut source, y compris `checked_in`. « Le patient ne s'est pas
    // présenté » est un fait distinct, porté par l'endpoint dédié
    // `POST .../no-show`, pas par `cancel`.
    let new_status = "cancelled";

    sqlx::query(
        "UPDATE appointment \
         SET status = $2, cancelled_at = now(), cancel_reason = $3, updated_at = now() \
         WHERE id = $1",
    )
    .bind(id)
    .bind(new_status)
    .bind(reason)
    .execute(&mut **tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Cul-de-sac #7482 : une séance de plan de traitement (treatment_session,
    // #7173) pointée sur ce RDV via appointment_id reste sinon bloquée en
    // `scheduled` pour toujours (schedule_treatment_session refuse tout
    // nouveau schedule tant que le statut n'est pas `planned`). Une
    // annulation la rend donc replanifiable.
    sqlx::query(
        "UPDATE treatment_session \
         SET status = 'planned', appointment_id = NULL, updated_at = now() \
         WHERE appointment_id = $1 AND cabinet_id = $2",
    )
    .bind(id)
    .bind(claims.cabinet_id)
    .execute(&mut **tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Best-effort : cf. commentaire de `no_show_appointment` (#5698,
    // symétrique de cancel_appointment #5392/#5393).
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
         VALUES ($1, $2, $3, 'cancel_appointment', 'appointment', $4)",
    )
    .bind(claims.cabinet_id)
    .bind(claims.sub)
    .bind(&claims.role)
    .bind(id)
    .execute(&mut **tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Notification in-app au patient (#7099, même pattern que
    // patch_cabinet_appointment ::appointment_rescheduled) — y compris pour
    // un `checked_in` (#7932) : c'est une annulation à l'initiative du
    // cabinet, le patient doit en être informé comme pour toute autre.
    let mut push_target: Option<(Uuid, Uuid)> = None;
    if new_status == "cancelled" {
        let pat_row = sqlx::query(
            "SELECT app_user_id, patient_account_id FROM patient \
             WHERE id = $1 AND deleted_at IS NULL",
        )
        .bind(patient_id)
        .fetch_optional(&mut **tx)
        .await
        .map_err(|_| AppError::Internal)?;
        if let Some(row) = pat_row {
            let uid: Option<Uuid> = row.try_get("app_user_id").map_err(|_| AppError::Internal)?;
            let account_id: Option<Uuid> = row
                .try_get("patient_account_id")
                .map_err(|_| AppError::Internal)?;
            let notify_data = serde_json::json!({ "appointment_id": id, "reason": reason });
            if let Some(uid) = uid {
                if let Some(notification_id) = notify::notify_user(
                    tx,
                    uid,
                    "appointment_cancelled",
                    "Rendez-vous annulé",
                    notify_data,
                )
                .await?
                {
                    push_target = Some((uid, notification_id));
                }
            } else if let Some(account_id) = account_id {
                // Responsable légal (#6423, même résolution que
                // patch_cabinet_appointment ci-dessous) : si le bénéficiaire
                // du RDV est un dépendant géré par un tuteur, la notification
                // doit atteindre le tuteur.
                let (guardians, _dependents) =
                    patient_guardianship::aggregate_guardianship(tx, account_id).await?;
                let notify_target = guardians
                    .into_iter()
                    .next()
                    .map(|g| g.account_id)
                    .unwrap_or(account_id);
                push_target = notify::notify_patient_account(
                    tx,
                    notify_target,
                    "appointment_cancelled",
                    "Rendez-vous annulé",
                    notify_data,
                )
                .await?;
            }
        }
    }

    Ok((id, new_status, push_target))
}

// ── Cabinet PATCH appointment ─────────────────────────────────────────────────

/// Corps de la requête `PATCH /v1/cabinet/appointments/:id`.
///
/// `deny_unknown_fields` (#6548) : même garde-fou que
/// `PatchNotificationPreferencesBody` (auth/mod.rs) / `PatchMeNotificationPreferencesBody`
/// (notifications.rs) — un champ inconnu (ex. `slot_id`, qui n'existe que sur
/// `POST /v1/cabinet/appointments`) était ignoré par serde sans erreur, et le
/// PATCH renvoyait 200 sans avoir rien changé tout en notifiant à tort le
/// patient d'un changement de motif.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PatchCabinetAppointmentBody {
    /// Nouveau créneau de début (ISO 8601 UTC). La durée est préservée.
    pub starts_at: Option<String>,
    /// Nouveau motif administratif.
    pub motif: Option<String>,
    /// Transition de clôture explicite. Valeurs acceptées : `no_show` (sortir
    /// un RDV `checked_in` — jour passé ou non — de la file, #3670) et
    /// `cancelled` (annulation cabinet, #6953 : même transition que
    /// `POST …/:id/cancel`, `motif` faisant alors office de motif
    /// d'annulation). Toute autre valeur → `422 validation_error`.
    pub status: Option<String>,
}

/// Réponse de `PATCH /v1/cabinet/appointments/:id`.
#[derive(Serialize)]
pub struct PatchCabinetAppointmentResponse {
    pub appointment_id: Uuid,
    pub status: String,
}

fn is_exclusion_violation(e: &sqlx::Error) -> bool {
    matches!(
        e,
        sqlx::Error::Database(db_err) if db_err.code().as_deref() == Some("23P01")
    )
}

// ── Start consultation ────────────────────────────────────────────────────────

/// Réponse de `POST /v1/cabinet/appointments/:id/start`.
#[derive(Serialize)]
pub struct StartConsultationResponse {
    pub appointment_id: Uuid,
    pub consultation_id: Uuid,
    pub status: String,
    pub started_at: String,
}

/// `POST /v1/cabinet/appointments/:id/start` — démarre une séance de consultation au fauteuil.
///
/// Token pro praticien requis (secretary → 403, R.4127-72 §07 §4.1).
/// `cabinet_id` extrait du JWT, jamais du body. RLS via `app.current_cabinet_id`.
/// Transition d'état : `confirmed|checked_in → in_progress`. Accepte aussi `in_progress`
/// sans `consultation_session` existante (RDV appelé via call-next, #3477) ; si une
/// session existe déjà pour ce RDV → `409 invalid_status` (double démarrage).
/// Garde temporelle quel que soit le statut d'entrée (#6770, cf.
/// `appointment_time_guards`) : depuis `confirmed`, `starts_at ± 60 min`
/// (#3822) ; depuis `checked_in`/`in_progress`, `now ≥ starts_at − 2 h` →
/// sinon `409 too_early` / `409 out_of_window`.
/// Pose `started_at = now()` sur l'appointment. Audité (`start_consultation`, `appointment`).
///
/// Le `SELECT` de statut est posé sous verrou `FOR UPDATE` (#8742, même
/// pattern que `confirm_appointment`/`cancel_cabinet_appointment_tx`,
/// #8735/#8740) : sans lui, N démarrages concurrents lisaient tous un statut
/// démarrable, passaient tous la garde `existing_session.is_none()` (lue
/// avant que quiconque ait commité son `INSERT`), et créaient chacun sa
/// propre `consultation_session` `in_progress` sur le même RDV.
pub async fn start_consultation(
    State(state): State<AppState>,
    claims: ProPractitionerClaims,
    Path(appt_id): Path<Uuid>,
) -> Result<Json<StartConsultationResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(
        "SELECT id, status, practitioner_id, starts_at FROM appointment a \
         WHERE id = $1 AND cabinet_id = $2 AND deleted_at IS NULL \
         FOR UPDATE OF a",
    )
    .bind(appt_id)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
    let practitioner_id: Uuid = row
        .try_get("practitioner_id")
        .map_err(|_| AppError::Internal)?;
    let starts_at: chrono::DateTime<chrono::Utc> =
        row.try_get("starts_at").map_err(|_| AppError::Internal)?;

    // Seul le praticien du RDV peut démarrer la séance (elle est ouverte à SON
    // nom : consultation_session.practitioner_id + audit). Le scope cabinet ne
    // suffit pas — même garde que add_consultation_act / complete_consultation. #3688.
    let owner = sqlx::query(
        "SELECT id FROM practitioner WHERE id = $1 AND user_id = $2 AND cabinet_id = $3",
    )
    .bind(practitioner_id)
    .bind(claims.sub)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    if owner.is_none() {
        return Err(AppError::Forbidden);
    }

    if status != "confirmed" && status != "checked_in" && status != "in_progress" {
        return Err(AppError::InvalidStatus);
    }

    // Garde temporelle QUEL QUE SOIT le statut d'entrée (#6770) : depuis
    // 'confirmed' (démarrage direct sans check-in), même fenêtre ±60 min que
    // le check-in patient (#3822) ; depuis checked_in/in_progress, borne basse
    // starts_at − 2 h (celle du check-in cabinet). Avant, la fenêtre n'était
    // appliquée que depuis 'confirmed', sur la prémisse que checked_in avait
    // « déjà passé cette garde via le check-in » — fausse par le chemin
    // cabinet, qui n'avait pas de fenêtre : un RDV de 2027 passait
    // checked_in → in_progress → done. Règle centralisée dans
    // appointment_time_guards.
    crate::appointment_time_guards::check_start_window(chrono::Utc::now(), starts_at, &status)?;

    // `in_progress` sans consultation_session = patient appelé via call-next mais pas
    // encore ouvert (#3477) : on laisse passer. Si une session existe déjà, le RDV a
    // déjà été démarré → 409 pour éviter une double séance.
    if status == "in_progress" {
        let existing_session =
            sqlx::query("SELECT id FROM consultation_session WHERE appointment_id = $1")
                .bind(id)
                .fetch_optional(&mut *tx)
                .await
                .map_err(|_| AppError::Internal)?;

        if existing_session.is_some() {
            return Err(AppError::InvalidStatus);
        }
    }

    // COALESCE(checkin_at, now()) : un RDV démarré directement depuis 'confirmed'
    // (sans passer par checkin_appointment) n'a jamais checkin_at posé, alors
    // que get_waiting_room exige checkin_at IS NOT NULL — le RDV disparaissait
    // de la salle d'attente dès qu'il passait in_progress (#3734). Ne touche
    // pas un checkin_at déjà posé (checked_in → in_progress normal).
    let updated = sqlx::query(
        "UPDATE appointment \
         SET status = 'in_progress', started_at = now(), \
             checkin_at = COALESCE(checkin_at, now()), updated_at = now() \
         WHERE id = $1 \
         RETURNING started_at",
    )
    .bind(id)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let started_at: chrono::DateTime<chrono::Utc> = updated
        .try_get("started_at")
        .map_err(|_| AppError::Internal)?;

    // Crée la séance de consultation liée à ce rendez-vous.
    let session_row = sqlx::query(
        "INSERT INTO consultation_session \
         (cabinet_id, appointment_id, practitioner_id) \
         VALUES ($1, $2, $3) \
         RETURNING id",
    )
    .bind(claims.cabinet_id)
    .bind(id)
    .bind(practitioner_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let consultation_id: Uuid = session_row.try_get("id").map_err(|_| AppError::Internal)?;

    sqlx::query(
        "INSERT INTO audit_log \
         (cabinet_id, actor_id, actor_role, action, entity, entity_id) \
         VALUES ($1, $2, 'practitioner', 'start_consultation', 'appointment', $3)",
    )
    .bind(claims.cabinet_id)
    .bind(claims.sub)
    .bind(id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        appointment_id = %id,
        consultation_id = %consultation_id,
        "consultation started"
    );

    Ok(Json(StartConsultationResponse {
        appointment_id: id,
        consultation_id,
        status: "in_progress".to_string(),
        started_at: started_at.to_rfc3339(),
    }))
}

/// `PATCH /v1/cabinet/appointments/:id` — déplace ou édite un RDV côté cabinet.
///
/// Token pro requis (secretary+). `cabinet_id` extrait du JWT. 404 si le RDV
/// n'appartient pas au cabinet (RLS). Statut valide pour modification :
/// `requested` ou `confirmed` → `409 invalid_status` sinon.
/// `status: "no_show"` : clôture cabinet d'un RDV `requested`, `confirmed`,
/// `checked_in` ou `in_progress` → `409 invalid_status` si le RDV est dans un
/// autre état, `422`/`400 validation_error` si une autre valeur est fournie.
/// RDV pas encore commencé (`now() < starts_at`) → `409 too_early` (#4369).
/// `status: "cancelled"` (#6953, voie 2 du QA — renvoyait 422) : annulation
/// cabinet, strictement la même transition que
/// `POST /v1/cabinet/appointments/:id/cancel` (`cancel_cabinet_appointment_tx`) ;
/// `motif` est alors enregistré comme `cancel_reason`, `starts_at` ignoré.
/// Nouveau `starts_at` : doit être dans le futur et correspondre à un
/// `availability_slot` `open` du praticien → `409 slot_unavailable` sinon
/// (même garde que `patch_appointment` côté patient, #3558).
/// Conflit créneau (contrainte PG `23P01`) → `409 slot_taken`.
/// Statut inchangé par le déplacement (#6761) : un RDV `confirmed` déplacé
/// reste `confirmed` — c'est le cabinet, seule autorité de confirmation, qui
/// choisit le nouveau créneau, rien à lui faire reconfirmer.
/// Toute modification est auditée dans `audit_log`.
pub async fn patch_cabinet_appointment(
    State(state): State<AppState>,
    Extension(dispatcher): Extension<std::sync::Arc<dyn JobDispatcher>>,
    claims: ProSecretaryPlusClaims,
    Path(appt_id): Path<Uuid>,
    Json(body): Json<PatchCabinetAppointmentBody>,
) -> Result<Json<PatchCabinetAppointmentResponse>, AppError> {
    let new_starts_at: Option<chrono::DateTime<chrono::Utc>> = body
        .starts_at
        .as_deref()
        .map(|s| s.parse::<chrono::DateTime<chrono::Utc>>())
        .transpose()
        .map_err(|_| AppError::ValidationError)?;

    if let Some(motif) = body.motif.as_deref() {
        crate::text_validation::reject_nul_byte(motif)?;
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // #6953 : annulation par le PATCH générique — une seule règle, partagée
    // avec la route dédiée. Avant ce correctif `status:"cancelled"` tombait
    // dans le 422 ci-dessous et le cabinet n'avait que `no_show` (faux au
    // dossier patient) comme sortie.
    if body.status.as_deref() == Some("cancelled") {
        let (id, new_status, push_target) =
            cancel_cabinet_appointment_tx(&mut tx, &claims, appt_id, body.motif.as_deref()).await?;
        tx.commit().await.map_err(|_| AppError::Internal)?;
        // Push temps réel/mobile APRÈS commit (#8074 : notify::* insère
        // seulement, c'est à l'appelant d'enfiler le push via JobDispatcher,
        // cf. notify.rs:5).
        if let Some((app_user_id, notification_id)) = push_target {
            dispatcher.enqueue_push_notification(app_user_id, notification_id);
        }
        tracing::info!(
            cabinet_id = %claims.cabinet_id,
            user_id = %claims.sub,
            appointment_id = %id,
            "cabinet appointment cancelled"
        );
        return Ok(Json(PatchCabinetAppointmentResponse {
            appointment_id: id,
            status: new_status.to_string(),
        }));
    }

    // R10 : secrétaire scopée au secrétariat actif — même garde que
    // confirm_appointment/no_show_appointment/get_waiting_room, jusqu'ici
    // absente ici (secrétaire pouvait déplacer/éditer le RDV d'un praticien
    // assigné à un AUTRE secrétariat du même cabinet).
    let secretariat_scope = if claims.role == "secretary" {
        Some(claims.secretariat_id.ok_or(AppError::NotFound)?)
    } else {
        None
    };

    let row = sqlx::query(
        "SELECT id, status, slot_id, practitioner_id, starts_at, patient_id, motif FROM appointment a \
         WHERE a.id = $1 AND a.cabinet_id = $2 AND a.deleted_at IS NULL \
           AND ($3::uuid IS NULL OR EXISTS ( \
               SELECT 1 FROM provider pr \
               JOIN provider_secretariat ps ON ps.provider_id = pr.id \
               WHERE pr.practitioner_id = a.practitioner_id \
                 AND ps.secretariat_id = $3 \
                 AND ps.active = true \
           ))",
    )
    .bind(appt_id)
    .bind(claims.cabinet_id)
    .bind(secretariat_scope)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
    let slot_id: Option<Uuid> = row.try_get("slot_id").map_err(|_| AppError::Internal)?;
    let practitioner_id: Uuid = row
        .try_get("practitioner_id")
        .map_err(|_| AppError::Internal)?;
    let starts_at: chrono::DateTime<chrono::Utc> =
        row.try_get("starts_at").map_err(|_| AppError::Internal)?;
    let patient_id: Uuid = row.try_get("patient_id").map_err(|_| AppError::Internal)?;
    let current_motif: Option<String> = row.try_get("motif").map_err(|_| AppError::Internal)?;

    // Clôture cabinet d'un `checked_in` (typiquement périmé, d'un jour passé,
    // donc absent de waiting-room/queue) : seule sortie de file possible avant
    // ce correctif était un cul-de-sac (#3670). Même statut cible que le
    // patient sortant lui-même de la file (cancel_appointment, appointments.rs).
    //
    // Étendu à `requested`/`confirmed` (#3733) : un patient qui ne se présente
    // jamais (jamais checked_in) laissait le RDV bloqué `confirmed` à vie — le
    // cabinet ne pouvait ni no_show (réservé à checked_in) ni cancel (aucune
    // transition cabinet n'existait), et le patient se heurtait à la fenêtre
    // des 2h. `no_show` couvre les deux cas : « vu puis parti » ET « jamais vu ».
    //
    // Étendu à `in_progress` (#3858) : call_next_patient (waiting-room) fait
    // passer checked_in → in_progress SANS créer de consultation_session (elle
    // n'existe qu'après /start) — un patient appelé puis absent était bloqué
    // dans un cul-de-sac : ni no_show (réservé à checked_in) ni cancel
    // (appointments.rs n'accepte pas in_progress), seule sortie possible =
    // fabriquer une consultation start→complete→done (no-show comptabilisé
    // comme consultation réalisée).
    if let Some(target_status) = body.status.as_deref() {
        if target_status != "no_show" {
            return Err(AppError::ValidationError);
        }
        if status != "checked_in"
            && status != "requested"
            && status != "confirmed"
            && status != "in_progress"
        {
            return Err(AppError::InvalidStatus);
        }
        // #4396 : idem no_show_appointment ci-dessus — checked_in/in_progress
        // signifient que le patient est arrivé, la garde temporelle ne
        // s'applique qu'à requested/confirmed (jamais présenté).
        if (status == "requested" || status == "confirmed") && chrono::Utc::now() < starts_at {
            return Err(AppError::TooEarly);
        }
        // #4417 : idem no_show_appointment — un `in_progress` avec une
        // consultation_session déjà ouverte (/start) est réellement en
        // cours, pas juste appelé via call-next → 409, pas de no-show.
        if status == "in_progress" {
            let existing_session =
                sqlx::query("SELECT id FROM consultation_session WHERE appointment_id = $1")
                    .bind(id)
                    .fetch_optional(&mut *tx)
                    .await
                    .map_err(|_| AppError::Internal)?;
            if existing_session.is_some() {
                return Err(AppError::InvalidStatus);
            }
        }

        sqlx::query(
            "UPDATE appointment \
             SET status = 'no_show', cancelled_at = now(), \
                 cancel_reason = COALESCE($2, cancel_reason), updated_at = now() \
             WHERE id = $1",
        )
        .bind(id)
        .bind(body.motif.as_deref())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

        // Best-effort : un AUTRE créneau `open` du même praticien peut déjà
        // chevaucher cette plage et faire violer `slot_practitioner_no_overlap`
        // (23P01) ici. Le no-show est l'opération primaire demandée : ce
        // conflit ne doit jamais la faire échouer (#5698, symétrique de
        // cancel_appointment #5392/#5393). On isole donc cette UPDATE dans un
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
             VALUES ($1, $2, $3, 'update_appointment', 'appointment', $4)",
        )
        .bind(claims.cabinet_id)
        .bind(claims.sub)
        .bind(&claims.role)
        .bind(id)
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

        // Notification in-app au patient (#6907, même pattern que
        // no_show_appointment/cancel_appointment ci-dessus) : ce PATCH est
        // l'alias générique de POST …/no-show, même transition, même devoir
        // d'information.
        let pat_row = sqlx::query(
            "SELECT app_user_id, patient_account_id FROM patient \
             WHERE id = $1 AND deleted_at IS NULL",
        )
        .bind(patient_id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
        let mut push_target: Option<(Uuid, Uuid)> = None;
        if let Some(row) = pat_row {
            let uid: Option<Uuid> = row.try_get("app_user_id").map_err(|_| AppError::Internal)?;
            let account_id: Option<Uuid> = row
                .try_get("patient_account_id")
                .map_err(|_| AppError::Internal)?;
            let notify_data = serde_json::json!({ "appointment_id": id });
            if let Some(uid) = uid {
                if let Some(notification_id) = notify::notify_user(
                    &mut tx,
                    uid,
                    "appointment_no_show",
                    "Rendez-vous marqué comme non honoré",
                    notify_data,
                )
                .await?
                {
                    push_target = Some((uid, notification_id));
                }
            } else if let Some(account_id) = account_id {
                let (guardians, _dependents) =
                    patient_guardianship::aggregate_guardianship(&mut tx, account_id).await?;
                let notify_target = guardians
                    .into_iter()
                    .next()
                    .map(|g| g.account_id)
                    .unwrap_or(account_id);
                push_target = notify::notify_patient_account(
                    &mut tx,
                    notify_target,
                    "appointment_no_show",
                    "Rendez-vous marqué comme non honoré",
                    notify_data,
                )
                .await?;
            }
        }

        tx.commit().await.map_err(|_| AppError::Internal)?;

        // Push temps réel/mobile APRÈS commit (#8074 : notify::* insère
        // seulement, c'est à l'appelant d'enfiler le push via JobDispatcher,
        // cf. notify.rs:5).
        if let Some((app_user_id, notification_id)) = push_target {
            dispatcher.enqueue_push_notification(app_user_id, notification_id);
        }

        return Ok(Json(PatchCabinetAppointmentResponse {
            appointment_id: id,
            status: "no_show".to_string(),
        }));
    }

    if status != "requested" && status != "confirmed" {
        return Err(AppError::InvalidStatus);
    }

    // Reprogrammation cabinet : même garde que patch_appointment côté patient
    // (#3558) — le nouveau starts_at doit être (a) dans le futur ET (b)
    // correspondre à un availability_slot 'open' du praticien, sinon le RDV
    // se retrouve délié de tout créneau (slot_id NULL) et fantôme dans l'agenda.
    let mut new_slot_id: Option<Uuid> = None;
    if let Some(new_ts) = new_starts_at {
        if new_ts <= chrono::Utc::now() {
            return Err(AppError::SlotUnavailable);
        }
        let candidate_slot: Option<(Uuid, bool)> = sqlx::query(
            "SELECT s.id, EXISTS ( \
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
                 AND s.deleted_at IS NULL",
        )
        .bind(practitioner_id)
        .bind(new_ts)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?
        .map(|row| {
            Ok::<_, AppError>((
                row.try_get("id").map_err(|_| AppError::Internal)?,
                row.try_get("unavailable").map_err(|_| AppError::Internal)?,
            ))
        })
        .transpose()?;
        let (slot_id, unavailable) = candidate_slot.ok_or(AppError::SlotUnavailable)?;
        // #5482 : même garde provider_unavailability que create_cabinet_appointment
        // (scheduling.rs:1013-1019) — un slot 'open' pendant une indisponibilité
        // déclarée ne doit pas être une destination de reprogrammation valide.
        // slot_taken (pas slot_unavailable) : le créneau existe bel et bien, il
        // est juste indisponible, symétrique du 409 renvoyé par l'INSERT en cas
        // de conflit (23P01 → is_exclusion_violation ci-dessous).
        if unavailable {
            return Err(AppError::SlotTaken);
        }
        new_slot_id = Some(slot_id);
    }

    // Préserve la durée si starts_at change. 23P01 → slot_taken.
    // Un starts_at différent délie le RDV de son créneau d'origine et le
    // rattache au nouveau créneau de destination (slot_id = new_slot_id),
    // symétrique de create_appointment.
    //
    // #6761 : le statut n'est PAS remis à 'requested' ici, contrairement à
    // patch_appointment côté patient (#4445). Là-bas, le raisonnement tient :
    // c'est le PATIENT qui propose un nouvel horaire, que le cabinet n'a pas
    // encore validé. Ici c'est l'inverse — c'est le CABINET, seule autorité
    // de confirmation (POST .../confirm, réservé au token pro), qui choisit
    // lui-même le nouveau créneau : rien à reconfirmer puisqu'il vient de le
    // décider. Avant ce correctif, déplacer un RDV confirmed le faisait
    // silencieusement retomber en requested — le secrétariat se recréait sa
    // propre file « à confirmer » et le patient revoyait « en attente » sans
    // qu'aucun signal ne l'annonce.
    let result = sqlx::query(
        "UPDATE appointment \
         SET \
           starts_at  = COALESCE($1, starts_at), \
           ends_at    = CASE WHEN $1 IS NOT NULL \
                             THEN $1 + (ends_at - starts_at) \
                             ELSE ends_at END, \
           motif      = COALESCE($2, motif), \
           slot_id    = CASE WHEN $1 IS NOT NULL THEN $4 ELSE slot_id END, \
           updated_at = now() \
         WHERE id = $3 \
         RETURNING id, status",
    )
    .bind(new_starts_at)
    .bind(body.motif.as_deref())
    .bind(id)
    .bind(new_slot_id)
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

        // Consomme le créneau de destination (symétrique de create_appointment) :
        // sinon il reste 'open' et apparaît comme réservable dans la recherche
        // publique alors qu'il est déjà occupé (#3707).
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

    let appointment_id: Uuid = updated.try_get("id").map_err(|_| AppError::Internal)?;
    let new_status: String = updated.try_get("status").map_err(|_| AppError::Internal)?;

    sqlx::query(
        "INSERT INTO audit_log \
         (cabinet_id, actor_id, actor_role, action, entity, entity_id) \
         VALUES ($1, $2, $3, 'update_appointment', 'appointment', $4)",
    )
    .bind(claims.cabinet_id)
    .bind(claims.sub)
    .bind(&claims.role)
    .bind(id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Notification in-app au patient (#6133) : reprogrammation (nouvel
    // horaire) ou changement de motif par le cabinet doivent l'informer,
    // même résolution app_user_id / patient_account_id que confirm_appointment/
    // offer_waiting_list_slot ci-dessus.
    //
    // #6548 : ne notifier que si quelque chose a réellement changé — un PATCH
    // sans starts_at et avec un motif identique (ou absent) à l'existant est
    // un no-op et ne doit jamais déclencher « Motif du rendez-vous modifié ».
    let motif_changed = body
        .motif
        .as_deref()
        .is_some_and(|m| Some(m) != current_motif.as_deref());
    let mut push_target: Option<(Uuid, Uuid)> = None;
    if new_starts_at.is_some() || motif_changed {
        let pat_row = sqlx::query(
            "SELECT app_user_id, patient_account_id FROM patient WHERE id = $1 AND deleted_at IS NULL",
        )
        .bind(patient_id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
        if let Some(row) = pat_row {
            let uid: Option<Uuid> = row.try_get("app_user_id").map_err(|_| AppError::Internal)?;
            let account_id: Option<Uuid> = row
                .try_get("patient_account_id")
                .map_err(|_| AppError::Internal)?;
            let (kind, title) = if new_starts_at.is_some() {
                ("appointment_rescheduled", "Rendez-vous reprogrammé")
            } else {
                ("appointment_motif_changed", "Motif du rendez-vous modifié")
            };
            let notify_data = serde_json::json!({ "appointment_id": id });
            if let Some(uid) = uid {
                if let Some(notification_id) =
                    notify::notify_user(&mut tx, uid, kind, title, notify_data).await?
                {
                    push_target = Some((uid, notification_id));
                }
            } else if let Some(account_id) = account_id {
                // Responsable légal (#6423, même résolution que cabinet_quotes.rs
                // ::create_cabinet_quote #4098) : si le bénéficiaire du RDV est un
                // dépendant géré par un tuteur (account_guardianship actif), la
                // notification doit atteindre le tuteur — c'est lui qui gère le
                // RDV et voit l'app, jamais le compte du dépendant lui-même.
                let (guardians, _dependents) =
                    patient_guardianship::aggregate_guardianship(&mut tx, account_id).await?;
                let notify_target = guardians
                    .into_iter()
                    .next()
                    .map(|g| g.account_id)
                    .unwrap_or(account_id);
                push_target = notify::notify_patient_account(
                    &mut tx,
                    notify_target,
                    kind,
                    title,
                    notify_data,
                )
                .await?;
            }
        }
    }

    tx.commit().await.map_err(|_| AppError::Internal)?;

    // Push temps réel/mobile APRÈS commit (#8074 : notify::* insère seulement,
    // c'est à l'appelant d'enfiler le push via JobDispatcher, cf. notify.rs:5).
    if let Some((app_user_id, notification_id)) = push_target {
        dispatcher.enqueue_push_notification(app_user_id, notification_id);
    }

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        appointment_id = %id,
        "cabinet appointment patched"
    );

    Ok(Json(PatchCabinetAppointmentResponse {
        appointment_id,
        status: new_status,
    }))
}

// ── BO slot management (§13) ──────────────────────────────────────────────────

/// Réponse d'un créneau cabinet.
#[derive(Serialize)]
pub struct CabinetSlotResponse {
    pub id: Uuid,
    pub practitioner_id: Uuid,
    pub starts_at: String,
    pub ends_at: String,
    pub status: String,
    pub online_booking: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub motif: Option<String>,
}

/// Corps de `POST /v1/cabinet/slots`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreateSlotBody {
    pub practitioner_id: Uuid,
    pub starts_at: String,
    pub ends_at: String,
    pub status: Option<String>,
    pub motif: Option<String>,
}

/// `POST /v1/cabinet/slots` — ouvre ou bloque un créneau cabinet (§13).
///
/// Statuts autorisés : `open` (par défaut) ou `blocked`.
/// Contrainte d'exclusion praticien (23P01) → 409 slot_taken.
/// `cabinet_id` extrait du JWT. RBAC : secretary+.
pub async fn create_cabinet_slot(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    // On accepte le rejet de l'extracteur JSON pour le convertir en `AppError`
    // (corps JSON standard `{"code":"validation_error"}`) : sinon Axum renvoie
    // un 400/422 en texte brut (« Failed to deserialize… ») qui casse le front (#3413).
    body: Result<Json<CreateSlotBody>, JsonRejection>,
) -> Result<(StatusCode, Json<CabinetSlotResponse>), AppError> {
    let Json(body) = body.map_err(|_| AppError::ValidationError)?;
    if claims.role == "practitioner" {
        return Err(AppError::Forbidden);
    }
    let starts_at = body
        .starts_at
        .parse::<chrono::DateTime<chrono::Utc>>()
        .map_err(|_| AppError::ValidationError)?;
    let ends_at = body
        .ends_at
        .parse::<chrono::DateTime<chrono::Utc>>()
        .map_err(|_| AppError::ValidationError)?;
    if ends_at <= starts_at {
        return Err(AppError::ValidationError);
    }
    if starts_at <= chrono::Utc::now() {
        return Err(AppError::StartAtNotFuture);
    }

    let status = body.status.as_deref().unwrap_or("open").to_string();
    if status != "open" && status != "blocked" {
        return Err(AppError::ValidationError);
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Vérifie que le praticien appartient au cabinet (RLS garantit l'isolation).
    let pract = sqlx::query("SELECT id FROM practitioner WHERE id = $1 AND cabinet_id = $2")
        .bind(body.practitioner_id)
        .bind(claims.cabinet_id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?
        .ok_or(AppError::NotFound)?;
    let practitioner_id: Uuid = pract.try_get("id").map_err(|_| AppError::Internal)?;

    // Trouve le provider associé au praticien pour le lien marketplace.
    let maybe_provider = sqlx::query(
        "SELECT id FROM provider WHERE practitioner_id = $1 AND cabinet_id = $2 LIMIT 1",
    )
    .bind(practitioner_id)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let provider_id: Option<Uuid> = if let Some(row) = maybe_provider {
        Some(row.try_get("id").map_err(|_| AppError::Internal)?)
    } else {
        None
    };

    // Refuse un créneau qui chevauche un rendez-vous actif du même praticien :
    // la seule contrainte DB active sur availability_slot (slot_practitioner_no_overlap)
    // ne couvre pas les chevauchements avec `appointment`, ce qui laissait créer des
    // créneaux "fantômes" (is_available:true mais 409 slot_taken à la réservation).
    let overlapping_appointment = sqlx::query(
        "SELECT 1 FROM appointment \
         WHERE practitioner_id = $1 \
           AND status NOT IN ('cancelled', 'no_show') \
           AND starts_at < $2 \
           AND ends_at > $3",
    )
    .bind(practitioner_id)
    .bind(ends_at)
    .bind(starts_at)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    if overlapping_appointment.is_some() {
        return Err(AppError::SlotTaken);
    }

    // #5511 : même garde `provider_unavailability` déjà posée sur
    // create_appointment/create_cabinet_appointment/offer_waiting_list_slot
    // (appointments_create.rs:265-271, #4660) — sans elle, un créneau `open`
    // pouvait être créé (puis publié en ligne) en pleine période de vacances
    // déclarée du praticien : listé `is_available:true` alors que la
    // réservation effective se heurte à un 409 slot_taken.
    //
    // #6237 : ce chevauchement n'est PAS un conflit de créneau (l'agenda peut
    // être entièrement vide) — renvoyer `slot_taken` rendait le vrai motif
    // (indisponibilité déclarée) invisible pour le secrétariat. Code dédié
    // `provider_unavailable`, avec la période/motif déjà lus pour la garde.
    let overlapping_unavailability = sqlx::query(
        "SELECT pu.starts_at, pu.ends_at, pu.reason FROM provider_unavailability pu \
         JOIN provider prov ON prov.id = pu.provider_id \
         WHERE prov.practitioner_id = $1 \
           AND pu.starts_at < $2 \
           AND pu.ends_at > $3",
    )
    .bind(practitioner_id)
    .bind(ends_at)
    .bind(starts_at)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    if let Some(row) = overlapping_unavailability {
        let unavail_starts_at: chrono::DateTime<chrono::Utc> =
            row.try_get("starts_at").map_err(|_| AppError::Internal)?;
        let unavail_ends_at: chrono::DateTime<chrono::Utc> =
            row.try_get("ends_at").map_err(|_| AppError::Internal)?;
        let reason: Option<String> = row.try_get("reason").map_err(|_| AppError::Internal)?;
        return Err(AppError::ProviderUnavailable(json!({
            "starts_at": unavail_starts_at.to_rfc3339(),
            "ends_at": unavail_ends_at.to_rfc3339(),
            "reason": reason,
        })));
    }

    // #9189 : même garde `leave_request` `approved` que `create_shift`
    // (staff.rs:182-210) — jusqu'ici absente de ce chemin, le secrétariat
    // pouvait ouvrir un créneau `open` (donc publiable en ligne) en pleine
    // période de congé validé du praticien, repoussant la détection du
    // conflit à la réservation effective (#9181/#9182).
    let overlapping_leave = sqlx::query(
        "SELECT lr.starts_at, lr.ends_at, lr.kind FROM leave_request lr \
         JOIN practitioner pr ON pr.user_id = lr.user_id \
         WHERE pr.id = $1 AND lr.status = 'approved' \
           AND lr.starts_at < $2 AND lr.ends_at > $3",
    )
    .bind(practitioner_id)
    .bind(ends_at)
    .bind(starts_at)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    if let Some(row) = overlapping_leave {
        let leave_starts_at: chrono::DateTime<chrono::Utc> =
            row.try_get("starts_at").map_err(|_| AppError::Internal)?;
        let leave_ends_at: chrono::DateTime<chrono::Utc> =
            row.try_get("ends_at").map_err(|_| AppError::Internal)?;
        let kind: String = row.try_get("kind").map_err(|_| AppError::Internal)?;
        return Err(AppError::StaffOnLeave(json!({
            "starts_at": leave_starts_at.to_rfc3339(),
            "ends_at": leave_ends_at.to_rfc3339(),
            "kind": kind,
        })));
    }

    let slot_id = Uuid::new_v4();

    let result = sqlx::query(
        "INSERT INTO availability_slot \
         (id, provider_id, cabinet_id, practitioner_id, starts_at, ends_at, status, motif, online_booking) \
         VALUES ($1, $2, $3, $4, $5, $6, $7, $8, false) \
         RETURNING id, practitioner_id, starts_at, ends_at, status, motif, online_booking",
    )
    .bind(slot_id)
    .bind(provider_id)
    .bind(claims.cabinet_id)
    .bind(practitioner_id)
    .bind(starts_at)
    .bind(ends_at)
    .bind(&status)
    .bind(body.motif.as_deref())
    .fetch_one(&mut *tx)
    .await;

    let row = match result {
        Ok(r) => r,
        Err(e) if is_exclusion_violation(&e) => return Err(AppError::SlotTaken),
        Err(_) => return Err(AppError::Internal),
    };

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let pid: Uuid = row
        .try_get("practitioner_id")
        .map_err(|_| AppError::Internal)?;
    let sa: chrono::DateTime<chrono::Utc> =
        row.try_get("starts_at").map_err(|_| AppError::Internal)?;
    let ea: chrono::DateTime<chrono::Utc> =
        row.try_get("ends_at").map_err(|_| AppError::Internal)?;
    let st: String = row.try_get("status").map_err(|_| AppError::Internal)?;
    let motif: Option<String> = row.try_get("motif").map_err(|_| AppError::Internal)?;
    let online_booking: bool = row
        .try_get("online_booking")
        .map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        slot_id = %id,
        "cabinet slot created"
    );

    Ok((
        StatusCode::CREATED,
        Json(CabinetSlotResponse {
            id,
            practitioner_id: pid,
            starts_at: sa.to_rfc3339(),
            ends_at: ea.to_rfc3339(),
            status: st,
            online_booking,
            motif,
        }),
    ))
}

/// Élément de la liste `GET /v1/cabinet/slots` (contrat front `SlotDto`).
#[derive(Serialize)]
pub struct CabinetSlotListItem {
    pub id: Uuid,
    pub cabinet_id: Uuid,
    pub practitioner_id: Uuid,
    pub starts_at: String,
    pub ends_at: String,
    /// `true` si le créneau est ouvert (statut `open`), `false` sinon.
    pub is_available: bool,
}

/// Query params de `GET /v1/cabinet/slots`.
#[derive(Deserialize)]
pub struct ListSlotsQuery {
    pub from: Option<String>,
    pub to: Option<String>,
    pub practitioner_id: Option<Uuid>,
    pub limit: Option<i64>,
    pub offset: Option<i64>,
    /// Capté uniquement pour rejeter explicitement `?page` (non supporté ici :
    /// cet endpoint pagine via `limit`/`offset`). Avant #3521 le param était
    /// désérialisé dans le néant et ignoré silencieusement.
    pub page: Option<String>,
    /// Capté uniquement pour rejeter explicitement `?per_page` (#8830 : la
    /// garde #8816/#8822 n'avait été posée que sur `CabinetAppointmentsQuery`,
    /// laissant cet endpoint renvoyer silencieusement la liste entière).
    pub per_page: Option<String>,
    /// Idem pour les variantes `?perPage` et `?pageSize` (#8830).
    #[serde(rename = "perPage")]
    pub per_page_camel: Option<String>,
    #[serde(rename = "pageSize")]
    pub page_size: Option<String>,
    /// Capté uniquement pour rejeter explicitement `?date` (#8916 : `date`
    /// est honoré par l'endpoint sœur `GET /v1/cabinet/appointments` du même
    /// domaine scheduling, donc un appelant qui le réutilise ici se
    /// retrouvait avec la liste entière (les créneaux les plus anciens du
    /// cabinet) jetée en silence plutôt qu'un signal explicite — même
    /// doctrine que #8840/#8871, propagée au frère).
    pub date: Option<String>,
    /// Idem pour `?from_date` (#8916).
    pub from_date: Option<String>,
    /// Idem pour `?to_date` (#8916).
    pub to_date: Option<String>,
}

/// `GET /v1/cabinet/slots` — liste les créneaux réservables du cabinet (§13).
///
/// Token pro requis (secretary, practitioner, admin, manager). `cabinet_id`
/// extrait du JWT, RLS scopée via `app.current_cabinet_id` (fail-closed).
/// Filtres optionnels `from`/`to` (ISO 8601) et `practitioner_id`.
/// `limit` (défaut 200, max 500) et `offset` bornent le résultat (#3516 :
/// sans ça l'endpoint renvoyait tous les créneaux du cabinet, ~1.2 Mo/appel).
/// Tri `starts_at, id` : `id` sert de départageur pour garantir un ordre
/// total (#8669 : sans lui, la pagination offset doublonne/oublie des
/// créneaux ex æquo sur `starts_at`).
/// `?page`/`?per_page`/`?perPage`/`?pageSize` sont refusés explicitement
/// (`400 unsupported_pagination_param`, #8830 : seul `?page` était rejeté,
/// les trois autres variantes renvoyaient silencieusement la liste entière).
/// `?date`/`?from_date`/`?to_date` sont refusés explicitement de la même
/// façon (`400 unsupported_date_window_param`, #8916 : ces trois noms sont
/// honorés par `/v1/cabinet/appointments` dans le même domaine scheduling,
/// donc un appelant qui les réutilise ici se retrouvait avec la liste
/// entière jetée en silence — les créneaux les plus anciens du cabinet
/// plutôt que ceux de la fenêtre demandée).
pub async fn list_cabinet_slots(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Query(params): Query<ListSlotsQuery>,
) -> Result<Json<Vec<CabinetSlotListItem>>, AppError> {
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
    const SLOTS_DATE_WINDOW_HINT: &str = "utilisez `from` et/ou `to`.";
    if params.date.is_some() {
        return Err(AppError::UnsupportedDateWindowParam(
            "date",
            SLOTS_DATE_WINDOW_HINT,
        ));
    }
    if params.from_date.is_some() {
        return Err(AppError::UnsupportedDateWindowParam(
            "from_date",
            SLOTS_DATE_WINDOW_HINT,
        ));
    }
    if params.to_date.is_some() {
        return Err(AppError::UnsupportedDateWindowParam(
            "to_date",
            SLOTS_DATE_WINDOW_HINT,
        ));
    }
    let from: Option<chrono::DateTime<chrono::Utc>> = params
        .from
        .as_deref()
        .map(|s| s.parse::<chrono::DateTime<chrono::Utc>>())
        .transpose()
        .map_err(|_| AppError::ValidationError)?;
    let to: Option<chrono::DateTime<chrono::Utc>> = params
        .to
        .as_deref()
        .map(|s| s.parse::<chrono::DateTime<chrono::Utc>>())
        .transpose()
        .map_err(|_| AppError::ValidationError)?;
    let limit: i64 = params.limit.unwrap_or(200).clamp(1, 500);
    let offset: i64 = params.offset.unwrap_or(0).max(0);

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let rows = sqlx::query(
        "SELECT id, cabinet_id, practitioner_id, starts_at, ends_at, status \
         FROM availability_slot \
         WHERE cabinet_id = $1 \
           AND deleted_at IS NULL \
           AND ($2::timestamptz IS NULL OR starts_at >= $2) \
           AND ($3::timestamptz IS NULL OR starts_at < $3) \
           AND ($4::uuid IS NULL OR practitioner_id = $4) \
         ORDER BY starts_at, id \
         LIMIT $5 OFFSET $6",
    )
    .bind(claims.cabinet_id)
    .bind(from)
    .bind(to)
    .bind(params.practitioner_id)
    .bind(limit)
    .bind(offset)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let items = rows
        .into_iter()
        .map(|row| {
            let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
            let cabinet_id: Uuid = row.try_get("cabinet_id").map_err(|_| AppError::Internal)?;
            let practitioner_id: Uuid = row
                .try_get("practitioner_id")
                .map_err(|_| AppError::Internal)?;
            let starts_at: chrono::DateTime<chrono::Utc> =
                row.try_get("starts_at").map_err(|_| AppError::Internal)?;
            let ends_at: chrono::DateTime<chrono::Utc> =
                row.try_get("ends_at").map_err(|_| AppError::Internal)?;
            let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
            Ok(CabinetSlotListItem {
                id,
                cabinet_id,
                practitioner_id,
                starts_at: starts_at.to_rfc3339(),
                ends_at: ends_at.to_rfc3339(),
                is_available: status == "open",
            })
        })
        .collect::<Result<Vec<_>, AppError>>()?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        count = items.len(),
        "cabinet slots listed"
    );

    Ok(Json(items))
}

/// Corps de `PATCH /v1/cabinet/slots/:id`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PatchSlotBody {
    pub starts_at: Option<String>,
    pub ends_at: Option<String>,
    pub status: Option<String>,
    pub motif: Option<String>,
}

/// `PATCH /v1/cabinet/slots/:id` — édite un créneau cabinet (§13).
///
/// Un créneau `booked` avec un RDV actif ne peut pas être modifié (409
/// invalid_status). Un créneau `booked` SANS RDV actif (orphelin, #9157) est
/// traité comme modifiable — sinon aucun chemin de récupération n'existe.
/// Conflit d'exclusion (23P01) → 409 slot_taken.
/// RBAC : secretary+. `cabinet_id` extrait du JWT.
pub async fn patch_cabinet_slot(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Path(slot_id): Path<Uuid>,
    Json(body): Json<PatchSlotBody>,
) -> Result<Json<CabinetSlotResponse>, AppError> {
    // Même politique de rôle que create_cabinet_slot : un praticien ne gère
    // pas les créneaux (secretary/admin uniquement). Absente ici avant #3742
    // (idem delete_cabinet_slot / put_cabinet_slot_online, corrigés pareil).
    if claims.role == "practitioner" {
        return Err(AppError::Forbidden);
    }
    let new_starts_at: Option<chrono::DateTime<chrono::Utc>> = body
        .starts_at
        .as_deref()
        .map(|s| s.parse::<chrono::DateTime<chrono::Utc>>())
        .transpose()
        .map_err(|_| AppError::ValidationError)?;
    let new_ends_at: Option<chrono::DateTime<chrono::Utc>> = body
        .ends_at
        .as_deref()
        .map(|s| s.parse::<chrono::DateTime<chrono::Utc>>())
        .transpose()
        .map_err(|_| AppError::ValidationError)?;

    if let Some(sa) = new_starts_at {
        if sa <= chrono::Utc::now() {
            return Err(AppError::StartAtNotFuture);
        }
    }

    if let Some(s) = &body.status {
        if s != "open" && s != "blocked" {
            return Err(AppError::ValidationError);
        }
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let existing = sqlx::query(
        "SELECT id, practitioner_id, status, starts_at, ends_at FROM availability_slot \
         WHERE id = $1 AND cabinet_id = $2 AND deleted_at IS NULL",
    )
    .bind(slot_id)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let existing_practitioner_id: Uuid = existing
        .try_get("practitioner_id")
        .map_err(|_| AppError::Internal)?;
    let current_status: String = existing.try_get("status").map_err(|_| AppError::Internal)?;
    if current_status == "booked" {
        // #9157 : un créneau `booked` peut se retrouver sans AUCUN RDV actif
        // (ex. annulation dont la libération vers 'open' a échoué sur la
        // contrainte d'exclusion `slot_practitioner_no_overlap`, cf. le
        // savepoint best-effort de cancel_cabinet_appointment_tx) — se fier
        // au seul statut déclaratif du créneau bloque alors ce créneau
        // indéfiniment, sans aucun chemin de récupération. Même garde que
        // delete_cabinet_slot (ligne 4034 ci-dessous) : on vérifie le RDV
        // actif réel plutôt que le statut.
        let booking_row = sqlx::query(
            "SELECT EXISTS(\
               SELECT 1 FROM appointment \
               WHERE slot_id = $1 \
               AND status NOT IN ('cancelled', 'no_show')\
             )",
        )
        .bind(slot_id)
        .fetch_one(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
        let has_booking: bool = booking_row.try_get(0).map_err(|_| AppError::Internal)?;
        if has_booking {
            return Err(AppError::InvalidStatus);
        }
    }

    // Garde de cohérence temporelle (#3841) : un PATCH mono-champ (starts_at
    // OU ends_at seul) ne comparait jamais la nouvelle borne à la borne
    // EXISTANTE en base — seul le cas des deux champs fournis ensemble était
    // validé. L'UPDATE COALESCE(...) appliquait alors une borne isolée,
    // produisant un intervalle inversé rejeté par le CHECK SQL
    // (availability_slot_time_order, 23514) non mappé → 500 au lieu de 422.
    let existing_starts_at: chrono::DateTime<chrono::Utc> = existing
        .try_get("starts_at")
        .map_err(|_| AppError::Internal)?;
    let existing_ends_at: chrono::DateTime<chrono::Utc> = existing
        .try_get("ends_at")
        .map_err(|_| AppError::Internal)?;
    let effective_starts_at = new_starts_at.unwrap_or(existing_starts_at);
    let effective_ends_at = new_ends_at.unwrap_or(existing_ends_at);
    if effective_ends_at <= effective_starts_at {
        return Err(AppError::ValidationError);
    }
    // Un créneau `held` est tenu par un patient (hold en cours) : retimer ses
    // heures pendant qu'il est tenu décale silencieusement le RDV créé ensuite
    // par /bookings vers une heure jamais sélectionnée (#3743). resolve_slot_
    // for_booking lit les heures FRAÎCHES du slot sans les comparer à ce qui a
    // été tenu — la seule garde fiable est d'interdire le déplacement ici.
    if current_status == "held" && (new_starts_at.is_some() || new_ends_at.is_some()) {
        return Err(AppError::InvalidStatus);
    }

    // Même garde que create_cabinet_slot (#9158) : sans elle, déplacer un
    // créneau existant sur une plage où le praticien a déjà un RDV actif
    // produit exactement le créneau "fantôme" (is_available:true côté agenda
    // mais 409 slot_taken à la réservation) que la garde de create_cabinet_slot
    // (ligne 3509 ci-dessus) existe pour empêcher à la création.
    let overlapping_appointment = sqlx::query(
        "SELECT 1 FROM appointment \
         WHERE practitioner_id = $1 \
           AND status NOT IN ('cancelled', 'no_show') \
           AND starts_at < $2 \
           AND ends_at > $3",
    )
    .bind(existing_practitioner_id)
    .bind(effective_ends_at)
    .bind(effective_starts_at)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    if overlapping_appointment.is_some() {
        return Err(AppError::SlotTaken);
    }

    // #9191 : même garde `leave_request` `approved` que `create_cabinet_slot`
    // (#9190, ligne 3609 ci-dessus) — sans elle, il suffit de créer le créneau
    // HORS congé puis de le déplacer ici DANS le congé pour obtenir le
    // créneau fantôme (is_available:true côté agenda mais 409 slot_taken à
    // la réservation) que la garde de create_cabinet_slot existe pour
    // empêcher à la création.
    let overlapping_leave = sqlx::query(
        "SELECT lr.starts_at, lr.ends_at, lr.kind FROM leave_request lr \
         JOIN practitioner pr ON pr.user_id = lr.user_id \
         WHERE pr.id = $1 AND lr.status = 'approved' \
           AND lr.starts_at < $2 AND lr.ends_at > $3",
    )
    .bind(existing_practitioner_id)
    .bind(effective_ends_at)
    .bind(effective_starts_at)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    if let Some(row) = overlapping_leave {
        let leave_starts_at: chrono::DateTime<chrono::Utc> =
            row.try_get("starts_at").map_err(|_| AppError::Internal)?;
        let leave_ends_at: chrono::DateTime<chrono::Utc> =
            row.try_get("ends_at").map_err(|_| AppError::Internal)?;
        let kind: String = row.try_get("kind").map_err(|_| AppError::Internal)?;
        return Err(AppError::StaffOnLeave(json!({
            "starts_at": leave_starts_at.to_rfc3339(),
            "ends_at": leave_ends_at.to_rfc3339(),
            "kind": kind,
        })));
    }

    let result = sqlx::query(
        "UPDATE availability_slot \
         SET starts_at     = COALESCE($1, starts_at), \
             ends_at       = COALESCE($2, ends_at), \
             status        = COALESCE($3, status), \
             motif         = COALESCE($4, motif), \
             updated_at    = now() \
         WHERE id = $5 \
         RETURNING id, practitioner_id, starts_at, ends_at, status, motif, online_booking",
    )
    .bind(new_starts_at)
    .bind(new_ends_at)
    .bind(body.status.as_deref())
    .bind(body.motif.as_deref())
    .bind(slot_id)
    .fetch_one(&mut *tx)
    .await;

    let row = match result {
        Ok(r) => r,
        Err(e) if is_exclusion_violation(&e) => return Err(AppError::SlotTaken),
        Err(_) => return Err(AppError::Internal),
    };

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let practitioner_id: Uuid = row
        .try_get("practitioner_id")
        .map_err(|_| AppError::Internal)?;
    let sa: chrono::DateTime<chrono::Utc> =
        row.try_get("starts_at").map_err(|_| AppError::Internal)?;
    let ea: chrono::DateTime<chrono::Utc> =
        row.try_get("ends_at").map_err(|_| AppError::Internal)?;
    let st: String = row.try_get("status").map_err(|_| AppError::Internal)?;
    let motif: Option<String> = row.try_get("motif").map_err(|_| AppError::Internal)?;
    let online_booking: bool = row
        .try_get("online_booking")
        .map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        slot_id = %id,
        "cabinet slot patched"
    );

    Ok(Json(CabinetSlotResponse {
        id,
        practitioner_id,
        starts_at: sa.to_rfc3339(),
        ends_at: ea.to_rfc3339(),
        status: st,
        online_booking,
        motif,
    }))
}

/// `DELETE /v1/cabinet/slots/:id` — supprime un créneau cabinet (§13).
///
/// Un créneau `booked` ne peut pas être supprimé (409 invalid_status).
/// Soft-delete via `deleted_at`. RBAC : secretary+. `cabinet_id` extrait du JWT.
pub async fn delete_cabinet_slot(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Path(slot_id): Path<Uuid>,
) -> Result<StatusCode, AppError> {
    // Même politique de rôle que create_cabinet_slot (#3742).
    if claims.role == "practitioner" {
        return Err(AppError::Forbidden);
    }
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    sqlx::query(
        "SELECT id FROM availability_slot \
         WHERE id = $1 AND cabinet_id = $2 AND deleted_at IS NULL",
    )
    .bind(slot_id)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let booking_row = sqlx::query(
        "SELECT EXISTS(\
           SELECT 1 FROM appointment \
           WHERE slot_id = $1 \
           AND status NOT IN ('cancelled', 'no_show')\
         )",
    )
    .bind(slot_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let has_booking: bool = booking_row.try_get(0).map_err(|_| AppError::Internal)?;
    if has_booking {
        return Err(AppError::HasBooking);
    }

    sqlx::query(
        "UPDATE availability_slot SET deleted_at = now(), updated_at = now() WHERE id = $1",
    )
    .bind(slot_id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        slot_id = %slot_id,
        "cabinet slot deleted"
    );

    Ok(StatusCode::NO_CONTENT)
}

/// Réponse de `PUT /v1/cabinet/slots/:id/online`.
#[derive(Serialize)]
pub struct SlotOnlineResponse {
    pub id: Uuid,
    pub online_booking: bool,
}

/// `PUT /v1/cabinet/slots/:id/online` — bascule le flag `online_booking` (§13).
///
/// Corps : `{ "online_booking": true|false }`. RBAC : secretary+.
/// `cabinet_id` extrait du JWT. Créneau `booked` avec un RDV actif → `409
/// invalid_status`, même garde que `patch_cabinet_slot` (#3892) : sans elle,
/// un créneau réservé pour un patient pouvait être basculé « réservable en
/// ligne », effet différé visible dès la libération du créneau
/// (annulation/no_show → status='open' mais online_booking resté true,
/// réapparaît dans /search/slots). Un créneau `booked` SANS RDV actif
/// (orphelin, #9157) reste modifiable, même logique que `patch_cabinet_slot`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PutSlotOnlineBody {
    pub online_booking: bool,
}

pub async fn put_cabinet_slot_online(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Path(slot_id): Path<Uuid>,
    Json(body): Json<PutSlotOnlineBody>,
) -> Result<Json<SlotOnlineResponse>, AppError> {
    // Même politique de rôle que create_cabinet_slot (#3742).
    if claims.role == "practitioner" {
        return Err(AppError::Forbidden);
    }
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let existing = sqlx::query(
        "SELECT status FROM availability_slot \
         WHERE id = $1 AND cabinet_id = $2 AND deleted_at IS NULL",
    )
    .bind(slot_id)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let current_status: String = existing.try_get("status").map_err(|_| AppError::Internal)?;
    if current_status == "booked" {
        // #9157 : même garde que patch_cabinet_slot (ligne ~3892 ci-dessus) —
        // un créneau `booked` sans AUCUN RDV actif (libération échouée sur la
        // contrainte d'exclusion lors d'une annulation) ne doit pas rester
        // bloqué ici non plus. On vérifie le RDV actif réel, pas le statut.
        let booking_row = sqlx::query(
            "SELECT EXISTS(\
               SELECT 1 FROM appointment \
               WHERE slot_id = $1 \
               AND status NOT IN ('cancelled', 'no_show')\
             )",
        )
        .bind(slot_id)
        .fetch_one(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
        let has_booking: bool = booking_row.try_get(0).map_err(|_| AppError::Internal)?;
        if has_booking {
            return Err(AppError::InvalidStatus);
        }
    }

    let row = sqlx::query(
        "UPDATE availability_slot \
         SET online_booking = $1, updated_at = now() \
         WHERE id = $2 AND cabinet_id = $3 AND deleted_at IS NULL \
         RETURNING id, online_booking",
    )
    .bind(body.online_booking)
    .bind(slot_id)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let online_booking: bool = row
        .try_get("online_booking")
        .map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        slot_id = %id,
        online_booking = %online_booking,
        "cabinet slot online flag toggled"
    );

    Ok(Json(SlotOnlineResponse { id, online_booking }))
}
