//! Handler `GET /v1/cabinet/conversations` — file priorisée des conversations back-office.
//!
//! Section 18 — messagerie priorisée cabinet. Tri urgent en tête.

use axum::extract::{Path, Query, State};
use axum::http::StatusCode;
use axum::Json;
use serde::{Deserialize, Serialize};
use sqlx::Row;
use uuid::Uuid;

use crate::{
    auth::{AppError, ProSecretaryPlusClaims},
    notify, AppState,
};

/// `status` de qualification cabinet — élargi par la migration 0298 (#7152),
/// distinct du `status` historique `open`/`closed` de la messagerie brute.
pub const VALID_CONVERSATION_STATUSES: [&str; 4] = ["open", "in_progress", "done", "closed"];
/// Même énumération que `maintenance_ticket.priority` (migration 0291).
pub const VALID_CONVERSATION_PRIORITIES: [&str; 4] = ["low", "medium", "high", "urgent"];
pub const VALID_CONVERSATION_ORIGINS: [&str; 5] = ["phone", "app", "web", "email", "other"];
/// Vocabulaire fermé de `conversation.scope` (migrations 0126/0169). Hors énum
/// → 422 (#8707), même doctrine que `VALID_CONVERSATION_STATUSES`/`_PRIORITIES`/
/// `_ORIGINS` sur ce même endpoint.
pub const VALID_CONVERSATION_SCOPES: [&str; 5] = [
    "clinical",
    "patient_cabinet",
    "patient_pharmacy",
    "admin",
    "platform_support",
];

#[derive(Deserialize)]
pub struct ListCabinetConversationsQuery {
    /// Filtre optionnel sur `conversation.scope` (#8707). Hors
    /// `VALID_CONVERSATION_SCOPES` → 422.
    pub scope: Option<String>,
    pub limit: Option<i64>,
    pub cursor: Option<String>,
    /// Filtre de qualification (#7151). Hors énum `VALID_CONVERSATION_STATUSES` → 422.
    pub status: Option<String>,
    /// Hors énum `VALID_CONVERSATION_PRIORITIES` → 422.
    pub priority: Option<String>,
    /// `app_user.id` assigné à la conversation.
    pub assignee: Option<Uuid>,
    /// Hors énum `VALID_CONVERSATION_ORIGINS` → 422.
    pub origin: Option<String>,
}

/// Un fil de messagerie dans la file priorisée du cabinet.
#[derive(Serialize)]
pub struct CabinetConversationItem {
    pub id: Uuid,
    pub patient_first_name: String,
    pub patient_last_name: String,
    /// ISO 8601 UTC du dernier message, ou `null` si aucun message encore.
    pub last_message_at: Option<String>,
    /// Aperçu (tronqué) du dernier message — POC chiffrement UTF-8 (#3373).
    pub last_message_preview: Option<String>,
    /// `urgent` ou `normal` — `urgent` tant qu'un message patient urgent est non lu dans le fil.
    pub triage_flag: String,
    /// Messages patient non lus (`sender_kind='patient'`, `read_at IS NULL`).
    pub unread_count: i64,
    pub scope: String,
    pub status: String,
    /// Qualification cabinet (#7152/#7151) — `null` si non encore qualifiée.
    pub priority: Option<String>,
    pub origin: Option<String>,
    pub motif: Option<String>,
    pub assignee_user_id: Option<Uuid>,
    pub summary: Option<String>,
}

#[derive(Serialize)]
pub struct PageInfo {
    pub next_cursor: Option<String>,
    pub limit: i64,
}

#[derive(Serialize)]
pub struct ListCabinetConversationsResponse {
    pub data: Vec<CabinetConversationItem>,
    pub page: PageInfo,
}

/// Encode un curseur à partir des 3 clés de tri : urgency_int (0=urgent,1=normal),
/// last_message_at (vide si null), id.
fn encode_cursor(
    urgency_int: i32,
    last_message_at: Option<chrono::DateTime<chrono::Utc>>,
    id: Uuid,
) -> String {
    let ts = last_message_at
        .map(|dt| dt.timestamp_micros().to_string())
        .unwrap_or_default();
    format!("{}|{}|{}", urgency_int, ts, id)
}

