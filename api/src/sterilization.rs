//! Handlers traçabilité stérilisation (#4138), sur `sterilization_cycle`/
//! `sterilized_pouch` (migration 0190, #4137) :
//! - `GET/POST /v1/cabinet/sterilization-cycles`
//! - `GET/POST /v1/cabinet/sterilization-cycles/:id/pouches` (#4354 : le GET
//!   manquait — la traçabilité était write-only, jamais relisible)
//!
//! `ProSecretaryPlusClaims` (secretary/practitioner/admin/manager) : la
//! traçabilité de stérilisation est une tâche opérationnelle du cabinet,
//! pas une décision clinique — même pattern que
//! `cabinet_cash_register.rs`, pas de garde relation-de-soin.

use axum::{
    extract::{Path, Query, State},
    http::StatusCode,
    Json,
};
use serde::{Deserialize, Serialize};
use sqlx::Row;
use uuid::Uuid;

use crate::{
    auth::{AppError, ProSecretaryPlusClaims},
    AppState,
};

const VALID_TEST_KINDS: [&str; 2] = ["bowie_dick", "helix"];
const VALID_STATUSES: [&str; 2] = ["conforme", "non_conforme"];

/// Longueur max (en caractères) des champs texte libres du cycle — pas de
/// borne auparavant, un `autoclave_ref`/`test_result` de plusieurs milliers
/// de caractères était accepté (#7047).
const MAX_AUTOCLAVE_REF_LEN: usize = 100;
const MAX_TEST_RESULT_LEN: usize = 500;

/// Longueur max (en caractères) du code d'un sachet (#7253 : aucune borne
/// auparavant — un code de plusieurs milliers de caractères était accepté
/// et produisait une étiquette sans QR, cf. `sterilization_labels.rs`).
const MAX_POUCH_CODE_LEN: usize = 100;

/// Quand `test_result` est l'un de ces verdicts explicites, `status` doit
/// s'accorder avec lui — sinon rien n'empêchait un `test_result:"echec"`
/// d'être enregistré comme cycle `status:"conforme"` (#7047). Les autres
/// valeurs de `test_result` restent une note libre (ex. "virage complet"),
/// le champ n'est pas un énuméré fermé.
const RESULT_REQUIRED_STATUS: [(&str, &str); 3] = [
    ("conforme", "conforme"),
    ("non_conforme", "non_conforme"),
    ("echec", "non_conforme"),
];

/// Normalise `test_result` pour la comparaison contre
/// [`RESULT_REQUIRED_STATUS`] (#8848) : minuscules, diacritiques français
/// repliés (`échec` → `echec`) et espaces repliés en `_` (`non conforme` →
/// `non_conforme`) — sinon ces deux écritures, pourtant les plus naturelles
/// pour un francophone, contournaient le garde-fou #7047.
fn normalize_test_result(s: &str) -> String {
    s.to_lowercase()
        .chars()
        .map(|c| match c {
            'à' | 'â' | 'ä' => 'a',
            'é' | 'è' | 'ê' | 'ë' => 'e',
            'î' | 'ï' => 'i',
            'ô' | 'ö' => 'o',
            'ù' | 'û' | 'ü' => 'u',
            'ç' => 'c',
            'ñ' => 'n',
            c if c.is_whitespace() => '_',
            c => c,
        })
        .collect::<String>()
        .split('_')
        .filter(|part| !part.is_empty())
        .collect::<Vec<_>>()
        .join("_")
}

// ── GET/POST /v1/cabinet/sterilization-cycles ────────────────────────────────

/// Un cycle de stérilisation.
#[derive(Serialize)]
pub struct SterilizationCycleDto {
    pub id: Uuid,
    pub autoclave_ref: String,
    pub cycle_number: i32,
    pub started_at: String,
    pub test_kind: String,
    pub test_result: String,
    pub status: String,
}

/// Query de `GET /v1/cabinet/sterilization-cycles`.
#[derive(Deserialize)]
pub struct ListSterilizationCyclesQuery {
    pub status: Option<String>,
    /// `limit` (défaut 200, max 500) et `offset` bornent le résultat (#8930 :
    /// avant, l'endpoint renvoyait tous les cycles du cabinet, sans aucune
    /// borne). Même doctrine que `cabinet_tasks::ListCabinetTasksQuery`
    /// (#8919).
    pub limit: Option<i64>,
    pub offset: Option<i64>,
    /// Capté uniquement pour rejeter explicitement `?page` (#8930).
    pub page: Option<String>,
    /// Idem pour `?per_page` (#8930).
    pub per_page: Option<String>,
    /// Idem pour `?perPage` (#8930).
    #[serde(rename = "perPage")]
    pub per_page_camel: Option<String>,
    /// Idem pour `?pageSize` (#8930).
    #[serde(rename = "pageSize")]
    pub page_size: Option<String>,
}

