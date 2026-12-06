//! Handlers `GET /v1/cabinet/patients`, `POST /v1/cabinet/patients`,
//! `POST /v1/cabinet/patients/:id/notes`,
//! `GET /v1/cabinet/patients/:id/documents`,
//! `POST /v1/cabinet/patients/:id/documents`.
//!
//! `GET /v1/cabinet/patients/:id` vit dans `patient_detail.rs` (extrait,
//! #4090 — ce fichier dépassait le plafond absolu de 700 lignes).

use std::sync::Arc;

use axum::{
    extract::{Extension, Multipart, Path, Query, State},
    http::StatusCode,
    Json,
};
use serde::{Deserialize, Serialize};
use serde_json::Value;
use sqlx::Row;
use uuid::Uuid;

use crate::{
    auth::{AppError, ProPractitionerClaims, ProSecretaryPlusClaims},
    documents::resolve_cabinet_issuer,
    upload_storage, AppState, ObjectStorage,
};

#[derive(Deserialize)]
pub struct ListPatientsQuery {
    /// Filtre textuel sur nom/prénom (ILIKE).
    pub q: Option<String>,
    /// `in_treatment` ou `to_review`.
    pub filter: Option<String>,
    pub limit: Option<i64>,
    pub offset: Option<i64>,
    pub cursor: Option<String>,
}

#[derive(Serialize)]
pub struct PatientItem {
    pub id: Uuid,
    pub first_name: String,
    pub last_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub birth_date: Option<String>,
    pub created_at: String,
    /// Coordonnées (email, tel, adresse) — colonne JSONB `contact`, même
    /// forme que `PatientAdminSection.contact` (`patient_detail.rs`) (#6463 :
    /// absente de la liste jusqu'ici, colonne « Contact » toujours à « — »
    /// côté secrétariat alors que le détail sert bien le téléphone).
    pub contact: Value,
    /// Solde restant dû, en centimes (#4044/#4045) — même formule que
    /// `PatientAdminSection.balance_due_cents` (`patient_detail.rs`), agrégée
    /// ici par sous-requête corrélée pour tenir sur la même requête SQL que
    /// la page de résultats (#5112 : supprime le N+1 réseau — un fetch par
    /// ligne côté client — sans réintroduire un N+1 côté base).
    pub balance_due_cents: i64,
    /// Nombre de RDV en statut `no_show` (#4090), même agrégat que
    /// `PatientAdminSection.no_show_count`. Voir [`PatientItem::balance_due_cents`].
    pub no_show_count: i64,
    /// Au moins une alerte accueil active (#5970, corrigé #7786) : facture
    /// signée impayée échue depuis plus de 30 jours. L'absence de carte
    /// mutuelle scannée n'en fait plus partie depuis #7786 — cette condition
    /// était vraie pour la quasi-totalité des patients (dépôt facultatif et
    /// rare) et saturait l'indicateur ; voir [`PatientItem::missing_mutuelle_card`].
    /// Alimente le filtre rapide "Alertes" et la pastille de liste côté
    /// Flutter (`patients_page.dart`).
    pub has_active_alerts: bool,
    /// Carte mutuelle non scannée (#7786) — étiquette neutre distincte de
    /// [`PatientItem::has_active_alerts`], même condition que le
    /// `missing_document` de `GET /cabinet/patients/:id/alerts`
    /// (`patient_alerts.rs`), mais sans faire monter la pastille en sévérité
    /// `danger` : c'est un état fréquent (dépôt facultatif), pas un incident
    /// à traiter au comptoir.
    pub missing_mutuelle_card: bool,
    /// Au moins un RDV à venir (#5970), même condition que
    /// `GET /cabinet/appointments?filter=upcoming` (`appointments_read.rs`).
    /// Alimente le filtre rapide "Sans RDV à venir" côté Flutter.
    pub has_upcoming_appointment: bool,
    /// Date du dernier RDV honoré (`status = 'done'`), #6701 — le champ était
    /// lu par le DTO front (`cabinet_patients_dto.dart`) depuis #4044/#5112
    /// sans jamais avoir été projeté côté API : colonne « Dernière visite »
    /// structurellement vide (30 lignes/30). `null` si le patient n'a aucun
    /// RDV `done`.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub last_visit_at: Option<String>,
}

#[derive(Serialize)]
pub struct PageInfo {
    pub next_cursor: Option<String>,
    pub limit: i64,
    pub offset: i64,
}

#[derive(Serialize)]
pub struct ListPatientsResponse {
    pub data: Vec<PatientItem>,
    pub page: PageInfo,
}

/// Vocabulaire fermé de `?filter=` (#8749) — mêmes 2 valeurs documentées par
/// `ListPatientsQuery::filter`. Validée en amont de la requête, même
/// convention que `notifications::VALID_NOTIFICATION_TYPES` (#8724).
const VALID_PATIENT_FILTERS: [&str; 2] = ["in_treatment", "to_review"];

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