/// Décode un curseur en `(urgency_int, last_message_at?, id)`. Retourne `None` si malformé.
fn decode_cursor(s: &str) -> Option<(i32, Option<chrono::DateTime<chrono::Utc>>, Uuid)> {
    let mut parts = s.splitn(3, '|');
    let urgency: i32 = parts.next()?.parse().ok()?;
    let ts_str = parts.next()?;
    let ts = if ts_str.is_empty() {
        None
    } else {
        let micros: i64 = ts_str.parse().ok()?;
        Some(chrono::DateTime::from_timestamp_micros(micros)?)
    };
    let id = Uuid::parse_str(parts.next()?).ok()?;
    Some((urgency, ts, id))
}

/// `GET /v1/cabinet/conversations` — file priorisée des conversations du cabinet.
///
/// Token pro requis (secretary, practitioner, admin) — patient → 401/403.
/// RLS via `app.current_cabinet_id` (policy `tenant_isolation`, migration 0011).
/// Tri : `triage_flag` urgent en tête (`urgency_int ASC`), puis `last_message_at DESC NULLS LAST`,
/// puis `id DESC`.
/// Cloisonnement fil clinique : `scope='clinical'` → practitioner/admin uniquement ;
/// secrétaire → 403 si `?scope=clinical`. `scope` hors `VALID_CONVERSATION_SCOPES` → 422 (#8707).
pub async fn list_cabinet_conversations(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Query(params): Query<ListCabinetConversationsQuery>,
) -> Result<Json<ListCabinetConversationsResponse>, AppError> {
    // Cloisonnement fil clinique : secretary interdit sur scope=clinical (§07 §4.1).
    if claims.role == "secretary" && params.scope.as_deref() == Some("clinical") {
        return Err(AppError::Forbidden);
    }

    // #8707 : `scope` hors de VALID_CONVERSATION_SCOPES tombait dans le bras
    // `_` attrape-tout de `scope_filter` ci-dessous et rendait silencieusement
    // le complémentaire (tout sauf clinical) au lieu du fil demandé. Même
    // doctrine que `status`/`priority`/`origin` sur cet endpoint.
    if let Some(ref scope) = params.scope {
        if !VALID_CONVERSATION_SCOPES.contains(&scope.as_str()) {
            return Err(AppError::ValidationError);
        }
    }

    // R10 : secrétaire sans secrétariat actif → liste vide.
    if claims.role == "secretary" && claims.secretariat_id.is_none() {
        return Ok(Json(ListCabinetConversationsResponse {
            data: vec![],
            page: PageInfo {
                next_cursor: None,
                limit: params.limit.unwrap_or(20).clamp(1, 100),
            },
        }));
    }

    // #7151 : `status`/`priority`/`origin` hors énum → 422 (même doctrine que
    // `InvalidAppointmentStatusFilter`/`InvalidQuoteStatusFilter`, plutôt
    // qu'une liste vide silencieuse).
    if let Some(ref status) = params.status {
        if !VALID_CONVERSATION_STATUSES.contains(&status.as_str()) {
            return Err(AppError::ValidationError);
        }
    }
    if let Some(ref priority) = params.priority {
        if !VALID_CONVERSATION_PRIORITIES.contains(&priority.as_str()) {
            return Err(AppError::ValidationError);
        }
    }
    if let Some(ref origin) = params.origin {
        if !VALID_CONVERSATION_ORIGINS.contains(&origin.as_str()) {
            return Err(AppError::ValidationError);
        }
    }

    let limit: i64 = params.limit.unwrap_or(20).clamp(1, 100);
    let fetch_limit = limit + 1;
    let cursor = match params.cursor.as_deref() {
        Some(s) => Some(decode_cursor(s).ok_or(AppError::ValidationError)?),
        None => None,
    };

    // Filtre scope dans la CTE (références à c.scope). Le fil de support
    // admin↔plateforme (#4169) doit rester invisible pour tout rôle non-admin,
    // cohérent avec la garde posée sur les endpoints d'accès direct (#4843).
    // Visibilité de base par rôle, indépendante de la valeur demandée.
    let role_base: &'static str = match claims.role.as_str() {
        "secretary" => " AND c.scope != 'clinical' AND c.scope != 'platform_support'",
        "admin" => "",
        _ => " AND c.scope != 'platform_support'",
    };
    // #8707 : filtre exact sur la valeur demandée (déjà validée contre
    // VALID_CONVERSATION_SCOPES plus haut) plutôt qu'un bras `_` attrape-tout
    // qui rendait le complémentaire de `clinical` pour toute valeur non
    // reconnue (`CLINICAL`, `clinicl`, `bogus`, `''`…).
    let scope_filter = match params.scope.as_deref() {
        None => role_base.to_string(),
        Some("clinical") => format!("{role_base} AND c.scope = 'clinical'"),
        Some("patient_cabinet") => format!("{role_base} AND c.scope = 'patient_cabinet'"),
        Some("patient_pharmacy") => format!("{role_base} AND c.scope = 'patient_pharmacy'"),
        Some("admin") => format!("{role_base} AND c.scope = 'admin'"),
        Some("platform_support") => format!("{role_base} AND c.scope = 'platform_support'"),
        Some(_) => unreachable!("params.scope validé contre VALID_CONVERSATION_SCOPES plus haut"),
    };

    // Clause cursor dans la SELECT externe (pas d'alias de table — colonnes viennent de la CTE).
    // $2/$3/$4 (cursor avec ts) ou $2/$3 (cursor sans ts).
    let cursor_clause = match &cursor {
        None => String::new(),
        Some((_, Some(_), _)) => {
            // cursor_ts non-null : $2=urgency_c, $3=ts_c, $4=id_c
            " AND (urgency_int > $2 \
               OR (urgency_int = $2 AND last_message_at < $3) \
               OR (urgency_int = $2 AND last_message_at = $3 AND id < $4) \
               OR (urgency_int = $2 AND last_message_at IS NULL))"
                .to_string()
        }
        Some((_, None, _)) => {
            // cursor_ts null : $2=urgency_c, $3=id_c
            " AND (urgency_int > $2 \
               OR (urgency_int = $2 AND last_message_at IS NULL AND id < $3))"
                .to_string()
        }
    };

    // R10 : secrétaire scopée au secrétariat actif.
    // Le paramètre secretariat_id est toujours lié EN DERNIER (après les params curseur).
    // Numéro de param : pas de cursor → $2 ; cursor sans ts → $4 ; cursor avec ts → $5.
    let sec_param_n = match &cursor {
        None => 2,
        Some((_, None, _)) => 4,
        Some((_, Some(_), _)) => 5,
    };
    let sec_filter = if claims.role == "secretary" {
        format!(
            " AND EXISTS ( \
                 SELECT 1 FROM appointment a \
                 JOIN provider pr ON pr.practitioner_id = a.practitioner_id \
                 JOIN provider_secretariat ps ON ps.provider_id = pr.id \
                 WHERE a.patient_id = c.patient_id \
                   AND a.deleted_at IS NULL \
                   AND ps.active = true \
                   AND ps.secretariat_id = ${sec_param_n} \
             )"
        )
    } else {
        String::new()
    };

    // Filtres de qualification (#7151) : placeholders toujours posés (liés à
    // `None` quand le filtre n'est pas fourni) plutôt que du texte SQL
    // conditionnel supplémentaire — évite d'ajouter aux ~36 combinaisons déjà
    // générées par `scope_filter`/`cursor_clause`/`sec_filter` (cf. commentaire
    // #5551 ci-dessous). `$n::type IS NULL` laisse passer toutes les lignes
    // quand le filtre est absent.
    // Numéro de départ : juste après `sec_filter` s'il a consommé un
    // placeholder (secrétaire), sinon juste après le curseur.
    let qual_param_base = if claims.role == "secretary" {
        sec_param_n + 1
    } else {
        sec_param_n
    };
    let status_n = qual_param_base;
    let priority_n = qual_param_base + 1;
    let origin_n = qual_param_base + 2;
    let assignee_n = qual_param_base + 3;
    let qualification_filter = format!(
        " AND (${status_n}::text IS NULL OR c.status = ${status_n}) \
           AND (${priority_n}::text IS NULL OR c.priority = ${priority_n}) \
           AND (${origin_n}::text IS NULL OR c.origin = ${origin_n}) \
           AND (${assignee_n}::uuid IS NULL OR c.assignee_user_id = ${assignee_n})"
    );

    // `scope_filter`/`cursor_clause`/`sec_filter` multiplient les variantes de texte
    // SQL générées ici (jusqu'à ~36 combinaisons). Exécuté en `persistent(false)`
    // plus bas : évite de saturer/faire tourner le cache de plans préparés par
    // connexion avec autant de textes proches, cause suspectée du 500 intermittent
    // observé sur la branche `(_, None)` (#5551, régression #5446).
    let sql = format!(
        "WITH conv AS ( \
             SELECT \
                 c.id, \
                 COALESCE(p.first_name, pa.first_name, '') AS patient_first_name, \
                 COALESCE(p.last_name,  pa.last_name,  '') AS patient_last_name, \
                 c.scope, \
                 c.status, \
                 c.priority, \
                 c.origin, \
                 c.motif, \
                 c.assignee_user_id, \
                 c.summary, \
                 (SELECT MAX(m.created_at) \
                  FROM message m WHERE m.conversation_id = c.id) AS last_message_at, \
                 (SELECT m.body_ciphertext FROM message m \
                  WHERE m.conversation_id = c.id \
                  ORDER BY m.created_at DESC, m.id DESC LIMIT 1) AS last_body, \
                 CASE WHEN EXISTS ( \
                     SELECT 1 FROM message m \
                     WHERE m.conversation_id = c.id \
                       AND m.sender_kind = 'patient' \
                       AND m.triage_flag = 'urgent' \
                       AND m.read_at IS NULL \
                 ) THEN 'urgent' ELSE 'normal' END AS triage_flag, \
                 CASE WHEN EXISTS ( \
                     SELECT 1 FROM message m \
                     WHERE m.conversation_id = c.id \
                       AND m.sender_kind = 'patient' \
                       AND m.triage_flag = 'urgent' \
                       AND m.read_at IS NULL \
                 ) THEN 0 ELSE 1 END AS urgency_int, \
                 (SELECT COUNT(*) FROM message m \
                  WHERE m.conversation_id = c.id \
                    AND m.sender_kind = 'patient' \
                    AND m.read_at IS NULL) AS unread_count \
             FROM conversation c \
             LEFT JOIN patient p  ON p.id  = c.patient_id \
             LEFT JOIN patient_account pa ON pa.id = c.patient_account_id \
             WHERE true{scope_filter}{sec_filter}{qualification_filter} \
         ) \
         SELECT id, patient_first_name, patient_last_name, last_message_at, \
                last_body, triage_flag, urgency_int, unread_count, scope, status, \
                priority, origin, motif, assignee_user_id, summary \
         FROM conv \
         WHERE true{cursor_clause} \
         ORDER BY urgency_int ASC, last_message_at DESC NULLS LAST, id DESC \
         LIMIT $1"
    );

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    // RLS tenant : toutes les lectures (conversation, message, patient) scopées au cabinet.
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Lie les paramètres : $1=fetch_limit, puis curseur ($2...), puis secretariat_id si secretary,
    // puis les 4 filtres de qualification (#7151, toujours liés — cf. `qualification_filter`).
    // Le bind doit suivre EXACTEMENT la même condition que `sec_filter` (placeholder émis
    // seulement pour role == "secretary") : practitioner/admin portent aussi un
    // `secretariat_id` dans leur JWT, donc filtrer sur `Option::is_some()` seul désynchronise
    // le nombre de binds du nombre de `$n` et fait échouer la requête (#7608).
    let sid = if claims.role == "secretary" {
        claims.secretariat_id
    } else {
        None
    };
    let rows = match &cursor {
        None => {
            let q = sqlx::query(&sql).persistent(false).bind(fetch_limit);
            let q = if let Some(s) = sid { q.bind(s) } else { q };
            q.bind(params.status.clone())
                .bind(params.priority.clone())
                .bind(params.origin.clone())
                .bind(params.assignee)
                .fetch_all(&mut *tx)
                .await
                .map_err(|_| AppError::Internal)?
        }
        Some((urgency_c, Some(ts_c), id_c)) => {
            let q = sqlx::query(&sql)
                .persistent(false)
                .bind(fetch_limit)
                .bind(urgency_c)
                .bind(ts_c)
                .bind(id_c);
            let q = if let Some(s) = sid { q.bind(s) } else { q };
            q.bind(params.status.clone())
                .bind(params.priority.clone())
                .bind(params.origin.clone())
                .bind(params.assignee)
                .fetch_all(&mut *tx)
                .await
                .map_err(|_| AppError::Internal)?
        }
        Some((urgency_c, None, id_c)) => {
            let q = sqlx::query(&sql)
                .persistent(false)
                .bind(fetch_limit)
                .bind(urgency_c)
                .bind(id_c);
            let q = if let Some(s) = sid { q.bind(s) } else { q };
            q.bind(params.status.clone())
                .bind(params.priority.clone())
                .bind(params.origin.clone())
                .bind(params.assignee)
                .fetch_all(&mut *tx)
                .await
                .map_err(|_| AppError::Internal)?
        }
    };

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let has_more = rows.len() > limit as usize;
    let visible = if has_more {
        &rows[..limit as usize]
    } else {
        &rows[..]
    };

    let mut data: Vec<CabinetConversationItem> = Vec::with_capacity(visible.len());
    let mut last_urgency: Option<i32> = None;
    let mut last_lma: Option<chrono::DateTime<chrono::Utc>> = None;
    let mut last_id: Option<Uuid> = None;

    for row in visible {
        let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
        let patient_first_name: String = row
            .try_get("patient_first_name")
            .map_err(|_| AppError::Internal)?;
        let patient_last_name: String = row
            .try_get("patient_last_name")
            .map_err(|_| AppError::Internal)?;
        let lma: Option<chrono::DateTime<chrono::Utc>> = row
            .try_get("last_message_at")
            .map_err(|_| AppError::Internal)?;
        let triage_flag: String = row.try_get("triage_flag").map_err(|_| AppError::Internal)?;
        let urgency_int: i32 = row.try_get("urgency_int").map_err(|_| AppError::Internal)?;
        let unread_count: i64 = row
            .try_get("unread_count")
            .map_err(|_| AppError::Internal)?;
        let scope: String = row.try_get("scope").map_err(|_| AppError::Internal)?;
        let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
        let priority: Option<String> = row.try_get("priority").map_err(|_| AppError::Internal)?;
        let origin: Option<String> = row.try_get("origin").map_err(|_| AppError::Internal)?;
        let motif: Option<String> = row.try_get("motif").map_err(|_| AppError::Internal)?;
        let assignee_user_id: Option<Uuid> = row
            .try_get("assignee_user_id")
            .map_err(|_| AppError::Internal)?;
        let summary: Option<String> = row.try_get("summary").map_err(|_| AppError::Internal)?;
        // POC chiffrement : UTF-8 brut, aperçu tronqué à 120 caractères.
        let last_body: Option<Vec<u8>> =
            row.try_get("last_body").map_err(|_| AppError::Internal)?;
        let last_message_preview = last_body
            .and_then(|b| String::from_utf8(b).ok())
            .map(|t| t.chars().take(120).collect::<String>());

        last_urgency = Some(urgency_int);
        last_lma = lma;
        last_id = Some(id);

        data.push(CabinetConversationItem {
            id,
            patient_first_name,
            patient_last_name,
            last_message_at: lma.map(|dt| dt.to_rfc3339()),
            last_message_preview,
            triage_flag,
            unread_count,
            scope,
            status,
            priority,
            origin,
            motif,
            assignee_user_id,
            summary,
        });
    }

    let next_cursor = if has_more {
        last_urgency
            .zip(last_id)
            .map(|(urgency, id)| encode_cursor(urgency, last_lma, id))
    } else {
        None
    };

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        role = %claims.role,
        count = data.len(),
        has_more,
        "cabinet conversations listed"
    );

    Ok(Json(ListCabinetConversationsResponse {
        data,
        page: PageInfo { next_cursor, limit },
    }))
}