/// `GET /v1/cabinet/sterilization-cycles[?status=]` — liste les cycles du
/// cabinet, du plus récent au plus ancien.
///
/// `?status=` (#8920, propagation de la doctrine #8884) : valeur hors de
/// [`VALID_STATUSES`] → `422`, sinon restreint la liste à ce statut.
///
/// `limit`/`offset` bornent le résultat ; `?page`/`?per_page`/`?perPage`/
/// `?pageSize` sont refusés explicitement (`400 unsupported_pagination_param`,
/// #8930 : #8920 avait propagé `?status=` à cet endpoint sans appliquer la
/// doctrine jumelle de pagination).
pub async fn list_sterilization_cycles(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Query(params): Query<ListSterilizationCyclesQuery>,
) -> Result<Json<Vec<SterilizationCycleDto>>, AppError> {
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
        if !VALID_STATUSES.contains(&status.as_str()) {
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

    let rows = sqlx::query(
        "SELECT id, autoclave_ref, cycle_number, started_at, test_kind, test_result, status \
         FROM sterilization_cycle \
         WHERE cabinet_id = $1 \
           AND ($2::text IS NULL OR status = $2) \
         ORDER BY started_at DESC \
         LIMIT $3 OFFSET $4",
    )
    .bind(claims.cabinet_id)
    .bind(params.status.as_deref())
    .bind(limit)
    .bind(offset)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let mut cycles = Vec::with_capacity(rows.len());
    for row in &rows {
        let started_at: chrono::DateTime<chrono::Utc> =
            row.try_get("started_at").map_err(|_| AppError::Internal)?;
        cycles.push(SterilizationCycleDto {
            id: row.try_get("id").map_err(|_| AppError::Internal)?,
            autoclave_ref: row
                .try_get("autoclave_ref")
                .map_err(|_| AppError::Internal)?,
            cycle_number: row
                .try_get("cycle_number")
                .map_err(|_| AppError::Internal)?,
            started_at: started_at.to_rfc3339(),
            test_kind: row.try_get("test_kind").map_err(|_| AppError::Internal)?,
            test_result: row.try_get("test_result").map_err(|_| AppError::Internal)?,
            status: row.try_get("status").map_err(|_| AppError::Internal)?,
        });
    }

    Ok(Json(cycles))
}

/// Body de `POST /v1/cabinet/sterilization-cycles`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreateSterilizationCycleBody {
    pub autoclave_ref: String,
    pub cycle_number: i32,
    pub test_kind: String,
    pub test_result: String,
    pub status: String,
}

/// Réponse de `POST /v1/cabinet/sterilization-cycles`.
#[derive(Serialize)]
pub struct CreateSterilizationCycleResponse {
    pub cycle_id: Uuid,
}