/// `GET /v1/cabinet/patients` — liste paginée des dossiers patients du cabinet.
///
/// Token pro requis (secretary, practitioner, admin) — patient → 403.
/// `cabinet_id` extrait du JWT, jamais du query string (invariant tenancy).
/// RLS scopé via `app.current_cabinet_id`. Cloisonnement R.4127-72 : fiche admin uniquement
/// (données cliniques chiffrées non exposées ici).
/// Query : `q` (ILIKE nom/prénom, y compris nom complet "prénom nom" — #6155), `filter=in_treatment|to_review`, `limit`, `cursor`.
/// Quand `q` est fourni, les résultats sont triés par pertinence (prénom/nom
/// exact, puis préfixe, puis simple sous-chaîne) avant le tri chronologique
/// habituel — #9010 : sans ça, « Marc » faisait remonter « Sofia Marchetti »
/// avant « Marc Dubois ».
pub async fn list_cabinet_patients(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Query(params): Query<ListPatientsQuery>,
) -> Result<Json<ListPatientsResponse>, AppError> {
    let limit: i64 = params.limit.unwrap_or(50).clamp(1, 200);
    let offset: i64 = params.offset.unwrap_or(0).max(0);
    let fetch_limit = limit + 1;

    let cursor = match params.cursor.as_deref() {
        Some(s) => Some(decode_cursor(s).ok_or(AppError::ValidationError)?),
        None => None,
    };
    let (cursor_at, cursor_id) = cursor
        .map(|(at, id)| (Some(at), Some(id)))
        .unwrap_or((None, None));

    // #4397 : NUL byte non filtré → 500 au bind (ILIKE).
    if let Some(q) = params.q.as_deref() {
        crate::text_validation::reject_nul_byte(q)?;
    }

    // %q% search — #8886 : échappement des métacaractères LIKE (`%`/`_`)
    // AVANT de les envelopper dans le motif — sinon un `%`/`_` tapé dans la
    // barre de recherche du secrétariat est interprété comme un joker (un
    // `%` rendait la page entière de patients au lieu d'« aucun résultat »).
    let search_pattern = params
        .q
        .as_deref()
        .map(|q| format!("%{}%", crate::text_validation::escape_like_pattern(q)));

    // #9010 : tri par pertinence quand `q` est fourni — prénom/nom EXACT
    // d'abord (« Marc » → Marc Dubois), puis préfixe, le reste (sous-chaîne,
    // ex. « Marchetti ») retombe sur le tri par défaut. `exact_pattern` n'a
    // pas de joker : `ILIKE` sans `%`/`_` est une égalité insensible à la
    // casse. Les deux sont `None` quand `q` l'est, pour laisser le `CASE`
    // de `ORDER BY` retomber sur `created_at DESC` seul (liste par défaut
    // inchangée).
    let exact_pattern = params
        .q
        .as_deref()
        .map(crate::text_validation::escape_like_pattern);
    let prefix_pattern = params
        .q
        .as_deref()
        .map(|q| format!("{}%", crate::text_validation::escape_like_pattern(q)));

    // `?filter=` (#8749) : valeur hors des 2 valeurs connues → `400
    // invalid_filter`, même convention que `?type=` (notifications.rs,
    // #8724) — avant ce fix, le bras `_` attrape-tout ci-dessous retombait
    // sur `""` (aucune clause SQL), indiscernable de `None`, et une faute de
    // frappe rendait silencieusement la liste COMPLÈTE non filtrée.
    if let Some(ref f) = params.filter {
        if !VALID_PATIENT_FILTERS.contains(&f.as_str()) {
            return Err(AppError::InvalidPatientFilter);
        }
    }

    // Filtre statut : in_treatment = plan de traitement en cours ;
    // to_review = note clinique non validée (R.4127-72, praticien uniquement en pratique).
    let filter_clause = match params.filter.as_deref() {
        Some("in_treatment") => {
            " AND EXISTS (\
              SELECT 1 FROM treatment_plan tp2 \
              WHERE tp2.patient_id = p.id \
                AND tp2.status = 'in_progress' \
                AND tp2.deleted_at IS NULL\
            )"
        }
        Some("to_review") => {
            " AND EXISTS (\
              SELECT 1 FROM clinical_note cn \
              WHERE cn.patient_id = p.id \
                AND cn.validated_at IS NULL \
                AND cn.deleted_at IS NULL\
            )"
        }
        _ => "",
    };

    // $1 = fetch_limit, $2 = search_pattern (NULL → no filter), $3/$4 = cursor (NULL → no cursor).
    // R10 : secrétaires scopées — uniquement les patients ayant un RDV avec un praticien du secrétariat actif.
    // $5 = secretariat_id (NULL pour les rôles non-secretary → pas de filtre).
    let sec_clause = if claims.role == "secretary" {
        if claims.secretariat_id.is_none() {
            // Secrétaire sans secrétariat actif : aucun patient visible.
            let tx = state.db.begin().await.map_err(|_| AppError::Internal)?;
            tx.commit().await.map_err(|_| AppError::Internal)?;
            return Ok(Json(ListPatientsResponse {
                data: vec![],
                page: PageInfo {
                    next_cursor: None,
                    limit,
                    offset,
                },
            }));
        }
        // #5428 : un patient walk-in (quick_create_patient) n'a par construction
        // aucun appointment à la création — sans le OR ci-dessous, la secrétaire
        // qui vient de le créer ne le retrouve ni en liste ni en détail tant
        // qu'aucun RDV n'existe (dead-end). `created_by_secretariat_id` est posé
        // à la création (clinical.rs::quick_create_patient) et reste un scope
        // secrétariat, pas un accès ouvert.
        " AND (\
           EXISTS (\
             SELECT 1 FROM appointment a \
             JOIN provider pr ON pr.practitioner_id = a.practitioner_id \
             JOIN provider_secretariat ps ON ps.provider_id = pr.id \
             WHERE a.patient_id = p.id \
               AND a.deleted_at IS NULL \
               AND a.status <> 'cancelled' \
               AND ps.secretariat_id = $8 \
               AND ps.active = true\
           ) \
           OR p.created_by_secretariat_id = $8\
         )"
    } else {
        ""
    };

    // Solde (#4044/#4045) et compteur de lapins (#4090) agrégés en sous-
    // requêtes corrélées, même formule que `patient_detail.rs::get_cabinet_patient`
    // — calculés pour toute la page en un seul aller-retour DB, pour que la
    // liste expose ces colonnes sans le N+1 réseau que corrige #5112 (un
    // fetch détail par ligne côté client).
    let sql = format!(
        "SELECT p.id, p.first_name, p.last_name, p.birth_date, p.created_at, p.contact, \
                (( \
                   COALESCE((SELECT SUM(qi.qty * qi.unit_amount \
                                       - COALESCE(qi.amo_part, 0) - COALESCE(qi.amc_part, 0)) \
                             FROM quote q JOIN quote_item qi ON qi.quote_id = q.id \
                             WHERE q.patient_id = p.id AND q.cabinet_id = p.cabinet_id \
                               AND q.status = 'signed' AND q.deleted_at IS NULL), 0) \
                   - \
                   COALESCE((SELECT SUM(amount) FROM payment \
                             WHERE patient_id = p.id AND cabinet_id = p.cabinet_id \
                               AND quote_id IS NOT NULL \
                               AND status IN ('pending', 'paid')), 0) \
                 ) * 100)::bigint AS balance_due_cents, \
                (SELECT count(*)::bigint FROM appointment \
                 WHERE patient_id = p.id AND cabinet_id = p.cabinet_id \
                   AND status = 'no_show') AS no_show_count, \
                ( \
                  ( \
                    COALESCE((SELECT SUM(qi.qty * qi.unit_amount \
                                        - COALESCE(qi.amo_part, 0) - COALESCE(qi.amc_part, 0)) \
                              FROM quote_item qi JOIN quote q ON q.id = qi.quote_id \
                              WHERE q.patient_id = p.id AND q.cabinet_id = p.cabinet_id \
                                AND q.status = 'signed' AND q.deleted_at IS NULL), 0) \
                    - \
                    COALESCE((SELECT SUM(amount) FROM payment \
                              WHERE patient_id = p.id AND cabinet_id = p.cabinet_id \
                                AND quote_id IS NOT NULL \
                                AND status IN ('pending', 'paid')), 0) \
                  ) > 0 \
                  AND EXISTS (SELECT 1 FROM quote \
                              WHERE patient_id = p.id AND cabinet_id = p.cabinet_id \
                                AND status = 'signed' AND deleted_at IS NULL \
                                AND signed_at < now() - interval '30 days') \
                ) AS has_active_alerts, \
                NOT EXISTS ( \
                  SELECT 1 FROM document \
                  WHERE patient_id = p.id AND cabinet_id = p.cabinet_id \
                    AND category = 'carte_mutuelle' AND deleted_at IS NULL \
                ) AS missing_mutuelle_card, \
                EXISTS ( \
                  SELECT 1 FROM appointment a \
                  WHERE a.patient_id = p.id AND a.cabinet_id = p.cabinet_id \
                    AND a.deleted_at IS NULL \
                    AND ( \
                      (a.status IN ('checked_in', 'in_progress') \
                       AND a.starts_at >= now() - interval '1 day' \
                       AND a.starts_at < now() + interval '1 day') \
                      OR (a.starts_at > now() AND a.status IN ('requested', 'confirmed')) \
                    ) \
                ) AS has_upcoming_appointment, \
                (SELECT MAX(a.starts_at) FROM appointment a \
                 WHERE a.patient_id = p.id AND a.cabinet_id = p.cabinet_id \
                   AND a.status = 'done' AND a.starts_at <= now()) AS last_visit_at \
         FROM patient p \
         WHERE p.deleted_at IS NULL\
         {filter_clause}{sec_clause} \
         AND ($2::text IS NULL OR p.first_name ILIKE $2 ESCAPE '\\' OR p.last_name ILIKE $2 ESCAPE '\\' \
              OR (p.first_name || ' ' || p.last_name) ILIKE $2 ESCAPE '\\' \
              OR (p.last_name || ' ' || p.first_name) ILIKE $2 ESCAPE '\\') \
         AND ($3::timestamptz IS NULL \
              OR p.created_at < $3 \
              OR (p.created_at = $3 AND p.id < $4)) \
         ORDER BY (CASE \
                     WHEN p.first_name ILIKE $6 ESCAPE '\\' OR p.last_name ILIKE $6 ESCAPE '\\' THEN 0 \
                     WHEN p.first_name ILIKE $7 ESCAPE '\\' OR p.last_name ILIKE $7 ESCAPE '\\' THEN 1 \
                     ELSE 2 \
                   END), \
                  p.created_at DESC, p.id DESC \
         LIMIT $1 OFFSET $5"
    );

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let rows = if claims.role == "secretary" {
        // secretariat_id is guaranteed Some here (None case returned early above).
        sqlx::query(&sql)
            .bind(fetch_limit)
            .bind(search_pattern.as_deref())
            .bind(cursor_at)
            .bind(cursor_id)
            .bind(offset)
            .bind(exact_pattern.as_deref())
            .bind(prefix_pattern.as_deref())
            .bind(claims.secretariat_id)
            .fetch_all(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?
    } else {
        sqlx::query(&sql)
            .bind(fetch_limit)
            .bind(search_pattern.as_deref())
            .bind(cursor_at)
            .bind(cursor_id)
            .bind(offset)
            .bind(exact_pattern.as_deref())
            .bind(prefix_pattern.as_deref())
            .fetch_all(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?
    };

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let has_more = rows.len() > limit as usize;
    let visible = if has_more {
        &rows[..limit as usize]
    } else {
        &rows[..]
    };

    let mut data: Vec<PatientItem> = Vec::with_capacity(visible.len());
    let mut last_created_at: Option<chrono::DateTime<chrono::Utc>> = None;
    let mut last_id: Option<Uuid> = None;

    for row in visible {
        let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
        let first_name: String = row.try_get("first_name").map_err(|_| AppError::Internal)?;
        let last_name: String = row.try_get("last_name").map_err(|_| AppError::Internal)?;
        let birth_date: Option<chrono::NaiveDate> =
            row.try_get("birth_date").map_err(|_| AppError::Internal)?;
        let created_at: chrono::DateTime<chrono::Utc> =
            row.try_get("created_at").map_err(|_| AppError::Internal)?;
        let contact: Value = row.try_get("contact").map_err(|_| AppError::Internal)?;
        let balance_due_cents: i64 = row
            .try_get("balance_due_cents")
            .map_err(|_| AppError::Internal)?;
        let no_show_count: i64 = row
            .try_get("no_show_count")
            .map_err(|_| AppError::Internal)?;
        let has_active_alerts: bool = row
            .try_get("has_active_alerts")
            .map_err(|_| AppError::Internal)?;
        let missing_mutuelle_card: bool = row
            .try_get("missing_mutuelle_card")
            .map_err(|_| AppError::Internal)?;
        let has_upcoming_appointment: bool = row
            .try_get("has_upcoming_appointment")
            .map_err(|_| AppError::Internal)?;
        let last_visit_at: Option<chrono::DateTime<chrono::Utc>> = row
            .try_get("last_visit_at")
            .map_err(|_| AppError::Internal)?;

        last_created_at = Some(created_at);
        last_id = Some(id);

        data.push(PatientItem {
            id,
            first_name,
            last_name,
            birth_date: birth_date.map(|d| d.to_string()),
            created_at: created_at.to_rfc3339(),
            contact,
            balance_due_cents,
            no_show_count,
            has_active_alerts,
            missing_mutuelle_card,
            has_upcoming_appointment,
            last_visit_at: last_visit_at.map(|dt| dt.to_rfc3339()),
        });
    }

    let next_cursor = if has_more {
        last_created_at
            .zip(last_id)
            .map(|(dt, id)| encode_cursor(dt, id))
    } else {
        None
    };

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        role = %claims.role,
        count = data.len(),
        has_more,
        "cabinet patients listed"
    );

    Ok(Json(ListPatientsResponse {
        data,
        page: PageInfo {
            next_cursor,
            limit,
            offset,
        },
    }))
}

// ── POST /v1/cabinet/patients ─────────────────────────────────────────────────

/// Corps de la requête `POST /v1/cabinet/patients`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AttachPatientBody {
    /// Identifiant du compte patient plateforme à rattacher au cabinet.
    pub patient_account_id: Uuid,
    /// Note administrative optionnelle stockée dans `contact->>'note'`.
    pub note: Option<String>,
}

