//! Handlers `/v1/cabinet/quotes` — suivi et création des devis côté cabinet
//! (praticien/secrétariat), doc12 §10.
//!
//! Extrait de `billing.rs` (refactor de taille, #4056 / CLAUDE.md plafond
//! 700 lignes) — module autonome, mêmes handlers/contrats, aucun changement
//! fonctionnel.

use axum::extract::{Extension, Path, Query, State};
use axum::http::StatusCode;
use axum::Json;
use serde::{Deserialize, Serialize};
use sqlx::Row;
use uuid::Uuid;

use crate::{
    auth::AppError, notify, patient_guardianship::aggregate_guardianship,
    quote_events::record_quote_event, AppState, JobDispatcher,
};

/// Valide un code dent ISO 3950 (notation FDI) : `<quadrant><dent>`,
/// quadrant 1-4 (dentition permanente, dents 1-8) ou 5-8 (temporaire, 1-5).
/// Même règle que `consultation_acts.rs::is_valid_fdi_tooth` (#4426) —
/// dupliquée ici faute de module de validation partagé pour une fonction
/// aussi courte (#7434 : la ligne de devis n'était pas validée du tout,
/// contrairement à l'acte de consultation).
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

/// Vérifie que le praticien appelant a eu au moins un `appointment` avec le
/// patient dans ce cabinet (403 sinon). Même garde §14 que
/// `treatment_plans.rs`/`prescriptions.rs`/`lab_work_orders.rs` (#8860 :
/// absente jusqu'ici sur la création de devis, seul frère clinique à ne pas
/// l'imposer). N'a de sens que pour un appelant `practitioner` — `secretary`/
/// `admin` n'ont pas de relation de soin possible et restent autorisés, même
/// pattern que `clinical.rs::list_patient_documents`. Appelant responsable du
/// 404 patient-inexistant en amont.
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

// ── POST /v1/cabinet/quotes ──────────────────────────────────────────────────

/// Un item du devis dans le body de création.
///
/// `ccam_code`/`tooth`/`amo_part_cents`/`amc_part_cents` alignent le contrat
/// avec `docs/12-api-reference.md` §16 (#4060) : avant, `QuoteItemInput`
/// n'exposait que `label`+`amount_cents` et ces champs étaient silencieusement
/// ignorés côté API bien que documentés.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct QuoteItemInput {
    pub label: String,
    pub amount_cents: i64,
    pub ccam_code: Option<String>,
    pub tooth: Option<String>,
    pub amo_part_cents: Option<i64>,
    pub amc_part_cents: Option<i64>,
}

/// Body de `POST /v1/cabinet/quotes`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct CreateCabinetQuoteBody {
    pub patient_id: Uuid,
    pub items: Vec<QuoteItemInput>,
    pub deposit_pct: Option<f64>,
}

/// Réponse de `POST /v1/cabinet/quotes`.
#[derive(Serialize)]
pub struct CreateCabinetQuoteResponse {
    pub quote_id: Uuid,
    pub total_amount_cents: i64,
}

/// Plafond métier réaliste (#3762) : sans borne haute, un `amount_cents`
/// débordant la précision de la colonne `numeric(12,2)` (quote/quote_item)
/// provoquait une erreur SQL avalée par `.map_err(|_| AppError::Internal)` →
/// 500 au lieu d'un 422 propre. 100 000 000 cents = 1 000 000,00 € par ligne,
/// largement suffisant pour un acte dentaire/médical le plus lourd.
pub(crate) const MAX_ITEM_AMOUNT_CENTS: i64 = 100_000_000;

/// Plafond métier réaliste (#7226) : le libellé d'une ligne de devis n'était
/// borné que sur le vide — un acte de 20 000 caractères passait en 201 et
/// ressortait tel quel, sans césure ni retour à la ligne, sur le PDF du
/// devis signé. Une désignation d'acte tient largement dans 500 caractères.
pub(crate) const MAX_QUOTE_ITEM_LABEL_LEN: usize = 500;

/// Plafond métier réaliste (#7745) : les bornes par champ (#7226, #3762) ne
/// bornaient jamais le NOMBRE de lignes — un devis de 2 000 items passait en
/// 201 et resservait tel quel à l'app patient (170 Ko, écran de 45 489 px).
/// Un devis cabinet réel tient dans quelques dizaines d'actes ; même plafond
/// que `pharmacy/stock.rs::MAX_STOCK_REQUEST_ITEMS` et
/// `prescriptions.rs::MAX_PRESCRIPTION_ITEMS`.
pub(crate) const MAX_QUOTE_ITEMS: usize = 200;