/// `POST /v1/cabinet/sterilization-cycles` — enregistre un cycle
/// (conforme ou non — la traçabilité n'est jamais bloquante, un cycle
/// `non_conforme` doit pouvoir être tracé au même titre qu'un cycle
/// conforme, cf. #4138).
///
/// `autoclave_ref` non vide (≤ `MAX_AUTOCLAVE_REF_LEN`), `cycle_number > 0`,
/// `test_result` non vide (≤ `MAX_TEST_RESULT_LEN`), `test_kind` ∈
/// `VALID_TEST_KINDS`, `status` ∈ `VALID_STATUSES` → 422 sinon. Si
/// `test_result` est un verdict explicite (`conforme`/`non_conforme`/
/// `echec`), `status` doit s'accorder avec lui (#7047) → 422 sinon.
/// `(autoclave_ref, cycle_number)` déjà utilisé dans ce cabinet → `409
/// sterilization_cycle_number_already_used` (index unique `(cabinet_id,
/// autoclave_ref, cycle_number)`, migration 0202, #4489 — un cycle_number
/// pour un autoclave donné est un compteur physique unique, le registre de
/// traçabilité ne doit jamais contenir deux cycles homonymes).
pub async fn create_sterilization_cycle(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Json(body): Json<CreateSterilizationCycleBody>,
) -> Result<(StatusCode, Json<CreateSterilizationCycleResponse>), AppError> {
    let autoclave_ref = body.autoclave_ref.trim();
    let test_result = body.test_result.trim();
    if autoclave_ref.is_empty()
        || body.cycle_number <= 0
        || test_result.is_empty()
        || autoclave_ref.chars().count() > MAX_AUTOCLAVE_REF_LEN
        || test_result.chars().count() > MAX_TEST_RESULT_LEN
    {
        return Err(AppError::ValidationError);
    }
    if !VALID_TEST_KINDS.contains(&body.test_kind.as_str())
        || !VALID_STATUSES.contains(&body.status.as_str())
    {
        return Err(AppError::ValidationError);
    }
    // #7047 : `test_result` en "echec"/"conforme"/"non_conforme" doit
    // s'accorder avec `status` — sinon un test en échec pouvait être
    // enregistré comme cycle conforme. #8848 : `to_lowercase()` seul ne
    // repliait ni les diacritiques ("Échec" ≠ "echec") ni le séparateur
    // ("non conforme" ≠ "non_conforme") — la seule orthographe bloquée
    // était celle qu'un francophone n'écrit jamais.
    let normalized_result = normalize_test_result(test_result);
    if let Some(&(_, required_status)) = RESULT_REQUIRED_STATUS
        .iter()
        .find(|(result, _)| *result == normalized_result)
    {
        if body.status != required_status {
            return Err(AppError::ValidationError);
        }
    }
    // #4600 : NUL byte non filtré → bind Postgres échoue, masqué en 500.
    crate::text_validation::reject_nul_byte(&body.autoclave_ref)?;
    crate::text_validation::reject_nul_byte(&body.test_result)?;

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(
        "INSERT INTO sterilization_cycle \
         (cabinet_id, autoclave_ref, cycle_number, test_kind, test_result, status) \
         VALUES ($1, $2, $3, $4, $5, $6) \
         RETURNING id",
    )
    .bind(claims.cabinet_id)
    .bind(body.autoclave_ref.trim())
    .bind(body.cycle_number)
    .bind(&body.test_kind)
    .bind(body.test_result.trim())
    .bind(&body.status)
    .fetch_one(&mut *tx)
    .await
    .map_err(|e| match &e {
        sqlx::Error::Database(db) if db.code().as_deref() == Some("23505") => {
            AppError::SterilizationCycleNumberAlreadyUsed
        }
        _ => AppError::Internal,
    })?;

    let cycle_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        cycle_id = %cycle_id,
        status = %body.status,
        "sterilization cycle created"
    );

    Ok((
        StatusCode::CREATED,
        Json(CreateSterilizationCycleResponse { cycle_id }),
    ))
}

// ── POST /v1/cabinet/sterilization-cycles/:id/pouches ────────────────────────

/// Body de `POST /v1/cabinet/sterilization-cycles/:id/pouches`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AddPouchBody {
    pub code: String,
    pub consultation_act_id: Option<Uuid>,
}

/// Réponse de `POST /v1/cabinet/sterilization-cycles/:id/pouches`.
#[derive(Serialize)]
pub struct AddPouchResponse {
    pub pouch_id: Uuid,
}