// ── POST /v1/cabinet/conversations/:id/messages ──────────────────────────────

/// Corps de `POST /v1/cabinet/conversations/:id/messages`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct SendCabinetMessageBody {
    pub body: String,
}

/// Réponse de `POST /v1/cabinet/conversations/:id/messages`.
/// `message_id` (historique) + le message complet : le front parse la réponse
/// comme un MessageDto (`id`/`body`/`sender`/`created_at`) — sans ces champs,
/// l'envoi réussissait côté serveur mais crashait au parse côté cabinet.
#[derive(Serialize)]
pub struct SendCabinetMessageResponse {
    pub message_id: Uuid,
    pub id: Uuid,
    pub body: String,
    pub sender: String,
    pub sender_kind: String,
    pub created_at: String,
    pub read_at: Option<String>,
}

// ── GET /v1/cabinet/conversations/:id/messages ───────────────────────────────

/// Un message du fil côté cabinet. `sender` reprend `sender_kind`
/// (`patient` | `practitioner` | `secretary`) — le front ne distingue que
/// patient / cabinet.
#[derive(Serialize)]
pub struct CabinetMessageItem {
    pub id: Uuid,
    pub body: String,
    pub sender: String,
    pub sender_kind: String,
    pub created_at: String,
    pub read_at: Option<String>,
}