/// Valide les lignes d'un devis (partagé entre `create_cabinet_quote` et
/// `cabinet_quotes_patch::patch_cabinet_quote`, #4065) : non vide, borné à
/// `MAX_QUOTE_ITEMS` (#7745), `amount_cents` dans `]0, MAX_ITEM_AMOUNT_CENTS]`,
/// libellé non vide/blanc (#3770) et borné à `MAX_QUOTE_ITEM_LABEL_LEN`
/// (#7226), `amo_part_cents`/`amc_part_cents` non négatifs (#4060), leur
/// somme ne dépasse pas `amount_cents` (#4309) — sinon le reste à charge
/// patient (`amount_cents - amo_part - amc_part`) devient négatif — et
/// `tooth`, quand fourni, au format FDI (#7434, même règle que
/// `consultation_acts.rs`) : c'est cette valeur qui traverse jusqu'au bon de
/// travail prothétique puis au brief du cabinet (`tooth_fdi`) — et `label`/
/// `ccam_code` sans octet NUL (#8155, même défaut que #4600/#4727) : non
/// filtré, il échoue au `bind()` Postgres, masqué en 500 au lieu du 422
/// attendu.
pub(crate) fn validate_quote_items(items: &[QuoteItemInput]) -> Result<(), AppError> {
    if items.is_empty() || items.len() > MAX_QUOTE_ITEMS {
        return Err(AppError::ValidationError);
    }
    if items
        .iter()
        .any(|i| i.amount_cents <= 0 || i.amount_cents > MAX_ITEM_AMOUNT_CENTS)
    {
        return Err(AppError::ValidationError);
    }
    if items.iter().any(|i| i.label.trim().is_empty()) {
        return Err(AppError::ValidationError);
    }
    for item in items {
        crate::text_validation::reject_nul_byte(&item.label)?;
        crate::text_validation::validate_max_len(&item.label, MAX_QUOTE_ITEM_LABEL_LEN)?;
        if let Some(ccam_code) = &item.ccam_code {
            crate::text_validation::reject_nul_byte(ccam_code)?;
        }
    }
    if items
        .iter()
        .any(|i| i.amo_part_cents.is_some_and(|v| v < 0) || i.amc_part_cents.is_some_and(|v| v < 0))
    {
        return Err(AppError::ValidationError);
    }
    if items
        .iter()
        .any(|i| i.amo_part_cents.unwrap_or(0) + i.amc_part_cents.unwrap_or(0) > i.amount_cents)
    {
        return Err(AppError::ValidationError);
    }
    if items
        .iter()
        .any(|i| i.tooth.as_deref().is_some_and(|t| !is_valid_fdi_tooth(t)))
    {
        return Err(AppError::ValidationError);
    }
    Ok(())
}

/// Vérifie que chaque `ccam_code` fourni existe au référentiel `ccam_act`
/// (#7434, symétrique à `consultation_act_create.rs` #4412) — sans ce
/// contrôle, un code inconnu passait silencieusement jusqu'au devis signé,
/// référentiellement incohérent avec la cotation conventionnelle qu'il est
/// censé porter. Async (requiert la DB) donc séparée de `validate_quote_items`
/// (pure) — appelée après ouverture de la transaction par les deux appelants.
pub(crate) async fn validate_quote_items_ccam_codes(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    items: &[QuoteItemInput],
) -> Result<(), AppError> {
    for code in items.iter().filter_map(|i| i.ccam_code.as_deref()) {
        let code_exists = sqlx::query("SELECT 1 FROM ccam_act WHERE code = $1")
            .bind(code)
            .fetch_optional(&mut **tx)
            .await
            .map_err(|_| AppError::Internal)?;
        if code_exists.is_none() {
            return Err(AppError::ValidationError);
        }
    }
    Ok(())
}