/// Réponse de `POST /v1/cabinet/patients`.
#[derive(Serialize)]
pub struct AttachPatientResponse {
    pub patient_id: Uuid,
}

/// `POST /v1/cabinet/patients` — crée ou rattache un dossier patient au cabinet.
///
/// Token pro requis (secretary, practitioner, admin) — patient → 403.
/// `cabinet_id` extrait du JWT, `patient_account_id` depuis le body.
/// Idempotent : si un dossier existe déjà pour ce `patient_account_id` dans ce cabinet,
/// retourne le `patient_id` existant avec `201`.
///
/// **Garde cloisonnement (#3872)** : `patient_account_id` n'est PAS une simple clé
/// libre — un cabinet ne peut rattacher que des comptes avec lesquels il a une
/// relation métier déjà tracée dans CE cabinet. Faute de table de relation dédiée
/// (invitation explicite, etc. — cf. doc handler), on réutilise le seul signal fiable
/// du modèle actuel : un `appointment` existant, rattaché via `patient.patient_account_id`,
/// pour ce couple (compte, cabinet). RLS `tenant_isolation` (déjà positionnée via
/// `app.current_cabinet_id` juste en dessous) scope naturellement `appointment` ET
/// `patient` à CE cabinet — donc une seule requête suffit, aucun filtre cabinet_id
/// explicite nécessaire. Cette requête ne fuite RIEN sur l'existence globale du compte :
/// elle ne peut renvoyer une ligne que si ce cabinet a déjà eu un RDV avec ce compte.
/// Historique conservé même si la fiche `patient` a été soft-supprimée depuis
/// (`p.deleted_at` volontairement non filtré) : un rattachement a réellement existé.
///
/// Pas de relation légitime **OU** `patient_account_id` inexistant → même `404`
/// (`not_found`) dans les deux cas : les deux échecs sont indiscernables pour fermer
/// l'oracle d'existence (#3872) — voir aussi le rapport de fix associé.
///
/// **Limite connue** : ce garde-fou ne couvre pas le cas légitime « patient déjà
/// inscrit sur la plateforme mais qui n'a encore jamais eu de RDV via ce cabinet »
/// (ex: pris par téléphone hors plateforme). Une vraie solution demanderait une table
/// de relation explicite (invitation cabinet→patient avec consentement, ou vérification
/// d'identité en cabinet) — hors scope de ce fix ciblé, voir rapport.
pub async fn create_cabinet_patient(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Json(body): Json<AttachPatientBody>,
) -> Result<(StatusCode, Json<AttachPatientResponse>), AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    // Scope cabinet pour la RLS tenant_isolation sur patient.
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Idempotence : si un dossier existe déjà pour ce patient_account dans ce cabinet,
    // on retourne l'id existant sans insérer de doublon.
    let existing = sqlx::query(
        "SELECT id FROM patient \
         WHERE patient_account_id = $1 AND cabinet_id = $2 AND deleted_at IS NULL",
    )
    .bind(body.patient_account_id)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    if let Some(row) = existing {
        let patient_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
        tx.commit().await.map_err(|_| AppError::Internal)?;
        tracing::info!(
            cabinet_id = %claims.cabinet_id,
            patient_account_id = %body.patient_account_id,
            patient_id = %patient_id,
            "cabinet patient already attached (idempotent)"
        );
        return Ok((
            StatusCode::CREATED,
            Json(AttachPatientResponse { patient_id }),
        ));
    }

    // Garde cloisonnement (#3872) : refuse tout rattachement sans relation métier
    // déjà tracée entre ce cabinet et ce patient_account_id. Signal retenu : un
    // appointment existant (quel que soit son statut/deleted_at — l'historique
    // suffit à prouver la relation) rattaché via patient.patient_account_id.
    // RLS tenant_isolation (app.current_cabinet_id positionné ci-dessus) scope déjà
    // `appointment` et `patient` à ce cabinet : la requête ne peut renvoyer une ligne
    // que si CE cabinet a réellement eu un RDV avec ce compte, quelle que soit son
    // existence ailleurs sur la plateforme (ferme l'oracle d'existence).
    let has_legitimate_relation = sqlx::query(
        "SELECT 1 FROM appointment a \
         JOIN patient p ON p.id = a.patient_id \
         WHERE p.patient_account_id = $1 \
         LIMIT 1",
    )
    .bind(body.patient_account_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .is_some();

    if !has_legitimate_relation {
        tracing::warn!(
            cabinet_id = %claims.cabinet_id,
            user_id = %claims.sub,
            patient_account_id = %body.patient_account_id,
            "cabinet patient attach refused: no legitimate relation with this account"
        );
        // Même code que "compte inexistant" (cf. plus bas) : ne pas distinguer les
        // deux cas d'échec pour ne pas offrir d'oracle d'existence sur patient_account.
        return Err(AppError::NotFound);
    }

    // Lecture de patient_account via app.current_account_id (policy account_self_select).
    // On pose temporairement le GUC au patient_account_id fourni pour lire first/last name.
    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(body.patient_account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let account_row =
        sqlx::query("SELECT first_name, last_name FROM patient_account WHERE id = $1")
            .bind(body.patient_account_id)
            .fetch_optional(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?
            .ok_or(AppError::NotFound)?;

    let first_name: String = account_row
        .try_get("first_name")
        .map_err(|_| AppError::Internal)?;
    let last_name: String = account_row
        .try_get("last_name")
        .map_err(|_| AppError::Internal)?;

    // contact JSONB : { note? }
    let contact: serde_json::Value = match body.note.as_deref() {
        Some(n) => serde_json::json!({ "note": n }),
        None => serde_json::json!({}),
    };

    // INSERT patient — RLS tenant_isolation (current_cabinet_id déjà positionné).
    let row = sqlx::query(
        "INSERT INTO patient (cabinet_id, patient_account_id, first_name, last_name, contact) \
         VALUES ($1, $2, $3, $4, $5) \
         RETURNING id",
    )
    .bind(claims.cabinet_id)
    .bind(body.patient_account_id)
    .bind(&first_name)
    .bind(&last_name)
    .bind(&contact)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let patient_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        patient_account_id = %body.patient_account_id,
        patient_id = %patient_id,
        "cabinet patient created"
    );

    Ok((
        StatusCode::CREATED,
        Json(AttachPatientResponse { patient_id }),
    ))
}

// ── POST /v1/cabinet/patients/quick ─────────────────────────────────────────

/// Corps de la requête `POST /v1/cabinet/patients/quick`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct QuickCreatePatientBody {
    pub first_name: String,
    pub last_name: String,
    pub phone: Option<String>,
    /// ISO 8601 "YYYY-MM-DD".
    pub birth_date: Option<String>,
    /// Correspondant de l'annuaire du cabinet ayant adressé ce patient
    /// (#7193, DP-F8.c) — `cabinet_correspondent.id`. `None` si le patient
    /// n'a pas été adressé par un correspondant identifié.
    pub correspondent_id: Option<Uuid>,
}

/// Réponse de `POST /v1/cabinet/patients/quick`.
#[derive(Serialize)]
pub struct QuickCreatePatientResponse {
    pub id: Uuid,
    pub cabinet_id: Uuid,
    pub first_name: String,
    pub last_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub phone: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub birth_date: Option<String>,
    /// Voir [`QuickCreatePatientBody::correspondent_id`].
    #[serde(skip_serializing_if = "Option::is_none")]
    pub referred_by_correspondent_id: Option<Uuid>,
    pub created_at: String,
}