/// Réponse de `GET /v1/cabinet/conversations/:id/messages`.
#[derive(Serialize)]
pub struct CabinetMessagesResponse {
    pub data: Vec<CabinetMessageItem>,
    pub page: PageInfo,
}

/// Paramètres de `GET /v1/cabinet/conversations/:id/messages`.
#[derive(Deserialize)]
pub struct ListCabinetMessagesQuery {
    pub limit: Option<i64>,
    pub cursor: Option<String>,
}

/// Encode un curseur de fil de messages : `created_at` (jamais null), `id`.
/// Même schéma que `messaging::encode_cursor`, sans le cas `None` (inutile ici).
fn encode_message_cursor(created_at: chrono::DateTime<chrono::Utc>, id: Uuid) -> String {
    format!("{}|{}", created_at.timestamp_micros(), id)
}

/// Décode un curseur de fil de messages. Retourne `None` si malformé.
fn decode_message_cursor(s: &str) -> Option<(chrono::DateTime<chrono::Utc>, Uuid)> {
    let (ts_str, id_str) = s.split_once('|')?;
    let micros: i64 = ts_str.parse().ok()?;
    let ts = chrono::DateTime::from_timestamp_micros(micros)?;
    let id = Uuid::parse_str(id_str).ok()?;
    Some((ts, id))
}