/// `POST /v1/cabinet/quotes` — crée un devis (statut `draft`) avec ses lignes.
///
/// - `ProBillingClaims` (#8423) : même garde `permissions->>'billing'` que les
///   autres routes `/v1/cabinet/quotes` (`GET`, `send`, `remind`, `export`) —
///   `secretary`/`practitioner`/`admin` autorisés, patient → 403. Avant #8423,
///   `ProPractitionerClaims` excluait `secretary` alors que ce rôle gère déjà
///   tout le reste du cycle de vie du devis (lister, envoyer, relancer,
///   exporter).
/// - `cabinet_id` extrait du JWT.
/// - `items` vide, ou en nombre excédant `MAX_QUOTE_ITEMS` → 422 (#7745).
/// - `amount_cents` de chaque ligne doit être dans `]0, 100_000_000]` (1M€) → 422 sinon (#3762).
/// - `label` de chaque ligne ne doit pas être vide/blanc (trim), ni dépasser
///   `MAX_QUOTE_ITEM_LABEL_LEN` caractères → 422 sinon (#3770, #7226).
/// - `deposit_pct` doit être entre 0 et 100 si fourni → 422 sinon.
/// - `ccam_code`/`tooth`/`amo_part_cents`/`amc_part_cents` optionnels par ligne
///   (#4060) ; `amo_part_cents`/`amc_part_cents` négatifs → 422 ; `tooth` doit
///   être au format FDI si fourni → 422 sinon (#7434) ; `ccam_code`, si fourni,
///   doit exister au référentiel `ccam_act` → 422 sinon (#7434).
/// - `total_amount` calculé depuis les items (`sum(amount_cents) / 100`).
/// - Insert `quote` + N `quote_item` dans une transaction RLS-scopée.
/// - Retourne `201 { quote_id, total_amount_cents }`.
pub async fn create_cabinet_quote(
    State(state): State<AppState>,
    claims: crate::permissions::ProBillingClaims,
    Json(body): Json<CreateCabinetQuoteBody>,
) -> Result<(StatusCode, Json<CreateCabinetQuoteResponse>), AppError> {
    validate_quote_items(&body.items)?;
    if let Some(pct) = body.deposit_pct {
        if !(0.0..=100.0).contains(&pct) {
            return Err(AppError::ValidationError);
        }
    }

    let total_cents: i64 = body.items.iter().map(|i| i.amount_cents).sum();

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    // Scope RLS tenant.
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    validate_quote_items_ccam_codes(&mut tx, &body.items).await?;

    // Vérifie que le patient appartient au cabinet (RLS garantit le tenant),
    // récupère patient_account_id pour la résolution du responsable légal
    // (#4098, ci-dessous).
    let patient_row = sqlx::query(
        "SELECT patient_account_id FROM patient \
         WHERE id = $1 AND cabinet_id = $2 AND deleted_at IS NULL",
    )
    .bind(body.patient_id)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let Some(patient_row) = patient_row else {
        return Err(AppError::NotFound);
    };
    let patient_account_id: Option<Uuid> = patient_row
        .try_get("patient_account_id")
        .map_err(|_| AppError::Internal)?;

    // #8860 : garde §14 (relation de soin), absente jusqu'ici sur la création
    // de devis alors que ses frères cliniques (treatment-plans,
    // prescriptions, lab-work-orders, …) l'exigent tous. Ne s'applique qu'au
    // praticien appelant — `secretary`/`admin` n'ont pas de relation de soin
    // possible et peuvent créer un devis sans en avoir eu une.
    if claims.role == "practitioner" {
        ensure_care_relationship(&mut tx, body.patient_id, claims.cabinet_id, claims.sub).await?;
    }

    // Responsable légal (#4098) : si le bénéficiaire des soins a un compte
    // plateforme lié et qu'un tuteur actif lui est rattaché
    // (account_guardianship), le devis lui est aussi facturable — premier
    // tuteur trouvé s'il y en a plusieurs (aucun critère de priorité connu
    // pour en choisir un en particulier). NULL si pas de compte lié ou pas
    // de tuteur : comportement inchangé (facturé au bénéficiaire des soins).
    let billed_to_account_id = match patient_account_id {
        Some(account_id) => {
            let (guardians, _dependents) = aggregate_guardianship(&mut tx, account_id).await?;
            guardians.into_iter().next().map(|g| g.account_id)
        }
        None => None,
    };

    // Praticien émetteur (#6563) : résolu depuis le user_id JWT, `NULL` si le
    // créateur n'a pas de fiche `practitioner` (rôles admin/manager autorisés
    // par `ProPractitionerClaims` mais non cliniciens) — pas de 403, on ne
    // veut pas casser la création de devis par ces rôles.
    let practitioner_id: Option<Uuid> =
        sqlx::query("SELECT id FROM practitioner WHERE cabinet_id = $1 AND user_id = $2")
            .bind(claims.cabinet_id)
            .bind(claims.sub)
            .fetch_optional(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?
            .map(|row| row.try_get("id"))
            .transpose()
            .map_err(|_| AppError::Internal)?;

    // Insère le devis.
    let quote_row = sqlx::query(
        "INSERT INTO quote \
         (cabinet_id, patient_id, status, total_amount, currency, deposit_pct, \
          billed_to_account_id, practitioner_id) \
         VALUES ($1, $2, 'draft', $3::numeric / 100, 'EUR', $4, $5, $6) \
         RETURNING id",
    )
    .bind(claims.cabinet_id)
    .bind(body.patient_id)
    .bind(total_cents)
    .bind(body.deposit_pct)
    .bind(billed_to_account_id)
    .bind(practitioner_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let quote_id: Uuid = quote_row.try_get("id").map_err(|_| AppError::Internal)?;

    // Insère les lignes. ccam_code/tooth/amo_part/amc_part alignent l'INSERT
    // sur le contrat documenté (docs/12-api-reference.md §16, #4060) — avant,
    // seuls label+unit_amount étaient persistés.
    for item in &body.items {
        sqlx::query(
            "INSERT INTO quote_item \
             (cabinet_id, quote_id, label, unit_amount, ccam_code, tooth, amo_part, amc_part) \
             VALUES ($1, $2, $3, $4::numeric / 100, $5, $6, $7::numeric / 100, $8::numeric / 100)",
        )
        .bind(claims.cabinet_id)
        .bind(quote_id)
        .bind(&item.label)
        .bind(item.amount_cents)
        .bind(&item.ccam_code)
        .bind(&item.tooth)
        .bind(item.amo_part_cents)
        .bind(item.amc_part_cents)
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
    }

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        user_id = %claims.sub,
        cabinet_id = %claims.cabinet_id,
        quote_id = %quote_id,
        total_cents,
        "cabinet quote created"
    );

    Ok((
        StatusCode::CREATED,
        Json(CreateCabinetQuoteResponse {
            quote_id,
            total_amount_cents: total_cents,
        }),
    ))
}

// ---------------------------------------------------------------------------
// GET /v1/cabinet/quotes — suivi devis côté cabinet (doc12 §10)
// ---------------------------------------------------------------------------

#[derive(Deserialize)]
pub struct ListCabinetQuotesQuery {
    pub status: Option<String>,
    /// `limit` (défaut 200, max 500) et `offset` bornent le résultat (#3521 :
    /// avant, l'endpoint renvoyait tous les devis du cabinet en tableau nu).
    pub limit: Option<i64>,
    pub offset: Option<i64>,
    /// Capté uniquement pour rejeter explicitement `?page` (non supporté ici :
    /// pagination via `limit`/`offset`). Avant #3521 : ignoré silencieusement.
    pub page: Option<String>,
    /// Capté uniquement pour rejeter explicitement `?per_page` (#8830 : la
    /// garde #8816/#8822 n'avait été posée que sur
    /// `scheduling::CabinetAppointmentsQuery`, laissant cet endpoint renvoyer
    /// silencieusement la liste entière).
    pub per_page: Option<String>,
    /// Idem pour les variantes `?perPage` et `?pageSize` (#8830).
    #[serde(rename = "perPage")]
    pub per_page_camel: Option<String>,
    #[serde(rename = "pageSize")]
    pub page_size: Option<String>,
    /// `?overdue=true` (#4130) : ne garde que les devis `signed` dont le
    /// solde restant dû est positif ET sans activité de paiement récente
    /// (voir `OVERDUE_THRESHOLD_DAYS`). Implique `status = 'signed'` même si
    /// `?status=` n'est pas fourni.
    pub overdue: Option<bool>,
    /// `?patient_id=` : restreint la liste aux devis de ce patient (#4419/#4519 :
    /// avant, ce paramètre était capté mais jamais appliqué au SQL, renvoyant
    /// tous les devis du cabinet quelle que soit la valeur).
    pub patient_id: Option<Uuid>,
}

/// Délai (jours) au-delà duquel un devis `signed` sans activité de paiement
/// récente est considéré en impayé (#4130). Pas de mécanisme de
/// configuration par cabinet dans le schéma actuel — valeur fixe documentée
/// ici plutôt qu'inventer un canal de configuration non demandé par l'issue.
const OVERDUE_THRESHOLD_DAYS: i64 = 30;

/// Durée de validité d'un devis envoyé, en jours (#5597) : `quote` n'a pas de
/// colonne d'échéance, seulement `sent_at` (migration 0206, #4126). Comme
/// pour `OVERDUE_THRESHOLD_DAYS` ci-dessus, pas de mécanisme de configuration
/// par cabinet dans le schéma actuel — valeur fixe (convention usuelle d'un
/// devis dentaire) plutôt qu'inventer un canal de configuration non demandé
/// par l'issue. `expires_at = sent_at + QUOTE_VALIDITY_DAYS`, uniquement pour
/// les devis `sent` (les autres statuts n'ont pas d'échéance qui fasse sens).
///
/// `pub(crate)` : réutilisée par `reminders::fetch_sent_quotes` (#8535) pour
/// calculer la même échéance côté rappels patient.
pub(crate) const QUOTE_VALIDITY_DAYS: i64 = 30;

/// Un devis vu du cabinet. `total_amount` en **centimes** (conventions doc12 §1.7).
#[derive(Serialize)]
pub struct CabinetQuoteItem {
    pub id: Uuid,
    /// `'DEV-' || lpad(quote_seq, 4, '0')` (migration 0257, #6370) — référence
    /// lisible/prononçable, même pattern que `pharmacy_order.order_ref`
    /// (`CMD-0042`, migration 0245).
    pub quote_ref: String,
    pub patient_id: Option<Uuid>,
    pub patient_name: Option<String>,
    /// `provider.display_name` du praticien émetteur (#6563/#6764), `null`
    /// si le devis n'a pas de `practitioner_id` (créé avant la migration
    /// 0258, pas de backfill) ou si ce praticien n'a pas de fiche `provider`
    /// — même source que `billing::QuoteItem.practitioner_name` côté patient.
    pub practitioner_name: Option<String>,
    pub status: String,
    pub total_amount: i64,
    pub patient_share_cents: i64,
    pub created_at: String,
    /// `quote.signed_at` (#7100) : absent de la projection LISTE avant ce
    /// correctif alors que le détail (`CabinetQuoteDetail.signed_at`) l'a
    /// toujours exposé — le front affichait « Signé » nu au lieu de
    /// « Signé le JJ/MM » sur 100% des devis signés.
    pub signed_at: Option<String>,
    /// `sent_at + QUOTE_VALIDITY_DAYS`, `null` si le devis n'est pas `sent`
    /// ou n'a jamais été envoyé (#5597).
    pub expires_at: Option<String>,
    /// `quote.deposit_paid` (migration 0093, #5094) : acompte confirmé, sans
    /// changer `status` (qui reste `signed` — pas de statut back `paid`,
    /// cf. `VALID_QUOTE_STATUSES`). Le front dérive un statut `paid` distinct
    /// de `signed` à partir de ce booléen (doc12 §10, issue #5094).
    pub deposit_paid: bool,
    /// `quote.document_id` (#6952) : PDF du devis signé dans le coffre-fort
    /// (posé par `sign_quote`, migration 0264/#7046) — `null` avant signature.
    /// Condition du bouton « PDF » côté secrétariat, même contrat que
    /// `billing::QuoteDetail.document_id` côté patient.
    pub document_id: Option<Uuid>,
}

/// Valeurs valides de `quote.status` (CHECK, migration 0006). `cancelled`
/// n'en fait PAS partie côté back malgré `CabinetQuoteStatus.cancelled` côté
/// Flutter (incohérence préexistante, hors scope #4066).
///
/// `pub(crate)` : réutilisée par `cabinet_quotes_export::export_cabinet_quotes_csv`
/// (#4154) pour valider le même filtre `?status=`.
pub(crate) const VALID_QUOTE_STATUSES: [&str; 5] =
    ["draft", "sent", "signed", "refused", "expired"];

/// `GET /v1/cabinet/quotes` — liste les devis du cabinet courant.
///
/// Token pro requis (secretary, practitioner, admin, manager). `cabinet_id`
/// extrait du JWT, RLS scopée via `app.current_cabinet_id` (fail-closed).
/// `?page`/`?per_page`/`?perPage`/`?pageSize` sont refusés explicitement
/// (`400 unsupported_pagination_param`, #8830 : seul `?page` était rejeté,
/// les trois autres variantes renvoyaient silencieusement la liste entière).
/// Filtre optionnel `?status=`, doit être une valeur de `VALID_QUOTE_STATUSES`
/// sinon `400 invalid_status_filter` (#4066 : avant, une valeur hors énum
/// (ex. `pending`/`paid`, boutons factices côté web-console) passait telle
/// quelle en SQL et renvoyait silencieusement `[]`). Tri `created_at DESC`.
/// `ProBillingClaims` (#4081) : `403` supplémentaire si
/// `cabinet_membership.permissions->>'billing' = false` pour cet utilisateur,
/// même si son rôle autorise normalement l'accès (route billing pilote pour
/// la consommation du champ `permissions`, cf. `permissions.rs`).
///
/// `?overdue=true` (#4130) : solde restant dû = `patient_share_cents` (part
/// patient nette, AMO/AMC exclus — PAS `total_amount` brut, #5535 : un devis
/// 100% tiers-payant satisfaisait en permanence `brut > paiements` par
/// exactement `amo_part+amc_part` même reste-à-charge soldé) moins les
/// paiements `pending`/`paid` (même formule que `patient_detail::balance_due_cents`
/// et `cabinet_stats::outstanding_cents`) ; "sans activité de paiement
/// récente" = ni signature ni dernier paiement dans les
/// `OVERDUE_THRESHOLD_DAYS` derniers jours (un devis jamais payé se
/// rabat sur `signed_at`, seule date qui existe alors).
pub async fn list_cabinet_quotes(
    State(state): State<AppState>,
    claims: crate::permissions::ProBillingClaims,
    Query(params): Query<ListCabinetQuotesQuery>,
) -> Result<Json<Vec<CabinetQuoteItem>>, AppError> {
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
        if !VALID_QUOTE_STATUSES.contains(&status.as_str()) {
            return Err(AppError::InvalidQuoteStatusFilter);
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

    // `expires_at` (#5597) : QUOTE_VALIDITY_DAYS est une constante Rust fixe,
    // pas une valeur utilisateur — l'interpoler dans le SQL est sûr (même
    // pattern que OVERDUE_THRESHOLD_DAYS dans overdue_sql plus bas).
    let base_sql = format!(
        "SELECT q.id, ('DEV-' || lpad(q.quote_seq::text, 4, '0')) AS quote_ref, q.patient_id, \
                    trim(concat(p.first_name, ' ', p.last_name)) AS patient_name, \
                    practitioner_display_name(q.practitioner_id) AS practitioner_name, \
                    q.status, (q.total_amount * 100)::bigint AS amount_cents, \
                    (SELECT coalesce(sum((qi.qty * qi.unit_amount \
                        - coalesce(qi.amo_part, 0) - coalesce(qi.amc_part, 0)) * 100), 0)::bigint \
                     FROM quote_item qi WHERE qi.quote_id = q.id) AS patient_share_cents, \
                    q.created_at, q.signed_at, \
                    CASE WHEN q.status = 'sent' AND q.sent_at IS NOT NULL \
                         THEN q.sent_at + interval '{QUOTE_VALIDITY_DAYS} days' \
                         ELSE NULL END AS expires_at, \
                    q.deposit_paid, q.document_id \
             FROM quote q \
             LEFT JOIN patient p ON p.id = q.patient_id \
             WHERE q.cabinet_id = $1"
    );

    // Aucune valeur utilisateur interpolée : uniquement une clause fixe,
    // ajoutée ou non selon `overdue` (les $N restent liés via .bind()).
    let overdue_sql = if params.overdue == Some(true) {
        format!(
            " AND q.status = 'signed' \
              AND (SELECT coalesce(sum((qi.qty * qi.unit_amount \
                  - coalesce(qi.amo_part, 0) - coalesce(qi.amc_part, 0)) * 100), 0)::bigint \
                  FROM quote_item qi WHERE qi.quote_id = q.id) > COALESCE(( \
                  SELECT sum(amount * 100)::bigint FROM payment \
                  WHERE quote_id = q.id AND status IN ('pending', 'paid') \
              ), 0) \
              AND GREATEST(q.signed_at, COALESCE(( \
                  SELECT max(created_at) FROM payment \
                  WHERE quote_id = q.id AND status IN ('pending', 'paid') \
              ), q.signed_at)) < now() - interval '{OVERDUE_THRESHOLD_DAYS} days'"
        )
    } else {
        String::new()
    };

    // Clause `patient_id` (#4419/#4519) : bindée juste après `overdue_sql`,
    // avant `status` afin que les index `$N` restent simples à calculer pour
    // les deux branches ci-dessous.
    let patient_sql = if params.patient_id.is_some() {
        " AND q.patient_id = $2"
    } else {
        ""
    };

    let rows = match (params.patient_id, &params.status) {
        (Some(patient_id), Some(status)) => sqlx::query(&format!(
            "{base_sql}{overdue_sql}{patient_sql} AND q.status = $3 ORDER BY q.created_at DESC LIMIT $4 OFFSET $5"
        ))
        .bind(claims.cabinet_id)
        .bind(patient_id)
        .bind(status)
        .bind(limit)
        .bind(offset)
        .fetch_all(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?,
        (Some(patient_id), None) => sqlx::query(&format!(
            "{base_sql}{overdue_sql}{patient_sql} ORDER BY q.created_at DESC LIMIT $3 OFFSET $4"
        ))
        .bind(claims.cabinet_id)
        .bind(patient_id)
        .bind(limit)
        .bind(offset)
        .fetch_all(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?,
        (None, Some(status)) => sqlx::query(&format!(
            "{base_sql}{overdue_sql} AND q.status = $2 ORDER BY q.created_at DESC LIMIT $3 OFFSET $4"
        ))
        .bind(claims.cabinet_id)
        .bind(status)
        .bind(limit)
        .bind(offset)
        .fetch_all(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?,
        (None, None) => sqlx::query(&format!(
            "{base_sql}{overdue_sql} ORDER BY q.created_at DESC LIMIT $2 OFFSET $3"
        ))
        .bind(claims.cabinet_id)
        .bind(limit)
        .bind(offset)
        .fetch_all(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?,
    };

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let items = rows
        .into_iter()
        .map(|row| {
            let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
            let quote_ref: String = row.try_get("quote_ref").map_err(|_| AppError::Internal)?;
            let patient_id: Option<Uuid> =
                row.try_get("patient_id").map_err(|_| AppError::Internal)?;
            let patient_name: Option<String> = row
                .try_get("patient_name")
                .map_err(|_| AppError::Internal)?;
            let practitioner_name: Option<String> = row
                .try_get("practitioner_name")
                .map_err(|_| AppError::Internal)?;
            let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
            let amount_cents: i64 = row
                .try_get("amount_cents")
                .map_err(|_| AppError::Internal)?;
            let patient_share_cents: i64 = row
                .try_get("patient_share_cents")
                .map_err(|_| AppError::Internal)?;
            let created_at: chrono::DateTime<chrono::Utc> =
                row.try_get("created_at").map_err(|_| AppError::Internal)?;
            let signed_at: Option<chrono::DateTime<chrono::Utc>> =
                row.try_get("signed_at").map_err(|_| AppError::Internal)?;
            let expires_at: Option<chrono::DateTime<chrono::Utc>> =
                row.try_get("expires_at").map_err(|_| AppError::Internal)?;
            let deposit_paid: bool = row
                .try_get("deposit_paid")
                .map_err(|_| AppError::Internal)?;
            let document_id: Option<Uuid> =
                row.try_get("document_id").map_err(|_| AppError::Internal)?;
            Ok(CabinetQuoteItem {
                id,
                quote_ref,
                patient_id,
                patient_name: patient_name.filter(|n| !n.is_empty()),
                practitioner_name: practitioner_name.filter(|n| !n.is_empty()),
                status,
                total_amount: amount_cents,
                patient_share_cents,
                created_at: created_at.to_rfc3339(),
                signed_at: signed_at.map(|d| d.to_rfc3339()),
                expires_at: expires_at.map(|d| d.to_rfc3339()),
                deposit_paid,
                document_id,
            })
        })
        .collect::<Result<Vec<_>, AppError>>()?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        count = items.len(),
        "cabinet quotes listed"
    );

    Ok(Json(items))
}

// ---------------------------------------------------------------------------
// GET /v1/cabinet/quotes/:id — détail d'un devis côté cabinet (secrétariat+)
// ---------------------------------------------------------------------------

/// Une ligne de devis vue du cabinet. Montants en **centimes**.
///
/// Cloisonnement (R.4127-72) : on n'expose que le libellé administratif de
/// l'acte et les montants (aucun code CCAM ni numéro de dent, qui relèvent du
/// clinique et ne sont pas nécessaires au suivi financier du secrétariat).
/// `panier_sante` fait exception : c'est une classification de facturation
/// (RAC 0/modéré/libre), pas une donnée clinique — obligation conventionnelle
/// de présenter l'alternative RAC 0 dans le devis (#4055/#4056). `null` si la
/// ligne n'a pas de `ccam_code` ou si l'acte n'est pas encore classifié
/// (`ccam_act.panier_sante`, #4055 : catalogue partiel, cf. #4054).
/// `amo_share_cents`/`amc_share_cents` (#4063) : ventilation du reste à
/// charge, comme `patient_share_cents` déjà exposé — un montant de
/// remboursement n'est pas une donnée clinique, le cloisonnement ci-dessus ne
/// s'y applique pas.
#[derive(Serialize)]
pub struct CabinetQuoteLineItem {
    pub id: Uuid,
    pub label: String,
    pub total_amount: i64,
    pub patient_share_cents: i64,
    pub amo_share_cents: i64,
    pub amc_share_cents: i64,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub panier_sante: Option<String>,
}

/// Réponse de `GET /v1/cabinet/quotes/:id`. Montants en **centimes**.
#[derive(Serialize)]
pub struct CabinetQuoteDetail {
    pub id: Uuid,
    /// Voir `CabinetQuoteItem.quote_ref` (#6370).
    pub quote_ref: String,
    pub patient_id: Option<Uuid>,
    pub patient_name: Option<String>,
    /// Voir `CabinetQuoteItem.practitioner_name` (#6563/#6764).
    pub practitioner_name: Option<String>,
    pub status: String,
    pub total_amount: i64,
    pub patient_share_cents: i64,
    pub created_at: String,
    pub signed_at: Option<String>,
    /// `sent_at + QUOTE_VALIDITY_DAYS`, `null` si le devis n'est pas `sent`
    /// ou n'a jamais été envoyé (#5597).
    pub expires_at: Option<String>,
    pub items: Vec<CabinetQuoteLineItem>,
    /// Pourcentage d'acompte demandé à la création (0..100), `null` si aucun
    /// acompte imposé (#3761 : jamais exposé auparavant).
    pub deposit_pct: Option<f64>,
    /// Montant d'acompte minimum en centimes, dérivé de `deposit_pct`.
    pub deposit_amount_cents: Option<i64>,
    /// `quote.deposit_paid` (migration 0093, #5094) : voir `CabinetQuoteItem.deposit_paid`.
    pub deposit_paid: bool,
    /// Même définition que `?overdue=true` sur `GET /v1/cabinet/quotes`
    /// (#4130, `OVERDUE_THRESHOLD_DAYS`) : devis signé, solde restant dû
    /// positif, sans activité de paiement récente. Pilote l'affichage du
    /// bouton « Relancer le patient » (#7205).
    pub is_overdue: bool,
    /// Voir `CabinetQuoteItem.document_id` (#6952).
    pub document_id: Option<Uuid>,
}

/// `GET /v1/cabinet/quotes/:id` — détail d'un devis du cabinet courant.
///
/// Token pro requis (secretary, practitioner, admin, manager). `cabinet_id`
/// extrait du JWT, RLS scopée via `app.current_cabinet_id` (fail-closed).
/// `404` si le devis n'existe pas ou n'appartient pas au cabinet.
///
/// Pendant clairement identifié de `GET /v1/cabinet/quotes` : le détail patient
/// (`GET /v1/quotes/:id`) est réservé au token patient (403 pour un pro), d'où
/// la nécessité d'une route cabinet dédiée pour le secrétariat.
///
/// `ProBillingClaims` (#4081/#5729) : même garde `permissions->>'billing'`
/// que `list_cabinet_quotes` — sinon un membre à qui l'accès facturation a
/// été explicitement retiré peut contourner la LISTE en devinant/récupérant
/// l'UUID d'un devis ailleurs (fiche patient, notification, historique).
pub async fn get_cabinet_quote(
    State(state): State<AppState>,
    claims: crate::permissions::ProBillingClaims,
    Path(id): Path<Uuid>,
) -> Result<Json<CabinetQuoteDetail>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // `expires_at` (#5597) : QUOTE_VALIDITY_DAYS est une constante Rust fixe,
    // pas une valeur utilisateur — l'interpoler dans le SQL est sûr (même
    // pattern que dans list_cabinet_quotes ci-dessus).
    let quote_row = sqlx::query(&format!(
        "SELECT q.id, ('DEV-' || lpad(q.quote_seq::text, 4, '0')) AS quote_ref, q.patient_id, \
                trim(concat(p.first_name, ' ', p.last_name)) AS patient_name, \
                practitioner_display_name(q.practitioner_id) AS practitioner_name, \
                q.status, (q.total_amount * 100)::bigint AS amount_cents, \
                q.signed_at, q.created_at, q.deposit_pct::double precision AS deposit_pct, \
                q.deposit_paid, q.document_id, \
                CASE WHEN q.status = 'sent' AND q.sent_at IS NOT NULL \
                     THEN q.sent_at + interval '{QUOTE_VALIDITY_DAYS} days' \
                     ELSE NULL END AS expires_at, \
                COALESCE(q.status = 'signed' \
                 AND (SELECT coalesce(sum((qi.qty * qi.unit_amount \
                         - coalesce(qi.amo_part, 0) - coalesce(qi.amc_part, 0)) * 100), 0)::bigint \
                      FROM quote_item qi WHERE qi.quote_id = q.id) > COALESCE(( \
                      SELECT sum(amount * 100)::bigint FROM payment \
                      WHERE quote_id = q.id AND status IN ('pending', 'paid') \
                 ), 0) \
                 AND GREATEST(q.signed_at, COALESCE(( \
                      SELECT max(created_at) FROM payment \
                      WHERE quote_id = q.id AND status IN ('pending', 'paid') \
                 ), q.signed_at)) < now() - interval '{OVERDUE_THRESHOLD_DAYS} days', false) AS is_overdue \
         FROM quote q \
         LEFT JOIN patient p ON p.id = q.patient_id \
         WHERE q.id = $1 AND q.cabinet_id = $2 AND q.deleted_at IS NULL"
    ))
    .bind(id)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let item_rows = sqlx::query(
        "SELECT qi.id, qi.label, \
                (qi.qty * qi.unit_amount * 100)::bigint AS total_cents, \
                ((qi.qty * qi.unit_amount \
                  - coalesce(qi.amo_part, 0) - coalesce(qi.amc_part, 0)) * 100)::bigint \
                  AS patient_share_cents, \
                (coalesce(qi.amo_part, 0) * 100)::bigint AS amo_share_cents, \
                (coalesce(qi.amc_part, 0) * 100)::bigint AS amc_share_cents, \
                ca.panier_sante \
         FROM quote_item qi \
         LEFT JOIN ccam_act ca ON ca.code = qi.ccam_code \
         WHERE qi.quote_id = $1 \
         ORDER BY qi.id",
    )
    .bind(id)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let quote_ref: String = quote_row
        .try_get("quote_ref")
        .map_err(|_| AppError::Internal)?;
    let patient_id: Option<Uuid> = quote_row
        .try_get("patient_id")
        .map_err(|_| AppError::Internal)?;
    let patient_name: Option<String> = quote_row
        .try_get("patient_name")
        .map_err(|_| AppError::Internal)?;
    let practitioner_name: Option<String> = quote_row
        .try_get("practitioner_name")
        .map_err(|_| AppError::Internal)?;
    let status: String = quote_row
        .try_get("status")
        .map_err(|_| AppError::Internal)?;
    let amount_cents: i64 = quote_row
        .try_get("amount_cents")
        .map_err(|_| AppError::Internal)?;
    let signed_at: Option<chrono::DateTime<chrono::Utc>> = quote_row
        .try_get("signed_at")
        .map_err(|_| AppError::Internal)?;
    let created_at: chrono::DateTime<chrono::Utc> = quote_row
        .try_get("created_at")
        .map_err(|_| AppError::Internal)?;
    let expires_at: Option<chrono::DateTime<chrono::Utc>> = quote_row
        .try_get("expires_at")
        .map_err(|_| AppError::Internal)?;
    let deposit_pct: Option<f64> = quote_row
        .try_get("deposit_pct")
        .map_err(|_| AppError::Internal)?;
    let deposit_paid: bool = quote_row
        .try_get("deposit_paid")
        .map_err(|_| AppError::Internal)?;
    let is_overdue: bool = quote_row
        .try_get("is_overdue")
        .map_err(|_| AppError::Internal)?;
    let document_id: Option<Uuid> = quote_row
        .try_get("document_id")
        .map_err(|_| AppError::Internal)?;

    let mut items = Vec::with_capacity(item_rows.len());
    let mut patient_share_total: i64 = 0;
    for row in &item_rows {
        let item_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
        let label: String = row.try_get("label").map_err(|_| AppError::Internal)?;
        let total_amount: i64 = row.try_get("total_cents").map_err(|_| AppError::Internal)?;
        let patient_share_cents: i64 = row
            .try_get("patient_share_cents")
            .map_err(|_| AppError::Internal)?;
        let amo_share_cents: i64 = row
            .try_get("amo_share_cents")
            .map_err(|_| AppError::Internal)?;
        let amc_share_cents: i64 = row
            .try_get("amc_share_cents")
            .map_err(|_| AppError::Internal)?;
        let panier_sante: Option<String> = row
            .try_get("panier_sante")
            .map_err(|_| AppError::Internal)?;
        patient_share_total += patient_share_cents;
        items.push(CabinetQuoteLineItem {
            id: item_id,
            label,
            total_amount,
            patient_share_cents,
            amo_share_cents,
            amc_share_cents,
            panier_sante,
        });
    }

    // Acompte dérivé de la part patient nette (après AMO/AMC), pas du total
    // brut du devis — cohérent avec le plancher enforced sur `patient_share_cents`
    // dans billing_payments.rs (sinon l'acompte affiché peut dépasser le
    // reste-à-charge et devenir impayable en tiers-payant, #4583, #4610, #4611).
    let deposit_amount_cents =
        deposit_pct.map(|pct| ((patient_share_total as f64) * pct / 100.0).ceil() as i64);

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        quote_id = %id,
        "cabinet quote detail fetched"
    );

    Ok(Json(CabinetQuoteDetail {
        id,
        quote_ref,
        patient_id,
        patient_name: patient_name.filter(|n| !n.is_empty()),
        practitioner_name: practitioner_name.filter(|n| !n.is_empty()),
        status,
        total_amount: amount_cents,
        patient_share_cents: patient_share_total,
        created_at: created_at.to_rfc3339(),
        signed_at: signed_at.map(|d| d.to_rfc3339()),
        expires_at: expires_at.map(|d| d.to_rfc3339()),
        items,
        deposit_pct,
        deposit_amount_cents,
        deposit_paid,
        is_overdue,
        document_id,
    }))
}

// ── POST /v1/cabinet/quotes/:id/send ─────────────────────────────────────────

/// Réponse de `POST /v1/cabinet/quotes/:id/send`.
#[derive(Serialize)]
pub struct SendCabinetQuoteResponse {
    pub id: Uuid,
    pub status: String,
    pub sent: bool,
    /// `kind` des pièces jointes du devis (#7203) — listées ici et dans la
    /// notification patient (`quote_received`) pour que l'app patient sache
    /// qu'il y a des pièces à consulter (`GET /v1/quotes/:id/attachments`)
    /// avant de signer.
    pub attachments: Vec<String>,
}

/// `POST /v1/cabinet/quotes/:id/send` — envoie un devis (brouillon) au patient.
///
/// Token pro requis (secretary, practitioner, admin, manager) — patient → 403.
/// `cabinet_id` extrait du JWT, RLS scopée via `app.current_cabinet_id`.
/// - Devis inexistant ou hors tenant → 404 (`not_found`).
/// - Transition `draft → sent` : rend le devis visible côté patient (WEDGE).
/// - Idempotence : un devis déjà `sent` renvoie `200` sans nouvelle écriture.
/// - Devis `signed`/`refused`/`expired` → 409 (`invalid_status`).
///
/// `ProBillingClaims` (#4081/#5729) : même garde `permissions->>'billing'`
/// que `list_cabinet_quotes`/`get_cabinet_quote` — sans ça, la vérification
/// de statut ci-dessous s'exécutait AVANT tout contrôle RBAC facturation.
pub async fn send_cabinet_quote(
    State(state): State<AppState>,
    Extension(dispatcher): Extension<std::sync::Arc<dyn JobDispatcher>>,
    claims: crate::permissions::ProBillingClaims,
    Path(id): Path<Uuid>,
) -> Result<Json<SendCabinetQuoteResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    // Scope RLS tenant (fail-closed : hors cabinet → devis invisible → 404).
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Verrou FOR UPDATE (même pattern que payment_schedules.rs:218-222) : sérialise
    // avec tout autre envoi concurrent du même devis pour qu'un double-clic sur
    // « Envoyer » ne déclenche pas deux notifications `quote_received` (#7016).
    let row = sqlx::query(
        "SELECT q.status, p.patient_account_id \
         FROM quote q \
         LEFT JOIN patient p ON p.id = q.patient_id \
         WHERE q.id = $1 AND q.cabinet_id = $2 AND q.deleted_at IS NULL \
         FOR UPDATE OF q",
    )
    .bind(id)
    .bind(claims.cabinet_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
    let patient_account_id: Option<Uuid> = row
        .try_get("patient_account_id")
        .map_err(|_| AppError::Internal)?;

    // Pièces jointes (#7203) : listées dans la réponse et la notification
    // patient, quel que soit le statut (branche idempotente comprise).
    let attachments: Vec<String> = sqlx::query_scalar(
        "SELECT kind FROM quote_attachment WHERE quote_id = $1 AND cabinet_id = $2 ORDER BY created_at",
    )
    .bind(id)
    .bind(claims.cabinet_id)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Idempotence : déjà envoyé → 200 sans nouvelle écriture.
    if status == "sent" {
        tx.commit().await.map_err(|_| AppError::Internal)?;
        return Ok(Json(SendCabinetQuoteResponse {
            id,
            status,
            sent: true,
            attachments,
        }));
    }

    // Seul un brouillon peut être envoyé (signed/refused/expired → 409).
    if status != "draft" {
        return Err(AppError::InvalidStatus);
    }

    let updated = sqlx::query(
        // #4126 : sent_at pose la date de départ du calendrier de relance
        // J+3/J+7 (quote_relance_dispatch.rs) — jamais réécrit après (guard
        // idempotence status=='sent' ci-dessus empêche un second UPDATE).
        "UPDATE quote SET status = 'sent', sent_at = now(), updated_at = now() \
         WHERE id = $1 AND cabinet_id = $2 \
         RETURNING status",
    )
    .bind(id)
    .bind(claims.cabinet_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let status: String = updated.try_get("status").map_err(|_| AppError::Internal)?;

    // Journal du devis (#7176) : événement 'sent', émis par le cabinet.
    record_quote_event(
        &mut tx,
        id,
        claims.cabinet_id,
        "sent",
        "cabinet",
        Some(claims.sub),
        serde_json::json!({}),
    )
    .await?;

    // Notifie le patient (#6262). Titre sans montant (anti-PII). Patient sans
    // compte app (walk-in) : notification silencieusement absente, même choix
    // que `quote_relance_dispatch::maybe_send_milestone`.
    let mut push_target: Option<(Uuid, Uuid)> = None;
    if let Some(account_id) = patient_account_id {
        push_target = notify::notify_patient_account(
            &mut tx,
            account_id,
            "quote_received",
            "Un devis vous a été envoyé",
            serde_json::json!({ "quote_id": id, "attachments": attachments.clone() }),
        )
        .await?;
    }

    tx.commit().await.map_err(|_| AppError::Internal)?;

    // Push temps réel/mobile APRÈS commit (pattern pharmacy/orders.rs) — le
    // retour du notify était jeté, aucun push ne partait (#6329).
    if let Some((app_user_id, notification_id)) = push_target {
        dispatcher.enqueue_push_notification(app_user_id, notification_id);
    }

    tracing::info!(
        user_id = %claims.sub,
        cabinet_id = %claims.cabinet_id,
        quote_id = %id,
        "cabinet quote sent to patient"
    );

    Ok(Json(SendCabinetQuoteResponse {
        id,
        status,
        sent: true,
        attachments,
    }))
}