/// `POST /v1/cabinet/patients/quick` — création rapide d'un dossier patient
/// SANS compte plateforme (#4038, écran accueil secrétariat).
///
/// Distinct de `POST /v1/cabinet/patients` (`AttachPatientBody`) : ce dernier
/// RATTACHE un `patient_account` déjà existant (garde cloisonnement #3872,
/// exige une relation RDV déjà tracée) — inadapté au cas patient jamais
/// inscrit sur la plateforme (walk-in, pris par téléphone hors ligne). Cette
/// route crée directement une ligne `patient` avec `patient_account_id = NULL`
/// (colonne nullable, migration 0009) : le rattachement à un compte, s'il est
/// créé plus tard, se fait par un autre flux (hors scope ici).
///
/// Token pro requis (secretary, practitioner, admin) — patient → 403.
/// `cabinet_id` extrait du JWT, jamais du body. `first_name`/`last_name`
/// vides (après trim) → `422 {"code":"validation_error"}`. Auditée
/// (`quick_create_patient`) dans `audit_log`.
///
/// `correspondent_id` (#7193) : s'il est fourni, doit référencer un
/// `cabinet_correspondent` de CE cabinet (RLS `tenant_isolation`) — sinon
/// `404`, même convention qu'un `consultation_id` invalide sur
/// `POST /v1/prescriptions` (`prescriptions.rs`) plutôt qu'une violation FK
/// `23503` remontée en `500`.
pub async fn quick_create_patient(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Json(body): Json<QuickCreatePatientBody>,
) -> Result<(StatusCode, Json<QuickCreatePatientResponse>), AppError> {
    let first_name = body.first_name.trim().to_string();
    let last_name = body.last_name.trim().to_string();
    // Même borne que POST /v1/account/dependents et /v1/account/access-requests (#7041) :
    // sans elle, un nom déraisonnablement long passait en 201 (#7079).
    if first_name.is_empty()
        || last_name.is_empty()
        || first_name.chars().count() > 100
        || last_name.chars().count() > 100
    {
        return Err(AppError::ValidationError);
    }

    let birth_date: Option<chrono::NaiveDate> = match body.birth_date.as_deref() {
        Some(s) => {
            let d: chrono::NaiveDate = s.parse().map_err(|_| AppError::ValidationError)?;
            let today = chrono::Utc::now().date_naive();
            // Même borne que POST /v1/account/dependents et PATCH /v1/account (#6653,
            // #6993) : une naissance dans le futur ou il y a plus de 120 ans est
            // aussi impossible ici qu'ailleurs.
            let min_birth_date = today
                .checked_sub_months(chrono::Months::new(120 * 12))
                .ok_or(AppError::ValidationError)?;
            if d > today || d < min_birth_date {
                return Err(AppError::ValidationError);
            }
            Some(d)
        }
        None => None,
    };

    let phone = body
        .phone
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(crate::text_validation::normalize_phone_format);

    // Même format E.164 que PATCH /v1/account (#7079 : `phone` n'était borné nulle part
    // ici, laissant passer du HTML ou une chaîne quelconque telle quelle en base). La
    // saisie nationale (`0X…`) est tolérée en plus (#7436, cf. `normalize_phone_format`).
    if let Some(tel) = &phone {
        crate::text_validation::validate_phone_format(tel)?;
    }

    // contact JSONB : { tel? } — même clé que le reste du modèle (cf.
    // CabinetPatientDto.fromJson côté front, `contact->>'tel'`).
    let contact: serde_json::Value = match phone.as_deref() {
        Some(tel) => serde_json::json!({ "tel": tel }),
        None => serde_json::json!({}),
    };

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // #7193 : le correspondant, s'il est fourni, doit exister dans CE cabinet
    // (RLS tenant_isolation déjà positionnée ci-dessus) — sinon 404 plutôt
    // que la violation FK 23503 de l'INSERT plus bas remontée en 500.
    if let Some(correspondent_id) = body.correspondent_id {
        sqlx::query("SELECT 1 FROM cabinet_correspondent WHERE id = $1")
            .bind(correspondent_id)
            .fetch_optional(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?
            .ok_or(AppError::NotFound)?;
    }

    // #5428 : trace le secrétariat créateur (walk-in, aucun appointment à la
    // création) pour que la garde R10 (list_cabinet_patients / get_cabinet_patient)
    // puisse voir ce patient sans attendre un premier RDV. NULL pour un créateur
    // practitioner/admin (non scopé secrétariat, pas concerné par la garde).
    let created_by_secretariat_id = if claims.role == "secretary" {
        claims.secretariat_id
    } else {
        None
    };

    // #7001 : le SELECT-puis-INSERT ci-dessous est une race TOCTOU sous
    // requêtes concurrentes (double-clic, retry réseau) — N requêtes pour la
    // même saisie passent toutes le SELECT avant qu'aucun INSERT ne soit
    // visible, et créent N dossiers distincts (#6351 rouverte de fait). Même
    // correctif que #5725 (`add_dependent`, `api/src/auth/mod.rs`) : on
    // sérialise via un verrou advisory transactionnel sur le hash de
    // l'identité (cabinet + auteur + nom/prénom/date de naissance + contact)
    // — les transactions concurrentes pour la même identité font la queue
    // ici, et seule la première voit encore "pas de doublon" au SELECT.
    let lock_key = format!(
        "{}|{}|{}|{}|{}",
        claims.cabinet_id,
        created_by_secretariat_id
            .map(|id| id.to_string())
            .unwrap_or_default(),
        first_name.to_lowercase(),
        last_name.to_lowercase(),
        birth_date.map(|d| d.to_string()).unwrap_or_default(),
    );
    sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
        .bind(&lock_key)
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Garde anti double-submit (#6351) : un double-clic (ou un retry réseau)
    // rejouant la même saisie à quelques secondes d'intervalle créait deux
    // dossiers patient distincts pour la même personne — le front seul ne
    // suffit pas à s'en prémunir (contrôle uniquement l'appel courant, pas
    // les requêtes déjà en vol). Si un patient identique vient d'être créé
    // par le même auteur dans ce cabinet, on renvoie ce dossier existant au
    // lieu d'en insérer un second.
    let duplicate = sqlx::query(
        "SELECT id, created_at, referred_by_correspondent_id FROM patient \
         WHERE cabinet_id = $1 \
           AND created_by_secretariat_id IS NOT DISTINCT FROM $2 \
           AND first_name = $3 AND last_name = $4 \
           AND birth_date IS NOT DISTINCT FROM $5 \
           AND contact = $6 \
           AND created_at > now() - interval '10 seconds' \
         ORDER BY created_at DESC LIMIT 1",
    )
    .bind(claims.cabinet_id)
    .bind(created_by_secretariat_id)
    .bind(&first_name)
    .bind(&last_name)
    .bind(birth_date)
    .bind(&contact)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    if let Some(row) = duplicate {
        let patient_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
        let created_at: chrono::DateTime<chrono::Utc> =
            row.try_get("created_at").map_err(|_| AppError::Internal)?;
        let referred_by_correspondent_id: Option<Uuid> = row
            .try_get("referred_by_correspondent_id")
            .map_err(|_| AppError::Internal)?;
        tx.commit().await.map_err(|_| AppError::Internal)?;
        tracing::warn!(
            cabinet_id = %claims.cabinet_id,
            patient_id = %patient_id,
            "cabinet patient quick-create : double-submit ignoré (#6351)"
        );
        return Ok((
            StatusCode::CREATED,
            Json(QuickCreatePatientResponse {
                id: patient_id,
                cabinet_id: claims.cabinet_id,
                first_name,
                last_name,
                phone: phone.clone(),
                birth_date: birth_date.map(|d| d.to_string()),
                referred_by_correspondent_id,
                created_at: created_at.to_rfc3339(),
            }),
        ));
    }

    let row = sqlx::query(
        "INSERT INTO patient (cabinet_id, first_name, last_name, birth_date, contact, created_by_secretariat_id, referred_by_correspondent_id) \
         VALUES ($1, $2, $3, $4, $5, $6, $7) \
         RETURNING id, created_at",
    )
    .bind(claims.cabinet_id)
    .bind(&first_name)
    .bind(&last_name)
    .bind(birth_date)
    .bind(&contact)
    .bind(created_by_secretariat_id)
    .bind(body.correspondent_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let patient_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let created_at: chrono::DateTime<chrono::Utc> =
        row.try_get("created_at").map_err(|_| AppError::Internal)?;

    sqlx::query(
        "INSERT INTO audit_log \
         (cabinet_id, actor_id, actor_role, action, entity, entity_id) \
         VALUES ($1, $2, $3, 'quick_create_patient', 'patient', $4)",
    )
    .bind(claims.cabinet_id)
    .bind(claims.sub)
    .bind(&claims.role)
    .bind(patient_id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        patient_id = %patient_id,
        "cabinet patient quick-created"
    );

    Ok((
        StatusCode::CREATED,
        Json(QuickCreatePatientResponse {
            id: patient_id,
            cabinet_id: claims.cabinet_id,
            first_name,
            last_name,
            phone: phone.clone(),
            birth_date: birth_date.map(|d| d.to_string()),
            referred_by_correspondent_id: body.correspondent_id,
            created_at: created_at.to_rfc3339(),
        }),
    ))
}

// ── GET /v1/cabinet/patients/:id/notes ───────────────────────────────────────

#[derive(Deserialize)]
pub struct ListNotesQuery {
    pub limit: Option<i64>,
    pub cursor: Option<String>,
}

#[derive(Serialize)]
pub struct ClinicalNoteItem {
    pub note_id: Uuid,
    pub note_kind: String,
    pub text: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub tooth: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub act_ref: Option<Value>,
    pub author_id: Uuid,
    pub created_at: String,
}

#[derive(Serialize)]
pub struct ListNotesResponse {
    pub data: Vec<ClinicalNoteItem>,
    pub page: PageInfo,
}

/// Texte de repli quand `stub_decrypt` échoue sur une note clinique (#7568).
/// `add_patient_note` refuse un texte vide à l'écriture : un `text: ""` en
/// lecture est donc toujours un échec de déchiffrement, jamais une note
/// réellement vide — indiscernable à l'écran sans ce marquage explicite.
pub(crate) const UNREADABLE_NOTE_TEXT: &str = "[Contenu illisible — échec de déchiffrement]";

/// Inverse du stub chiffrement : supprime le préfixe `STUB_ENC:` et XOR 0xFF.
/// Retourne `None` si le ciphertext ne commence pas par le préfixe attendu.
/// `pub(crate)` : partagé avec `patient_detail::get_cabinet_patient`.
pub(crate) fn stub_decrypt(ciphertext: &[u8]) -> Option<String> {
    let prefix = b"STUB_ENC:";
    let payload = ciphertext.strip_prefix(prefix.as_ref())?;
    let plain: Vec<u8> = payload.iter().map(|b| b ^ 0xFF).collect();
    String::from_utf8(plain).ok()
}

/// `GET /v1/cabinet/patients/:id/notes` — liste paginée (cursor) des notes cliniques.
///
/// Praticien uniquement (R.4127-72) — secrétaire → 403.
/// Exclut les notes soft-deleted (`deleted_at IS NOT NULL`).
/// Déchiffre `content_ciphertext` → `text` via stub (KMS à NUB-T3).
/// Patient inexistant ou hors tenant → 404.
pub async fn list_patient_notes(
    State(state): State<AppState>,
    claims: ProPractitionerClaims,
    Path(patient_id): Path<Uuid>,
    Query(params): Query<ListNotesQuery>,
) -> Result<Json<ListNotesResponse>, AppError> {
    let limit: i64 = params.limit.unwrap_or(20).clamp(1, 100);
    let fetch_limit = limit + 1;

    let cursor = match params.cursor.as_deref() {
        Some(s) => Some(decode_cursor(s).ok_or(AppError::ValidationError)?),
        None => None,
    };
    let (cursor_at, cursor_id) = cursor
        .map(|(at, id)| (Some(at), Some(id)))
        .unwrap_or((None, None));

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Vérifie que le patient appartient au cabinet (RLS garantit le tenant).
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

    // RLS strict E.2.16.c : le praticien doit avoir eu au moins un appointment
    // avec ce patient dans ce cabinet (§14 — accès journal clinique).
    let has_appointment = sqlx::query(
        "SELECT 1 FROM appointment a \
         JOIN practitioner p ON p.id = a.practitioner_id \
         WHERE a.patient_id = $1 AND a.cabinet_id = $2 \
           AND p.user_id = $3 AND a.deleted_at IS NULL",
    )
    .bind(patient_id)
    .bind(claims.cabinet_id)
    .bind(claims.sub)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    if has_appointment.is_none() {
        return Err(AppError::Forbidden);
    }

    let rows = sqlx::query(
        "SELECT id, note_kind, content_ciphertext, tooth, act_ref, author_id, created_at \
         FROM clinical_note \
         WHERE patient_id = $1 AND cabinet_id = $2 AND deleted_at IS NULL \
         AND ($3::timestamptz IS NULL \
              OR created_at < $3 \
              OR (created_at = $3 AND id < $4)) \
         ORDER BY created_at DESC, id DESC \
         LIMIT $5",
    )
    .bind(patient_id)
    .bind(claims.cabinet_id)
    .bind(cursor_at)
    .bind(cursor_id)
    .bind(fetch_limit)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let has_more = rows.len() > limit as usize;
    let visible = if has_more {
        &rows[..limit as usize]
    } else {
        &rows[..]
    };

    let mut data: Vec<ClinicalNoteItem> = Vec::with_capacity(visible.len());
    let mut last_created_at: Option<chrono::DateTime<chrono::Utc>> = None;
    let mut last_id: Option<Uuid> = None;

    for row in visible {
        let note_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
        let note_kind: String = row.try_get("note_kind").map_err(|_| AppError::Internal)?;
        let ciphertext: Vec<u8> = row
            .try_get("content_ciphertext")
            .map_err(|_| AppError::Internal)?;
        let tooth: Option<String> = row.try_get("tooth").map_err(|_| AppError::Internal)?;
        let act_ref: Option<Value> = row.try_get("act_ref").map_err(|_| AppError::Internal)?;
        let author_id: Uuid = row.try_get("author_id").map_err(|_| AppError::Internal)?;
        let created_at: chrono::DateTime<chrono::Utc> =
            row.try_get("created_at").map_err(|_| AppError::Internal)?;

        let text = stub_decrypt(&ciphertext).unwrap_or_else(|| UNREADABLE_NOTE_TEXT.to_string());

        last_created_at = Some(created_at);
        last_id = Some(note_id);

        data.push(ClinicalNoteItem {
            note_id,
            note_kind,
            text,
            tooth,
            act_ref,
            author_id,
            created_at: created_at.to_rfc3339(),
        });
    }

    let next_cursor = if has_more {
        last_created_at
            .zip(last_id)
            .map(|(dt, id)| encode_cursor(dt, id))
    } else {
        None
    };

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        patient_id = %patient_id,
        count = data.len(),
        has_more,
        "clinical notes listed"
    );

    Ok(Json(ListNotesResponse {
        data,
        page: PageInfo {
            next_cursor,
            limit,
            offset: 0,
        },
    }))
}

// ── POST /v1/cabinet/patients/:id/notes ──────────────────────────────────────

/// Valide un code dent ISO 3950 (notation FDI) : `<quadrant><dent>`,
/// quadrant 1-4 (dentition permanente, dents 1-8) ou 5-8 (temporaire, 1-5).
/// Même règle que `dental_chart.rs::validate_teeth`, `consultation_acts.rs`
/// et `treatment_phases.rs::is_valid_fdi_tooth` (#4426) — dupliquée ici
/// faute de module de validation partagé pour une fonction aussi courte.
fn is_valid_fdi_tooth(code: &str) -> bool {
    code.len() == 2 && code.chars().all(|c| c.is_ascii_digit()) && {
        let quadrant = code.as_bytes()[0] - b'0';
        let tooth = code.as_bytes()[1] - b'0';
        match quadrant {
            1..=4 => (1..=8).contains(&tooth),
            5..=8 => (1..=5).contains(&tooth),
            _ => false,
        }
    }
}

/// Borne haute de `AddClinicalNoteBody::text` (#8373) — même ordre de
/// grandeur que les autres écritures de contenu clinique/document long
/// (`consultation_cr.rs::MAX_CR_SECTION_CONTENT_LEN`, `consent_templates.rs::MAX_BODY_LEN`).
const MAX_CLINICAL_NOTE_TEXT_LEN: usize = 20_000;

/// Corps de la requête `POST /v1/cabinet/patients/:id/notes`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AddClinicalNoteBody {
    /// Type de note : `"observation"` ou `"act"`.
    pub note_kind: String,
    /// Texte libre de la note (chiffré avant stockage).
    pub text: String,
    /// Numérotation ISO 3950, optionnelle (notes de type `"act"`).
    pub tooth: Option<String>,
    /// Référence d'acte JSONB : `{ label, ccam?, quote_item_id? }` — optionnel.
    pub act_ref: Option<Value>,
}

/// Réponse de `POST /v1/cabinet/patients/:id/notes`.
#[derive(Serialize)]
pub struct AddClinicalNoteResponse {
    pub note_id: Uuid,
    pub created_at: String,
}

/// `POST /v1/cabinet/patients/:id/notes` — ajoute une note clinique chiffrée.
///
/// Praticien uniquement (R.4127-72, §07 §4.1) — secrétaire → 403.
/// `cabinet_id` extrait du JWT, jamais du path/query (invariant tenancy).
/// RLS tenant-scoped via `app.current_cabinet_id`.
/// Chiffrement colonne : stub `"STUB_ENC:" + UTF-8` en dev — AES-256-GCM KMS à NUB-T3 (ADR-009).
/// Patient inexistant ou hors tenant → 404. `note_kind` invalide → 422.
pub async fn add_patient_note(
    State(state): State<AppState>,
    claims: ProPractitionerClaims,
    Path(patient_id): Path<Uuid>,
    Json(body): Json<AddClinicalNoteBody>,
) -> Result<(StatusCode, Json<AddClinicalNoteResponse>), AppError> {
    if body.note_kind != "observation" && body.note_kind != "act" {
        return Err(AppError::ValidationError);
    }
    if body.text.trim().is_empty() {
        return Err(AppError::ValidationError);
    }
    // #8373 : `text` est chiffré en `bytea` avant l'INSERT (jamais un `jsonb`
    // Postgres), donc rien ne filtre nativement l'octet NUL ni ne borne la
    // longueur en écriture.
    crate::text_validation::reject_nul_byte(&body.text)?;
    crate::text_validation::validate_max_len(&body.text, MAX_CLINICAL_NOTE_TEXT_LEN)?;
    if let Some(tooth) = body.tooth.as_deref() {
        if !is_valid_fdi_tooth(tooth) {
            return Err(AppError::ValidationError);
        }
    }

    // Stub chiffrement : préfixe "STUB_ENC:" + XOR 0xFF octet à octet.
    // Garantit que le ciphertext ne contient pas le texte clair comme fenêtre contigüe.
    // Remplacé par AES-256-GCM + KMS Scaleway à NUB-T3 (ADR-009).
    let mut ciphertext: Vec<u8> = b"STUB_ENC:".to_vec();
    ciphertext.extend(body.text.as_bytes().iter().map(|b| b ^ 0xFF));

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Vérifie que le patient appartient au cabinet (RLS garantit le tenant).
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

    // RLS strict E.2.16.c : le praticien doit avoir eu au moins un appointment
    // avec ce patient dans ce cabinet (§14 — accès journal clinique), y compris en écriture.
    let has_appointment = sqlx::query(
        "SELECT 1 FROM appointment a \
         JOIN practitioner p ON p.id = a.practitioner_id \
         WHERE a.patient_id = $1 AND a.cabinet_id = $2 \
           AND p.user_id = $3 AND a.deleted_at IS NULL",
    )
    .bind(patient_id)
    .bind(claims.cabinet_id)
    .bind(claims.sub)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    if has_appointment.is_none() {
        return Err(AppError::Forbidden);
    }

    let act_ref = body.act_ref.unwrap_or_else(|| serde_json::json!({}));

    let row = sqlx::query(
        "INSERT INTO clinical_note \
         (cabinet_id, patient_id, author_id, content_ciphertext, content_key_ref, \
          note_kind, tooth, act_ref) \
         VALUES ($1, $2, $3, $4, 'stub-key-ref', $5, $6, $7) \
         RETURNING id, created_at",
    )
    .bind(claims.cabinet_id)
    .bind(patient_id)
    .bind(claims.sub)
    .bind(&ciphertext)
    .bind(&body.note_kind)
    .bind(body.tooth.as_deref())
    .bind(&act_ref)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let note_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let created_at: chrono::DateTime<chrono::Utc> =
        row.try_get("created_at").map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        patient_id = %patient_id,
        note_id = %note_id,
        note_kind = %body.note_kind,
        "clinical note added"
    );

    Ok((
        StatusCode::CREATED,
        Json(AddClinicalNoteResponse {
            note_id,
            created_at: created_at.to_rfc3339(),
        }),
    ))
}

