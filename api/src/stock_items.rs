//! Handlers inventaire cabinet (#4144), sur `stock_item`/`stock_movement`
//! (migration 0192, #4143) :
//! - `GET/POST /v1/cabinet/stock-items`
//! - `GET/POST /v1/cabinet/stock-items/:id/movements`
//!
//! `ProSecretaryPlusClaims` (secretary/practitioner/admin/manager) : la
//! gestion d'inventaire est une tâche opérationnelle du cabinet, pas une
//! décision clinique — même pattern que `sterilization.rs`.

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
    stock_locations::{adjust_location_quantity, ensure_main_location},
    AppState,
};

const VALID_REASONS: [&str; 4] = ["reception", "consumption", "adjustment", "peremption"];

/// Plafonds de longueur (#8538) : `reference`/`label`/`unit` ne bornaient que
/// le vide, jamais le haut — un libellé ou une unité de 100 000 caractères
/// passaient en 201 et repartaient intégralement sur `GET
/// /v1/cabinet/stock-items`, alourdissant chaque ouverture de
/// `/stock-inventory`/`/stock`. Même bornes que l'import CSV sur ces mêmes
/// colonnes (`stock_import.rs::MAX_REFERENCE_LEN`/`MAX_LABEL_LEN`) ; `unit`
/// est une unité de mesure (`u`, `boîte`, `mL`), toujours très courte.
const MAX_STOCK_ITEM_REFERENCE_LEN: usize = 100;
const MAX_STOCK_ITEM_LABEL_LEN: usize = 500;
const MAX_STOCK_ITEM_UNIT_LEN: usize = 20;

/// Même borne que l'import CSV (`stock_import::MAX_IMPORT_QUANTITY`, #7453) :
/// sans plafond, un `delta` aberrant (ex. 2 000 000 000) était accepté et
/// portait `quantity_on_hand` à une valeur tout aussi aberrante, faussant
/// durablement les seuils d'alerte et la valorisation du stock (#7552).
const MAX_STOCK_MOVEMENT_DELTA: i32 = 100_000;

// ── GET/POST /v1/cabinet/stock-items ─────────────────────────────────────────

/// Un article d'inventaire cabinet.
#[derive(Serialize)]
pub struct StockItemDto {
    pub id: Uuid,
    pub reference: String,
    pub label: String,
    pub unit: String,
    pub quantity_on_hand: i32,
    pub alert_threshold: Option<i32>,
}

/// Query de `GET /v1/cabinet/stock-items`.
#[derive(Deserialize)]
pub struct ListStockItemsQuery {
    /// `limit` (défaut 200, max 500) et `offset` bornent le résultat (#8930 :
    /// avant, l'endpoint renvoyait tout l'inventaire du cabinet, sans aucune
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

/// `GET /v1/cabinet/stock-items[?limit=&offset=]` — liste les articles du
/// cabinet, par référence.
///
/// `limit`/`offset` bornent le résultat ; `?page`/`?per_page`/`?perPage`/
/// `?pageSize` sont refusés explicitement (`400 unsupported_pagination_param`,
/// #8930 : avant, aucun extracteur de pagination n'existait et l'endpoint
/// rendait systématiquement l'inventaire entier, quels que soient les
/// paramètres fournis).
pub async fn list_stock_items(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Query(params): Query<ListStockItemsQuery>,
) -> Result<Json<Vec<StockItemDto>>, AppError> {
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

    let rows = sqlx::query(
        "SELECT id, reference, label, unit, quantity_on_hand, alert_threshold \
         FROM stock_item \
         WHERE cabinet_id = $1 \
         ORDER BY reference \
         LIMIT $2 OFFSET $3",
    )
    .bind(claims.cabinet_id)
    .bind(limit)
    .bind(offset)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let mut items = Vec::with_capacity(rows.len());
    for row in &rows {
        items.push(StockItemDto {
            id: row.try_get("id").map_err(|_| AppError::Internal)?,
            reference: row.try_get("reference").map_err(|_| AppError::Internal)?,
            label: row.try_get("label").map_err(|_| AppError::Internal)?,
            unit: row.try_get("unit").map_err(|_| AppError::Internal)?,
            quantity_on_hand: row
                .try_get("quantity_on_hand")
                .map_err(|_| AppError::Internal)?,
            alert_threshold: row
                .try_get("alert_threshold")
                .map_err(|_| AppError::Internal)?,
        });
    }

    Ok(Json(items))
}

/// Body de `POST /v1/cabinet/stock-items`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreateStockItemBody {
    pub reference: String,
    pub label: String,
    pub unit: String,
    pub alert_threshold: Option<i32>,
}