/// `POST /v1/cabinet/sterilization-cycles/:id/pouches` — scan d'une
/// pochette (datamatrix/barcode), avec association optionnelle à l'acte
/// où elle a été utilisée.
///
/// Cycle inexistant/hors tenant → 404. `code` non vide et ≤
/// `MAX_POUCH_CODE_LEN` → 422 sinon.
/// Reste possible quel que soit `sterilization_cycle.status` (traçabilité
/// non bloquante, cf. #4138 — un cycle non conforme doit pouvoir être
/// documenté, pas seulement les cycles réussis).
/// `consultation_act_id` (si fourni) doit exister dans ce cabinet → 404
/// sinon (FK composite (id, cabinet_id), migration 0190 — pré-vérifié pour
/// ne pas laisser remonter la contrainte en 500, cf. précédent
/// `prescriptions.rs`).
/// `code` déjà scanné dans ce cabinet → `409 pouch_code_already_used`
/// (index unique `(cabinet_id, code)`, migration 0191, #4139).
pub async fn add_sterilized_pouch(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Path(cycle_id): Path<Uuid>,
    Json(body): Json<AddPouchBody>,
) -> Result<(StatusCode, Json<AddPouchResponse>), AppError> {
    if body.code.trim().is_empty() || body.code.chars().count() > MAX_POUCH_CODE_LEN {
        return Err(AppError::ValidationError);
    }
    // #4600/#4727 : NUL byte non filtré → bind Postgres échoue, masqué en 500.
    crate::text_validation::reject_nul_byte(&body.code)?;

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let cycle_exists =
        sqlx::query("SELECT 1 FROM sterilization_cycle WHERE id = $1 AND cabinet_id = $2")
            .bind(cycle_id)
            .bind(claims.cabinet_id)
            .fetch_optional(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;
    if cycle_exists.is_none() {
        return Err(AppError::NotFound);
    }

    if let Some(act_id) = body.consultation_act_id {
        let act_exists =
            sqlx::query("SELECT 1 FROM consultation_act WHERE id = $1 AND cabinet_id = $2")
                .bind(act_id)
                .bind(claims.cabinet_id)
                .fetch_optional(&mut *tx)
                .await
                .map_err(|_| AppError::Internal)?;
        if act_exists.is_none() {
            return Err(AppError::NotFound);
        }
    }

    let row = sqlx::query(
        "INSERT INTO sterilized_pouch (cabinet_id, cycle_id, code, consultation_act_id) \
         VALUES ($1, $2, $3, $4) \
         RETURNING id",
    )
    .bind(claims.cabinet_id)
    .bind(cycle_id)
    .bind(body.code.trim())
    .bind(body.consultation_act_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(|e| match &e {
        sqlx::Error::Database(db) if db.code().as_deref() == Some("23505") => {
            AppError::PouchCodeAlreadyUsed
        }
        _ => AppError::Internal,
    })?;

    let pouch_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        cycle_id = %cycle_id,
        pouch_id = %pouch_id,
        "sterilized pouch added"
    );

    Ok((StatusCode::CREATED, Json(AddPouchResponse { pouch_id })))
}

// ── GET /v1/cabinet/sterilization-cycles/:id/pouches ─────────────────────────

/// Une pochette stérilisée scannée.
#[derive(Serialize)]
pub struct SterilizedPouchDto {
    pub id: Uuid,
    pub code: String,
    pub consultation_act_id: Option<Uuid>,
    /// Patient sur lequel le sachet a été ouvert (scan `POST
    /// /v1/sterilization/pouches/:code/use`, migration 0269, #7181).
    pub patient_id: Option<Uuid>,
    pub consultation_id: Option<Uuid>,
    pub used_at: Option<String>,
    pub used_by: Option<Uuid>,
}

/// `GET /v1/cabinet/sterilization-cycles/:id/pouches` — liste les pochettes
/// scannées pour un cycle (#4354 : la donnée était write-only, aucun
/// endpoint ne la relisait, contrairement au but même du registre —
/// traçabilité lot ↔ patient ↔ acte, migration 0190). Expose aussi
/// `patient_id`/`consultation_id`/`used_at`/`used_by` (migration 0269,
/// #7181/#7244) : sans ça, un sachet ouvert sur un patient ressortait comme
/// neuf ici, rendant le rappel de lot impossible.
///
/// Cycle inexistant/hors tenant → 404.
pub async fn list_sterilized_pouches(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Path(cycle_id): Path<Uuid>,
) -> Result<Json<Vec<SterilizedPouchDto>>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let cycle_exists =
        sqlx::query("SELECT 1 FROM sterilization_cycle WHERE id = $1 AND cabinet_id = $2")
            .bind(cycle_id)
            .bind(claims.cabinet_id)
            .fetch_optional(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;
    if cycle_exists.is_none() {
        return Err(AppError::NotFound);
    }

    let rows = sqlx::query(
        "SELECT id, code, consultation_act_id, patient_id, consultation_id, used_at, used_by \
         FROM sterilized_pouch \
         WHERE cycle_id = $1 AND cabinet_id = $2 ORDER BY code",
    )
    .bind(cycle_id)
    .bind(claims.cabinet_id)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let pouches = rows
        .into_iter()
        .map(|row| {
            let used_at: Option<chrono::DateTime<chrono::Utc>> =
                row.try_get("used_at").map_err(|_| AppError::Internal)?;
            Ok(SterilizedPouchDto {
                id: row.try_get("id").map_err(|_| AppError::Internal)?,
                code: row.try_get("code").map_err(|_| AppError::Internal)?,
                consultation_act_id: row
                    .try_get("consultation_act_id")
                    .map_err(|_| AppError::Internal)?,
                patient_id: row.try_get("patient_id").map_err(|_| AppError::Internal)?,
                consultation_id: row
                    .try_get("consultation_id")
                    .map_err(|_| AppError::Internal)?,
                used_at: used_at.map(|dt| dt.to_rfc3339()),
                used_by: row.try_get("used_by").map_err(|_| AppError::Internal)?,
            })
        })
        .collect::<Result<Vec<_>, AppError>>()?;

    Ok(Json(pouches))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn normalize_test_result_folds_accents_and_separators() {
        assert_eq!(normalize_test_result("echec"), "echec");
        assert_eq!(normalize_test_result("ECHEC"), "echec");
        assert_eq!(normalize_test_result("Échec"), "echec");
        assert_eq!(normalize_test_result("échec"), "echec");
        assert_eq!(normalize_test_result("non_conforme"), "non_conforme");
        assert_eq!(normalize_test_result("non conforme"), "non_conforme");
        assert_eq!(normalize_test_result("Non conforme"), "non_conforme");
        assert_eq!(normalize_test_result("NON CONFORME"), "non_conforme");
        assert_eq!(normalize_test_result("  non   conforme  "), "non_conforme");
        assert_eq!(normalize_test_result("virage complet"), "virage_complet");
    }
}