// GET /v1/cabinet/patients/:id : déplacé dans patient_detail.rs (refactor
// #4090 — clinical.rs dépassait le plafond absolu de 700 lignes).

// ── GET /v1/cabinet/patients/:id/documents ───────────────────────────────────

const VALID_CATEGORIES: &[&str] = &[
    "devis",
    "facture",
    "ordonnance",
    "radio",
    "cbct",
    "photo",
    "cr",
    "consigne",
    "attestation",
    "carte_mutuelle",
    "passeport_implantaire",
    "consentement",
    "courrier",
    "dmsm",
    "courrier_confrere",
];

// §14 — catégories administratives, accessibles sans relation de soin (secrétaire/admin).
// Le reste (ordonnance, radio, cbct, photo, cr, consigne, passeport_implantaire,
// consentement, courrier_confrere) est clinique et exige une relation de soin
// (praticien + appointment).
//
// `dmsm` (#7170) : déclaration réglementaire de dispositif médical sur mesure,
// pas un jugement clinique — même statut administratif que `courrier`.
//
// `courrier_confrere` (#8952) : volontairement absente d'ici — contrairement
// aux autres types de lettres, la correspondance médicale entre praticiens
// est clinique et doit être masquée au secrétariat, comme `cr`.
//
// `pub(crate)` : réutilisée par `cabinet_document_download` (#4286) pour appliquer
// la même garde §14 à la route de téléchargement, symétrique à
// `cabinet_quotes::VALID_QUOTE_STATUSES`.
pub(crate) const NON_CLINICAL_CATEGORIES: &[&str] = &[
    "devis",
    "facture",
    "attestation",
    "carte_mutuelle",
    "courrier",
    "dmsm",
];