/// `GET /v1/cabinet/conversations/:id/messages` — fil chronologique côté
/// cabinet (#3366 : la route n'existait qu'en POST, ouvrir un fil → 405).
/// Secrétaire et praticien. Conversation hors tenant → 404 (RLS + garde).
/// Chiffrement POC : UTF-8 brut (NUB-T3 pour le réel).
/// Paginé par curseur (#8391), même schéma que `messaging::get_conversation_messages`.
pub async fn get_cabinet_conversation_messages(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Path(conversation_id): Path<Uuid>,
    Query(params): Query<ListCabinetMessagesQuery>,
) -> Result<Json<CabinetMessagesResponse>, AppError> {
    let limit: i64 = params.limit.unwrap_or(20).clamp(1, 100);
    let cursor = match params.cursor.as_deref() {
        Some(s) => Some(decode_message_cursor(s).ok_or(AppError::ValidationError)?),
        None => None,
    };

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Conversation du cabinet, hors fils cliniques pour un secrétaire (§07 §4.1)
    // et hors fil de support admin↔plateforme pour tout rôle non-admin (#4843).
    // R10 (#5715) : pour une secrétaire, cloisonnement au secrétariat rattaché
    // au(x) praticien(s) suivant le patient — même EXISTS que list_cabinet_conversations,
    // sinon accès direct par :id contourne le filtre appliqué sur la liste.
    sqlx::query(
        "SELECT 1 FROM conversation WHERE id = $1 AND cabinet_id = $2 \
         AND (scope != 'clinical' OR $3 != 'secretary') \
         AND (scope != 'platform_support' OR $3 = 'admin') \
         AND ($3 != 'secretary' OR EXISTS ( \
             SELECT 1 FROM appointment a \
             JOIN provider pr ON pr.practitioner_id = a.practitioner_id \
             JOIN provider_secretariat ps ON ps.provider_id = pr.id \
             WHERE a.patient_id = conversation.patient_id \
               AND a.deleted_at IS NULL \
               AND ps.active = true \
               AND ps.secretariat_id = $4 \
         ))",
    )
    .bind(conversation_id)
    .bind(claims.cabinet_id)
    .bind(&claims.role)
    .bind(claims.secretariat_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let cursor_clause = if cursor.is_some() {
        " AND (created_at > $3 OR (created_at = $3 AND id > $4))"
    } else {
        ""
    };

    let fetch_limit = limit + 1;
    let sql = format!(
        "SELECT id, body_ciphertext, sender_kind, created_at, read_at \
         FROM message WHERE conversation_id = $1 \
         {cursor_clause} \
         ORDER BY created_at ASC, id ASC LIMIT $2"
    );

    let rows = match cursor {
        Some((cursor_ts, cursor_id)) => sqlx::query(&sql)
            .bind(conversation_id)
            .bind(fetch_limit)
            .bind(cursor_ts)
            .bind(cursor_id)
            .fetch_all(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?,
        None => sqlx::query(&sql)
            .bind(conversation_id)
            .bind(fetch_limit)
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

    let mut last_created_at: Option<chrono::DateTime<chrono::Utc>> = None;
    let mut last_id: Option<Uuid> = None;

    let data = visible
        .iter()
        .map(|row| {
            let ciphertext: Vec<u8> = row
                .try_get("body_ciphertext")
                .map_err(|_| AppError::Internal)?;
            let sender_kind: String = row.try_get("sender_kind").map_err(|_| AppError::Internal)?;
            let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
            let created_at: chrono::DateTime<chrono::Utc> =
                row.try_get("created_at").map_err(|_| AppError::Internal)?;
            last_created_at = Some(created_at);
            last_id = Some(id);
            Ok(CabinetMessageItem {
                id,
                body: String::from_utf8_lossy(&ciphertext).into_owned(),
                sender: sender_kind.clone(),
                sender_kind,
                created_at: created_at.to_rfc3339(),
                read_at: row
                    .try_get::<Option<chrono::DateTime<chrono::Utc>>, _>("read_at")
                    .map_err(|_| AppError::Internal)?
                    .map(|dt| dt.to_rfc3339()),
            })
        })
        .collect::<Result<Vec<_>, AppError>>()?;

    let next_cursor = if has_more {
        last_created_at
            .zip(last_id)
            .map(|(dt, id)| encode_message_cursor(dt, id))
    } else {
        None
    };

    Ok(Json(CabinetMessagesResponse {
        data,
        page: PageInfo { next_cursor, limit },
    }))
}

/// `POST /v1/cabinet/conversations/:id/messages` — réponse du cabinet dans un
/// fil patient (#3238). Secrétaire et praticien (`sender_kind` dérivé du rôle).
///
/// `cabinet_id` extrait du JWT (invariant tenancy), RLS `tenant_isolation`.
/// Conversation hors tenant → 404. Body vide, contenant un octet NUL, ou
/// dépassant `MAX_MESSAGE_BODY_CHARS` (même borne que le sens patient→cabinet,
/// #6968) → 422.
/// Chiffrement POC : `body_ciphertext` = UTF-8 brut (NUB-T3 pour le réel).
/// Publie `message_created` sur le canal WS `conversation:<id>`.
pub async fn send_cabinet_message(
    State(state): State<AppState>,
    axum::Extension(hub): axum::Extension<std::sync::Arc<crate::realtime::WsHub>>,
    axum::Extension(dispatcher): axum::Extension<std::sync::Arc<dyn crate::JobDispatcher>>,
    claims: ProSecretaryPlusClaims,
    Path(conversation_id): Path<Uuid>,
    Json(body): Json<SendCabinetMessageBody>,
) -> Result<(StatusCode, Json<SendCabinetMessageResponse>), AppError> {
    if body.body.trim().is_empty()
        || body.body.chars().count() > crate::messaging::MAX_MESSAGE_BODY_CHARS
    {
        return Err(AppError::ValidationError);
    }
    crate::text_validation::reject_nul_byte(&body.body)?;
    let sender_kind = if claims.role == "secretary" {
        "secretary"
    } else {
        "practitioner"
    };

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Conversation du cabinet uniquement (RLS + garde explicite), hors fils
    // cliniques pour un secrétaire (§07 §4.1) et hors fil de support
    // admin↔plateforme pour tout rôle non-admin (#4843).
    // R10 (#5715) : pour une secrétaire, cloisonnement au secrétariat rattaché
    // au(x) praticien(s) suivant le patient — même EXISTS que list_cabinet_conversations,
    // sinon accès direct par :id contourne le filtre appliqué sur la liste.
    let conv_row = sqlx::query(
        "SELECT patient_account_id FROM conversation WHERE id = $1 AND cabinet_id = $2 \
         AND (scope != 'clinical' OR $3 != 'secretary') \
         AND (scope != 'platform_support' OR $3 = 'admin') \
         AND ($3 != 'secretary' OR EXISTS ( \
             SELECT 1 FROM appointment a \
             JOIN provider pr ON pr.practitioner_id = a.practitioner_id \
             JOIN provider_secretariat ps ON ps.provider_id = pr.id \
             WHERE a.patient_id = conversation.patient_id \
               AND a.deleted_at IS NULL \
               AND ps.active = true \
               AND ps.secretariat_id = $4 \
         ))",
    )
    .bind(conversation_id)
    .bind(claims.cabinet_id)
    .bind(&claims.role)
    .bind(claims.secretariat_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;
    let patient_account_id: Option<Uuid> = conv_row
        .try_get("patient_account_id")
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(
        "INSERT INTO message \
         (cabinet_id, conversation_id, sender_kind, sender_id, \
          body_ciphertext, body_key_ref, triage_flag) \
         VALUES ($1, $2, $3, $4, $5, 'poc-stub', 'normal') \
         RETURNING id, created_at",
    )
    .bind(claims.cabinet_id)
    .bind(conversation_id)
    .bind(sender_kind)
    .bind(claims.sub)
    .bind(body.body.as_bytes())
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let message_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let created_at: chrono::DateTime<chrono::Utc> =
        row.try_get("created_at").map_err(|_| AppError::Internal)?;

    // Notifie le patient (#6259). Titre sans contenu du message (anti-PII).
    // Patient sans compte app (walk-in) : notification silencieusement
    // absente, même choix que `cabinet_quotes::send_cabinet_quote`.
    let mut push_target: Option<(uuid::Uuid, uuid::Uuid)> = None;
    if let Some(account_id) = patient_account_id {
        push_target = notify::notify_patient_account(
            &mut tx,
            account_id,
            "message_received",
            "Vous avez reçu un nouveau message",
            serde_json::json!({ "conversation_id": conversation_id, "type": "cabinet" }),
        )
        .await?;
    }

    tx.commit().await.map_err(|_| AppError::Internal)?;

    // Push temps réel/mobile APRÈS commit (pattern pharmacy/orders.rs) — le
    // retour du notify était jeté, aucun push ne partait (#6259 incomplet).
    if let Some((app_user_id, notification_id)) = push_target {
        dispatcher.enqueue_push_notification(app_user_id, notification_id);
    }

    // Temps réel : notifie le patient abonné au fil — #3238.
    let channel = format!("conversation:{conversation_id}");
    hub.publish_named(
        &channel,
        serde_json::json!({
            "channel": channel,
            "event": "message_created",
            "data": { "message_id": message_id, "sender_kind": sender_kind }
        })
        .to_string(),
    );

    Ok((
        StatusCode::CREATED,
        Json(SendCabinetMessageResponse {
            message_id,
            id: message_id,
            body: body.body,
            sender: sender_kind.to_string(),
            sender_kind: sender_kind.to_string(),
            created_at: created_at.to_rfc3339(),
            read_at: None,
        }),
    ))
}

// ── POST /v1/cabinet/conversations/:id/read ──────────────────────────────────

/// `POST /v1/cabinet/conversations/:id/read` — marque les messages patient du
/// fil comme lus par le cabinet (#3238). Publie `read` sur le canal WS
/// `conversation:<id>` (double coche côté patient). Conversation hors tenant → 404.
pub async fn mark_cabinet_conversation_read(
    State(state): State<AppState>,
    axum::Extension(hub): axum::Extension<std::sync::Arc<crate::realtime::WsHub>>,
    claims: ProSecretaryPlusClaims,
    Path(conversation_id): Path<Uuid>,
) -> Result<StatusCode, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Conversation du cabinet, hors fils cliniques pour un secrétaire (§07 §4.1)
    // et hors fil de support admin↔plateforme pour tout rôle non-admin (#4843).
    // R10 (#5715) : pour une secrétaire, cloisonnement au secrétariat rattaché
    // au(x) praticien(s) suivant le patient — même EXISTS que list_cabinet_conversations,
    // sinon accès direct par :id contourne le filtre appliqué sur la liste.
    sqlx::query(
        "SELECT 1 FROM conversation WHERE id = $1 AND cabinet_id = $2 \
         AND (scope != 'clinical' OR $3 != 'secretary') \
         AND (scope != 'platform_support' OR $3 = 'admin') \
         AND ($3 != 'secretary' OR EXISTS ( \
             SELECT 1 FROM appointment a \
             JOIN provider pr ON pr.practitioner_id = a.practitioner_id \
             JOIN provider_secretariat ps ON ps.provider_id = pr.id \
             WHERE a.patient_id = conversation.patient_id \
               AND a.deleted_at IS NULL \
               AND ps.active = true \
               AND ps.secretariat_id = $4 \
         ))",
    )
    .bind(conversation_id)
    .bind(claims.cabinet_id)
    .bind(&claims.role)
    .bind(claims.secretariat_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    sqlx::query(
        "UPDATE message SET read_at = now() \
         WHERE conversation_id = $1 AND cabinet_id = $2 \
           AND sender_kind = 'patient' AND read_at IS NULL",
    )
    .bind(conversation_id)
    .bind(claims.cabinet_id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let channel = format!("conversation:{conversation_id}");
    hub.publish_named(
        &channel,
        serde_json::json!({
            "channel": channel,
            "event": "read",
            "data": { "conversation_id": conversation_id, "by": "cabinet" }
        })
        .to_string(),
    );

    Ok(StatusCode::NO_CONTENT)
}