/// Réponse de `POST /v1/cabinet/stock-items`.
#[derive(Serialize)]
pub struct CreateStockItemResponse {
    pub item_id: Uuid,
}

/// `POST /v1/cabinet/stock-items` — crée un article, `quantity_on_hand`
/// démarre à 0 (alimenté ensuite par des mouvements de réception).
///
/// `reference`/`label`/`unit` non vides, ou au-delà de
/// `MAX_STOCK_ITEM_REFERENCE_LEN`/`MAX_STOCK_ITEM_LABEL_LEN`/
/// `MAX_STOCK_ITEM_UNIT_LEN` → 422 (#8538). `reference` déjà utilisée dans ce
/// cabinet → `409 stock_reference_already_used` (index unique `(cabinet_id,
/// reference)`, migration 0192). `alert_threshold` négatif → 422 (#9187 —
/// c'est un point de réappro, donc une quantité ; négatif rend la condition
/// d'alerte `quantity_on_hand <= alert_threshold` infalsifiable puisque
/// `quantity_on_hand` ne descend jamais sous 0).
pub async fn create_stock_item(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Json(body): Json<CreateStockItemBody>,
) -> Result<(StatusCode, Json<CreateStockItemResponse>), AppError> {
    if body.reference.trim().is_empty()
        || body.label.trim().is_empty()
        || body.unit.trim().is_empty()
        || body.alert_threshold.is_some_and(|t| t < 0)
    {
        return Err(AppError::ValidationError);
    }
    // #4600 : NUL byte non filtré → bind Postgres échoue, masqué en 500.
    crate::text_validation::reject_nul_byte(&body.reference)?;
    crate::text_validation::reject_nul_byte(&body.label)?;
    crate::text_validation::reject_nul_byte(&body.unit)?;
    crate::text_validation::validate_max_len(&body.reference, MAX_STOCK_ITEM_REFERENCE_LEN)?;
    crate::text_validation::validate_max_len(&body.label, MAX_STOCK_ITEM_LABEL_LEN)?;
    crate::text_validation::validate_max_len(&body.unit, MAX_STOCK_ITEM_UNIT_LEN)?;

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(
        "INSERT INTO stock_item (cabinet_id, reference, label, unit, alert_threshold) \
         VALUES ($1, $2, $3, $4, $5) \
         RETURNING id",
    )
    .bind(claims.cabinet_id)
    .bind(body.reference.trim())
    .bind(body.label.trim())
    .bind(body.unit.trim())
    .bind(body.alert_threshold)
    .fetch_one(&mut *tx)
    .await
    .map_err(|e| match &e {
        sqlx::Error::Database(db) if db.code().as_deref() == Some("23505") => {
            AppError::StockReferenceAlreadyUsed
        }
        _ => AppError::Internal,
    })?;

    let item_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        item_id = %item_id,
        "stock item created"
    );

    Ok((
        StatusCode::CREATED,
        Json(CreateStockItemResponse { item_id }),
    ))
}

// ── POST /v1/cabinet/stock-items/:id/movements ───────────────────────────────

/// Body de `POST /v1/cabinet/stock-items/:id/movements`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AddStockMovementBody {
    pub delta: i32,
    pub reason: String,
    pub expiry_date: Option<String>,
    pub consultation_act_id: Option<Uuid>,
}

/// Réponse de `POST /v1/cabinet/stock-items/:id/movements`.
#[derive(Serialize)]
pub struct AddStockMovementResponse {
    pub movement_id: Uuid,
    pub quantity_on_hand: i32,
}