#[derive(Deserialize)]
pub struct ListPatientDocumentsQuery {
    pub category: Option<String>,
    pub limit: Option<i64>,
    pub cursor: Option<String>,
}

#[derive(Serialize)]
pub struct PatientDocumentItem {
    pub id: Uuid,
    pub category: String,
    pub filename: String,
    pub mime_type: String,
    pub size_bytes: i64,
    pub created_at: String,
    /// Provenance affichée côté cabinet (#8987) : symétrique du `issuer`
    /// côté coffre-fort patient (`documents.rs`) — un praticien qui lit ce
    /// dossier doit pouvoir distinguer une pièce émise par le cabinet d'un
    /// dépôt du patient, ce que la seule forme du DTO ne permettait pas.
    pub issuer: Option<String>,
}

#[derive(Serialize)]
pub struct PatientDocumentsPageInfo {
    pub next_cursor: Option<String>,
    pub limit: i64,
    /// Effectif réel correspondant au filtre courant (catégorie éventuelle),
    /// indépendant de la pagination — même rôle que `page.total` dans
    /// `documents.rs` (#8279) et `appointments_read.rs` (#8902). Jusqu'ici
    /// absent ici : le front n'avait que `data.len()` (20 au plus, défaut de
    /// `limit`) comme compteur de pastille (#8939).
    pub total: i64,
}

#[derive(Serialize)]
pub struct ListPatientDocumentsResponse {
    pub data: Vec<PatientDocumentItem>,
    pub page: PatientDocumentsPageInfo,
}

fn doc_encode_cursor(created_at: chrono::DateTime<chrono::Utc>, id: Uuid) -> String {
    format!("{}|{}", created_at.timestamp_micros(), id)
}

fn doc_decode_cursor(s: &str) -> Option<(chrono::DateTime<chrono::Utc>, Uuid)> {
    let (micros_str, id_str) = s.split_once('|')?;
    let micros: i64 = micros_str.parse().ok()?;
    let dt = chrono::DateTime::from_timestamp_micros(micros)?;
    let id = Uuid::parse_str(id_str).ok()?;
    Some((dt, id))
}

/// `GET /v1/cabinet/patients/:id/documents` — liste paginée des documents du dossier.
///
/// Token pro requis (secretary, practitioner, admin) — patient → 403.
/// `cabinet_id` extrait du JWT. RLS via `app.current_cabinet_id`.
/// Patient hors cabinet → 404. `?category=` filtre par catégorie (catégorie inconnue → liste vide).
///
/// §14 — relation de soin : un praticien sans `appointment` avec ce patient reste
/// cantonné aux catégories administratives (`NON_CLINICAL_CATEGORIES`), exactement
/// comme un rôle non-praticien (secretary, admin…) — il ne doit pas être *plus*
/// restreint qu'eux sur le non-clinique (#7274). Toute catégorie clinique demandée
/// explicitement, ou l'absence de filtre, ne renvoie que ces catégories pour lui.
/// (`notes`/`medical-record`/`dental-chart` n'exposent eux que du clinique et
/// gardent un 403 sec sans relation de soin.)
pub async fn list_patient_documents(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Path(patient_id): Path<Uuid>,
    Query(params): Query<ListPatientDocumentsQuery>,
) -> Result<Json<ListPatientDocumentsResponse>, AppError> {
    let limit: i64 = params.limit.unwrap_or(20).clamp(1, 100);
    let is_practitioner = claims.role == "practitioner";

    let empty_response = || {
        Ok(Json(ListPatientDocumentsResponse {
            data: vec![],
            page: PatientDocumentsPageInfo {
                next_cursor: None,
                limit,
                total: 0,
            },
        }))
    };

    // Catégorie inconnue → liste vide immédiate, sans requête DB.
    if let Some(ref cat) = params.category {
        if !VALID_CATEGORIES.contains(&cat.as_str()) {
            return empty_response();
        }
        // §14 : les rôles non-praticiens n'ont pas de relation de soin possible
        // et ne peuvent pas demander une catégorie clinique explicitement.
        if !is_practitioner && !NON_CLINICAL_CATEGORIES.contains(&cat.as_str()) {
            return empty_response();
        }
    }

    // Un cursor corrompu/indécodable doit être rejeté par 422 avant toute
    // autre vérification (existence patient, relation de soin, scope
    // secrétariat) — sinon il est silencieusement ignoré (repli page 1),
    // ou masqué par un 403/404 métier trompeur (#4755).
    let cursor = match params.cursor.as_deref() {
        Some(s) => Some(doc_decode_cursor(s).ok_or(AppError::ValidationError)?),
        None => None,
    };

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Vérifie que le patient appartient au cabinet (RLS garantit le tenant).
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

    // RLS strict E.2.16.c : le praticien doit avoir eu au moins un appointment
    // avec ce patient dans ce cabinet pour accéder au *clinique* (§14). Sans
    // relation de soin, il n'est pas rejeté en bloc : il retombe sur les
    // catégories administratives (`NON_CLINICAL_CATEGORIES`), comme un
    // non-praticien — un praticien du cabinet ne doit pas être plus restreint
    // qu'une secrétaire du même cabinet sur du non-clinique (#7274).
    let practitioner_has_relation = if is_practitioner {
        let has_appointment = sqlx::query(
            "SELECT 1 FROM appointment a \
             JOIN practitioner p ON p.id = a.practitioner_id \
             WHERE a.patient_id = $1 AND a.cabinet_id = $2 \
               AND p.user_id = $3 AND a.deleted_at IS NULL",
        )
        .bind(patient_id)
        .bind(claims.cabinet_id)
        .bind(claims.sub)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

        has_appointment.is_some()
    } else {
        false
    };

    if is_practitioner && !practitioner_has_relation {
        if let Some(ref cat) = params.category {
            if !NON_CLINICAL_CATEGORIES.contains(&cat.as_str()) {
                return empty_response();
            }
        }
    }

    // R10 : même garde de scope secrétariat que list_cabinet_patients
    // (sec_clause) et get_cabinet_patient (#3821) — sans elle, une secrétaire
    // pouvait sonder l'existence (200 vs 404) et lister les documents non-
    // cliniques d'un patient hors de son secrétariat, masqué de sa propre
    // liste (#3823, frère de #3821).
    if claims.role == "secretary" {
        let in_scope = match claims.secretariat_id {
            // #5509 : même garde que list_cabinet_patients/get_cabinet_patient (#5428) —
            // un patient walk-in (quick_create_patient) n'a aucun appointment à la
            // création, d'où le OR sur created_by_secretariat_id (posé à la création).
            Some(secretariat_id) => sqlx::query(
                "SELECT 1 FROM patient p \
                 WHERE p.id = $1 \
                   AND (\
                     EXISTS (\
                       SELECT 1 FROM appointment a \
                       JOIN provider pr ON pr.practitioner_id = a.practitioner_id \
                       JOIN provider_secretariat ps ON ps.provider_id = pr.id \
                       WHERE a.patient_id = p.id \
                         AND a.deleted_at IS NULL \
                         AND a.status <> 'cancelled' \
                         AND ps.secretariat_id = $2 \
                         AND ps.active = true\
                     ) \
                     OR p.created_by_secretariat_id = $2\
                   )",
            )
            .bind(patient_id)
            .bind(secretariat_id)
            .fetch_optional(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?
            .is_some(),
            None => false,
        };
        if !in_scope {
            return Err(AppError::NotFound);
        }
    }

    let fetch_limit = limit + 1;

    let (cursor_at, cursor_id) = cursor
        .map(|(at, id)| (Some(at), Some(id)))
        .unwrap_or((None, None));

    // §14 : un praticien avec relation de soin voit tout (filtre catégorie
    // optionnel, déjà validé ci-dessus). Un rôle non-praticien, ou un
    // praticien sans relation de soin (#7274), reste cantonné aux catégories
    // administratives, même sans filtre explicite.
    let category_filter: Option<Vec<&str>> = if is_practitioner && practitioner_has_relation {
        params.category.as_deref().map(|c| vec![c])
    } else {
        Some(match params.category.as_deref() {
            Some(c) => vec![c],
            None => NON_CLINICAL_CATEGORIES.to_vec(),
        })
    };

    // Deux familles de documents pointent vers un même dossier patient :
    // - ceux créés côté cabinet (patient_id + cabinet_id renseignés) ;
    // - ceux déposés par le patient dans son coffre-fort (plateforme, sans
    //   cabinet_id/patient_id — cf. migration 0026), rattachés via
    //   patient_account_id (résolu depuis patient.id, symétrique à la policy
    //   RLS document_cabinet_read_via_patient_account, migration 0135).
    let rows = sqlx::query(
        "SELECT d.id, d.category, d.filename, d.mime_type, d.size_bytes, d.created_at, \
         d.cabinet_id, d.uploaded_by \
         FROM document d \
         WHERE ( \
           (d.patient_id = $1 AND d.cabinet_id = $2) \
           OR (d.cabinet_id IS NULL \
               AND d.patient_account_id = ( \
                 SELECT patient_account_id FROM patient WHERE id = $1 \
               )) \
         ) \
         AND d.deleted_at IS NULL \
         AND ($3::text[] IS NULL OR d.category = ANY($3)) \
         AND ($4::timestamptz IS NULL \
              OR d.created_at < $4 \
              OR (d.created_at = $4 AND d.id < $5)) \
         ORDER BY d.created_at DESC, d.id DESC \
         LIMIT $6",
    )
    .bind(patient_id)
    .bind(claims.cabinet_id)
    .bind(category_filter.clone())
    .bind(cursor_at)
    .bind(cursor_id)
    .bind(fetch_limit)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Total indépendant de la pagination (#8939) : même filtre que la requête
    // de liste ci-dessus (mêmes deux familles de documents, même
    // `category_filter`), sans la clause de curseur ni le `LIMIT` — même
    // rôle que `page.total` dans `documents.rs` (#8279) et
    // `appointments_read.rs` (#8902).
    let total: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM document d \
         WHERE ( \
           (d.patient_id = $1 AND d.cabinet_id = $2) \
           OR (d.cabinet_id IS NULL \
               AND d.patient_account_id = ( \
                 SELECT patient_account_id FROM patient WHERE id = $1 \
               )) \
         ) \
         AND d.deleted_at IS NULL \
         AND ($3::text[] IS NULL OR d.category = ANY($3))",
    )
    .bind(patient_id)
    .bind(claims.cabinet_id)
    .bind(category_filter)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let has_more = rows.len() > limit as usize;
    let visible = if has_more {
        &rows[..limit as usize]
    } else {
        &rows[..]
    };

    let mut data: Vec<PatientDocumentItem> = Vec::with_capacity(visible.len());
    let mut last_created_at: Option<chrono::DateTime<chrono::Utc>> = None;
    let mut last_id: Option<Uuid> = None;

    for row in visible {
        let did: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
        let category: String = row.try_get("category").map_err(|_| AppError::Internal)?;
        let filename: String = row.try_get("filename").map_err(|_| AppError::Internal)?;
        let mime_type: String = row.try_get("mime_type").map_err(|_| AppError::Internal)?;
        let size_bytes: i64 = row.try_get("size_bytes").map_err(|_| AppError::Internal)?;
        let doc_created_at: chrono::DateTime<chrono::Utc> =
            row.try_get("created_at").map_err(|_| AppError::Internal)?;
        let doc_cabinet_id: Option<Uuid> =
            row.try_get("cabinet_id").map_err(|_| AppError::Internal)?;
        let uploaded_by: Option<Uuid> =
            row.try_get("uploaded_by").map_err(|_| AppError::Internal)?;

        last_created_at = Some(doc_created_at);
        last_id = Some(did);

        // Provenance côté cabinet (#8987), symétrique du `issuer` du
        // coffre-fort patient (`documents.rs`) : document plateforme
        // (`cabinet_id` absent) — toujours un dépôt du patient, cf. clause
        // WHERE ci-dessus — sinon émis par ce cabinet.
        let issuer = match doc_cabinet_id {
            None => Some("Déposé par le patient".to_string()),
            Some(doc_cabinet_id) => {
                resolve_cabinet_issuer(&mut tx, doc_cabinet_id, uploaded_by).await?
            }
        };

        data.push(PatientDocumentItem {
            id: did,
            category,
            filename,
            mime_type,
            size_bytes,
            created_at: doc_created_at.to_rfc3339(),
            issuer,
        });
    }

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let next_cursor = if has_more {
        last_created_at
            .zip(last_id)
            .map(|(dt, id)| doc_encode_cursor(dt, id))
    } else {
        None
    };

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        patient_id = %patient_id,
        count = data.len(),
        "patient documents listed"
    );

    Ok(Json(ListPatientDocumentsResponse {
        data,
        page: PatientDocumentsPageInfo {
            next_cursor,
            limit,
            total,
        },
    }))
}

// ── POST /v1/cabinet/patients/:id/documents ───────────────────────────────────

const MAX_CABINET_DOC_SIZE: usize = 20 * 1024 * 1024;
const ALLOWED_CABINET_DOC_MIMES: &[&str] = &["application/pdf", "image/jpeg", "image/png"];

/// Réponse de `POST /v1/cabinet/patients/:id/documents`.
#[derive(Serialize)]
pub struct UploadPatientDocumentResponse {
    pub document_id: Uuid,
}