/// `POST /v1/cabinet/stock-items/:id/movements` — réception, consommation,
/// ajustement ou péremption manuelle ; met à jour `quantity_on_hand` de
/// façon atomique dans la même transaction que l'insertion du mouvement.
/// Répercute aussi le `delta` sur la localisation principale du cabinet
/// (`stock_locations::adjust_location_quantity`, #7451) — aucune
/// localisation n'étant choisie côté saisie manuelle — pour garder
/// `sum(stock_item_location.quantity) == stock_item.quantity_on_hand`, même
/// invariant que l'import CSV et le décrément automatique.
///
/// Article inexistant/hors tenant → 404. `delta` non nul, `abs(delta) <=
/// MAX_STOCK_MOVEMENT_DELTA` (même borne que l'import CSV, #7453) et
/// `reason` ∈ `VALID_REASONS` → 422 sinon. Signe de `delta` incohérent avec `reason`
/// (`reception` négatif, `consumption`/`peremption` positif) → 422
/// (#4479 — `adjustment` reste libre dans les deux sens).
/// `quantity_on_hand + delta < 0` → 422
/// `insufficient_stock` (#4341 — un inventaire physique n'est jamais
/// négatif ; ligne verrouillée `FOR UPDATE` le temps de la transaction,
/// anti-course avec un mouvement concurrent). `consultation_act_id` (si
/// fourni) doit exister dans ce cabinet → 404 sinon (FK composite (id,
/// cabinet_id), migration 0192 — pré-vérifié pour ne pas laisser remonter
/// la contrainte en 500, cf. précédent `sterilization.rs`).
pub async fn add_stock_movement(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Path(item_id): Path<Uuid>,
    Json(body): Json<AddStockMovementBody>,
) -> Result<(StatusCode, Json<AddStockMovementResponse>), AppError> {
    if body.delta == 0
        || !(-MAX_STOCK_MOVEMENT_DELTA..=MAX_STOCK_MOVEMENT_DELTA).contains(&body.delta)
        || !VALID_REASONS.contains(&body.reason.as_str())
    {
        return Err(AppError::ValidationError);
    }
    // #4479 : le signe de delta portait le sens réel du mouvement, mais
    // rien ne le couplait au reason déclaré — une "consumption" positive
    // gonflait le stock, une "reception" négative le vidait. reception =
    // entrée (delta > 0) ; consumption/peremption = sortie (delta < 0).
    // adjustment reste libre dans les deux sens (correction manuelle).
    match body.reason.as_str() {
        "reception" if body.delta < 0 => return Err(AppError::ValidationError),
        "consumption" | "peremption" if body.delta > 0 => return Err(AppError::ValidationError),
        _ => {}
    }
    let expiry_date = body
        .expiry_date
        .as_deref()
        .map(|s| chrono::NaiveDate::parse_from_str(s, "%Y-%m-%d"))
        .transpose()
        .map_err(|_| AppError::ValidationError)?;

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // #4341 : FOR UPDATE verrouille la ligne pour la duree de la transaction
    // - anti-course avec un mouvement concurrent sur le meme article - et
    // recupere la quantite courante pour la borne basse ci-dessous.
    let item_row = sqlx::query(
        "SELECT quantity_on_hand FROM stock_item WHERE id = $1 AND cabinet_id = $2 FOR UPDATE",
    )
    .bind(item_id)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    let Some(item_row) = item_row else {
        return Err(AppError::NotFound);
    };
    let current_quantity: i32 = item_row
        .try_get("quantity_on_hand")
        .map_err(|_| AppError::Internal)?;
    // Un inventaire physique n'est jamais negatif - un mouvement qui ferait
    // passer le stock sous 0 est refuse plutot que de persister une donnee
    // fausse (meme esprit que l'anti-sur-encaissement #4311).
    // #7453 : `current_quantity + body.delta` en `i32` non protege s'enroulait
    // vers le negatif quand `current_quantity` etait deja proche de `i32::MAX`
    // (donnee corrompue par un import CSV sans borne haute), et le garde-fou
    // ci-dessous l'attrapait alors par accident, rendant "stock insuffisant"
    // sur une reception qui ne fait qu'ajouter une unite. `checked_add`
    // distingue le vrai depassement de capacite du sous-stock reel.
    let Some(new_quantity) = current_quantity.checked_add(body.delta) else {
        return Err(AppError::ValidationError);
    };
    if new_quantity < 0 {
        return Err(AppError::InsufficientStock);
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
        "INSERT INTO stock_movement \
         (cabinet_id, stock_item_id, delta, reason, expiry_date, consultation_act_id) \
         VALUES ($1, $2, $3, $4, $5, $6) \
         RETURNING id",
    )
    .bind(claims.cabinet_id)
    .bind(item_id)
    .bind(body.delta)
    .bind(&body.reason)
    .bind(expiry_date)
    .bind(body.consultation_act_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let movement_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;

    let updated = sqlx::query(
        "UPDATE stock_item SET quantity_on_hand = quantity_on_hand + $1 \
         WHERE id = $2 AND cabinet_id = $3 \
         RETURNING quantity_on_hand",
    )
    .bind(body.delta)
    .bind(item_id)
    .bind(claims.cabinet_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let quantity_on_hand: i32 = updated
        .try_get("quantity_on_hand")
        .map_err(|_| AppError::Internal)?;

    // #7451 : le mouvement manuel doit alimenter le registre par salle comme
    // les deux autres chemins d'écriture (`stock_import.rs`,
    // `consultation_act_stock.rs`), sous peine de faire diverger
    // `quantity_on_hand` de la somme des `stock_item_location.quantity` —
    // aucune localisation n'étant choisie depuis l'écran Inventaire, la
    // localisation principale (auto-créée si besoin) reçoit le mouvement.
    let main_location_id = ensure_main_location(&mut tx, claims.cabinet_id).await?;
    adjust_location_quantity(
        &mut tx,
        claims.cabinet_id,
        item_id,
        main_location_id,
        body.delta,
    )
    .await?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        item_id = %item_id,
        movement_id = %movement_id,
        delta = body.delta,
        reason = %body.reason,
        quantity_on_hand,
        "stock movement added"
    );

    Ok((
        StatusCode::CREATED,
        Json(AddStockMovementResponse {
            movement_id,
            quantity_on_hand,
        }),
    ))
}

// ── GET /v1/cabinet/stock-items/:id/movements ────────────────────────────────

/// Un mouvement de stock (réception, consommation, ajustement, péremption).
#[derive(Serialize)]
pub struct StockMovementDto {
    pub id: Uuid,
    pub delta: i32,
    pub reason: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub expiry_date: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub consultation_act_id: Option<Uuid>,
    pub created_at: String,
}

/// `GET /v1/cabinet/stock-items/:id/movements` — liste les mouvements d'un
/// article, du plus récent au plus ancien (#4832 : le ledger était
/// write-only, aucun endpoint ne relisait `expiry_date`/`consultation_act_id`
/// — même défaut déjà corrigé pour le registre de stérilisation, cf.
/// `sterilization.rs` `list_sterilized_pouches`, #4354).
///
/// Article inexistant/hors tenant → 404.
pub async fn list_stock_movements(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Path(item_id): Path<Uuid>,
) -> Result<Json<Vec<StockMovementDto>>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let item_exists = sqlx::query("SELECT 1 FROM stock_item WHERE id = $1 AND cabinet_id = $2")
        .bind(item_id)
        .bind(claims.cabinet_id)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
    if item_exists.is_none() {
        return Err(AppError::NotFound);
    }

    let rows = sqlx::query(
        "SELECT id, delta, reason, expiry_date, consultation_act_id, created_at \
         FROM stock_movement \
         WHERE stock_item_id = $1 AND cabinet_id = $2 \
         ORDER BY created_at DESC",
    )
    .bind(item_id)
    .bind(claims.cabinet_id)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let movements = rows
        .into_iter()
        .map(|row| {
            let expiry_date: Option<chrono::NaiveDate> =
                row.try_get("expiry_date").map_err(|_| AppError::Internal)?;
            let created_at: chrono::DateTime<chrono::Utc> =
                row.try_get("created_at").map_err(|_| AppError::Internal)?;
            Ok(StockMovementDto {
                id: row.try_get("id").map_err(|_| AppError::Internal)?,
                delta: row.try_get("delta").map_err(|_| AppError::Internal)?,
                reason: row.try_get("reason").map_err(|_| AppError::Internal)?,
                expiry_date: expiry_date.map(|d| d.to_string()),
                consultation_act_id: row
                    .try_get("consultation_act_id")
                    .map_err(|_| AppError::Internal)?,
                created_at: created_at.to_rfc3339(),
            })
        })
        .collect::<Result<Vec<_>, AppError>>()?;

    Ok(Json(movements))
}