/// `POST /v1/cabinet/patients/:id/documents` — upload d'un document dans le dossier cabinet.
///
/// Token pro requis (secretary, practitioner, admin) — patient → 403.
/// `cabinet_id` extrait du JWT. Patient hors cabinet → 404.
///
/// §14 : catégorie clinique (ordonnance, radio, cbct, photo, cr, consigne,
/// passeport_implantaire, consentement) demandée par un non-praticien → 403
/// (même garde que `list_patient_documents` côté lecture).
///
/// R10 : une secrétaire hors du secrétariat en charge du patient → 404
/// (même garde que `list_patient_documents` côté lecture, #4870).
///
/// Champs multipart :
/// - `file` : binaire requis, non vide (PDF / JPEG / PNG ≤ 20 Mo). MIME déclaré
///   vérifié → 422 sinon ; 0 octet → 422 aussi (#3875, symétrique de documents.rs).
/// - `category` : enum strict requis → 422 si absent ou invalide.
/// - `filename` : optionnel.
///
/// Antivirus : stub, `scan_status = 'pending'`.
/// Stockage : les octets sont écrits dans l'`ObjectStorage` injecté
/// (`upload_storage::store_upload`, clé `dossier/<uuid>`) après toutes les
/// gardes et avant le `COMMIT` — #6894/#7135 : la clé était inventée sans
/// jamais écrire l'objet (le `StorageClient` injecté restait inutilisé),
/// d'où un `404` définitif au téléchargement. Chiffrement au repos :
/// AES-256-GCM KMS à NUB-T3 (ADR-009).
/// Retour : `201 { document_id }`.
pub async fn upload_patient_document(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Extension(object_storage): Extension<Arc<dyn ObjectStorage>>,
    Path(patient_id): Path<Uuid>,
    mut multipart: Multipart,
) -> Result<(StatusCode, Json<UploadPatientDocumentResponse>), AppError> {
    let is_practitioner = claims.role == "practitioner";
    let mut category_raw: Option<String> = None;
    let mut filename_field: Option<String> = None;
    let mut file_mime: Option<String> = None;
    let mut file_bytes: Option<Vec<u8>> = None;
    let mut file_filename: Option<String> = None;

    while let Some(field) = multipart
        .next_field()
        .await
        .map_err(|_| AppError::ValidationError)?
    {
        let name = field.name().unwrap_or("").to_string();
        match name.as_str() {
            "category" => {
                category_raw = Some(field.text().await.map_err(|_| AppError::ValidationError)?);
            }
            "filename" => {
                filename_field = Some(field.text().await.map_err(|_| AppError::ValidationError)?);
            }
            "file" => {
                file_mime = field
                    .content_type()
                    .map(|s| s.split(';').next().unwrap_or("").trim().to_string());
                file_filename = field.file_name().map(|s| s.to_string());
                let bytes = field.bytes().await.map_err(|_| AppError::ValidationError)?;
                if bytes.len() > MAX_CABINET_DOC_SIZE {
                    return Err(AppError::ValidationError);
                }
                file_bytes = Some(bytes.to_vec());
            }
            _ => {}
        }
    }

    let category = category_raw.ok_or(AppError::ValidationError)?;
    if !VALID_CATEGORIES.contains(&category.as_str()) {
        return Err(AppError::ValidationError);
    }

    // §14 : garde manquante côté écriture (#3834) — le GET (list_patient_documents)
    // interdit déjà aux non-praticiens (secretary, admin) toute catégorie clinique
    // faute de relation de soin possible ; le POST laissait passer TOUTES les
    // catégories, permettant à une secrétaire de créer une ordonnance/radio/cbct/
    // cr/consentement qu'elle ne peut ensuite même pas relire. Même garde ici,
    // avant toute écriture DB.
    if !is_practitioner && !NON_CLINICAL_CATEGORIES.contains(&category.as_str()) {
        return Err(AppError::Forbidden);
    }

    let file_bytes = file_bytes.ok_or(AppError::ValidationError)?;
    // Fichier 0 octet → 422, comme le coffre patient depuis #3653 (documents.rs) :
    // sans cette garde, un document clinique fantôme (size_bytes=0, illisible)
    // était persisté et listé dans le dossier du patient (#3875).
    if file_bytes.is_empty() {
        return Err(AppError::ValidationError);
    }
    // #7325 : même garde antivirus (stub EICAR) que le coffre patient et la
    // carte mutuelle — les trois endpoints écrivent dans la même table `document`.
    crate::file_scan::reject_eicar(&file_bytes)?;
    let file_mime = file_mime.ok_or(AppError::ValidationError)?;
    if !ALLOWED_CABINET_DOC_MIMES.contains(&file_mime.as_str()) {
        return Err(AppError::ValidationError);
    }
    // #7302 : même garde que le coffre patient (documents.rs) — le MIME
    // déclaré par le client n'est pas fiable, confronte le nombre magique.
    crate::file_scan::verify_content_matches_declared_mime(&file_bytes, &file_mime)?;

    let size_bytes = file_bytes.len() as i64;
    let fname = filename_field
        .or(file_filename)
        .unwrap_or_else(|| "document.bin".to_string());

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Vérifie que le patient appartient au cabinet (RLS garantit le tenant).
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

    // RLS strict E.2.16.c : même garde en écriture qu'en lecture
    // (list_patient_documents) — un praticien doit avoir eu au moins un
    // appointment avec ce patient dans ce cabinet pour écrire dans son
    // dossier (§14). Les rôles non-praticiens (secretary, admin) n'ont pas
    // de relation de soin possible et restent hors de cette garde.
    if is_practitioner {
        let has_appointment = sqlx::query(
            "SELECT 1 FROM appointment a \
             JOIN practitioner p ON p.id = a.practitioner_id \
             WHERE a.patient_id = $1 AND a.cabinet_id = $2 \
               AND p.user_id = $3 AND a.deleted_at IS NULL",
        )
        .bind(patient_id)
        .bind(claims.cabinet_id)
        .bind(claims.sub)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

        if has_appointment.is_none() {
            return Err(AppError::Forbidden);
        }
    }

    // R10 : même garde de scope secrétariat qu'en lecture (list_patient_documents,
    // #3821/#3823) — sans elle, une secrétaire pouvait écrire un document dans le
    // dossier d'un patient hors de son secrétariat, patient qu'elle ne peut ni
    // lister ni relire (404) une fois l'upload fait (#4870).
    if claims.role == "secretary" {
        let in_scope = match claims.secretariat_id {
            // #5509 : même garde que list_cabinet_patients/get_cabinet_patient (#5428) —
            // un patient walk-in (quick_create_patient) n'a aucun appointment à la
            // création, d'où le OR sur created_by_secretariat_id (posé à la création).
            Some(secretariat_id) => sqlx::query(
                "SELECT 1 FROM patient p \
                 WHERE p.id = $1 \
                   AND (\
                     EXISTS (\
                       SELECT 1 FROM appointment a \
                       JOIN provider pr ON pr.practitioner_id = a.practitioner_id \
                       JOIN provider_secretariat ps ON ps.provider_id = pr.id \
                       WHERE a.patient_id = p.id \
                         AND a.deleted_at IS NULL \
                         AND a.status <> 'cancelled' \
                         AND ps.secretariat_id = $2 \
                         AND ps.active = true\
                     ) \
                     OR p.created_by_secretariat_id = $2\
                   )",
            )
            .bind(patient_id)
            .bind(secretariat_id)
            .fetch_optional(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?
            .is_some(),
            None => false,
        };
        if !in_scope {
            return Err(AppError::NotFound);
        }
    }

    // Écriture effective des octets (#6894/#7135) — après les gardes 403/404
    // (pas de blob orphelin pour une requête refusée) et avant l'INSERT : un
    // échec abandonne la transaction, aucune ligne `document` orpheline.
    let storage_key = upload_storage::store_upload(
        object_storage.as_ref(),
        upload_storage::PREFIX_CABINET_DOCUMENT,
        &file_mime,
        file_bytes.clone(),
    )
    .await?;

    let row = sqlx::query(
        "INSERT INTO document \
         (cabinet_id, patient_id, category, storage_key, filename, mime_type, \
          size_bytes, sha256, scan_status, uploaded_by) \
         VALUES ($1, $2, $3, $4, $5, $6, $7, \
                 encode(digest($8, 'sha256'), 'hex'), 'pending', $9) \
         RETURNING id",
    )
    .bind(claims.cabinet_id)
    .bind(patient_id)
    .bind(&category)
    .bind(&storage_key)
    .bind(&fname)
    .bind(&file_mime)
    .bind(size_bytes)
    .bind(&file_bytes)
    .bind(claims.sub)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let document_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;

    // Audit — action upload_document.
    sqlx::query(
        "INSERT INTO audit_log \
         (cabinet_id, actor_id, actor_role, action, entity, entity_id) \
         VALUES ($1, $2, $3, 'upload_document', 'document', $4)",
    )
    .bind(claims.cabinet_id)
    .bind(claims.sub)
    .bind(&claims.role)
    .bind(document_id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        patient_id = %patient_id,
        document_id = %document_id,
        category = %category,
        size_bytes,
        "patient document uploaded"
    );

    Ok((
        StatusCode::CREATED,
        Json(UploadPatientDocumentResponse { document_id }),
    ))
}

// ── GET /v1/cabinet/today-notes ──────────────────────────────────────────────

/// Résumé d'une séance du jour pour la carte « Notes du jour » du dashboard
/// praticien.
#[derive(Serialize)]
pub struct TodayNoteItem {
    pub id: Uuid,
    /// Début de séance, RFC 3339 (clé lue `timestamp`/`started_at` côté front).
    pub started_at: String,
    /// Nom complet du patient (#5047 — le praticien voit son propre patient,
    /// pas de restriction PII ici, contrairement à d'autres cartes du
    /// dashboard partagées avec le secrétariat).
    pub patient_name: String,
    pub patient_initials: String,
    /// `in_progress` | `completed` | `cancelled`.
    pub status: String,
}

/// Réponse de `GET /v1/cabinet/today-notes`.
#[derive(Serialize)]
pub struct TodayNotesResponse {
    pub data: Vec<TodayNoteItem>,
}

/// `GET /v1/cabinet/today-notes` — séances de consultation démarrées
/// aujourd'hui dans le cabinet (#3368 : la route n'existait pas, le dashboard
/// affichait un faux état vide sur un 404).
///
/// Praticien uniquement (même périmètre que le journal clinique).
pub async fn list_today_notes(
    State(state): State<AppState>,
    claims: ProPractitionerClaims,
) -> Result<Json<TodayNotesResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let rows = sqlx::query(
        "SELECT cs.id, cs.started_at, cs.status, p.first_name, p.last_name \
         FROM consultation_session cs \
         JOIN appointment a ON a.id = cs.appointment_id \
         JOIN patient p ON p.id = a.patient_id \
         WHERE cs.cabinet_id = $1 \
           AND cs.started_at >= date_trunc('day', now()) \
           AND cs.started_at < date_trunc('day', now()) + interval '1 day' \
         ORDER BY cs.started_at DESC \
         LIMIT 50",
    )
    .bind(claims.cabinet_id)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let data = rows
        .iter()
        .map(|row| {
            let first: String = row.try_get("first_name").map_err(|_| AppError::Internal)?;
            let last: String = row.try_get("last_name").map_err(|_| AppError::Internal)?;
            let initials = [first.chars().next(), last.chars().next()]
                .into_iter()
                .flatten()
                .map(|c| format!("{}.", c.to_uppercase()))
                .collect::<String>();
            Ok(TodayNoteItem {
                id: row.try_get("id").map_err(|_| AppError::Internal)?,
                started_at: row
                    .try_get::<chrono::DateTime<chrono::Utc>, _>("started_at")
                    .map_err(|_| AppError::Internal)?
                    .to_rfc3339(),
                patient_name: format!("{} {}", first.trim(), last.trim())
                    .trim()
                    .to_string(),
                patient_initials: initials,
                status: row.try_get("status").map_err(|_| AppError::Internal)?,
            })
        })
        .collect::<Result<Vec<_>, AppError>>()?;

    Ok(Json(TodayNotesResponse { data }))
}
