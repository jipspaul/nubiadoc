//! Handlers d'authentification (routes publiques `/v1/auth/*`).

pub mod forgot_password;
pub mod login;
pub mod logout;
pub mod mfa_crypto;
pub mod mfa_disable;
pub mod mfa_enroll;
pub mod mfa_verify;
pub mod refresh;
pub mod register;
pub mod reset_password;
pub mod select_context;
pub mod select_nurse_context;
pub mod select_pharmacy_context;

use argon2::{
    password_hash::{rand_core::OsRng, PasswordHasher, SaltString},
    Argon2,
};
use async_trait::async_trait;
use axum::{
    body::Bytes,
    extract::{Extension, FromRequestParts, Multipart, Path, Query, State},
    http::{header::RETRY_AFTER, request::Parts, HeaderValue, StatusCode},
    response::{IntoResponse, Response},
    Json,
};
use jsonwebtoken::{decode, encode, DecodingKey, EncodingKey, Header, Validation};
use serde::{Deserialize, Serialize};
use serde_json::{json, Value};
use sqlx::{Acquire, Row};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};
use uuid::Uuid;

use crate::{
    appointments_response::{format_establishment_address, is_exclusion_violation},
    upload_storage, AppState, JobDispatcher, ObjectStorage, StorageSigner,
};

/// Réponse de `POST /v1/auth/login`.
#[derive(Serialize)]
pub struct LoginResponse {
    access_token: String,
    refresh_token: String,
    token_type: String,
    expires_in: u64,
    #[serde(skip_serializing_if = "Option::is_none")]
    context_required: Option<bool>,
}

/// Sous-corps cabinet pour `POST /v1/pro/register`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProRegisterCabinetBody {
    raison_sociale: String,
    siret: Option<String>,
    specialite: String,
}

/// Sous-corps praticien pour `POST /v1/pro/register`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProRegisterPractitionerBody {
    first_name: String,
    last_name: String,
    rpps: Option<String>,
    adeli: Option<String>,
}

/// Corps de la requête `POST /v1/pro/register`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProRegisterBody {
    email: String,
    password: String,
    cabinet: ProRegisterCabinetBody,
    practitioner: ProRegisterPractitionerBody,
}

/// Réponse de `POST /v1/pro/register`.
#[derive(Serialize)]
pub struct ProRegisterResponse {
    account_id: Uuid,
    cabinet_id: Uuid,
    provider_id: Uuid,
    access_token: String,
}

/// Claims JWT émis par `POST /v1/pro/register` — porte `cabinet_id` + `role` + `secretariat_id` optionnel.
#[derive(Serialize, Deserialize)]
pub(crate) struct ProRegisterClaims {
    sub: Uuid,
    kind: String,
    cabinet_id: Uuid,
    role: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    secretariat_id: Option<Uuid>,
    exp: u64,
}

#[derive(Serialize)]
struct PatientClaims {
    sub: Uuid,
    kind: String,
    account_id: Uuid,
    exp: u64,
}

/// Claims JWT portées par les utilisateurs pro.
#[derive(Debug, Serialize, Deserialize)]
pub(crate) struct ProClaims {
    /// Identifiant de l'utilisateur (`app_user.id`).
    pub(crate) sub: Uuid,
    /// Type de compte : "pro".
    kind: String,
    exp: u64,
}

/// Erreur HTTP renvoyée au client.
#[derive(Debug)]
pub(crate) enum AppError {
    Unauthorized,
    Unauthenticated,
    MfaRequired,
    ValidationError,
    Internal,
    CguRequired,
    PasswordPolicy,
    Forbidden,
    Conflict,
    NotFound,
    ProviderNotVerified,
    MemberAlreadyExists,
    SlotTaken,
    GuardianshipRequired,
    InvalidStatus,
    HasBooking,
    OutOfWindow,
    TooEarly,
    TooLate,
    LinkExpired,
    HoldInvalid,
    TooManyRequests(u32),
    MissingIdempotencyKey,
    AppointmentNotHonored,
    ReviewAlreadyExists,
    AlreadyOnWaitingList,
    InsufficientStock,
    NoActiveMembership,
    LastAdminCannotBeRemoved,
    StartAtNotFuture,
    InvitationInvalid,
    AlreadyOrdered,
    IdempotencyKeyConflict,
    /// Param de pagination non supporté par cet endpoint (ex: `?page` sur une
    /// liste qui pagine via `limit`/`offset`). Renvoie un 400 explicite plutôt
    /// que d'ignorer silencieusement le paramètre (#3521). Porte le nom du
    /// paramètre reçu (#8822 : #8816 avait étendu le rejet à `per_page`/
    /// `perPage`/`pageSize` sans porter le nom reçu jusqu'au message, qui
    /// désignait toujours `page`), puis le nom du paramètre à utiliser à la
    /// place (#8882 : `billing::list_quotes` pagine par `cursor`, pas par
    /// `offset` comme `cabinet_quotes` — un message qui renverrait toujours
    /// vers `offset` serait faux sur ce jumeau, et contradictoire quand
    /// `offset` est lui-même le paramètre rejeté).
    UnsupportedPageParam(&'static str, &'static str),
    /// Jumeau de `UnsupportedPageParam` pour les endpoints qui paginent par
    /// `page`/`per_page` plutôt que `limit`/`offset` (annuaires publics
    /// `/v1/pharmacies` et `/v1/search/providers`, #8948) — le message fixe
    /// d'`UnsupportedPageParam` renvoie en dur vers `limit`, faux pour cette
    /// famille. Porte uniquement le nom du paramètre reçu : le remplacement
    /// (`page`+`per_page`) est le même partout où cette variante est utilisée.
    UnsupportedPaginationParam(&'static str),
    /// `?status=` hors de l'énum `quote.status` (CHECK, migration 0006) sur
    /// `GET /v1/cabinet/quotes` — avant, une valeur comme `pending`/`paid`
    /// (boutons factices côté web-console) passait telle quelle dans
    /// `WHERE q.status = $2` et renvoyait silencieusement une liste vide au
    /// lieu d'un 400 (#4066).
    InvalidQuoteStatusFilter,
    /// `?status=` hors de l'énum `appointment.status` (CHECK, migration 0005)
    /// sur `GET /v1/cabinet/appointments` — même lacune que
    /// `InvalidQuoteStatusFilter` (#4066) : une valeur hors énum passait
    /// telle quelle dans `WHERE a.status = $2` et renvoyait silencieusement
    /// une liste vide au lieu d'un 400 (#4420).
    InvalidAppointmentStatusFilter,
    /// `?category=` hors de `documents::VALID_CATEGORIES` sur
    /// `GET /v1/documents` — même lacune que `InvalidQuoteStatusFilter`
    /// (#4066/#4276) : une valeur hors énum passait telle quelle dans
    /// `WHERE d.category = $n` et renvoyait silencieusement une liste vide
    /// au lieu d'un 400 (#8635).
    InvalidCategoryFilter,
    /// `?available=` hors du vocabulaire de `marketplace::available_time_clause`
    /// sur `GET /v1/search/providers` et `GET /v1/search/slots` — même lacune
    /// que `InvalidQuoteStatusFilter`/`InvalidCategoryFilter` (#4066/#4276/
    /// #8635) : une valeur hors vocabulaire désactivait silencieusement le
    /// filtre (clause SQL vide) et rendait l'annuaire ENTIER non filtré au
    /// lieu d'un 400 (#8655).
    InvalidAvailableFilter,
    /// `?sector=` hors de `marketplace::VALID_SECTORS` sur
    /// `GET /v1/search/providers` et `GET /v1/search/slots` — même lacune
    /// que `InvalidAvailableFilter` (#8655) : seule `reject_nul_byte`
    /// gardait `sector`, toute autre valeur (y compris la chaîne vide)
    /// passait telle quelle dans `WHERE p.sector = $n` et rendait
    /// silencieusement une liste vide au lieu d'un 400 (#8675).
    InvalidSectorFilter,
    /// `?sort=` hors de `marketplace::VALID_SORT_VALUES` sur
    /// `GET /v1/search/providers` et `GET /v1/search/slots` — même lacune
    /// que `InvalidSectorFilter`/`InvalidAvailableFilter` (#8655/#8675) : le
    /// bras `_` attrape-tout du `match` sur `sort` absorbait toute valeur
    /// hors vocabulaire (`prix`, `RATING` en casse différente, `''`) et
    /// retombait silencieusement sur le tri par défaut au lieu d'un 400
    /// (#8698).
    InvalidSortFilter,
    /// `?languages=` hors de `marketplace::VALID_LANGUAGES` sur
    /// `GET /v1/search/providers` et `GET /v1/search/slots` — même lacune
    /// que `InvalidSectorFilter`/`InvalidSortFilter` (#8675/#8698) : seule
    /// `reject_nul_byte` (#5694) gardait `languages`, toute autre valeur
    /// passait telle quelle dans le chevauchement de tableaux
    /// `p.languages && $n` et rendait silencieusement une liste vide au
    /// lieu d'un 400 (#8758).
    InvalidLanguagesFilter,
    /// `?type=` hors de `notifications::VALID_NOTIFICATION_TYPES` sur
    /// `GET /v1/notifications` — même lacune que `InvalidCategoryFilter`
    /// (#8635) : le bras `_` attrape-tout de `type_filter_sql` retombait sur
    /// `None`, interprété comme « aucune ligne ne matche » (`1=0`) plutôt que
    /// comme une valeur d'appel invalide, et rendait silencieusement
    /// `data: []` + `page.total: 0` au lieu d'un 400 (#8724).
    InvalidTypeFilter,
    /// `?filter=` hors de `clinical::VALID_PATIENT_FILTERS` sur
    /// `GET /v1/cabinet/patients` — même lacune que `InvalidTypeFilter`
    /// (#8724) : le bras `_` attrape-tout de `filter_clause` retombait sur
    /// `""` (aucune clause SQL), indiscernable de `None`, et rendait
    /// silencieusement la liste COMPLÈTE non filtrée au lieu d'un 400
    /// (#8749).
    InvalidPatientFilter,
    /// `PATCH /v1/cabinet/quotes/:id` sur un devis déjà signé — remonte le
    /// trigger `enforce_quote_immutable` (migration 0051, SQLSTATE `P0001`)
    /// en `409 quote_locked` (contrat documenté doc12 §16, #4065).
    QuoteLocked,
    /// `POST /v1/quotes/:id/signature` (#4064) : provider de signature
    /// (Yousign) injoignable ou en erreur → `502`, jamais une session
    /// fabriquée côté API.
    UpstreamUnavailable,
    /// `POST /v1/quotes/:id/signature` (#5688) : `YOUSIGN_API_KEY` absente
    /// (provider pas encore provisionné, cf. `deploy.yml`) — distinct d'une
    /// vraie panne provider (`UpstreamUnavailable`) : `503`, pas `502`,
    /// pour ne pas faire passer une lacune de configuration connue pour un
    /// incident Yousign en production.
    SignatureProviderNotConfigured,
    /// `POST /v1/auth/mfa/verify` / `POST /v1/auth/login` (MFA) / reprise
    /// de données (#6980, #7216) : `KMS_MASTER_KEY` absente ou mal formée
    /// dans l'environnement du processus (cf. `crate::kms_env`) — même
    /// doctrine que `SignatureProviderNotConfigured` : `503` explicite et
    /// logué plutôt qu'un `500 internal_error` muet sur la dernière marche
    /// du parcours. Normalement inatteignable en prod : `main.rs` refuse de
    /// démarrer sans clé valide.
    KmsNotConfigured,
    /// `POST /v1/cabinet/cash-register/closing` (#4071) : une clôture existe
    /// déjà pour ce cabinet+jour (`UNIQUE (cabinet_id, closing_date)`,
    /// migration 0165) — pré-vérifiée explicitement plutôt que de laisser
    /// la contrainte remonter en 500.
    CashRegisterAlreadyClosed,
    /// `PATCH /v1/appointments/:id` avec un `starts_at` qui ne correspond à
    /// aucun `availability_slot` ouvert du praticien (ou dans le passé) → 409
    /// (#3558 : reprogrammation vers un créneau inexistant / date passée).
    SlotUnavailable,
    /// `POST /v1/cabinet/consultations/:id/acts` : le `ccam_code` soumis est
    /// à risque au vu d'un flag du dossier médical du patient (#4057, table
    /// de correspondance v1 simple) → 409 bloquant. Le `String` porte le
    /// message d'alerte affiché au praticien (ex. "Anticoagulants —
    /// vérifier le risque hémorragique avant un acte invasif").
    ClinicalRiskWarning(String),
    /// `POST /v1/account/medical-questionnaire` (#4108) : un brouillon existe
    /// déjà pour ce cabinet — le client doit utiliser `PATCH` plutôt que de
    /// créer un doublon (pas de contrainte d'unicité en base, garde applicative).
    MedicalQuestionnaireDraftExists,
    /// `POST /v1/cabinet/practitioners/me/favorite-acts` (#4112) : cet acte
    /// CCAM est déjà dans les favoris de ce praticien (pré-vérifié, la table
    /// a bien `UNIQUE (practitioner_id, ccam_code)` mais l'app évite de
    /// laisser remonter une violation de contrainte brute en 500).
    FavoriteActAlreadyExists,
    /// `POST /v1/cabinet/practitioner-objectives` (#7189) : un objectif existe
    /// déjà pour ce couple `(cabinet_id, provider_id, month)` (`UNIQUE
    /// practitioner_objective_unique_cabinet_provider_month`, migration
    /// 0282) — même choix que `FavoriteActAlreadyExists` : le manager doit
    /// utiliser `PATCH` sur l'objectif existant plutôt que d'en recréer un.
    ObjectiveAlreadyExists,
    /// `POST /v1/cabinet/orthodontics/:id/steps` (#4135) : `step_number`
    /// déjà utilisé pour ce traitement (index unique `(treatment_id,
    /// step_number)`, migration 0189) — même choix que
    /// `FavoriteActAlreadyExists`, pas de violation brute en 500.
    StepNumberTaken,
    /// `POST /v1/cabinet/sterilization-cycles/:id/pouches` (#4139) : `code`
    /// déjà scanné dans ce cabinet (index unique `(cabinet_id, code)`,
    /// migration 0191) — même choix que `StepNumberTaken`.
    PouchCodeAlreadyUsed,
    /// `POST /v1/sterilization/pouches/:code/use` (#7181) : sachet déjà
    /// rattaché à un autre patient (ou une autre séance) — usage unique,
    /// pas de « ré-affectation » silencieuse d'un sachet ouvert.
    PouchAlreadyUsed,
    /// `POST /v1/sterilization/pouches/:code/use` (#7243) : le sachet
    /// provient d'un `sterilization_cycle` enregistré `non_conforme` — même
    /// signal que celui imprimé sur l'étiquette (« CYCLE NON CONFORME - ne
    /// pas utiliser »), refusé pour usage sur un patient plutôt que tracé
    /// avec un `200` muet.
    PouchCycleNonConforme,
    /// `POST /v1/cabinet/sterilization-cycles` (#4489) : `(autoclave_ref,
    /// cycle_number)` déjà utilisé dans ce cabinet (index unique
    /// `(cabinet_id, autoclave_ref, cycle_number)`, migration 0202) — même
    /// choix que `StepNumberTaken`/`PouchCodeAlreadyUsed` (registre de
    /// traçabilité médico-légale, pas de doublon corrigeable).
    SterilizationCycleNumberAlreadyUsed,
    /// `POST /v1/cabinet/consultations/:id/acts` (#4117) : le code CCAM
    /// soumis figure dans `ccam_act_incompatibility` avec un acte déjà
    /// présent dans la séance — `422` (erreur de saisie côté praticien,
    /// pas un conflit d'état comme `ClinicalRiskWarning` qui, lui, reste
    /// franchissable après revue clinique ; un cumul interdit n'a pas
    /// d'exception). Le `String` porte le motif (`ccam_act_incompatibility.reason`).
    IncompatibleActs(String),
    /// `POST /v1/cabinet/stock-items` (#4144) : `reference` déjà utilisée
    /// dans ce cabinet (index unique `(cabinet_id, reference)`, migration
    /// 0192) — même choix que `StepNumberTaken`/`PouchCodeAlreadyUsed`.
    StockReferenceAlreadyUsed,
    /// `POST /v1/cabinet/ccam-stock-mappings` (#4798) : ce couple
    /// `(cabinet_id, ccam_code, stock_item_id)` a déjà un mapping (index
    /// unique, migration 0192) — même choix que `StockReferenceAlreadyUsed`.
    StockMappingAlreadyExists,
    /// `POST /v1/cabinet/consultations/:id/acts` (#4411) : un acte strictement
    /// identique (même `ccam_code`/`tooth`/`amount_cents`) est déjà présent
    /// sur cette séance — protège contre un double-submit/retry réseau qui
    /// gonflerait le devis facturé au patient. `409`, pas `422` : l'acte en
    /// lui-même est valide, c'est sa répétition qui est refusée.
    DuplicateAct,
    /// `POST /v1/account/dependents` (#4475) : un lien de tutelle actif
    /// existe déjà pour ce couple (guardian, nom+prénom+date de naissance) —
    /// `dependent_account_id` étant toujours neuf, l'index unique
    /// `account_guardianship_active_pair_uidx` (migration 0025) ne peut
    /// jamais se déclencher structurellement ; contrôle applicatif requis.
    DuplicateDependent,
    /// `POST /v1/account/access-requests` (#6119) : une invitation active
    /// (`envoyee` ou `acceptee`, non annulée/révoquée) existe déjà pour ce
    /// couple (requester, email/téléphone) — contrôle applicatif, comme
    /// `DuplicateDependent`.
    DuplicateAccessRequest,
    /// `POST /v1/account/dependents` (#7009) : le rattachement direct (compte
    /// géré, `authority='full'`, sans accord) est réservé à un ENFANT MINEUR.
    /// Un adulte (`conjoint`/`parent`/`autre`, ou `enfant` de 18 ans et plus)
    /// ne peut être rattaché qu'après son consentement explicite, via
    /// `POST /v1/account/access-requests` — garde-fou serveur, pas seulement UI.
    AdultRequiresConsent,
    /// `DELETE /v1/cabinet/consultations/:id/acts/:act_id` (#4481, restreint
    /// à `sterilized_pouch` par #6618 — un `stock_movement` est désormais
    /// défait plutôt que de bloquer, cf. `consultation_act_stock::reverse_stock_consumption`) :
    /// l'acte est référencé par une pochette de stérilisation (FK composite
    /// `(consultation_act_id, cabinet_id)` sans `ON DELETE`, migration 0190)
    /// — pré-vérifié pour éviter de laisser remonter la violation FK
    /// Postgres (23503) en 500.
    ActLinkedToStock,
    /// `POST /v1/account/visit-requests` (#5724) : le patient a déjà une
    /// demande de visite infirmière active (index unique partiel, migration
    /// 0234) — même anti-pattern que `MemberAlreadyExists` (#3828) :
    /// `AppError::Conflict` rend `{"code":"verification_pending"}`, un
    /// contrat trompeur pour un simple doublon de demande.
    VisitRequestAlreadyActive,
    /// `POST /v1/pharmacy/orders/pickup-scan` (#6349) : le token scanné est
    /// valide et `ready`, mais il appartient à une commande DIFFÉRENTE de
    /// celle transmise par le client (`expected_order_id`, écran
    /// `/orders/:id/pickup`) — vérifié AVANT toute écriture, donc aucune
    /// transition n'a lieu. Porte la commande réellement scannée (même
    /// forme que le payload de succès) pour que le front affiche l'encart
    /// de non-correspondance sans re-fetch.
    PickupOrderMismatch(serde_json::Value),
    /// `POST /v1/cabinet/slots` (#6237) : le créneau demandé chevauche une
    /// `provider_unavailability` déclarée (congés, formation) du praticien —
    /// distinct d'un chevauchement réel de créneau/RDV (`SlotTaken`), sinon
    /// le secrétariat voit « créneau déjà pris » sur un agenda vide sans
    /// moyen de savoir que le praticien est indisponible. Le `Value` porte
    /// `starts_at`/`ends_at`/`reason` de la période déclarée.
    ProviderUnavailable(serde_json::Value),
    /// Moteur de courriers types (#7197) : placeholders `{{…}}` hors de
    /// `letters::KNOWN_PLACEHOLDERS` dans un modèle ou dans les `overrides`
    /// — `422` avec la liste (dédoublonnée) pour que le client corrige le
    /// modèle plutôt que de deviner.
    UnknownPlaceholders(Vec<String>),
    /// Moteur de courriers types (#7197) : placeholders connus mais sans
    /// valeur résolue (pas de RDV, pas de RPPS, correspondant…) ni override
    /// — `422` avec la liste ; un courrier n'est jamais rendu avec un trou.
    MissingPlaceholderValues(Vec<String>),
    /// `DELETE /v1/cabinet/correspondents/:id` (#7194) : ce correspondant est
    /// référencé par au moins un `patient.referred_by_correspondent_id` ou un
    /// `document.correspondent_id` (FK composite, migrations 0280/0281) —
    /// `409` explicite plutôt que de laisser la violation `23503` remonter
    /// en `500`.
    CorrespondentInUse,
    /// `POST`/`PATCH /v1/cabinet/correspondents[/:id]` (#8064) : un champ
    /// précis de l'annuaire est invalide (`display_name` vide/trop long,
    /// `email` mal formé, borne dépassée) — porte le nom du champ fautif
    /// (`display_name`/`specialty`/`email`/`phone`/`address`/`rpps`/`notes`)
    /// pour que le front désigne CE champ au lieu d'un message générique
    /// qui accusait toujours le nom.
    CorrespondentFieldInvalid(&'static str),
    /// `POST /v1/invoices/:id/reminder` (#7206) : une relance existe déjà
    /// pour cette facture (devis signé) dans les 7 derniers jours — garde-fou
    /// anti-spam, pré-vérifié plutôt que de laisser une contrainte le faire.
    InvoiceReminderCooldown,
    /// `POST /v1/cabinet/quotes/:id/attestation` (#7203) : une attestation
    /// d'information existe déjà pour ce devis et n'est pas encore signée —
    /// le cabinet doit attendre la signature (ou que le patient réponde)
    /// avant d'en déposer une nouvelle, `quote_attestation.rs`.
    AttestationAlreadyPending,
    /// `POST /v1/quotes/:id/sign` (#7203) : une attestation d'information
    /// existe pour ce devis et n'est pas signée — la signature du devis est
    /// bloquée tant que le patient n'a pas signé l'attestation via
    /// `POST /v1/quotes/:id/attestation/sign`.
    AttestationNotSigned,
    /// `PUT /v1/cabinet/settings/act-categories` (#7186) : une `category`
    /// soumise n'appartient pas à la liste autorisée (CHECK, migration 0283)
    /// — `400` explicite plutôt que de laisser la contrainte Postgres (23514)
    /// remonter en 500, même doctrine que `InvalidQuoteStatusFilter`.
    InvalidActCategory,
    /// `POST /v1/cabinet/stock-locations` (#7183) : `name` déjà utilisé dans
    /// ce cabinet (index unique `(cabinet_id, name)`, migration 0285) — même
    /// choix que `StockReferenceAlreadyUsed`.
    StockLocationNameAlreadyUsed,
    /// `DELETE /v1/cabinet/stock-locations/:id` (#7183) : la localisation
    /// principale (`is_main`, migration 0285) ne peut pas être supprimée — un
    /// cabinet doit toujours conserver une localisation par défaut pour le
    /// décrément automatique (`consultation_act_stock::apply_stock_consumption`).
    StockLocationIsMain,
    /// `DELETE /v1/cabinet/stock-locations/:id` (#7183) : au moins un
    /// `stock_item_location` référence encore cette localisation (FK
    /// composite `(location_id, cabinet_id)`, migration 0285) — pré-vérifié
    /// plutôt que de laisser la violation `23503` remonter en 500, même
    /// doctrine que `CorrespondentInUse`.
    StockLocationInUse,
    /// `POST /v1/cabinet/treatment-plans/:id/sessions/:sessionId/schedule`
    /// (#7173) : la séance n'est plus `planned` (déjà `scheduled` ou plus
    /// avancée) — un RDV lui est déjà lié, un second appel ne doit pas en
    /// créer un doublon. `409` explicite plutôt que de laisser passer une
    /// deuxième réservation silencieuse.
    SessionAlreadyScheduled,
    /// `DELETE /v1/cabinet/equipment/:id` (#7167) : au moins un
    /// `maintenance_ticket` référence encore cet équipement (FK composite
    /// `(equipment_id, cabinet_id)`, migration 0291) — pré-vérifié plutôt que
    /// de laisser la violation `23503` remonter en 500, même doctrine que
    /// `CorrespondentInUse`/`StockLocationInUse`.
    EquipmentInUse,
    /// `POST /v1/cabinet/questionnaire-templates` (#7159, DP-F21.b) : le
    /// cabinet a déjà un modèle de questionnaire actif — il doit faire
    /// évoluer celui-ci via `PATCH` (nouvelle version) plutôt que d'en créer
    /// un second, ce qui rendrait ambigu le modèle actif servi au patient
    /// (`resolve_active_questionnaire_template` ne saurait lequel choisir).
    QuestionnaireTemplateAlreadyExists,
    /// `POST`/`PATCH /v1/account/medical-questionnaire` (#7159, DP-F21.b) :
    /// le `payload` soumis ne respecte pas le schéma du modèle de
    /// questionnaire référencé (type de réponse invalide, ou réponse requise
    /// manquante à la soumission finale). `422`, le `String` porte le détail
    /// (clé de question fautive) pour que le client cible le champ en cause.
    QuestionnaireSchemaViolation(String),
    /// `POST /v1/cabinet/staff/shifts` (#7632) : le créneau demandé chevauche
    /// un `leave_request` `approved` du membre visé — même distinction que
    /// `ProviderUnavailable` : ce n'est pas un chevauchement de créneau
    /// (`staff_shift` peut être vide), le secrétariat doit voir le congé
    /// validé plutôt qu'un motif générique. Le `Value` porte
    /// `starts_at`/`ends_at`/`kind` du congé.
    StaffOnLeave(serde_json::Value),
    /// Corps JSON syntaxiquement invalide sur un endpoint qui parse le body
    /// lui-meme plutot que via l'extracteur `Json<T>` (typiquement un corps
    /// optionnel, ex. `POST .../accept`, #7688) - meme code que le fallback
    /// `normalize_extractor_rejections` (`lib.rs`) pour un rejet `Json<T>`
    /// standard, afin de garder un contrat identique aux endpoints jumeaux.
    BadRequest,
    /// `POST /v1/cabinet/prescriptions/:id/sign` (#6778) : `practitioner.rpps`
    /// n'est pas renseigné pour le prescripteur — le RPPS est une mention
    /// obligatoire sur une ordonnance en France (non opposable en pharmacie
    /// sans lui), donc on refuse d'émettre le PDF plutôt que d'imprimer une
    /// ligne vide.
    PractitionerRppsMissing,
    /// `POST /v1/pharmacy/orders/:id/ready` (#8586) : la commande est bien en
    /// `preparing` (transition légale) mais il reste au moins une ligne de
    /// l'ordonnance non cochée « sortie des rayons »
    /// (`pharmacy_order_item_prepared`). Distinct de `InvalidStatus` — même
    /// 409, mais la cause n'est PAS la machine à états — pour que le front
    /// affiche le compte « X sur Y préparées » plutôt que le message
    /// générique qui désigne à tort le statut de la commande. Porte
    /// `(préparées, total)`.
    ItemsNotPrepared(i64, i64),
    /// `POST /v1/cabinet/prescriptions/:id/send` (#8643) : le patient a
    /// explicitement révoqué le consentement `partage_pharmacie`
    /// (`consent_record.revoked_at IS NOT NULL`) — le partage est bloqué
    /// tant que le patient ne le réaccorde pas lui-même (`PUT
    /// /v1/account/consents/partage_pharmacie {"granted": true}`), pour que
    /// le registre RGPD ne soit jamais en contradiction avec un partage qui
    /// a effectivement lieu.
    ConsentRevoked,
    /// `GET /v1/cabinet/appointments` (#8840, #8871) : `?from`/`?to`/`?to_date`
    /// ne sont pas des paramètres supportés par cet endpoint (qui filtre la
    /// fenêtre de dates via `date`/`from_date`) — avant, ils étaient
    /// désérialisés dans le néant par `axum::extract::Query` et jetés sans
    /// aucun signal. Pour `from`/`to`, ça renvoyait silencieusement les RDV
    /// les plus anciens du cabinet au lieu de ceux de la fenêtre demandée ;
    /// pour `to_date` (#8871), ça laissait `from_date` seul appliquer sa
    /// fenêtre ouverte de 100 ans, rendant une borne de fin manifestement
    /// ignorée. Même doctrine que `UnsupportedPageParam`
    /// (#7223/#8816/#8822/#8830), appliquée ici à la famille fenêtre de
    /// dates plutôt qu'à la pagination. Porte le nom du paramètre reçu, puis
    /// (comme `UnsupportedPageParam`) l'indication de rechange à donner à
    /// l'appelant — les deux endpoints sœurs du domaine scheduling supportent
    /// des vocabulaires de fenêtre de dates opposés (`date`/`from_date` ici,
    /// `from`/`to` sur `GET /v1/cabinet/slots`, #8916), donc un message figé
    /// sur l'un serait faux sur l'autre.
    UnsupportedDateWindowParam(&'static str, &'static str),
}

impl IntoResponse for AppError {
    fn into_response(self) -> Response {
        match self {
            AppError::Unauthorized => (
                StatusCode::UNAUTHORIZED,
                Json(json!({"code": "unauthorized"})),
            )
                .into_response(),
            AppError::Unauthenticated => (
                StatusCode::UNAUTHORIZED,
                Json(json!({"code": "unauthenticated"})),
            )
                .into_response(),
            AppError::MfaRequired => (
                StatusCode::UNAUTHORIZED,
                Json(json!({"code": "mfa_required"})),
            )
                .into_response(),
            AppError::ValidationError => (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(json!({"code": "validation_error"})),
            )
                .into_response(),
            AppError::Internal => (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(json!({"code": "internal_error"})),
            )
                .into_response(),
            AppError::CguRequired => (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(json!({"code": "cgu_required"})),
            )
                .into_response(),
            AppError::PasswordPolicy => (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(json!({"code": "password_policy"})),
            )
                .into_response(),
            AppError::Forbidden => {
                (StatusCode::FORBIDDEN, Json(json!({"code": "forbidden"}))).into_response()
            }
            AppError::Conflict => (
                StatusCode::CONFLICT,
                Json(json!({"code": "verification_pending"})),
            )
                .into_response(),
            AppError::NotFound => {
                (StatusCode::NOT_FOUND, Json(json!({"code": "not_found"}))).into_response()
            }
            AppError::ProviderNotVerified => (
                StatusCode::CONFLICT,
                Json(json!({"code": "provider_not_verified"})),
            )
                .into_response(),
            AppError::MemberAlreadyExists => (
                StatusCode::CONFLICT,
                Json(json!({"code": "member_already_exists"})),
            )
                .into_response(),
            AppError::SlotTaken => {
                (StatusCode::CONFLICT, Json(json!({"code": "slot_taken"}))).into_response()
            }
            AppError::GuardianshipRequired => (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(json!({"code": "guardianship_required"})),
            )
                .into_response(),
            AppError::InvalidStatus => (
                StatusCode::CONFLICT,
                Json(json!({"code": "invalid_status"})),
            )
                .into_response(),
            AppError::ItemsNotPrepared(prepared, total) => (
                StatusCode::CONFLICT,
                Json(json!({
                    "code": "items_not_prepared",
                    "prepared": prepared,
                    "total": total,
                })),
            )
                .into_response(),
            AppError::ConsentRevoked => (
                StatusCode::CONFLICT,
                Json(json!({"code": "consent_revoked"})),
            )
                .into_response(),
            AppError::UnsupportedDateWindowParam(param, hint) => (
                StatusCode::BAD_REQUEST,
                Json(json!({
                    "code": "unsupported_date_window_param",
                    "message": format!(
                        "Le paramètre `{param}` n'est pas supporté sur cet endpoint ; {hint}"
                    ),
                })),
            )
                .into_response(),
            // #3844 : "hors fenêtre" est un conflit d'état/temps (comme
            // too_early/too_late/invalid_status, tous en 409), pas une erreur
            // de validation de payload. Avant ce fix, la même garde ±60min
            // renvoyait 409 (trop tôt) mais 422 (trop tard) — incohérence
            // contredisant la doc du handler qui promettait 409.
            AppError::OutOfWindow => {
                (StatusCode::CONFLICT, Json(json!({"code": "out_of_window"}))).into_response()
            }
            AppError::TooEarly => {
                (StatusCode::CONFLICT, Json(json!({"code": "too_early"}))).into_response()
            }
            AppError::TooLate => {
                (StatusCode::CONFLICT, Json(json!({"code": "too_late"}))).into_response()
            }
            AppError::LinkExpired => {
                (StatusCode::GONE, Json(json!({"code": "link_expired"}))).into_response()
            }
            AppError::HoldInvalid => {
                (StatusCode::CONFLICT, Json(json!({"code": "hold_invalid"}))).into_response()
            }
            AppError::TooManyRequests(retry_after) => {
                let mut resp = (
                    StatusCode::TOO_MANY_REQUESTS,
                    Json(json!({"code": "too_many_requests"})),
                )
                    .into_response();
                if let Ok(val) = HeaderValue::from_str(&retry_after.to_string()) {
                    resp.headers_mut().insert(RETRY_AFTER, val);
                }
                resp
            }
            AppError::MissingIdempotencyKey => (
                StatusCode::BAD_REQUEST,
                Json(json!({"code": "missing_idempotency_key"})),
            )
                .into_response(),
            AppError::AppointmentNotHonored => (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(json!({"code": "appointment_not_honored"})),
            )
                .into_response(),
            AppError::ReviewAlreadyExists => (
                StatusCode::CONFLICT,
                Json(json!({"code": "review_already_exists"})),
            )
                .into_response(),
            AppError::AlreadyOnWaitingList => (
                StatusCode::CONFLICT,
                Json(json!({"code": "already_on_waiting_list"})),
            )
                .into_response(),
            AppError::InsufficientStock => (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(json!({"code": "insufficient_stock"})),
            )
                .into_response(),
            AppError::NoActiveMembership => (
                StatusCode::FORBIDDEN,
                Json(json!({"code": "no_membership"})),
            )
                .into_response(),
            AppError::LastAdminCannotBeRemoved => (
                StatusCode::CONFLICT,
                Json(json!({"code": "last_admin_cannot_be_removed"})),
            )
                .into_response(),
            AppError::StartAtNotFuture => (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(json!({"code": "start_at_not_future"})),
            )
                .into_response(),
            AppError::HasBooking => {
                (StatusCode::CONFLICT, Json(json!({"code": "has_booking"}))).into_response()
            }
            AppError::InvitationInvalid => (
                StatusCode::BAD_REQUEST,
                Json(json!({"code": "invitation_invalid"})),
            )
                .into_response(),
            AppError::AlreadyOrdered => (
                StatusCode::CONFLICT,
                Json(json!({"code": "already_ordered"})),
            )
                .into_response(),
            AppError::IdempotencyKeyConflict => (
                StatusCode::CONFLICT,
                Json(json!({"code": "idempotency_key_conflict"})),
            )
                .into_response(),
            AppError::UnsupportedPageParam(param, alt) => (
                StatusCode::BAD_REQUEST,
                Json(json!({
                    "code": "unsupported_pagination_param",
                    "message": format!(
                        "Le paramètre `{param}` n'est pas supporté sur cet endpoint ; \
                        utilisez `limit` et `{alt}` pour paginer."
                    ),
                })),
            )
                .into_response(),
            AppError::UnsupportedPaginationParam(param) => (
                StatusCode::BAD_REQUEST,
                Json(json!({
                    "code": "unsupported_pagination_param",
                    "message": format!(
                        "Le paramètre `{param}` n'est pas supporté sur cet endpoint ; \
                        utilisez `page` et `per_page` pour paginer."
                    ),
                })),
            )
                .into_response(),
            AppError::InvalidQuoteStatusFilter => (
                StatusCode::BAD_REQUEST,
                Json(json!({
                    "code": "invalid_status_filter",
                    "message": "`status` doit être l'une des valeurs : \
                                draft, sent, signed, refused, expired.",
                })),
            )
                .into_response(),
            AppError::InvalidAppointmentStatusFilter => (
                StatusCode::BAD_REQUEST,
                Json(json!({
                    "code": "invalid_status_filter",
                    "message": "`status` doit être l'une des valeurs : \
                                requested, confirmed, checked_in, in_progress, done, cancelled, no_show.",
                })),
            )
                .into_response(),
            AppError::InvalidCategoryFilter => (
                StatusCode::BAD_REQUEST,
                Json(json!({
                    "code": "invalid_category_filter",
                    "message": "`category` doit être l'une des valeurs : \
                                devis, facture, ordonnance, radio, cbct, photo, cr, consigne, \
                                attestation, carte_mutuelle, passeport_implantaire, consentement, \
                                courrier, dmsm.",
                })),
            )
                .into_response(),
            AppError::InvalidAvailableFilter => (
                StatusCode::BAD_REQUEST,
                Json(json!({
                    "code": "invalid_available_filter",
                    "message": "`available` doit être l'une des valeurs : \
                                today, tomorrow, week, this_week, 48h, monday, tuesday, \
                                wednesday, thursday, friday, saturday, sunday.",
                })),
            )
                .into_response(),
            AppError::InvalidSectorFilter => (
                StatusCode::BAD_REQUEST,
                Json(json!({
                    "code": "invalid_sector_filter",
                    "message": "`sector` doit être l'une des valeurs : 1, 2.",
                })),
            )
                .into_response(),
            AppError::InvalidSortFilter => (
                StatusCode::BAD_REQUEST,
                Json(json!({
                    "code": "invalid_sort_filter",
                    "message": "`sort` doit être l'une des valeurs : relevance, distance, next_slot, rating.",
                })),
            )
                .into_response(),
            AppError::InvalidLanguagesFilter => (
                StatusCode::BAD_REQUEST,
                Json(json!({
                    "code": "invalid_languages_filter",
                    "message": "`languages` doit être l'une des valeurs : \
                                fr, en, es, de, it, pt, ar, vi.",
                })),
            )
                .into_response(),
            AppError::InvalidTypeFilter => (
                StatusCode::BAD_REQUEST,
                Json(json!({
                    "code": "invalid_type_filter",
                    "message": "`type` doit être l'une des valeurs : appointment, document, payment, other.",
                })),
            )
                .into_response(),
            AppError::InvalidPatientFilter => (
                StatusCode::BAD_REQUEST,
                Json(json!({
                    "code": "invalid_filter",
                    "message": "`filter` doit être l'une des valeurs : in_treatment, to_review.",
                })),
            )
                .into_response(),
            AppError::QuoteLocked => {
                (StatusCode::CONFLICT, Json(json!({"code": "quote_locked"}))).into_response()
            }
            AppError::UpstreamUnavailable => (
                StatusCode::BAD_GATEWAY,
                Json(json!({"code": "upstream_unavailable"})),
            )
                .into_response(),
            AppError::SignatureProviderNotConfigured => (
                StatusCode::SERVICE_UNAVAILABLE,
                Json(json!({"code": "signature_provider_not_configured"})),
            )
                .into_response(),
            AppError::KmsNotConfigured => (
                StatusCode::SERVICE_UNAVAILABLE,
                Json(json!({"code": "kms_not_configured"})),
            )
                .into_response(),
            AppError::CashRegisterAlreadyClosed => (
                StatusCode::CONFLICT,
                Json(json!({"code": "cash_register_already_closed"})),
            )
                .into_response(),
            AppError::SlotUnavailable => (
                StatusCode::CONFLICT,
                Json(json!({"code": "slot_unavailable"})),
            )
                .into_response(),
            AppError::ClinicalRiskWarning(message) => (
                StatusCode::CONFLICT,
                Json(json!({"code": "clinical_risk_warning", "message": message})),
            )
                .into_response(),
            AppError::MedicalQuestionnaireDraftExists => (
                StatusCode::CONFLICT,
                Json(json!({"code": "medical_questionnaire_draft_exists"})),
            )
                .into_response(),
            AppError::FavoriteActAlreadyExists => (
                StatusCode::CONFLICT,
                Json(json!({"code": "favorite_act_already_exists"})),
            )
                .into_response(),
            AppError::ObjectiveAlreadyExists => (
                StatusCode::CONFLICT,
                Json(json!({"code": "objective_already_exists"})),
            )
                .into_response(),
            AppError::StepNumberTaken => (
                StatusCode::CONFLICT,
                Json(json!({"code": "step_number_taken"})),
            )
                .into_response(),
            AppError::PouchCodeAlreadyUsed => (
                StatusCode::CONFLICT,
                Json(json!({"code": "pouch_code_already_used"})),
            )
                .into_response(),
            AppError::PouchAlreadyUsed => (
                StatusCode::CONFLICT,
                Json(json!({"code": "pouch_already_used"})),
            )
                .into_response(),
            AppError::PouchCycleNonConforme => (
                StatusCode::CONFLICT,
                Json(json!({"code": "pouch_cycle_non_conforme"})),
            )
                .into_response(),
            AppError::SterilizationCycleNumberAlreadyUsed => (
                StatusCode::CONFLICT,
                Json(json!({"code": "sterilization_cycle_number_already_used"})),
            )
                .into_response(),
            AppError::IncompatibleActs(reason) => (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(json!({"code": "incompatible_acts", "reason": reason})),
            )
                .into_response(),
            AppError::StockReferenceAlreadyUsed => (
                StatusCode::CONFLICT,
                Json(json!({"code": "stock_reference_already_used"})),
            )
                .into_response(),
            AppError::StockMappingAlreadyExists => (
                StatusCode::CONFLICT,
                Json(json!({"code": "stock_mapping_already_exists"})),
            )
                .into_response(),
            AppError::DuplicateAct => (
                StatusCode::CONFLICT,
                Json(json!({"code": "duplicate_act"})),
            )
                .into_response(),
            AppError::DuplicateDependent => (
                StatusCode::CONFLICT,
                Json(json!({"code": "duplicate_dependent"})),
            )
                .into_response(),
            AppError::DuplicateAccessRequest => (
                StatusCode::CONFLICT,
                Json(json!({"code": "duplicate_access_request"})),
            )
                .into_response(),
            AppError::AdultRequiresConsent => (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(json!({"code": "adult_requires_consent"})),
            )
                .into_response(),
            AppError::ActLinkedToStock => (
                StatusCode::CONFLICT,
                Json(json!({"code": "act_linked_to_stock"})),
            )
                .into_response(),
            AppError::VisitRequestAlreadyActive => (
                StatusCode::CONFLICT,
                Json(json!({"code": "visit_request_already_active"})),
            )
                .into_response(),
            AppError::PickupOrderMismatch(order) => (
                StatusCode::CONFLICT,
                Json(json!({"code": "pickup_order_mismatch", "order": order})),
            )
                .into_response(),
            AppError::ProviderUnavailable(unavailability) => (
                StatusCode::CONFLICT,
                Json(json!({"code": "provider_unavailable", "unavailability": unavailability})),
            )
                .into_response(),
            AppError::UnknownPlaceholders(placeholders) => (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(json!({"code": "unknown_placeholders", "placeholders": placeholders})),
            )
                .into_response(),
            AppError::MissingPlaceholderValues(placeholders) => (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(json!({"code": "missing_placeholder_values", "placeholders": placeholders})),
            )
                .into_response(),
            AppError::CorrespondentInUse => (
                StatusCode::CONFLICT,
                Json(json!({"code": "correspondent_in_use"})),
            )
                .into_response(),
            AppError::CorrespondentFieldInvalid(field) => (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(json!({"code": "validation_error", "field": field})),
            )
                .into_response(),
            AppError::InvoiceReminderCooldown => (
                StatusCode::CONFLICT,
                Json(json!({"code": "invoice_reminder_cooldown"})),
            )
                .into_response(),
            AppError::AttestationAlreadyPending => (
                StatusCode::CONFLICT,
                Json(json!({"code": "attestation_already_pending"})),
            )
                .into_response(),
            AppError::AttestationNotSigned => (
                StatusCode::CONFLICT,
                Json(json!({"code": "attestation_not_signed"})),
            )
                .into_response(),
            AppError::InvalidActCategory => (
                StatusCode::BAD_REQUEST,
                Json(json!({
                    "code": "invalid_act_category",
                    "message": "`category` doit être l'une des valeurs : \
                        consultation, soins_conservateurs, endo, paro, prothese, \
                        ortho, chirurgie, implanto, imagerie, atm, esthetique, \
                        appareillages."
                })),
            )
                .into_response(),
            AppError::StockLocationNameAlreadyUsed => (
                StatusCode::CONFLICT,
                Json(json!({"code": "stock_location_name_already_used"})),
            )
                .into_response(),
            AppError::StockLocationIsMain => (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(json!({"code": "stock_location_is_main"})),
            )
                .into_response(),
            AppError::StockLocationInUse => (
                StatusCode::CONFLICT,
                Json(json!({"code": "stock_location_in_use"})),
            )
                .into_response(),
            AppError::SessionAlreadyScheduled => (
                StatusCode::CONFLICT,
                Json(json!({"code": "session_already_scheduled"})),
            )
                .into_response(),
            AppError::EquipmentInUse => (
                StatusCode::CONFLICT,
                Json(json!({"code": "equipment_in_use"})),
            )
                .into_response(),
            AppError::QuestionnaireTemplateAlreadyExists => (
                StatusCode::CONFLICT,
                Json(json!({"code": "questionnaire_template_already_exists"})),
            )
                .into_response(),
            AppError::QuestionnaireSchemaViolation(message) => (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(json!({"code": "questionnaire_schema_violation", "message": message})),
            )
                .into_response(),
            AppError::StaffOnLeave(leave) => (
                StatusCode::CONFLICT,
                Json(json!({"code": "staff_on_leave", "leave": leave})),
            )
                .into_response(),
            AppError::BadRequest => (
                StatusCode::BAD_REQUEST,
                Json(json!({"code": "bad_request"})),
            )
                .into_response(),
            AppError::PractitionerRppsMissing => (
                StatusCode::UNPROCESSABLE_ENTITY,
                Json(json!({"code": "practitioner_rpps_missing"})),
            )
                .into_response(),
        }
    }
}

/// Lit le JWT dans `Authorization: Bearer <token>`, vérifie la signature et `kind == "pro"`.
#[async_trait]
impl FromRequestParts<AppState> for ProClaims {
    type Rejection = AppError;

    async fn from_request_parts(
        parts: &mut Parts,
        state: &AppState,
    ) -> Result<Self, Self::Rejection> {
        let auth = parts
            .headers
            .get("Authorization")
            .and_then(|v| v.to_str().ok())
            .ok_or(AppError::Unauthorized)?;

        let token = auth.strip_prefix("Bearer ").ok_or(AppError::Unauthorized)?;

        let key = DecodingKey::from_secret(state.jwt_secret.as_bytes());
        let mut validation = Validation::default();
        validation.validate_exp = true;
        validation.leeway = 0;

        let data =
            decode::<ProClaims>(token, &key, &validation).map_err(|_| AppError::Unauthorized)?;

        if data.claims.kind != "pro" {
            return Err(AppError::Forbidden);
        }

        Ok(data.claims)
    }
}

/// Claims JWT pour `GET /v1/me` — accepte patient et pro, extrait `kind`, `account_id`.
#[derive(Debug, Deserialize)]
pub(crate) struct MeClaims {
    pub(crate) sub: Uuid,
    pub(crate) kind: String,
    /// Présent uniquement dans les tokens patient.
    pub(crate) account_id: Option<Uuid>,
    /// Présents uniquement dans les tokens `kind:"pharma"` (émis par
    /// `select-pharmacy-context`) — #3853.
    pub(crate) pharmacy_id: Option<Uuid>,
    pub(crate) role: Option<String>,
}

/// Appartenance à un cabinet.
#[derive(Serialize)]
pub struct CabinetMembership {
    cabinet_id: Uuid,
    role: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    secretariat_id: Option<Uuid>,
    cabinet_name: String,
    /// Id `practitioner` (distinct de `user_id`, cf. #6251) pour ce cabinet —
    /// `None` si l'utilisateur n'a pas d'entité praticien dans ce cabinet
    /// (secrétaire, admin non-praticien).
    #[serde(skip_serializing_if = "Option::is_none")]
    practitioner_id: Option<Uuid>,
}

/// Appartenance à une pharmacie.
#[derive(Serialize)]
pub struct PharmacyMembership {
    pharmacy_id: Uuid,
    role: String,
    pharmacy_name: String,
}

/// Réponse de `GET /v1/me`.
#[derive(Serialize)]
pub struct MeResponse {
    user_id: Uuid,
    email: String,
    kind: String,
    account_id: Option<Uuid>,
    /// Nom affichable de l'utilisateur (#6170, même cause que #6165) —
    /// `"{first_name} {last_name}"` (`app_user`), `None` si les deux sont
    /// vides (compte pro seedé sans identité, cf. `db/seed/seed.sql`).
    display_name: Option<String>,
    memberships: Vec<CabinetMembership>,
    pharmacy_memberships: Vec<PharmacyMembership>,
}

/// `GET /v1/me` — retourne le profil du porteur du token (patient, pro ou pharma).
///
/// Pour les tokens pro portant un `cabinet_id` (émis par `POST /v1/pro/register`),
/// interroge `cabinet_membership` via RLS (SET LOCAL). Pour les tokens pro sans
/// `cabinet_id` (émis par `POST /v1/auth/login`), `memberships` est vide.
/// Pour un token `kind:"pharma"` déjà scopé (émis par `select-pharmacy-context`),
/// `pharmacy_memberships` est dérivé directement de ses propres claims (#3853) —
/// sans cette dérivation, un restore de session sur un token pharma persisté
/// obtenait une liste vide et déclenchait une déconnexion silencieuse.
/// Toujours auditée (`read_profile` sur `app_user`, cabinet_id nil UUID sentinel).
pub async fn me(
    State(state): State<AppState>,
    claims: MeClaims,
) -> Result<Json<MeResponse>, AppError> {
    // user_self_select exige app.current_user_id : on le pose en SET LOCAL.
    let mut etx = state.db.begin().await.map_err(|_| AppError::Internal)?;
    sqlx::query("SELECT set_config('app.current_user_id', $1, true)")
        .bind(claims.sub.to_string())
        .execute(&mut *etx)
        .await
        .map_err(|_| AppError::Internal)?;
    let row = sqlx::query("SELECT email, first_name, last_name FROM app_user WHERE id = $1")
        .bind(claims.sub)
        .fetch_optional(&mut *etx)
        .await
        .map_err(|_| AppError::Internal)?
        .ok_or(AppError::Unauthorized)?;
    etx.commit().await.map_err(|_| AppError::Internal)?;

    let email: String = row.try_get("email").map_err(|_| AppError::Internal)?;
    let first_name: Option<String> = row.try_get("first_name").map_err(|_| AppError::Internal)?;
    let last_name: Option<String> = row.try_get("last_name").map_err(|_| AppError::Internal)?;
    // #6170 (même cause que #6165) : le shell pro n'affiche jamais l'identité
    // réelle faute de display_name exposé par /me — first_name/last_name
    // existent déjà sur app_user (migration 0021) mais n'étaient jamais lus ici.
    let display_name = [first_name, last_name]
        .into_iter()
        .flatten()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    let display_name = if display_name.is_empty() {
        None
    } else {
        Some(display_name)
    };

    // Pour les tokens pro (login ou register), retourne tous les memberships actifs
    // via user_all_memberships() (SECURITY DEFINER — contourne la RLS cabinet-scoped).
    let memberships = if claims.kind == "pro" {
        let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;
        sqlx::query("SELECT set_config('app.current_user_id', $1, true)")
            .bind(claims.sub.to_string())
            .execute(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;
        let rows = sqlx::query(
            "SELECT cabinet_id, role, secretariat_id, cabinet_name \
             FROM user_all_memberships($1)",
        )
        .bind(claims.sub)
        .fetch_all(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
        tx.commit().await.map_err(|_| AppError::Internal)?;

        // Mapping cabinet_id -> practitioner_id (#6251) : `practitioner` est une
        // table tenant, RLS fail-closed FORCE (migration 0011) — une requête
        // directe sur une connexion nue (sans `app.current_cabinet_id`, il n'y a
        // pas UN cabinet à poser puisque l'utilisateur peut en avoir plusieurs)
        // renvoie toujours 0 ligne, `practitioner_id` toujours absent malgré des
        // données correctes (#6504, récidive de #6446). `user_practitioner_ids()`
        // (migration 0254, SECURITY DEFINER — même pattern que
        // `user_all_memberships`) contourne cette RLS. `session.userId`
        // (= claims.sub, un `app_user.id`) n'est PAS un `practitioner_id` — ce
        // sont deux entités distinctes (`practitioner.user_id` référence l'une
        // vers l'autre) ; sans cette résolution, le front n'a aucun moyen de
        // savoir quel practitioner_id correspond à l'utilisateur connecté.
        let practitioner_ids_by_cabinet: std::collections::HashMap<Uuid, Uuid> =
            sqlx::query("SELECT cabinet_id, practitioner_id FROM user_practitioner_ids($1)")
                .bind(claims.sub)
                .fetch_all(&state.db)
                .await
                .map_err(|_| AppError::Internal)?
                .into_iter()
                .map(|r| {
                    let cabinet_id: Uuid =
                        r.try_get("cabinet_id").map_err(|_| AppError::Internal)?;
                    let practitioner_id: Uuid = r
                        .try_get("practitioner_id")
                        .map_err(|_| AppError::Internal)?;
                    Ok((cabinet_id, practitioner_id))
                })
                .collect::<Result<_, AppError>>()?;

        rows.into_iter()
            .map(|r| {
                let cid: Uuid = r.try_get("cabinet_id").map_err(|_| AppError::Internal)?;
                let role: String = r.try_get("role").map_err(|_| AppError::Internal)?;
                let secretariat_id: Option<Uuid> = r
                    .try_get("secretariat_id")
                    .map_err(|_| AppError::Internal)?;
                let cabinet_name: String =
                    r.try_get("cabinet_name").map_err(|_| AppError::Internal)?;
                let practitioner_id = practitioner_ids_by_cabinet.get(&cid).copied();
                Ok(CabinetMembership {
                    cabinet_id: cid,
                    role,
                    secretariat_id,
                    cabinet_name,
                    practitioner_id,
                })
            })
            .collect::<Result<Vec<_>, AppError>>()?
    } else {
        vec![]
    };

    // Memberships pharmacie (tenant dédié, cf. migration 0121) : mêmes tokens de
    // login `kind == "pro"`, résolus via user_pharmacy_memberships() (SECURITY
    // DEFINER — contourne la RLS pharmacy-scoped). Permet au front pharmacie de
    // savoir quel contexte proposer avant POST /v1/auth/select-pharmacy-context.
    //
    // `kind == "pharma"` (#3853) : le token DÉJÀ scopé porte pharmacy_id/role
    // dans ses propres claims — pas besoin de requête, on les redérive tels
    // quels. Avant ce fix, `pharmacy_memberships` restait vide pour ce kind :
    // au restore de session (reload de page), le front persiste le DERNIER
    // token (celui de select-pharmacy-context, kind=pharma, jamais kind=pro),
    // relit `/me`, obtient `pharmacy_memberships:[]`, et déconnecte
    // silencieusement le pharmacien en effaçant son token pourtant valide.
    let pharmacy_memberships = if claims.kind == "pro" {
        let rows = sqlx::query(
            "SELECT pharmacy_id, role, pharmacy_name FROM user_pharmacy_memberships($1)",
        )
        .bind(claims.sub)
        .fetch_all(&state.db)
        .await
        .map_err(|_| AppError::Internal)?;
        rows.into_iter()
            .map(|r| {
                let pharmacy_id: Uuid = r.try_get("pharmacy_id").map_err(|_| AppError::Internal)?;
                let role: String = r.try_get("role").map_err(|_| AppError::Internal)?;
                let pharmacy_name: String =
                    r.try_get("pharmacy_name").map_err(|_| AppError::Internal)?;
                Ok(PharmacyMembership {
                    pharmacy_id,
                    role,
                    pharmacy_name,
                })
            })
            .collect::<Result<Vec<_>, AppError>>()?
    } else if claims.kind == "pharma" {
        match (claims.pharmacy_id, claims.role.clone()) {
            (Some(pharmacy_id), Some(role)) => {
                // Token déjà scopé (#3853) : pharmacy_id/role viennent des
                // claims, mais leur nom n'y est pas porté — on le redérive
                // via la même fonction SECURITY DEFINER (contourne la RLS
                // pharmacy-scoped, cf. select_pharmacy_context.rs).
                let row = sqlx::query(
                    "SELECT pharmacy_name FROM user_pharmacy_memberships($1) \
                     WHERE pharmacy_id = $2",
                )
                .bind(claims.sub)
                .bind(pharmacy_id)
                .fetch_optional(&state.db)
                .await
                .map_err(|_| AppError::Internal)?;
                let pharmacy_name = row
                    .and_then(|r| r.try_get::<String, _>("pharmacy_name").ok())
                    .unwrap_or_default();
                vec![PharmacyMembership {
                    pharmacy_id,
                    role,
                    pharmacy_name,
                }]
            }
            _ => vec![],
        }
    } else {
        vec![]
    };

    // Audit log : entité plateforme → nil UUID comme sentinel cabinet_id.
    let mut atx = state.db.begin().await.map_err(|_| AppError::Internal)?;
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(Uuid::nil().to_string())
        .execute(&mut *atx)
        .await
        .map_err(|_| AppError::Internal)?;
    sqlx::query(
        "INSERT INTO audit_log \
         (cabinet_id, actor_id, actor_role, action, entity, entity_id, metadata) \
         VALUES ($1, $2, $3, 'read_profile', 'app_user', $4, $5)",
    )
    .bind(Uuid::nil())
    .bind(claims.sub)
    .bind(&claims.kind)
    .bind(claims.sub)
    .bind(json!({}))
    .execute(&mut *atx)
    .await
    .map_err(|_| AppError::Internal)?;
    atx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        user_id = %claims.sub,
        kind = %claims.kind,
        "profile read"
    );

    Ok(Json(MeResponse {
        user_id: claims.sub,
        email,
        kind: claims.kind,
        account_id: claims.account_id,
        display_name,
        memberships,
        pharmacy_memberships,
    }))
}

/// Corps de `PATCH /v1/me`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PatchMeBody {
    first_name: Option<String>,
    last_name: Option<String>,
}

/// Réponse de `PATCH /v1/me`.
#[derive(Serialize)]
pub struct PatchMeResponse {
    user_id: Uuid,
    display_name: Option<String>,
}

/// `PATCH /v1/me` — renseigne le nom affichable d'un compte pro (#6850).
///
/// Comptes pro uniquement (`ProClaims`) : les patients passent par `PATCH
/// /v1/account` (`patient_account`, distinct de `app_user`). `app_user.
/// first_name`/`last_name` sont la seule source de nom pour un pro qui n'est
/// pas praticien (pas de ligne `provider`, donc pas de `display_name`
/// cabinet) — déjà lus par `GET /v1/me` (#6170) et par la résolution de
/// `sender_name` de la messagerie d'équipe (`cabinet_team_messages.rs`).
/// Avant cette route, rien ne permettait de les renseigner : un secrétaire
/// restait indéfiniment affiché sous le repli "Membre du cabinet".
/// Champs absents = non modifiés (COALESCE, même convention que `PATCH
/// /v1/account`). Vide/blanc ou > 100 caractères → `422`.
pub async fn patch_me(
    State(state): State<AppState>,
    claims: ProClaims,
    Json(body): Json<PatchMeBody>,
) -> Result<Json<PatchMeResponse>, AppError> {
    if body
        .first_name
        .as_deref()
        .is_some_and(|s| s.trim().is_empty() || s.chars().count() > 100)
        || body
            .last_name
            .as_deref()
            .is_some_and(|s| s.trim().is_empty() || s.chars().count() > 100)
    {
        return Err(AppError::ValidationError);
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_user_id', $1, true)")
        .bind(claims.sub.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(
        "UPDATE app_user \
         SET first_name = COALESCE($1, first_name), \
             last_name  = COALESCE($2, last_name) \
         WHERE id = $3 \
         RETURNING first_name, last_name",
    )
    .bind(body.first_name.as_deref())
    .bind(body.last_name.as_deref())
    .bind(claims.sub)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let first_name: Option<String> = row.try_get("first_name").map_err(|_| AppError::Internal)?;
    let last_name: Option<String> = row.try_get("last_name").map_err(|_| AppError::Internal)?;
    let display_name = [first_name, last_name]
        .into_iter()
        .flatten()
        .map(|s| s.trim().to_string())
        .filter(|s| !s.is_empty())
        .collect::<Vec<_>>()
        .join(" ");
    let display_name = if display_name.is_empty() {
        None
    } else {
        Some(display_name)
    };

    tracing::info!(user_id = %claims.sub, "profile updated");

    Ok(Json(PatchMeResponse {
        user_id: claims.sub,
        display_name,
    }))
}

/// Lit le JWT dans `Authorization: Bearer <token>`, vérifie la signature.
/// Accepte les tokens patient et pro, extrait `kind` et `account_id`.
#[async_trait]
impl FromRequestParts<AppState> for MeClaims {
    type Rejection = AppError;

    async fn from_request_parts(
        parts: &mut Parts,
        state: &AppState,
    ) -> Result<Self, Self::Rejection> {
        let auth = parts
            .headers
            .get("Authorization")
            .and_then(|v| v.to_str().ok())
            .ok_or(AppError::Unauthorized)?;

        let token = auth.strip_prefix("Bearer ").ok_or(AppError::Unauthorized)?;

        let key = DecodingKey::from_secret(state.jwt_secret.as_bytes());
        let mut validation = Validation::default();
        validation.validate_exp = true;

        decode::<MeClaims>(token, &key, &validation)
            .map(|d| d.claims)
            .map_err(|_| AppError::Unauthorized)
    }
}

/// `POST /v1/pro/register` — crée un compte pro + cabinet + membership admin + provider
/// en une transaction atomique. Émet un JWT portant `cabinet_id` et `role:"admin"`.
///
/// Anti-énumération (#3748) : email déjà pris → `201` générique quand même (aucun
/// compte créé, JWT décoratif sur des IDs jetables), jamais `409 email_taken`.
///
/// Validation (#7218) : `email` syntaxiquement invalide, `siret`/`rpps` non
/// conformes au format réglementaire (14/11 chiffres), ou `raison_sociale`/
/// `first_name`/`last_name` hors bornes → `422 validation_error`.
pub async fn pro_register(
    State(state): State<AppState>,
    Json(body): Json<ProRegisterBody>,
) -> Result<(StatusCode, Json<ProRegisterResponse>), AppError> {
    if body.password.len() < 8 || !body.password.chars().any(|c| c.is_ascii_digit()) {
        return Err(AppError::PasswordPolicy);
    }

    // #7218 : cet endpoint est anonyme et crée un tenant complet (admin + cabinet)
    // sur simple déclaratif — sans validation, un email syntaxiquement invalide
    // rend le compte irrécupérable (aucun canal de contact) dès le mot de passe
    // perdu. Mêmes règles que `POST /v1/auth/register` et `POST /v1/cabinet/members`
    // (#3879) pour l'email, que `POST /v1/account/access-requests` pour la longueur
    // des noms, et que le format réglementaire RPPS (11 chiffres, cf. `pro_verification`).
    if !is_valid_email_format(&body.email) {
        return Err(AppError::ValidationError);
    }

    if body.cabinet.raison_sociale.trim().is_empty()
        || body.cabinet.raison_sociale.chars().count() > 200
        || body.cabinet.specialite.trim().is_empty()
        || body.practitioner.first_name.trim().is_empty()
        || body.practitioner.first_name.chars().count() > 100
        || body.practitioner.last_name.trim().is_empty()
        || body.practitioner.last_name.chars().count() > 100
    {
        return Err(AppError::ValidationError);
    }

    // #7303 : `cabinet.siret` est stocké en `char(14)` — une valeur plus longue
    // fait lever à Postgres `22001 value too long for type character(14)`, remonté
    // en 500 par le `map_err` générique de l'INSERT ci-dessous. Un SIRET est un
    // identifiant à 14 chiffres : toute autre forme est une entrée invalide, pas
    // une panne serveur (referme aussi la moitié « SIRET » de #7218).
    if let Some(siret) = &body.cabinet.siret {
        if !siret.is_empty() && (siret.len() != 14 || !siret.chars().all(|c| c.is_ascii_digit())) {
            return Err(AppError::ValidationError);
        }
    }

    // RPPS : identifiant réglementaire du praticien, 11 chiffres (même règle que
    // `POST /v1/pro/verification`). Optionnel ici (vérifié plus tard via ce même
    // endpoint), mais s'il est fourni il doit être plausible — pas du texte libre.
    if let Some(rpps) = &body.practitioner.rpps {
        if !rpps.is_empty() && (rpps.len() != 11 || !rpps.chars().all(|c| c.is_ascii_digit())) {
            return Err(AppError::ValidationError);
        }
    }

    let salt = SaltString::generate(&mut OsRng);
    let password_hash = Argon2::default()
        .hash_password(body.password.as_bytes(), &salt)
        .map_err(|_| AppError::Internal)?
        .to_string();

    // Pre-generate UUIDs so we can avoid RETURNING on RLS-protected tables.
    // app_user has FORCE RLS (migration 0045): RETURNING id would be blocked by the
    // user_self_select policy (requires app.current_user_id = id, not yet set at insert time).
    // cabinet has FORCE RLS: WITH CHECK requires id = current_setting('app.current_cabinet_id').
    let user_id = Uuid::new_v4();
    let cabinet_id = Uuid::new_v4();

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    // Insert app_user with explicit id — no RETURNING needed (we already know user_id).
    // #6745 : `first_name`/`last_name` sont validés ci-dessus (non vides, ≤100
    // caractères) mais n'étaient jusqu'ici jamais écrits sur `app_user` — à la
    // différence de `post_cabinet_members`, qui les persiste déjà pour tout
    // rôle. Conséquence : `GET /me` (`display_name`) et la messagerie interne
    // (`cabinet_team_messages.rs`, repli "Membre du cabinet") n'avaient aucune
    // identité à lire pour ce compte en dehors de `provider.display_name`.
    let insert_result = sqlx::query(
        "INSERT INTO app_user (id, email, password_hash, kind, first_name, last_name) \
         VALUES ($1, $2, $3, 'pro', $4, $5)",
    )
    .bind(user_id)
    .bind(&body.email)
    .bind(&password_hash)
    .bind(&body.practitioner.first_name)
    .bind(&body.practitioner.last_name)
    .execute(&mut *tx)
    .await;
    if let Err(e) = insert_result {
        if is_unique_violation(&e) {
            // Anti-énumération (#3748) : un 409 email_taken vs 201 est un oracle
            // fiable d'existence de compte sur un endpoint anonyme sans rate-limit
            // ni CAPTCHA. `tx` n'est jamais commit (drop = rollback implicite) —
            // aucune écriture, aucun compte réel ni token n'accède au compte
            // d'autrui. Réponse 201 structurellement indiscernable d'un succès :
            // mêmes types de champs, un vrai JWT signé (même format/longueur),
            // mais portant des IDs jetables jamais persistés en base — inutilisable
            // pour accéder à quoi que ce soit.
            tracing::warn!(
                "pro_register: tentative sur un email déjà pris (anti-énumération, aucun compte créé)"
            );
            let decoy_user_id = Uuid::new_v4();
            let decoy_cabinet_id = Uuid::new_v4();
            let exp = SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_secs()
                + 900;
            let decoy_claims = ProRegisterClaims {
                sub: decoy_user_id,
                kind: "pro".to_string(),
                cabinet_id: decoy_cabinet_id,
                role: "admin".to_string(),
                secretariat_id: None,
                exp,
            };
            let access_token = encode(
                &Header::default(),
                &decoy_claims,
                &EncodingKey::from_secret(state.jwt_secret.as_bytes()),
            )
            .map_err(|_| AppError::Internal)?;
            return Ok((
                StatusCode::CREATED,
                Json(ProRegisterResponse {
                    account_id: decoy_user_id,
                    cabinet_id: decoy_cabinet_id,
                    provider_id: Uuid::new_v4(),
                    access_token,
                }),
            ));
        }
        return Err(AppError::Internal);
    }

    // Scope the tenant GUC to this transaction (SET LOCAL) so subsequent inserts
    // pass the cabinet / cabinet_membership / provider RLS WITH CHECK.
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    sqlx::query(
        "INSERT INTO cabinet (id, raison_sociale, siret, specialite) VALUES ($1, $2, $3, $4)",
    )
    .bind(cabinet_id)
    .bind(&body.cabinet.raison_sociale)
    .bind(&body.cabinet.siret)
    .bind(&body.cabinet.specialite)
    .execute(&mut *tx)
    .await
    .map_err(|e| {
        if is_string_data_right_truncation(&e) {
            AppError::ValidationError
        } else {
            AppError::Internal
        }
    })?;

    sqlx::query(
        "INSERT INTO cabinet_membership (cabinet_id, user_id, role) VALUES ($1, $2, 'admin')",
    )
    .bind(cabinet_id)
    .bind(user_id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let display_name = format!(
        "{} {}",
        body.practitioner.first_name, body.practitioner.last_name
    );

    // Ligne cabinet-interne (0002_cabinet_identity.sql), sans laquelle le cabinet
    // n'a aucun praticien exploitable : `create_cabinet_slot` (scheduling.rs) et
    // `get_cabinet_agenda` ne lisent que `practitioner`, jamais `provider`.
    let practitioner_row = sqlx::query(
        "INSERT INTO practitioner (cabinet_id, user_id, rpps, specialite) \
         VALUES ($1, $2, $3, $4) RETURNING id",
    )
    .bind(cabinet_id)
    .bind(user_id)
    .bind(&body.practitioner.rpps)
    .bind(&body.cabinet.specialite)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    let practitioner_id: Uuid = practitioner_row
        .try_get(0)
        .map_err(|_| AppError::Internal)?;

    // Profil marketplace public, lié au praticien cabinet via `practitioner_id`
    // (colonne nullable, 0009_marketplace.sql) — c'est ce lien que
    // `create_cabinet_slot` utilise pour retrouver le provider associé.
    let provider_row = sqlx::query(
        "INSERT INTO provider (cabinet_id, user_id, practitioner_id, display_name, rpps, adeli) \
         VALUES ($1, $2, $3, $4, $5, $6) RETURNING id",
    )
    .bind(cabinet_id)
    .bind(user_id)
    .bind(practitioner_id)
    .bind(&display_name)
    .bind(&body.practitioner.rpps)
    .bind(&body.practitioner.adeli)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    let provider_id: Uuid = provider_row.try_get(0).map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let exp = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
        + 900;
    let claims = ProRegisterClaims {
        sub: user_id,
        kind: "pro".to_string(),
        cabinet_id,
        role: "admin".to_string(),
        secretariat_id: None,
        exp,
    };
    let access_token = encode(
        &Header::default(),
        &claims,
        &EncodingKey::from_secret(state.jwt_secret.as_bytes()),
    )
    .map_err(|_| AppError::Internal)?;

    Ok((
        StatusCode::CREATED,
        Json(ProRegisterResponse {
            account_id: user_id,
            cabinet_id,
            provider_id,
            access_token,
        }),
    ))
}

/// Réponse de `GET /v1/cabinet`.
#[derive(Serialize)]
pub struct CabinetResponse {
    id: Uuid,
    name: String,
    siret: Option<String>,
    settings: Value,
}

/// Forme interne : extrait `kind` et `cabinet_id` optionnel pour le double-décodage.
#[derive(Deserialize)]
struct KindClaims {
    kind: String,
    cabinet_id: Option<Uuid>,
    sub: Uuid,
}

/// Claims JWT pro (tous rôles) — extrait du token portant `cabinet_id`.
///
/// Renvoie `401` si le token est absent ou invalide, `403` si `kind != "pro"`.
#[derive(Debug, Deserialize)]
pub(crate) struct ProMemberClaims {
    pub(crate) sub: Uuid,
    pub(crate) cabinet_id: Uuid,
}

#[async_trait]
impl FromRequestParts<AppState> for ProMemberClaims {
    type Rejection = AppError;

    async fn from_request_parts(
        parts: &mut Parts,
        state: &AppState,
    ) -> Result<Self, Self::Rejection> {
        let auth = parts
            .headers
            .get("Authorization")
            .and_then(|v| v.to_str().ok())
            .ok_or(AppError::Unauthorized)?;

        let token = auth.strip_prefix("Bearer ").ok_or(AppError::Unauthorized)?;

        let key = DecodingKey::from_secret(state.jwt_secret.as_bytes());
        let mut validation = Validation::default();
        validation.validate_exp = true;

        let basic = decode::<KindClaims>(token, &key, &validation)
            .map(|d| d.claims)
            .map_err(|_| AppError::Unauthorized)?;

        if basic.kind != "pro" {
            return Err(AppError::Forbidden);
        }

        let cabinet_id = basic.cabinet_id.ok_or(AppError::Unauthorized)?;

        Ok(ProMemberClaims {
            sub: basic.sub,
            cabinet_id,
        })
    }
}

/// `GET /v1/cabinet` — retourne le cabinet courant du porteur du token pro.
///
/// `cabinet_id` extrait du JWT (jamais du body/query). RLS-scoped via `set_config`.
pub async fn get_cabinet(
    State(state): State<AppState>,
    claims: ProMemberClaims,
) -> Result<Json<CabinetResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query("SELECT id, raison_sociale, siret, settings FROM cabinet WHERE id = $1")
        .bind(claims.cabinet_id)
        .fetch_one(&mut *tx)
        .await
        .map_err(|_| AppError::NotFound)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let name: String = row
        .try_get("raison_sociale")
        .map_err(|_| AppError::Internal)?;
    let siret: Option<String> = row
        .try_get::<Option<String>, _>("siret")
        .map_err(|_| AppError::Internal)?
        .map(|s| s.trim().to_string());
    let settings: Value = row.try_get("settings").map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        "cabinet settings queried"
    );

    Ok(Json(CabinetResponse {
        id,
        name,
        siret,
        settings,
    }))
}

/// Corps de la requête `PATCH /v1/cabinet`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PatchCabinetBody {
    pub name: Option<String>,
    pub address: Option<String>,
    pub phone: Option<String>,
    pub siret: Option<String>,
    pub settings: Option<Value>,
}

/// `PATCH /v1/cabinet` — édite les réglages/infos pratiques du cabinet (admin uniquement).
///
/// Merge patch : les champs absents du body restent inchangés. `address` est fusionné à
/// plat dans le JSONB `settings` (`settings.address`), `phone` sous `settings.contact.phone`
/// (shape lue par `cabinet_vcard`/`cabinet_info`). Toute modification est auditée dans `audit_log`.
pub async fn patch_cabinet(
    State(state): State<AppState>,
    claims: ProAdminClaims,
    Json(body): Json<PatchCabinetBody>,
) -> Result<Json<CabinetResponse>, AppError> {
    if let Some(name) = &body.name {
        crate::text_validation::reject_nul_byte(name)?;
        if name.trim().is_empty() {
            return Err(AppError::ValidationError);
        }
    }
    if let Some(siret) = &body.siret {
        crate::text_validation::reject_nul_byte(siret)?;
    }
    if let Some(addr) = &body.address {
        crate::text_validation::reject_nul_byte(addr)?;
    }
    if let Some(phone) = &body.phone {
        crate::text_validation::reject_nul_byte(phone)?;
    }
    if let Some(s) = &body.settings {
        crate::text_validation::reject_nul_byte_in_json(s)?;
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Snapshot avant modification pour l'audit log.
    let old = sqlx::query("SELECT raison_sociale, siret, settings FROM cabinet WHERE id = $1")
        .bind(claims.cabinet_id)
        .fetch_one(&mut *tx)
        .await
        .map_err(|_| AppError::NotFound)?;
    let old_name: String = old
        .try_get("raison_sociale")
        .map_err(|_| AppError::Internal)?;
    let old_siret: Option<String> = old.try_get("siret").map_err(|_| AppError::Internal)?;
    let old_settings: Value = old.try_get("settings").map_err(|_| AppError::Internal)?;

    // Construit le delta settings : address, phone et settings explicites fusionnés.
    let mut settings_delta = serde_json::Map::new();
    if let Some(addr) = &body.address {
        settings_delta.insert("address".to_string(), Value::String(addr.clone()));
    }
    if let Some(phone) = &body.phone {
        // `settings.contact.phone` (pas un champ `phone` à plat) : c'est la shape lue par
        // `cabinet_vcard::build_vcard` et `cabinet_info::get_cabinet_info`. Fusion manuelle
        // pour préserver les autres champs de `contact` (ex: email) déjà présents.
        let mut contact = old_settings
            .get("contact")
            .and_then(|c| c.as_object())
            .cloned()
            .unwrap_or_default();
        contact.insert("phone".to_string(), Value::String(phone.clone()));
        settings_delta.insert("contact".to_string(), Value::Object(contact));
    }
    if let Some(s) = &body.settings {
        if let Some(obj) = s.as_object() {
            for (k, v) in obj {
                settings_delta.insert(k.clone(), v.clone());
            }
        }
    }
    let settings_delta = Value::Object(settings_delta);

    let row = sqlx::query(
        "UPDATE cabinet
         SET
             raison_sociale = COALESCE($1, raison_sociale),
             siret          = COALESCE($2, siret),
             settings       = settings || $3,
             updated_at     = now()
         WHERE id = $4
         RETURNING id, raison_sociale, siret, settings",
    )
    .bind(body.name.as_deref())
    .bind(body.siret.as_deref())
    .bind(&settings_delta)
    .bind(claims.cabinet_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let new_name: String = row
        .try_get("raison_sociale")
        .map_err(|_| AppError::Internal)?;
    let new_siret: Option<String> = row
        .try_get::<Option<String>, _>("siret")
        .map_err(|_| AppError::Internal)?;
    let new_settings: Value = row.try_get("settings").map_err(|_| AppError::Internal)?;

    // Construit les métadonnées d'audit : un objet {champ: {old, new}} par champ modifié.
    let mut changes = serde_json::Map::new();
    if body.name.is_some() && new_name != old_name {
        changes.insert(
            "name".to_string(),
            json!({"old": old_name, "new": new_name}),
        );
    }
    if body.siret.is_some() && new_siret != old_siret {
        changes.insert(
            "siret".to_string(),
            json!({"old": old_siret, "new": new_siret}),
        );
    }
    let settings_changed = settings_delta.as_object().is_some_and(|m| !m.is_empty());
    if settings_changed {
        changes.insert(
            "settings".to_string(),
            json!({"old": old_settings, "new": new_settings}),
        );
    }

    if !changes.is_empty() {
        sqlx::query(
            "INSERT INTO audit_log \
             (cabinet_id, actor_id, actor_role, action, entity, entity_id, metadata) \
             VALUES ($1, $2, 'admin', 'update_cabinet', 'cabinet', $3, $4)",
        )
        .bind(claims.cabinet_id)
        .bind(claims.sub)
        .bind(claims.cabinet_id)
        .bind(Value::Object(changes))
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
    }

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let siret = new_siret.map(|s| s.trim().to_string());

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        "cabinet updated"
    );

    Ok(Json(CabinetResponse {
        id,
        name: new_name,
        siret,
        settings: new_settings,
    }))
}

/// Réponse de `GET /v1/pro/verification`.
#[derive(Serialize)]
pub struct ProVerificationStatusResponse {
    verification_id: Uuid,
    id_type: String,
    identifier: String,
    status: String,
    created_at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    resolved_at: Option<String>,
}

/// `GET /v1/pro/verification` — retourne le statut de la dernière vérification ANS du praticien.
///
/// Renvoie `200` avec le dernier enregistrement `provider_verification` (ORDER BY created_at DESC).
/// Aucun enregistrement → `404`.
///
/// RBAC : le profil provider interrogé est CELUI DE L'APPELANT (`user_id = sub`).
/// Seul un praticien possède un profil provider ; l'endpoint est donc réservé aux
/// rôles `practitioner`/`admin` (`ProPractitionerClaims`) et non à `admin` seul —
/// sinon un praticien ne peut pas consulter son propre statut de vérif (#3412).
pub async fn get_pro_verification(
    State(state): State<AppState>,
    claims: ProPractitionerClaims,
) -> Result<Json<ProVerificationStatusResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Pas de profil provider pour l'appelant (ex. admin non-praticien) → 404 propre,
    // jamais un 500 (#3412).
    let provider_row =
        sqlx::query("SELECT id FROM provider WHERE cabinet_id = $1 AND user_id = $2")
            .bind(claims.cabinet_id)
            .bind(claims.sub)
            .fetch_optional(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?
            .ok_or(AppError::NotFound)?;
    let provider_id: Uuid = provider_row.try_get(0).map_err(|_| AppError::Internal)?;

    let row = sqlx::query(
        "SELECT id, id_type, identifier, status, created_at, resolved_at \
         FROM provider_verification \
         WHERE provider_id = $1 \
         ORDER BY created_at DESC LIMIT 1",
    )
    .bind(provider_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let row = row.ok_or(AppError::NotFound)?;

    let verification_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let id_type: String = row.try_get("id_type").map_err(|_| AppError::Internal)?;
    let identifier: String = row.try_get("identifier").map_err(|_| AppError::Internal)?;
    let status: String = row.try_get("status").map_err(|_| AppError::Internal)?;
    let created_at: chrono::DateTime<chrono::Utc> =
        row.try_get("created_at").map_err(|_| AppError::Internal)?;
    let resolved_at: Option<chrono::DateTime<chrono::Utc>> =
        row.try_get("resolved_at").map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        provider_id = %provider_id,
        verification_id = %verification_id,
        "provider verification status queried"
    );

    Ok(Json(ProVerificationStatusResponse {
        verification_id,
        id_type,
        identifier,
        status,
        created_at: created_at.to_rfc3339(),
        resolved_at: resolved_at.map(|t| t.to_rfc3339()),
    }))
}

fn is_unique_violation(e: &sqlx::Error) -> bool {
    matches!(
        e,
        sqlx::Error::Database(db_err) if db_err.code().as_deref() == Some("23505")
    )
}

/// Détecte une violation de contrainte FOREIGN KEY Postgres (SQLSTATE `23503`),
/// cf. `maintenance.rs`/`cabinet_correspondents.rs`.
fn is_foreign_key_violation(e: &sqlx::Error) -> bool {
    matches!(
        e,
        sqlx::Error::Database(db_err) if db_err.code().as_deref() == Some("23503")
    )
}

/// `22001 string_data_right_truncation` — valeur trop longue pour une colonne à
/// longueur fixe/bornée (ex: `cabinet.siret char(14)`, #7303). Filet de sécurité :
/// la validation d'entrée doit déjà avoir écarté ce cas, mais une violation de ce
/// type reste une faute du client, pas une panne serveur.
fn is_string_data_right_truncation(e: &sqlx::Error) -> bool {
    matches!(
        e,
        sqlx::Error::Database(db_err) if db_err.code().as_deref() == Some("22001")
    )
}

/// Claims JWT pro avec rôle admin — extrait du token émis par `POST /v1/pro/register`.
///
/// `exp` absent du struct : validé par jsonwebtoken sur le JSON brut (`validate_exp = true`).
#[derive(Debug, Deserialize)]
pub(crate) struct ProAdminClaims {
    pub(crate) sub: Uuid,
    /// `cabinet_id` porté par le token (jamais du body/query — invariant tenancy).
    pub(crate) cabinet_id: Uuid,
    role: String,
}

#[async_trait]
impl FromRequestParts<AppState> for ProAdminClaims {
    type Rejection = AppError;

    async fn from_request_parts(
        parts: &mut Parts,
        state: &AppState,
    ) -> Result<Self, Self::Rejection> {
        let auth = parts
            .headers
            .get("Authorization")
            .and_then(|v| v.to_str().ok())
            .ok_or(AppError::Unauthorized)?;

        let token = auth.strip_prefix("Bearer ").ok_or(AppError::Unauthorized)?;

        let key = DecodingKey::from_secret(state.jwt_secret.as_bytes());
        let mut validation = Validation::default();
        validation.validate_exp = true;

        // Première passe : extrait `kind` pour renvoyer 403 (pas 401)
        // si le token est valide mais n'appartient pas à un pro (ex. token
        // patient) — #3806, décoder directement ProAdminClaims (cabinet_id/role
        // obligatoires, absents d'un token patient) faisait échouer serde
        // avant même le test kind, retombant sur 401 Unauthorized.
        let basic = decode::<KindClaims>(token, &key, &validation)
            .map(|d| d.claims)
            .map_err(|_| AppError::Unauthorized)?;

        if basic.kind != "pro" {
            return Err(AppError::Forbidden);
        }

        // Deuxième passe : décode les champs pro obligatoires (cabinet_id, role).
        // Un token `pro` valide dont le porteur n'a pas (encore) de cabinet
        // n'est pas « non authentifié » : 403, pas 401 (#8982).
        let claims = decode::<ProAdminClaims>(token, &key, &validation)
            .map(|d| d.claims)
            .map_err(|_| AppError::Forbidden)?;

        if claims.role != "admin" {
            return Err(AppError::Forbidden);
        }

        Ok(claims)
    }
}

/// Claims JWT pro avec rôle `admin` ou `manager` — pour R13 (provisionnement secrétaire).
///
/// Renvoie `403` si le rôle est `secretary` ou `practitioner`.
#[derive(Debug, Deserialize)]
pub(crate) struct ProAdminOrManagerClaims {
    pub(crate) sub: Uuid,
    pub(crate) cabinet_id: Uuid,
    pub(crate) role: String,
}

#[async_trait]
impl FromRequestParts<AppState> for ProAdminOrManagerClaims {
    type Rejection = AppError;

    async fn from_request_parts(
        parts: &mut Parts,
        state: &AppState,
    ) -> Result<Self, Self::Rejection> {
        let auth = parts
            .headers
            .get("Authorization")
            .and_then(|v| v.to_str().ok())
            .ok_or(AppError::Unauthorized)?;

        let token = auth.strip_prefix("Bearer ").ok_or(AppError::Unauthorized)?;

        let key = DecodingKey::from_secret(state.jwt_secret.as_bytes());
        let mut validation = Validation::default();
        validation.validate_exp = true;

        // Première passe : extrait `kind` pour renvoyer 403 (pas 401) — #3806,
        // même défaut que ProAdminClaims (décoder directement échouait la
        // désérialisation serde pour un token patient, avant le test kind).
        let basic = decode::<KindClaims>(token, &key, &validation)
            .map(|d| d.claims)
            .map_err(|_| AppError::Unauthorized)?;

        if basic.kind != "pro" {
            return Err(AppError::Forbidden);
        }

        // Deuxième passe : décode les champs pro obligatoires (cabinet_id, role).
        // Un token `pro` valide dont le porteur n'a pas (encore) de cabinet
        // n'est pas « non authentifié » : 403, pas 401 (#8982).
        let claims = decode::<ProAdminOrManagerClaims>(token, &key, &validation)
            .map(|d| d.claims)
            .map_err(|_| AppError::Forbidden)?;

        if claims.role != "admin" && claims.role != "manager" {
            return Err(AppError::Forbidden);
        }

        Ok(claims)
    }
}

/// Claims JWT pro avec rôle praticien (`practitioner` ou `admin`) — rejette `secretary`.
///
/// Permet l'accès aux endpoints cliniques non accessibles au secrétariat (§07 §4.1).
#[derive(Debug, Deserialize)]
pub(crate) struct ProPractitionerClaims {
    pub(crate) sub: Uuid,
    pub(crate) cabinet_id: Uuid,
    pub(crate) role: String,
}

#[async_trait]
impl FromRequestParts<AppState> for ProPractitionerClaims {
    type Rejection = AppError;

    async fn from_request_parts(
        parts: &mut Parts,
        state: &AppState,
    ) -> Result<Self, Self::Rejection> {
        let auth = parts
            .headers
            .get("Authorization")
            .and_then(|v| v.to_str().ok())
            .ok_or(AppError::Unauthorized)?;

        let token = auth.strip_prefix("Bearer ").ok_or(AppError::Unauthorized)?;

        let key = DecodingKey::from_secret(state.jwt_secret.as_bytes());
        let mut validation = Validation::default();
        validation.validate_exp = true;

        // Première passe : extrait `kind` pour renvoyer 403 (pas 401)
        // si le token est valide mais n'appartient pas à un pro (ex. token patient).
        let basic = decode::<KindClaims>(token, &key, &validation)
            .map(|d| d.claims)
            .map_err(|_| AppError::Unauthorized)?;

        if basic.kind != "pro" {
            return Err(AppError::Forbidden);
        }

        // Deuxième passe : décode les champs pro obligatoires (cabinet_id, role).
        // Un token `pro` valide dont le porteur n'a pas (encore) de cabinet
        // n'est pas « non authentifié » : 403, pas 401 (#8982).
        let claims = decode::<ProPractitionerClaims>(token, &key, &validation)
            .map(|d| d.claims)
            .map_err(|_| AppError::Forbidden)?;

        // `manager` est un rôle de secrétariat (front-office, créé via
        // /cabinet/secretariats/:id/staff) : même tier non-clinique que
        // `secretary` (§07 §4.1 — le secrétariat n'accède pas au contenu
        // clinique). Sans ce blocage il lisait dossier médical, notes et
        // ordonnances (#5718).
        if claims.role == "secretary" || claims.role == "manager" {
            return Err(AppError::Forbidden);
        }

        Ok(claims)
    }
}

/// Claims JWT pharmacie, tout rôle actif (`pharmacist`, `preparator`, `admin`).
///
/// Émis par `POST /v1/auth/select-pharmacy-context` (`kind == "pharma"`).
/// Renvoie `401` si absent/invalide, `403` si `kind != "pharma"` — un token
/// pro ou patient ne peut jamais ouvrir l'espace pharmacie (cloisonnement
/// structurel, docs/07 §4).
#[derive(Debug, Deserialize)]
pub(crate) struct PharmaMemberClaims {
    pub(crate) sub: Uuid,
    pub(crate) pharmacy_id: Uuid,
    #[allow(dead_code)] // consommé au lot B3 (reject réservé pharmacist/admin)
    pub(crate) role: String,
}

#[async_trait]
impl FromRequestParts<AppState> for PharmaMemberClaims {
    type Rejection = AppError;

    async fn from_request_parts(
        parts: &mut Parts,
        state: &AppState,
    ) -> Result<Self, Self::Rejection> {
        let auth = parts
            .headers
            .get("Authorization")
            .and_then(|v| v.to_str().ok())
            .ok_or(AppError::Unauthorized)?;

        let token = auth.strip_prefix("Bearer ").ok_or(AppError::Unauthorized)?;

        let key = DecodingKey::from_secret(state.jwt_secret.as_bytes());
        let mut validation = Validation::default();
        validation.validate_exp = true;

        // Première passe : extrait uniquement `kind` pour renvoyer 403 (pas 401)
        // si le token est valide mais n'est pas un token pharmacie (ex. pro/patient).
        let basic = decode::<KindClaims>(token, &key, &validation)
            .map(|d| d.claims)
            .map_err(|_| AppError::Unauthorized)?;

        if basic.kind != "pharma" {
            return Err(AppError::Forbidden);
        }

        // Deuxième passe : décode les champs pharmacie obligatoires.
        let claims = decode::<PharmaMemberClaims>(token, &key, &validation)
            .map(|d| d.claims)
            .map_err(|_| AppError::Unauthorized)?;

        Ok(claims)
    }
}

/// Claims JWT pharmacie avec rôle décisionnaire (`pharmacist` ou `admin`) —
/// rejette `preparator` (403). Requis pour refuser une commande ou envoyer
/// un devis.
#[derive(Debug, Deserialize)]
pub(crate) struct PharmaPharmacistClaims {
    pub(crate) sub: Uuid,
    pub(crate) pharmacy_id: Uuid,
    role: String,
}

#[async_trait]
impl FromRequestParts<AppState> for PharmaPharmacistClaims {
    type Rejection = AppError;

    async fn from_request_parts(
        parts: &mut Parts,
        state: &AppState,
    ) -> Result<Self, Self::Rejection> {
        let auth = parts
            .headers
            .get("Authorization")
            .and_then(|v| v.to_str().ok())
            .ok_or(AppError::Unauthorized)?;

        let token = auth.strip_prefix("Bearer ").ok_or(AppError::Unauthorized)?;

        let key = DecodingKey::from_secret(state.jwt_secret.as_bytes());
        let mut validation = Validation::default();
        validation.validate_exp = true;

        let basic = decode::<KindClaims>(token, &key, &validation)
            .map(|d| d.claims)
            .map_err(|_| AppError::Unauthorized)?;

        if basic.kind != "pharma" {
            return Err(AppError::Forbidden);
        }

        let claims = decode::<PharmaPharmacistClaims>(token, &key, &validation)
            .map(|d| d.claims)
            .map_err(|_| AppError::Unauthorized)?;

        if claims.role != "pharmacist" && claims.role != "admin" {
            return Err(AppError::Forbidden);
        }

        Ok(claims)
    }
}

/// Claims JWT pro avec accès secrétariat+ (secretary, practitioner, admin).
///
/// Renvoie `401` si absent/invalide, `403` si `kind != "pro"`.
/// `role` est exposé pour le cloisonnement clinique R.4127-72 (motif admin vs clinique).
/// `secretariat_id` présent uniquement pour les secrétaires (R10 : filtrage scope secrétariat).
#[derive(Debug, Deserialize)]
pub(crate) struct ProSecretaryPlusClaims {
    pub(crate) sub: Uuid,
    pub(crate) cabinet_id: Uuid,
    pub(crate) role: String,
    #[serde(default)]
    pub(crate) secretariat_id: Option<Uuid>,
}

#[async_trait]
impl FromRequestParts<AppState> for ProSecretaryPlusClaims {
    type Rejection = AppError;

    async fn from_request_parts(
        parts: &mut Parts,
        state: &AppState,
    ) -> Result<Self, Self::Rejection> {
        let auth = parts
            .headers
            .get("Authorization")
            .and_then(|v| v.to_str().ok())
            .ok_or(AppError::Unauthorized)?;

        let token = auth.strip_prefix("Bearer ").ok_or(AppError::Unauthorized)?;

        let key = DecodingKey::from_secret(state.jwt_secret.as_bytes());
        let mut validation = Validation::default();
        validation.validate_exp = true;

        // Première passe : extrait uniquement `kind` pour renvoyer 403 (pas 401)
        // si le token est valide mais n'appartient pas à un pro (ex. token patient).
        let basic = decode::<KindClaims>(token, &key, &validation)
            .map(|d| d.claims)
            .map_err(|_| AppError::Unauthorized)?;

        if basic.kind != "pro" {
            return Err(AppError::Forbidden);
        }

        // Deuxième passe : décode les champs pro obligatoires (cabinet_id, role).
        // Un token `pro` valide dont le porteur n'a pas (encore) de cabinet
        // n'est pas « non authentifié » : 403, pas 401 (#8982).
        let claims = decode::<ProSecretaryPlusClaims>(token, &key, &validation)
            .map(|d| d.claims)
            .map_err(|_| AppError::Forbidden)?;

        Ok(claims)
    }
}

/// Claims JWT émis par `POST /v1/auth/select-pharmacy-context` —
/// porte `pharmacy_id` + `role` avec `kind = "pharma"`.
///
/// GUC et audience distincts du tenant cabinet : un token pharma est rejeté
/// (403) par tous les extracteurs `Pro*Claims`, et réciproquement.
#[derive(Serialize, Deserialize)]
pub(crate) struct PharmaContextClaims {
    pub(crate) sub: Uuid,
    pub(crate) kind: String,
    pub(crate) pharmacy_id: Uuid,
    pub(crate) role: String,
    pub(crate) exp: u64,
}

/// Claims JWT émis par `POST /v1/auth/select-nurse-context` — porte `nurse_id` +
/// `role` avec `kind = "nurse"`. GUC et audience distincts des tenants
/// cabinet/pharmacie : un token nurse est rejeté (403) par les extracteurs
/// `Pro*Claims`/`Pharma*Claims`, et réciproquement. Clone de `PharmaContextClaims`.
#[derive(Serialize, Deserialize)]
pub(crate) struct NurseContextClaims {
    pub(crate) sub: Uuid,
    pub(crate) kind: String,
    pub(crate) nurse_id: Uuid,
    pub(crate) role: String,
    pub(crate) exp: u64,
}

/// Extracteur des endpoints `/v1/nurse/*` : exige un token `kind:"nurse"` (issu de
/// select-nurse-context). Clone de `PharmaMemberClaims` (double passe : 403 si le
/// token est valide mais pas un token infirmier).
#[derive(Debug, Deserialize)]
pub(crate) struct NurseMemberClaims {
    #[allow(dead_code)] // présent dans le JWT ; les handlers scopent via nurse_id
    pub(crate) sub: Uuid,
    pub(crate) nurse_id: Uuid,
    #[allow(dead_code)] // consommé par les endpoints réservés au rôle admin
    pub(crate) role: String,
}

#[async_trait]
impl FromRequestParts<AppState> for NurseMemberClaims {
    type Rejection = AppError;

    async fn from_request_parts(
        parts: &mut Parts,
        state: &AppState,
    ) -> Result<Self, Self::Rejection> {
        let auth = parts
            .headers
            .get("Authorization")
            .and_then(|v| v.to_str().ok())
            .ok_or(AppError::Unauthorized)?;

        let token = auth.strip_prefix("Bearer ").ok_or(AppError::Unauthorized)?;

        let key = DecodingKey::from_secret(state.jwt_secret.as_bytes());
        let mut validation = Validation::default();
        validation.validate_exp = true;

        // Première passe : `kind` seul → 403 (pas 401) si le token est valide mais
        // n'est pas un token infirmier (ex. pro/pharma/patient).
        let basic = decode::<KindClaims>(token, &key, &validation)
            .map(|d| d.claims)
            .map_err(|_| AppError::Unauthorized)?;

        if basic.kind != "nurse" {
            return Err(AppError::Forbidden);
        }

        // Deuxième passe : décode les champs infirmier obligatoires.
        let claims = decode::<NurseMemberClaims>(token, &key, &validation)
            .map(|d| d.claims)
            .map_err(|_| AppError::Unauthorized)?;

        Ok(claims)
    }
}

/// Corps de la requête `PATCH /v1/cabinet/provider`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PatchProviderBody {
    bio: Option<String>,
    specialite: Option<String>,
    langues: Option<Vec<String>>,
    pmr: Option<bool>,
}

/// Réponse de `PATCH /v1/cabinet/provider`.
#[derive(Serialize)]
pub struct ProviderProfileResponse {
    id: Uuid,
    bio: Option<String>,
    specialite: Option<String>,
    langues: Option<Vec<String>>,
    pmr: Option<bool>,
    is_listed: bool,
    rpps_verified: bool,
}

/// `PATCH /v1/cabinet/provider` — met à jour le profil public du praticien.
///
/// Champs absents du body = non modifiés (COALESCE SQL). `is_listed` et
/// `rpps_verified` ne sont pas modifiables ici (§07 §4.7). Rôle `secretary` → 403.
pub async fn patch_cabinet_provider(
    State(state): State<AppState>,
    claims: ProPractitionerClaims,
    Json(body): Json<PatchProviderBody>,
) -> Result<Json<ProviderProfileResponse>, AppError> {
    // Postgres refuse l'octet NUL dans `text`/`text[]` : sans cette garde le
    // bind échoue et remonte en 500 au lieu du 422 attendu (#4776).
    if let Some(bio) = &body.bio {
        crate::text_validation::reject_nul_byte(bio)?;
    }
    if let Some(specialite) = &body.specialite {
        crate::text_validation::reject_nul_byte(specialite)?;
    }
    if let Some(langues) = &body.langues {
        for langue in langues {
            crate::text_validation::reject_nul_byte(langue)?;
        }
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(
        "UPDATE provider
         SET
             bio        = COALESCE($1, bio),
             specialite = COALESCE($2, specialite),
             languages  = COALESCE($3::text[], languages),
             pmr        = COALESCE($4, pmr)
         WHERE cabinet_id = $5 AND user_id = $6
         RETURNING id, bio, specialite, languages, pmr, is_listed, rpps_verified",
    )
    .bind(&body.bio)
    .bind(&body.specialite)
    .bind(&body.langues)
    .bind(body.pmr)
    .bind(claims.cabinet_id)
    .bind(claims.sub)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let bio: Option<String> = row.try_get("bio").map_err(|_| AppError::Internal)?;
    let specialite: Option<String> = row.try_get("specialite").map_err(|_| AppError::Internal)?;
    let langues: Option<Vec<String>> = row.try_get("languages").map_err(|_| AppError::Internal)?;
    let pmr: Option<bool> = row.try_get("pmr").map_err(|_| AppError::Internal)?;
    let is_listed: bool = row.try_get("is_listed").map_err(|_| AppError::Internal)?;
    let rpps_verified: bool = row
        .try_get("rpps_verified")
        .map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        provider_id = %id,
        "provider profile updated"
    );

    Ok(Json(ProviderProfileResponse {
        id,
        bio,
        specialite,
        langues,
        pmr,
        is_listed,
        rpps_verified,
    }))
}

/// Un membre du cabinet tel que retourné par `GET /v1/cabinet/members`.
#[derive(Serialize)]
pub struct CabinetMemberItem {
    user_id: Uuid,
    cabinet_id: Uuid,
    email: String,
    first_name: Option<String>,
    last_name: Option<String>,
    role: String,
    active: bool,
    joined_at: String,
}

/// Query de `GET /v1/cabinet/members`.
#[derive(Deserialize)]
pub struct ListCabinetMembersQuery {
    /// `limit` (défaut 200, max 500) et `offset` bornent le résultat (#8930 :
    /// avant, l'endpoint renvoyait tout le roster du cabinet, sans aucune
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

/// `GET /v1/cabinet/members[?limit=&offset=]` — liste tous les membres (y compris inactifs) du cabinet courant.
///
/// Accès secrétariat+ (secretary, practitioner, admin) — #7351 : lire le
/// roster de son propre cabinet n'est pas un acte d'administration, c'est le
/// pré-requis du sélecteur « Assigné à » des tâches (#7210/#7211), inatteignable
/// pour ces deux rôles tant que l'endpoint était réservé à `admin`.
/// `cabinet_id` toujours extrait du JWT. RLS scoped via `SET LOCAL`.
///
/// `limit`/`offset` bornent le résultat ; `?page`/`?per_page`/`?perPage`/
/// `?pageSize` sont refusés explicitement (`400 unsupported_pagination_param`,
/// #8930 : avant, aucun extracteur de pagination n'existait et l'endpoint
/// rendait systématiquement le roster entier, quels que soient les
/// paramètres fournis).
pub async fn get_cabinet_members(
    State(state): State<AppState>,
    claims: ProSecretaryPlusClaims,
    Query(params): Query<ListCabinetMembersQuery>,
) -> Result<Json<Vec<CabinetMemberItem>>, AppError> {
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

    // La RLS user_self_select (migration 0045) bloque le JOIN avec app_user si
    // app.current_user_id ne correspond pas à chaque ligne. On récupère d'abord
    // les membership depuis cabinet_membership (accessible sous la RLS cabinet),
    // puis on pose app.current_user_id pour chaque membre afin de lire son email.
    let cm_rows = sqlx::query(
        "SELECT user_id, role, active, created_at AS joined_at \
         FROM cabinet_membership \
         WHERE cabinet_id = $1 \
         ORDER BY created_at ASC \
         LIMIT $2 OFFSET $3",
    )
    .bind(claims.cabinet_id)
    .bind(limit)
    .bind(offset)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let mut members: Vec<CabinetMemberItem> = Vec::with_capacity(cm_rows.len());
    for row in cm_rows {
        let user_id: Uuid = row.try_get("user_id").map_err(|_| AppError::Internal)?;
        let role: String = row.try_get("role").map_err(|_| AppError::Internal)?;
        let active: bool = row.try_get("active").map_err(|_| AppError::Internal)?;
        let joined_at: chrono::DateTime<chrono::Utc> =
            row.try_get("joined_at").map_err(|_| AppError::Internal)?;

        // Pose current_user_id pour satisfaire user_self_select lors du SELECT email.
        sqlx::query("SELECT set_config('app.current_user_id', $1, true)")
            .bind(user_id.to_string())
            .execute(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;

        let user_row =
            sqlx::query("SELECT email, first_name, last_name FROM app_user WHERE id = $1")
                .bind(user_id)
                .fetch_optional(&mut *tx)
                .await
                .map_err(|_| AppError::Internal)?;
        let (email, first_name, last_name) = match user_row {
            Some(r) => (
                r.try_get::<String, _>("email").unwrap_or_default(),
                r.try_get::<Option<String>, _>("first_name").unwrap_or(None),
                r.try_get::<Option<String>, _>("last_name").unwrap_or(None),
            ),
            None => (String::new(), None, None),
        };

        members.push(CabinetMemberItem {
            user_id,
            cabinet_id: claims.cabinet_id,
            email,
            first_name,
            last_name,
            role,
            active,
            joined_at: joined_at.to_rfc3339(),
        });
    }

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        count = members.len(),
        "cabinet members listed"
    );

    Ok(Json(members))
}

/// Corps de la requête `PUT /v1/cabinet/provider/listing`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PutListingBody {
    pub online: bool,
}

/// Réponse de `PUT /v1/cabinet/provider/listing`.
#[derive(Serialize)]
pub struct ListingResponse {
    pub is_listed: bool,
}

/// `PUT /v1/cabinet/provider/listing` — active ou désactive la mise en ligne du praticien.
///
/// Règle métier (§07 §4.7, §05 §9.3) : `is_listed=true` uniquement si `rpps_verified=true`.
/// Sinon → `409 provider_not_verified`. Rôle `admin` requis.
pub async fn put_cabinet_provider_listing(
    State(state): State<AppState>,
    claims: ProAdminClaims,
    Json(body): Json<PutListingBody>,
) -> Result<Json<ListingResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    if body.online {
        let row = sqlx::query(
            "SELECT rpps_verified FROM provider WHERE cabinet_id = $1 AND user_id = $2",
        )
        .bind(claims.cabinet_id)
        .bind(claims.sub)
        .fetch_optional(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?
        .ok_or(AppError::NotFound)?;

        let rpps_verified: bool = row
            .try_get("rpps_verified")
            .map_err(|_| AppError::Internal)?;
        if !rpps_verified {
            return Err(AppError::ProviderNotVerified);
        }
    }

    let row = sqlx::query(
        "UPDATE provider SET is_listed = $1 \
         WHERE cabinet_id = $2 AND user_id = $3 \
         RETURNING is_listed",
    )
    .bind(body.online)
    .bind(claims.cabinet_id)
    .bind(claims.sub)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let is_listed: bool = row.try_get("is_listed").map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %claims.sub,
        is_listed,
        "provider listing updated"
    );

    Ok(Json(ListingResponse { is_listed }))
}

/// Corps de la requête `POST /v1/cabinet/members`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PostCabinetMemberBody {
    email: String,
    role: String,
    first_name: String,
    last_name: String,
    rpps: Option<String>,
}

/// Validation de format email minimale (syntaxique, pas de vérification DNS/MX) :
/// exactement un `@`, partie locale et domaine non vides, domaine contenant un
/// point, aucun espace. Suffisant pour rejeter les fautes de frappe grossières
/// (#3879 : "not-an-email" créait un compte pro orphelin + gaspillait le slot
/// UNIQUE(email)) sans dépendance externe — pas une validation RFC 5322 complète.
pub(crate) fn is_valid_email_format(email: &str) -> bool {
    let email = email.trim();
    if email.is_empty() || email.chars().any(char::is_whitespace) {
        return false;
    }
    let Some((local, domain)) = email.split_once('@') else {
        return false;
    };
    if local.is_empty() || domain.is_empty() || domain.contains('@') {
        return false;
    }
    domain.contains('.') && !domain.starts_with('.') && !domain.ends_with('.')
}

/// `POST /v1/cabinet/members` — crée un compte collaborateur et l'invite par email.
///
/// Si l'email est inconnu : crée `app_user` (password_hash NULL) + token invite 72 h
/// stocké dans `password_reset_token`. Si l'email correspond à un membre RETIRÉ de ce
/// cabinet (adhésion inactive) : réactive l'adhésion existante (`200`) plutôt que de
/// heurter l'unicité de l'email (#3878). Si l'email est déjà membre ACTIF du même
/// cabinet → `409`. Si `rpps` est fourni et `role=practitioner` → crée une entrée
/// `provider`. `email` syntaxiquement invalide → `422` (#3879). Rôle `admin` requis.
pub async fn post_cabinet_members(
    State(state): State<AppState>,
    claims: ProAdminClaims,
    Json(body): Json<PostCabinetMemberBody>,
) -> Result<(StatusCode, Json<CabinetMemberItem>), AppError> {
    // Rôles valides pour `cabinet_membership` (cf. `patch_cabinet_member`) :
    // `manager` est un rôle de secrétariat, pas de cabinet ; le rôle
    // praticien s'appelle `practitioner` (pas `doctor`).
    if !["practitioner", "secretary", "admin"].contains(&body.role.as_str()) {
        return Err(AppError::ValidationError);
    }
    if !is_valid_email_format(&body.email) {
        return Err(AppError::ValidationError);
    }

    // Pre-generate user_id so we can insert app_user without RETURNING.
    // RETURNING is blocked by the user_self_select RLS policy (migration 0045):
    // it requires app.current_user_id = id, which is only available for the user's own row.
    // By pre-generating the UUID and setting app.current_user_id before the INSERT,
    // the RLS SELECT policy passes for the newly inserted row.
    //
    // If the email already exists (23505 unique violation), we return MemberAlreadyExists:
    // the app_user SELECT RLS prevents looking up an existing user by email with nubia_app,
    // so inviting a user who already has an account via a different cabinet is not supported
    // in this flow (requires the owner role for the lookup, which is out of scope here).
    let user_id = Uuid::new_v4();

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Ré-invitation d'un membre retiré (#3878) : app_user.email est unique
    // globalement ; sans ce contrôle, un membre soft-deleted (active=false)
    // heurtait à vie 23505 sur l'INSERT app_user → 409 permanent, aucun chemin
    // de réactivation. reactivate_cabinet_member (SECURITY DEFINER, migration
    // 0148) contourne la RLS pour retrouver le compte par email et réactiver
    // son adhésion à CE cabinet si elle est inactive.
    let reactivation = sqlx::query(
        "SELECT matched_user_id, already_active FROM reactivate_cabinet_member($1, $2, $3)",
    )
    .bind(claims.cabinet_id)
    .bind(&body.email)
    .bind(&body.role)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    if let Some(row) = reactivation {
        let matched_user_id: Uuid = row
            .try_get("matched_user_id")
            .map_err(|_| AppError::Internal)?;
        let already_active: bool = row
            .try_get("already_active")
            .map_err(|_| AppError::Internal)?;

        if already_active {
            return Err(AppError::MemberAlreadyExists);
        }

        // Relit le profil via le même contournement RLS que get_cabinet_members
        // (user_self_select exige current_user_id = id de la ligne lue).
        sqlx::query("SELECT set_config('app.current_user_id', $1, true)")
            .bind(matched_user_id.to_string())
            .execute(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;

        let member_row = sqlx::query(
            "SELECT au.email, au.first_name, au.last_name, cm.created_at AS joined_at \
             FROM cabinet_membership cm JOIN app_user au ON au.id = cm.user_id \
             WHERE cm.cabinet_id = $1 AND cm.user_id = $2",
        )
        .bind(claims.cabinet_id)
        .bind(matched_user_id)
        .fetch_one(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

        let email: String = member_row
            .try_get("email")
            .map_err(|_| AppError::Internal)?;
        let first_name: Option<String> = member_row
            .try_get("first_name")
            .map_err(|_| AppError::Internal)?;
        let last_name: Option<String> = member_row
            .try_get("last_name")
            .map_err(|_| AppError::Internal)?;
        let joined_at: chrono::DateTime<chrono::Utc> = member_row
            .try_get("joined_at")
            .map_err(|_| AppError::Internal)?;

        tx.commit().await.map_err(|_| AppError::Internal)?;

        tracing::info!(
            cabinet_id = %claims.cabinet_id,
            user_id = %matched_user_id,
            role = %body.role,
            "cabinet member reactivated"
        );

        return Ok((
            StatusCode::OK,
            Json(CabinetMemberItem {
                user_id: matched_user_id,
                cabinet_id: claims.cabinet_id,
                email,
                first_name,
                last_name,
                role: body.role,
                active: true,
                joined_at: joined_at.to_rfc3339(),
            }),
        ));
    }

    // Set current_user_id to the pre-generated UUID so that the user_self_select policy
    // passes for this new row within the same transaction (used by subsequent SELECT if needed).
    sqlx::query("SELECT set_config('app.current_user_id', $1, true)")
        .bind(user_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Token brut conservé pour l'email d'invite (uniquement si nouveau compte).
    let raw_invite_token = Uuid::new_v4().to_string();

    // INSERT sans RETURNING (RETURNING bloqué par user_self_select quand current_user_id ≠ id).
    // On utilise l'id pré-généré. En cas de violation unique sur email → l'email existe déjà.
    sqlx::query(
        "INSERT INTO app_user \
         (id, email, password_hash, kind, first_name, last_name, \
          password_reset_token, password_reset_expires_at) \
         VALUES ($1, $2, NULL, 'pro', $3, $4, \
                 encode(digest($5, 'sha256'), 'hex'), now() + interval '72 hours')",
    )
    .bind(user_id)
    .bind(&body.email)
    .bind(&body.first_name)
    .bind(&body.last_name)
    .bind(&raw_invite_token)
    .execute(&mut *tx)
    .await
    .map_err(|e| {
        if is_unique_violation(&e) {
            // L'email est déjà utilisé. Sous RLS nubia_app, on ne peut pas résoudre
            // l'UUID de l'utilisateur existant par email → 409 member_already_exists.
            AppError::MemberAlreadyExists
        } else {
            AppError::Internal
        }
    })?;

    // Crée le membership — UNIQUE (cabinet_id, user_id) → 409 si doublon.
    let membership_insert = sqlx::query(
        "INSERT INTO cabinet_membership (cabinet_id, user_id, role, active) \
         VALUES ($1, $2, $3, true)",
    )
    .bind(claims.cabinet_id)
    .bind(user_id)
    .bind(&body.role)
    .execute(&mut *tx)
    .await;
    if let Err(e) = membership_insert {
        if is_unique_violation(&e) {
            return Err(AppError::MemberAlreadyExists);
        }
        if is_foreign_key_violation(&e) {
            // Anti-énumération (#3748/#8435) : le jeton admin leurre émis par
            // `POST /v1/pro/register` quand l'email de CIBLE est déjà pris porte
            // un `cabinet_id` jetable, jamais inséré en base. L'INSERT ci-dessus
            // lève alors `23503` (FK cabinet_membership.cabinet_id → cabinet.id),
            // remontée sinon en `500` — un oracle d'existence de compte encore
            // plus fiable que le `409` que #3748 masquait. `tx` n'est jamais
            // commit (drop = rollback implicite, y compris l'INSERT app_user
            // ci-dessus) : réponse `201` structurellement indiscernable d'un
            // succès, sans aucune écriture persistée.
            tracing::warn!(
                "post_cabinet_members: cabinet_id jetable (jeton leurre anti-énumération), aucune écriture"
            );
            return Ok((
                StatusCode::CREATED,
                Json(CabinetMemberItem {
                    user_id,
                    cabinet_id: claims.cabinet_id,
                    email: body.email,
                    first_name: Some(body.first_name),
                    last_name: Some(body.last_name),
                    role: body.role,
                    active: true,
                    joined_at: chrono::Utc::now().to_rfc3339(),
                }),
            ));
        }
        return Err(AppError::Internal);
    }

    // Si rpps fourni et role=practitioner → crée l'entrée provider (RLS scoped via GUC).
    if body.role == "practitioner" {
        if let Some(ref rpps) = body.rpps {
            let display_name = format!("{} {}", body.first_name, body.last_name);
            sqlx::query(
                "INSERT INTO provider (cabinet_id, user_id, display_name, rpps) \
                 VALUES ($1, $2, $3, $4)",
            )
            .bind(claims.cabinet_id)
            .bind(user_id)
            .bind(&display_name)
            .bind(rpps)
            .execute(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;
        }
    }

    tx.commit().await.map_err(|_| AppError::Internal)?;

    // Email d'invite envoyé après commit (fire-and-forget — nouveau compte).
    state.mailer.send_invite(&body.email, &raw_invite_token);

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        user_id = %user_id,
        role = %body.role,
        "cabinet member created"
    );

    let joined_at = chrono::Utc::now().to_rfc3339();
    Ok((
        StatusCode::CREATED,
        Json(CabinetMemberItem {
            user_id,
            cabinet_id: claims.cabinet_id,
            email: body.email,
            first_name: Some(body.first_name),
            last_name: Some(body.last_name),
            role: body.role,
            active: true,
            joined_at,
        }),
    ))
}

/// Claims JWT d'un patient — extrait `account_id` et `sub` depuis le token.
///
/// Renvoie `401` si le token est absent/invalide, `403` si `kind != "patient"`.
#[derive(Debug, Deserialize)]
pub(crate) struct PatientAccountClaims {
    pub(crate) sub: Uuid,
    pub(crate) account_id: Uuid,
}

#[async_trait]
impl FromRequestParts<AppState> for PatientAccountClaims {
    type Rejection = AppError;

    async fn from_request_parts(
        parts: &mut Parts,
        state: &AppState,
    ) -> Result<Self, Self::Rejection> {
        let auth = parts
            .headers
            .get("Authorization")
            .and_then(|v| v.to_str().ok())
            .ok_or(AppError::Unauthorized)?;

        let token = auth.strip_prefix("Bearer ").ok_or(AppError::Unauthorized)?;

        let key = DecodingKey::from_secret(state.jwt_secret.as_bytes());
        let mut validation = Validation::default();
        validation.validate_exp = true;

        // Première passe : extrait `kind` pour renvoyer 403 (pas 401)
        // si le token est valide mais n'appartient pas à un patient (ex. token pro).
        let basic = decode::<KindClaims>(token, &key, &validation)
            .map(|d| d.claims)
            .map_err(|_| AppError::Unauthorized)?;

        if basic.kind != "patient" {
            return Err(AppError::Forbidden);
        }

        // Deuxième passe : décode les champs patient obligatoires (account_id).
        let claims = decode::<PatientAccountClaims>(token, &key, &validation)
            .map(|d| d.claims)
            .map_err(|_| AppError::Unauthorized)?;

        Ok(claims)
    }
}

/// Réponse de `GET /v1/account`.
#[derive(Serialize)]
pub struct AccountResponse {
    id: Uuid,
    first_name: String,
    last_name: String,
    email: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    phone: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    birth_date: Option<String>,
    created_at: String,
}

/// `GET /v1/account` — retourne l'identité et les coordonnées du compte patient.
///
/// Données de niveau plateforme (portables entre cabinets). `nss` et colonnes chiffrées
/// ne sont jamais renvoyés (`05` §10.1). Auth JWT patient obligatoire.
pub async fn get_account(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
) -> Result<Json<AccountResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_user_id', $1, true)")
        .bind(claims.sub.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(
        "SELECT pa.id, pa.first_name, pa.last_name, pa.phone, pa.birth_date, pa.created_at, \
                au.email \
         FROM patient_account pa \
         JOIN app_user au ON au.id = pa.app_user_id \
         WHERE pa.id = $1 AND pa.app_user_id = $2 AND pa.deleted_at IS NULL",
    )
    .bind(claims.account_id)
    .bind(claims.sub)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let first_name: String = row.try_get("first_name").map_err(|_| AppError::Internal)?;
    let last_name: String = row.try_get("last_name").map_err(|_| AppError::Internal)?;
    let phone: Option<String> = row.try_get("phone").map_err(|_| AppError::Internal)?;
    let birth_date: Option<chrono::NaiveDate> =
        row.try_get("birth_date").map_err(|_| AppError::Internal)?;
    let created_at: chrono::DateTime<chrono::Utc> =
        row.try_get("created_at").map_err(|_| AppError::Internal)?;
    let email: String = row.try_get("email").map_err(|_| AppError::Internal)?;

    tracing::info!(
        account_id = %claims.account_id,
        user_id = %claims.sub,
        "patient account queried"
    );

    Ok(Json(AccountResponse {
        id,
        first_name,
        last_name,
        email,
        phone,
        birth_date: birth_date.map(|d| d.to_string()),
        created_at: created_at.to_rfc3339(),
    }))
}

/// Corps de la requête `POST /v1/pro/verification`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProVerificationBody {
    id_type: String,
    identifier: String,
}

/// Réponse de `POST /v1/pro/verification`.
#[derive(Serialize)]
pub struct ProVerificationResponse {
    verification_id: Uuid,
    status: String,
}

/// Corps de la requête `PATCH /v1/cabinet/members/{user_id}`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PatchCabinetMemberBody {
    role: Option<String>,
}

/// Réponse de `PATCH /v1/cabinet/members/{user_id}`.
#[derive(Serialize)]
pub struct PatchCabinetMemberResponse {
    user_id: Uuid,
    role: String,
}

/// `PATCH /v1/cabinet/members/{user_id}` — change le rôle d'un collaborateur (admin uniquement).
///
/// Merge patch : seul `role` est modifiable ici. Admin ne peut pas changer son propre rôle → `403`.
/// `user_id` absent du cabinet courant → `404`. Chaque changement de rôle est audité.
pub async fn patch_cabinet_member(
    State(state): State<AppState>,
    claims: ProAdminClaims,
    Path(target_user_id): Path<Uuid>,
    Json(body): Json<PatchCabinetMemberBody>,
) -> Result<Json<PatchCabinetMemberResponse>, AppError> {
    if target_user_id == claims.sub {
        return Err(AppError::Forbidden);
    }

    // Rôles valides pour `cabinet_membership` (cf. CHECK en base : migration
    // 0002). `manager` est un rôle de secrétariat, pas de cabinet ; le rôle
    // praticien s'appelle `practitioner` (pas `doctor`).
    if let Some(ref role) = body.role {
        if !["admin", "practitioner", "secretary"].contains(&role.as_str()) {
            return Err(AppError::ValidationError);
        }
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let current = sqlx::query(
        "SELECT role FROM cabinet_membership \
         WHERE cabinet_id = $1 AND user_id = $2",
    )
    .bind(claims.cabinet_id)
    .bind(target_user_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let old_role: String = current.try_get("role").map_err(|_| AppError::Internal)?;
    let new_role = body.role.unwrap_or_else(|| old_role.clone());

    let row = sqlx::query(
        "UPDATE cabinet_membership \
         SET role = $1 \
         WHERE cabinet_id = $2 AND user_id = $3 \
         RETURNING role",
    )
    .bind(&new_role)
    .bind(claims.cabinet_id)
    .bind(target_user_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let updated_role: String = row.try_get("role").map_err(|_| AppError::Internal)?;

    if new_role != old_role {
        sqlx::query(
            "INSERT INTO audit_log \
             (cabinet_id, actor_id, actor_role, action, entity, entity_id, metadata) \
             VALUES ($1, $2, 'admin', 'update_member_role', 'cabinet_membership', $3, $4)",
        )
        .bind(claims.cabinet_id)
        .bind(claims.sub)
        .bind(target_user_id)
        .bind(json!({"old_role": old_role, "new_role": updated_role}))
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
    }

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        actor_id = %claims.sub,
        target_user_id = %target_user_id,
        old_role = %old_role,
        new_role = %updated_role,
        "cabinet member role updated"
    );

    Ok(Json(PatchCabinetMemberResponse {
        user_id: target_user_id,
        role: updated_role,
    }))
}

/// `DELETE /v1/cabinet/members/{user_id}` — révoque l'accès d'un collaborateur (soft-delete).
///
/// Met `cabinet_membership.active = false` et `left_at = now()`. Invalide également
/// tous les refresh tokens actifs du membre. Admin ne peut pas se supprimer lui-même → `403`.
/// `user_id` absent ou déjà inactif dans le cabinet → `404`.
pub async fn delete_cabinet_member(
    State(state): State<AppState>,
    claims: ProAdminClaims,
    Path(target_user_id): Path<Uuid>,
) -> Result<StatusCode, AppError> {
    if target_user_id == claims.sub {
        return Err(AppError::Forbidden);
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Vérifie que le membre existe et est actif dans ce cabinet.
    sqlx::query(
        "SELECT id FROM cabinet_membership \
         WHERE cabinet_id = $1 AND user_id = $2 AND active = true",
    )
    .bind(claims.cabinet_id)
    .bind(target_user_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    // Bloque la suppression du dernier admin actif du cabinet → 409.
    let admin_count_row = sqlx::query(
        "SELECT COUNT(*) AS cnt FROM cabinet_membership \
         WHERE cabinet_id = $1 AND role = 'admin' AND active = true",
    )
    .bind(claims.cabinet_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    let admin_count: i64 = admin_count_row
        .try_get("cnt")
        .map_err(|_| AppError::Internal)?;

    let target_role_row = sqlx::query(
        "SELECT role FROM cabinet_membership \
         WHERE cabinet_id = $1 AND user_id = $2",
    )
    .bind(claims.cabinet_id)
    .bind(target_user_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    let target_role: String = target_role_row
        .try_get("role")
        .map_err(|_| AppError::Internal)?;

    if target_role == "admin" && admin_count <= 1 {
        return Err(AppError::LastAdminCannotBeRemoved);
    }

    sqlx::query(
        "UPDATE cabinet_membership \
         SET active = false, left_at = now() \
         WHERE cabinet_id = $1 AND user_id = $2",
    )
    .bind(claims.cabinet_id)
    .bind(target_user_id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Révoque toutes les sessions actives du membre (refresh_token sans cabinet_id → révocation globale).
    sqlx::query(
        "UPDATE refresh_token SET revoked_at = now() \
         WHERE app_user_id = $1 AND revoked_at IS NULL",
    )
    .bind(target_user_id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        actor_id = %claims.sub,
        target_user_id = %target_user_id,
        "cabinet member deactivated"
    );

    Ok(StatusCode::NO_CONTENT)
}

/// Sous-corps adresse pour `PATCH /v1/account`.
#[derive(Deserialize)]
pub struct PatchAccountAddress {
    line1: Option<String>,
    city: Option<String>,
    zip: Option<String>,
    country: Option<String>,
}

/// Corps de la requête `PATCH /v1/account`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PatchAccountBody {
    first_name: Option<String>,
    last_name: Option<String>,
    phone: Option<String>,
    address: Option<PatchAccountAddress>,
    /// Présence → `422` : non modifiable via cette route.
    email: Option<Value>,
    /// Réglable une seule fois (compte créé sans date de naissance, cf.
    /// `POST /v1/auth/register`) : accepté tant que `patient_account.birth_date`
    /// est encore `NULL`, sinon `422` (#7036).
    birth_date: Option<String>,
}

/// Construit le delta JSONB à fusionner dans `contact` à partir de l'adresse fournie.
fn contact_delta(address: Option<&PatchAccountAddress>) -> Value {
    let mut map = serde_json::Map::new();
    if let Some(addr) = address {
        let mut obj = serde_json::Map::new();
        if let Some(v) = &addr.line1 {
            obj.insert("line1".into(), Value::String(v.clone()));
        }
        if let Some(v) = &addr.city {
            obj.insert("city".into(), Value::String(v.clone()));
        }
        if let Some(v) = &addr.zip {
            obj.insert("zip".into(), Value::String(v.clone()));
        }
        if let Some(v) = &addr.country {
            obj.insert("country".into(), Value::String(v.clone()));
        }
        if !obj.is_empty() {
            map.insert("address".into(), Value::Object(obj));
        }
    }
    Value::Object(map)
}

/// `PATCH /v1/account` — met à jour les coordonnées du compte patient (partiel, audité).
///
/// Champs absents = non modifiés (COALESCE). `email` n'est jamais modifiable via
/// cette route → `422`. `birth_date` est réglable une seule fois : `POST
/// /v1/auth/register` crée le compte sans date de naissance (§ onboarding
/// `/account-setup`), donc le premier PATCH qui en fournit une l'enregistre ;
/// tout PATCH suivant qui en fournit une alors qu'elle est déjà connue → `422`
/// (#7036, sinon la donnée saisie à l'onboarding serait silencieusement jetée).
/// Chaque PATCH génère un log d'audit (`06` E3.1.2). `patient_account` est hors
/// RLS cabinet : audit_log utilise le nil UUID comme sentinel cabinet_id de
/// niveau plateforme.
pub async fn patch_account(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Json(mut body): Json<PatchAccountBody>,
) -> Result<Json<AccountResponse>, AppError> {
    if body.email.is_some() {
        return Err(AppError::ValidationError);
    }

    let new_birth_date: Option<chrono::NaiveDate> = match body.birth_date.as_deref() {
        Some(s) => {
            let d: chrono::NaiveDate = s.parse().map_err(|_| AppError::ValidationError)?;
            let today = chrono::Utc::now().date_naive();
            // Bornes symétriques à celles de `POST /v1/account/dependents` (#6653).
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

    if body
        .first_name
        .as_deref()
        .is_some_and(|s| s.trim().is_empty() || s.chars().count() > 100)
        || body
            .last_name
            .as_deref()
            .is_some_and(|s| s.trim().is_empty() || s.chars().count() > 100)
    {
        return Err(AppError::ValidationError);
    }

    if let Some(phone) = body.phone.take() {
        // Formulaire `profile_page.dart:549` sans indice de format : tolère la saisie
        // nationale (`0X…`) en plus de l'E.164 attendu par `validate_phone_format` (#7436).
        let phone = crate::text_validation::normalize_phone_format(&phone);
        crate::text_validation::validate_phone_format(&phone)?;
        body.phone = Some(phone);
    }

    let delta = contact_delta(body.address.as_ref());

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_user_id', $1, true)")
        .bind(claims.sub.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Snapshot avant modification (diff d'audit + garde l'immutabilité de birth_date).
    let old = sqlx::query(
        "SELECT first_name, last_name, phone, birth_date FROM patient_account \
         WHERE id = $1 AND app_user_id = $2 AND deleted_at IS NULL",
    )
    .bind(claims.account_id)
    .bind(claims.sub)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let old_first_name: String = old.try_get("first_name").map_err(|_| AppError::Internal)?;
    let old_last_name: String = old.try_get("last_name").map_err(|_| AppError::Internal)?;
    let old_phone: Option<String> = old.try_get("phone").map_err(|_| AppError::Internal)?;
    let old_birth_date: Option<chrono::NaiveDate> =
        old.try_get("birth_date").map_err(|_| AppError::Internal)?;

    if new_birth_date.is_some() && old_birth_date.is_some() {
        return Err(AppError::ValidationError);
    }

    // Mise à jour + récupération du profil mis à jour (CTE pour inclure email).
    // `birth_date` via COALESCE(birth_date, …) : ne pose que si encore NULL,
    // même sous une éventuelle course (double-tap) avec le contrôle ci-dessus.
    let row = sqlx::query(
        "WITH upd AS ( \
           UPDATE patient_account \
           SET \
             first_name = COALESCE($1, first_name), \
             last_name  = COALESCE($2, last_name), \
             phone      = COALESCE($3, phone), \
             birth_date = COALESCE(birth_date, $4), \
             contact    = contact || $5, \
             updated_at = now() \
           WHERE id = $6 AND app_user_id = $7 AND deleted_at IS NULL \
           RETURNING id, first_name, last_name, phone, birth_date, created_at, app_user_id \
         ) \
         SELECT u.id, u.first_name, u.last_name, u.phone, u.birth_date, u.created_at, \
                au.email \
         FROM upd u JOIN app_user au ON au.id = u.app_user_id",
    )
    .bind(body.first_name.as_deref())
    .bind(body.last_name.as_deref())
    .bind(body.phone.as_deref())
    .bind(new_birth_date)
    .bind(&delta)
    .bind(claims.account_id)
    .bind(claims.sub)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let new_first_name: String = row.try_get("first_name").map_err(|_| AppError::Internal)?;
    let new_last_name: String = row.try_get("last_name").map_err(|_| AppError::Internal)?;
    let new_phone: Option<String> = row.try_get("phone").map_err(|_| AppError::Internal)?;

    let mut diff = serde_json::Map::new();
    if body.first_name.is_some() && new_first_name != old_first_name {
        diff.insert(
            "first_name".into(),
            json!({"old": old_first_name, "new": new_first_name}),
        );
    }
    if body.last_name.is_some() && new_last_name != old_last_name {
        diff.insert(
            "last_name".into(),
            json!({"old": old_last_name, "new": new_last_name}),
        );
    }
    if body.phone.is_some() && new_phone != old_phone {
        diff.insert("phone".into(), json!({"old": old_phone, "new": new_phone}));
    }
    if let Some(d) = new_birth_date.filter(|_| old_birth_date.is_none()) {
        diff.insert(
            "birth_date".into(),
            json!({"old": null, "new": d.to_string()}),
        );
    }
    if body.address.is_some() {
        diff.insert("address".into(), json!("updated"));
    }

    // Audit log : entité plateforme → nil UUID comme sentinel cabinet_id.
    // SET LOCAL scoped à la transaction (requis par la policy RLS WITH CHECK d'audit_log).
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(Uuid::nil().to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    sqlx::query(
        "INSERT INTO audit_log \
         (cabinet_id, actor_id, actor_role, action, entity, entity_id, metadata) \
         VALUES ($1, $2, 'patient', 'update_account', 'patient_account', $3, $4)",
    )
    .bind(Uuid::nil())
    .bind(claims.sub)
    .bind(claims.account_id)
    .bind(Value::Object(diff))
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;
    let birth_date: Option<chrono::NaiveDate> =
        row.try_get("birth_date").map_err(|_| AppError::Internal)?;
    let created_at: chrono::DateTime<chrono::Utc> =
        row.try_get("created_at").map_err(|_| AppError::Internal)?;
    let email: String = row.try_get("email").map_err(|_| AppError::Internal)?;

    tracing::info!(
        account_id = %claims.account_id,
        user_id = %claims.sub,
        "patient account updated"
    );

    Ok(Json(AccountResponse {
        id,
        first_name: new_first_name,
        last_name: new_last_name,
        email,
        phone: new_phone,
        birth_date: birth_date.map(|d| d.to_string()),
        created_at: created_at.to_rfc3339(),
    }))
}

/// Réponse de `GET /v1/account/coverage`.
#[derive(Serialize)]
pub struct CoverageResponse {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub regime_obligatoire: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub nss_masked: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub amc: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub numero_adherent: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plateforme: Option<String>,
    pub tiers_payant: bool,
}

/// Valide le format d'un NSS fourni explicitement au PATCH (#3847) :
/// 13-15 chiffres (espaces tolérés, comme `mask_nss`), rejette toute autre
/// forme — chaîne vide, texte non numérique, longueur invalide. Avant ce
/// fix, `body.nss` n'était jamais validé (contrairement à
/// `regime_obligatoire` juste à côté) : une valeur invalide était acceptée
/// (200), écrasait le NSS existant via `COALESCE`, puis devenait illisible
/// via `mask_nss` (< 13 chiffres → `None`) — perte silencieuse d'un PII critique.
fn validate_nss(value: &Option<String>) -> Result<(), AppError> {
    if let Some(v) = value {
        let digits: String = v.chars().filter(|c| c.is_ascii_digit()).collect();
        let non_digit_non_space = v.chars().any(|c| !c.is_ascii_digit() && !c.is_whitespace());
        if non_digit_non_space || !(13..=15).contains(&digits.len()) {
            return Err(AppError::ValidationError);
        }
    }
    Ok(())
}

/// Masque un NSS : conserve sexe, année, mois + 2 derniers chiffres.
/// Entrée : chaîne quelconque (espaces tolérés). Retourne `None` si < 13 chiffres.
/// Exemple : "291037511607805" → "2 91 03 …05"
fn mask_nss(raw: &str) -> Option<String> {
    let digits: String = raw.chars().filter(|c| c.is_ascii_digit()).collect();
    if digits.len() < 13 {
        return None;
    }
    let last2 = &digits[digits.len() - 2..];
    Some(format!(
        "{} {} {} …{}",
        &digits[0..1],
        &digits[1..3],
        &digits[3..5],
        last2
    ))
}

/// `GET /v1/account/coverage` — retourne la couverture santé du patient.
///
/// `nss_encrypted` est déchiffré en mémoire et masqué avant sérialisation (`05` §10.1) :
/// le numéro de sécurité sociale n'apparaît jamais en clair dans la réponse.
/// Si aucune ligne dans `patient_coverage` → `200 { tiers_payant: false }`.
/// RLS scoped par `app.patient_account_id` (migration 0023).
///
/// Note KMS : le déchiffrement réel arrive avec NUB-T3. En attendant, les bytes sont
/// lus comme UTF-8 plaintext (dev / seed uniquement).
pub async fn get_account_coverage(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
) -> Result<Json<CoverageResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(
        "SELECT regime_obligatoire, nss_encrypted, amc, numero_adherent, plateforme, tiers_payant \
         FROM patient_coverage \
         WHERE patient_account_id = $1",
    )
    .bind(claims.account_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let Some(row) = row else {
        tracing::info!(account_id = %claims.account_id, "patient coverage: no row");
        return Ok(Json(CoverageResponse {
            regime_obligatoire: None,
            nss_masked: None,
            amc: None,
            numero_adherent: None,
            plateforme: None,
            tiers_payant: false,
        }));
    };

    let regime_obligatoire: Option<String> = row
        .try_get("regime_obligatoire")
        .map_err(|_| AppError::Internal)?;
    let nss_encrypted: Option<Vec<u8>> = row
        .try_get("nss_encrypted")
        .map_err(|_| AppError::Internal)?;
    let amc: Option<String> = row.try_get("amc").map_err(|_| AppError::Internal)?;
    let numero_adherent: Option<String> = row
        .try_get("numero_adherent")
        .map_err(|_| AppError::Internal)?;
    let plateforme: Option<String> = row.try_get("plateforme").map_err(|_| AppError::Internal)?;
    let tiers_payant: bool = row
        .try_get("tiers_payant")
        .map_err(|_| AppError::Internal)?;

    let nss_masked = nss_encrypted
        .as_deref()
        .and_then(|b| std::str::from_utf8(b).ok())
        .and_then(mask_nss);

    tracing::info!(account_id = %claims.account_id, "patient coverage queried");

    Ok(Json(CoverageResponse {
        regime_obligatoire,
        nss_masked,
        amc,
        numero_adherent,
        plateforme,
        tiers_payant,
    }))
}

/// Rejette une chaîne vide/whitespace-only fournie explicitement pour un champ
/// couverture requis (amc/numero_adherent) : `Some("")` passe `COALESCE($n, ...)`
/// (n'est pas NULL) et écrase silencieusement la valeur existante en base avec
/// une chaîne vide (#3797, même gap non couvert par la validation regime_obligatoire
/// juste à côté).
fn validate_coverage_field_non_empty(value: &Option<String>) -> Result<(), AppError> {
    if let Some(v) = value {
        if v.trim().is_empty() {
            return Err(AppError::ValidationError);
        }
    }
    Ok(())
}

/// Borne haute réaliste sur le nom d'organisme complémentaire (#6784) :
/// seule la vacuité de `mutuelle.amc` était rejetée, aucun plafond haut —
/// 100 000 caractères traversaient en 200 et étaient persistés/re-servis
/// tels quels. Même doctrine que `MAX_TASK_TITLE_LEN`/`MAX_CR_SECTION_TITLE_LEN`
/// (libellé court), largement au-dessus du nom d'organisme le plus long
/// réaliste (« Harmonie Mutuelle »).
const MAX_MUTUELLE_AMC_LEN: usize = 200;

/// Même gap, même branche de validation que [`MAX_MUTUELLE_AMC_LEN`] pour
/// `mutuelle.numero_adherent` (#6784).
const MAX_MUTUELLE_NUMERO_ADHERENT_LEN: usize = 100;

/// Sous-corps mutuelle pour `PATCH /v1/account/coverage`.
#[derive(Deserialize)]
pub struct PatchCoverageMutuelle {
    amc: String,
    numero_adherent: String,
    plateforme: Option<String>,
}

/// Corps de la requête `PATCH /v1/account/coverage`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PatchCoverageBody {
    regime_obligatoire: Option<String>,
    nss: Option<String>,
    mutuelle: Option<PatchCoverageMutuelle>,
    tiers_payant: Option<bool>,
}

/// `PATCH /v1/account/coverage` — met à jour la couverture santé du patient (partiel, audité).
///
/// `nss` est converti en `Vec<u8>` avant stockage (`nss_encrypted` BYTEA) — jamais de NSS
/// en clair en base (`05` §10.1). Note KMS : chiffrement AES-256-GCM réel à partir de NUB-T3 ;
/// en dev/test les octets UTF-8 sont stockés directement.
/// Upsert `ON CONFLICT (patient_account_id)` : création ou mise à jour atomique.
/// Champs absents du body = valeurs existantes conservées (COALESCE / CASE).
/// Exception : `mutuelle` fournie sans `plateforme` remet la plateforme à
/// NULL (#3817) — `mutuelle` porte une identité complète, la plateforme
/// tiers-payant de l'ancien organisme ne doit jamais lui survivre.
/// Réponse `200` avec coverage mise à jour (nss masqué via `mask_nss`).
pub async fn patch_account_coverage(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Json(body): Json<PatchCoverageBody>,
) -> Result<Json<CoverageResponse>, AppError> {
    if let Some(ref regime) = body.regime_obligatoire {
        if !["regime_general", "ame", "css"].contains(&regime.as_str()) {
            return Err(AppError::ValidationError);
        }
    }

    validate_nss(&body.nss)?;

    // dev/test : bytes UTF-8 du NSS plaintext (KMS AES-256-GCM à partir de NUB-T3).
    let nss_encrypted: Option<Vec<u8>> = body.nss.as_deref().map(|s| s.as_bytes().to_vec());

    // #3817 : `mutuelle` porte une identité COMPLÈTE (amc+numero_adherent
    // obligatoires sur le sous-objet) — un PATCH qui la fournit réaffirme
    // TOUJOURS l'organisme, y compris sa plateforme tiers-payant (absente =
    // explicitement remise à NULL, jamais héritée de l'ancien organisme).
    // Distinct d'un PATCH qui omet `mutuelle` entièrement (ne touche à rien).
    let mutuelle_provided = body.mutuelle.is_some();
    let (mutuelle_amc, mutuelle_numero, mutuelle_plateforme) = match body.mutuelle {
        Some(m) => {
            if m.amc.trim().is_empty() || m.numero_adherent.trim().is_empty() {
                return Err(AppError::ValidationError);
            }
            crate::text_validation::reject_nul_byte(&m.amc)?;
            crate::text_validation::reject_nul_byte(&m.numero_adherent)?;
            if let Some(plateforme) = &m.plateforme {
                crate::text_validation::reject_nul_byte(plateforme)?;
            }
            crate::text_validation::validate_max_len(&m.amc, MAX_MUTUELLE_AMC_LEN)?;
            crate::text_validation::validate_max_len(
                &m.numero_adherent,
                MAX_MUTUELLE_NUMERO_ADHERENT_LEN,
            )?;
            (Some(m.amc), Some(m.numero_adherent), m.plateforme)
        }
        None => (None, None, None),
    };

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Régime avant modification (#4095) — capturé avant l'upsert pour
    // journaliser l'ancien/nouveau régime dans audit_log. `None` si aucune
    // ligne patient_coverage n'existait encore (première déclaration).
    let old_regime_obligatoire: Option<String> = sqlx::query(
        "SELECT regime_obligatoire FROM patient_coverage WHERE patient_account_id = $1",
    )
    .bind(claims.account_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .map(|r| r.try_get("regime_obligatoire"))
    .transpose()
    .map_err(|_: sqlx::Error| AppError::Internal)?
    .flatten();

    let row = sqlx::query(
        "INSERT INTO patient_coverage \
           (patient_account_id, regime_obligatoire, nss_encrypted, \
            amc, numero_adherent, plateforme, tiers_payant) \
         VALUES ($1, $2, $3, $4, $5, $6, COALESCE($7, false)) \
         ON CONFLICT (patient_account_id) DO UPDATE SET \
           regime_obligatoire = COALESCE($2, patient_coverage.regime_obligatoire), \
           nss_encrypted      = COALESCE($3, patient_coverage.nss_encrypted), \
           amc                = COALESCE($4, patient_coverage.amc), \
           numero_adherent    = COALESCE($5, patient_coverage.numero_adherent), \
           plateforme         = CASE WHEN $8 THEN $6 ELSE patient_coverage.plateforme END, \
           tiers_payant       = CASE WHEN $7 IS NOT NULL \
                                     THEN $7 \
                                     ELSE patient_coverage.tiers_payant END, \
           updated_at         = now() \
         RETURNING regime_obligatoire, nss_encrypted, amc, numero_adherent, plateforme, tiers_payant",
    )
    .bind(claims.account_id)
    .bind(&body.regime_obligatoire)
    .bind(&nss_encrypted)
    .bind(&mutuelle_amc)
    .bind(&mutuelle_numero)
    .bind(&mutuelle_plateforme)
    .bind(body.tiers_payant)
    .bind(mutuelle_provided)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Audit log : entité plateforme → nil UUID comme sentinel cabinet_id.
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(Uuid::nil().to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Nouveau régime (#4095) : relu depuis `row` (RETURNING) plutôt que
    // `body.regime_obligatoire`, qui est `None` si le champ était absent du
    // PATCH (champ non modifié, mais le régime existant reste pertinent à
    // journaliser comme "nouveau" — c'est la valeur effective post-upsert).
    let new_regime_obligatoire: Option<String> = row
        .try_get("regime_obligatoire")
        .map_err(|_| AppError::Internal)?;

    sqlx::query(
        "INSERT INTO audit_log \
         (cabinet_id, actor_id, actor_role, action, entity, entity_id, metadata) \
         VALUES ($1, $2, 'patient', 'update_coverage', 'patient_coverage', $3, $4)",
    )
    .bind(Uuid::nil())
    .bind(claims.sub)
    .bind(claims.account_id)
    .bind(json!({
        "old_regime_obligatoire": old_regime_obligatoire,
        "new_regime_obligatoire": new_regime_obligatoire,
    }))
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let regime_obligatoire: Option<String> = row
        .try_get("regime_obligatoire")
        .map_err(|_| AppError::Internal)?;
    let nss_bytes: Option<Vec<u8>> = row
        .try_get("nss_encrypted")
        .map_err(|_| AppError::Internal)?;
    let amc: Option<String> = row.try_get("amc").map_err(|_| AppError::Internal)?;
    let numero_adherent: Option<String> = row
        .try_get("numero_adherent")
        .map_err(|_| AppError::Internal)?;
    let plateforme: Option<String> = row.try_get("plateforme").map_err(|_| AppError::Internal)?;
    let tiers_payant: bool = row
        .try_get("tiers_payant")
        .map_err(|_| AppError::Internal)?;

    let nss_masked = nss_bytes
        .as_deref()
        .and_then(|b| std::str::from_utf8(b).ok())
        .and_then(mask_nss);

    tracing::info!(
        account_id = %claims.account_id,
        user_id = %claims.sub,
        "patient coverage updated"
    );

    Ok(Json(CoverageResponse {
        regime_obligatoire,
        nss_masked,
        amc,
        numero_adherent,
        plateforme,
        tiers_payant,
    }))
}

/// Réponse de `POST /v1/account/coverage/card`.
#[derive(Serialize)]
pub struct CoverageCardResponse {
    document_id: Uuid,
    signed_url: String,
}

/// `POST /v1/account/coverage/card` — upload de la carte mutuelle (multipart).
///
/// Champs multipart attendus :
/// - `side` : `"recto"` ou `"verso"` (enum strict → `422` sinon).
/// - `file` : JPEG / PNG / PDF ≤ 10 Mo (`image/jpeg`, `image/png`, `application/pdf`).
///
/// Antivirus : fichier contenant la signature EICAR → `422`.
/// Le fichier est scanné (stub → `scan_status = 'pending'`) et inséré dans
/// `document` (`category = 'carte_mutuelle'`).
/// Stockage : les octets sont écrits dans l'`ObjectStorage` injecté
/// (`upload_storage::store_upload`, clé `carte-mutuelle/<uuid>`) avant le
/// `COMMIT` — #7135 : la clé était inventée sans jamais écrire l'objet, et
/// la `signed_url` du 201 (#7128) pointait sur un objet inexistant (`404`).
/// Chiffrement au repos : AES-256-GCM KMS à NUB-T3 (ADR-009).
/// Réponse : `201 { document_id, signed_url }`.
pub async fn post_coverage_card(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Extension(signer): Extension<Arc<dyn StorageSigner>>,
    Extension(object_storage): Extension<Arc<dyn ObjectStorage>>,
    mut multipart: Multipart,
) -> Result<(StatusCode, Json<CoverageCardResponse>), AppError> {
    const MAX_SIZE: usize = 10 * 1024 * 1024;
    const ALLOWED_MIMES: &[&str] = &["image/jpeg", "image/png", "application/pdf"];

    let mut side: Option<String> = None;
    let mut filename: Option<String> = None;
    let mut file_mime: Option<String> = None;
    let mut file_bytes: Option<Vec<u8>> = None;

    while let Some(field) = multipart
        .next_field()
        .await
        .map_err(|_| AppError::ValidationError)?
    {
        let name = field.name().unwrap_or("").to_string();
        match name.as_str() {
            "side" => {
                let val = field.text().await.map_err(|_| AppError::ValidationError)?;
                if val != "recto" && val != "verso" {
                    return Err(AppError::ValidationError);
                }
                side = Some(val);
            }
            "file" => {
                let ct = field
                    .content_type()
                    .map(|s| s.to_string())
                    .unwrap_or_default();
                // Extraire le base MIME (avant un éventuel "; charset=…")
                let base_ct = ct.split(';').next().unwrap_or("").trim().to_string();
                if !ALLOWED_MIMES.contains(&base_ct.as_str()) {
                    return Err(AppError::ValidationError);
                }
                file_mime = Some(base_ct);
                filename = field.file_name().map(|s| s.to_string());
                let bytes = field.bytes().await.map_err(|_| AppError::ValidationError)?;
                if bytes.len() > MAX_SIZE {
                    return Err(AppError::ValidationError);
                }
                file_bytes = Some(bytes.to_vec());
            }
            _ => {}
        }
    }

    let side = side.ok_or(AppError::ValidationError)?;
    let file_bytes = file_bytes.ok_or(AppError::ValidationError)?;
    // Fichier vide : même garde que POST /documents (#3552), angle mort non répliqué ici (#3731).
    if file_bytes.is_empty() {
        return Err(AppError::ValidationError);
    }
    let file_mime = file_mime.ok_or(AppError::ValidationError)?;

    // Antivirus : rejet EICAR (stub — intégration ClamAV à NUB-T3).
    crate::file_scan::reject_eicar(&file_bytes)?;
    // #7302 : même garde que le coffre patient (documents.rs) — le MIME
    // déclaré par le client n'est pas fiable, confronte le nombre magique.
    crate::file_scan::verify_content_matches_declared_mime(&file_bytes, &file_mime)?;

    let fname = filename.unwrap_or_else(|| format!("carte_mutuelle_{}.bin", side));
    let size_bytes = file_bytes.len() as i64;

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    // Écriture effective des octets (#7135) — avant l'INSERT : un échec
    // abandonne la transaction, aucune ligne `document` orpheline.
    let storage_key = upload_storage::store_upload(
        object_storage.as_ref(),
        upload_storage::PREFIX_COVERAGE_CARD,
        &file_mime,
        file_bytes.clone(),
    )
    .await?;

    sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(
        "INSERT INTO document \
         (patient_account_id, category, storage_key, filename, mime_type, \
          size_bytes, sha256, scan_status, side, uploaded_by) \
         VALUES ($1, 'carte_mutuelle', $2, $3, $4, $5, \
                 encode(digest($6, 'sha256'), 'hex'), 'pending', $7, $8) \
         RETURNING id",
    )
    .bind(claims.account_id)
    .bind(&storage_key)
    .bind(&fname)
    .bind(&file_mime)
    .bind(size_bytes)
    .bind(&file_bytes)
    .bind(&side)
    .bind(claims.sub)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let document_id: Uuid = row.try_get("id").map_err(|_| AppError::Internal)?;

    // URL signée valable 15 minutes — signer réel (Scaleway en prod, #4717),
    // jamais le StorageClient/StubStorageClient hardcodé sur storage.stub (#4835).
    let signed_url = signer
        .sign(&storage_key)
        .ok_or(AppError::UpstreamUnavailable)?;

    tracing::info!(
        account_id = %claims.account_id,
        document_id = %document_id,
        side = %side,
        "carte mutuelle uploaded"
    );

    Ok((
        StatusCode::CREATED,
        Json(CoverageCardResponse {
            document_id,
            signed_url,
        }),
    ))
}

/// Réponse de `GET`/`PUT /v1/account/referring-doctor`.
#[derive(Serialize)]
pub struct ReferringDoctorResponse {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub provider_id: Option<Uuid>,
    /// Nom résolu quand `provider_id` référence un praticien de l'annuaire.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub specialty: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub address: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub free_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub free_phone: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub free_address: Option<String>,
}

const NO_REFERRING_DOCTOR: ReferringDoctorResponse = ReferringDoctorResponse {
    provider_id: None,
    name: None,
    specialty: None,
    address: None,
    free_name: None,
    free_phone: None,
    free_address: None,
};

/// `GET /v1/account/referring-doctor` — retourne le médecin traitant déclaré par le patient.
///
/// Aucune déclaration existante → `200` avec tous les champs `null` (comme `patient_coverage`).
pub async fn get_account_referring_doctor(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
) -> Result<Json<ReferringDoctorResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(
        "SELECT prd.provider_id, prd.free_name, prd.free_phone, prd.free_address, \
             pv.display_name AS provider_name, s.label AS provider_specialty, \
             e.address AS provider_address \
         FROM patient_referring_doctor prd \
         LEFT JOIN provider pv ON pv.id = prd.provider_id \
         LEFT JOIN specialty s ON s.id = pv.specialty_id \
         LEFT JOIN establishment e ON e.id = pv.establishment_id \
         WHERE prd.patient_account_id = $1",
    )
    .bind(claims.account_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let Some(row) = row else {
        return Ok(Json(NO_REFERRING_DOCTOR));
    };

    let provider_address: Option<serde_json::Value> =
        row.try_get("provider_address").unwrap_or(None);

    Ok(Json(ReferringDoctorResponse {
        provider_id: row.try_get("provider_id").map_err(|_| AppError::Internal)?,
        name: row.try_get("provider_name").unwrap_or(None),
        specialty: row.try_get("provider_specialty").unwrap_or(None),
        address: provider_address
            .as_ref()
            .and_then(format_establishment_address),
        free_name: row.try_get("free_name").map_err(|_| AppError::Internal)?,
        free_phone: row.try_get("free_phone").map_err(|_| AppError::Internal)?,
        free_address: row
            .try_get("free_address")
            .map_err(|_| AppError::Internal)?,
    }))
}

/// Corps de la requête `PUT /v1/account/referring-doctor`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PutReferringDoctorBody {
    /// Référence vers un praticien listé dans l'annuaire Nubia.
    provider_id: Option<Uuid>,
    /// Saisie libre — médecin hors base Nubia. `free_name` obligatoire dans ce cas.
    free_name: Option<String>,
    free_phone: Option<String>,
    free_address: Option<String>,
}

/// `PUT /v1/account/referring-doctor` — déclare (ou remplace) le médecin traitant du patient.
///
/// Deux cas exclusifs (issue #3451) :
/// - `provider_id` seul : référence un praticien de l'annuaire Nubia (`provider`,
///   visible via la policy `provider_public_read` → `is_listed = true`, sinon `404`).
/// - `free_name` (+ `free_phone`/`free_address` optionnels) : médecin hors base,
///   aucune fiche praticien n'est créée.
///
/// Ni l'un ni l'autre, ou les deux à la fois → `422`.
/// Remplace intégralement la déclaration existante (upsert `ON CONFLICT (patient_account_id)`).
pub async fn put_account_referring_doctor(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Json(body): Json<PutReferringDoctorBody>,
) -> Result<Json<ReferringDoctorResponse>, AppError> {
    let free_name = body.free_name.filter(|s| !s.trim().is_empty());

    if body.provider_id.is_some() == free_name.is_some() {
        return Err(AppError::ValidationError);
    }
    if let Some(name) = &free_name {
        crate::text_validation::reject_nul_byte(name)?;
    }
    if let Some(phone) = &body.free_phone {
        crate::text_validation::reject_nul_byte(phone)?;
    }
    if let Some(address) = &body.free_address {
        crate::text_validation::reject_nul_byte(address)?;
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // `provider` reste soumis à sa propre RLS (provider_public_read : is_listed = true) :
    // un provider inconnu ou non listé est invisible ici → 404.
    if let Some(provider_id) = body.provider_id {
        sqlx::query("SELECT id FROM provider WHERE id = $1")
            .bind(provider_id)
            .fetch_optional(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?
            .ok_or(AppError::NotFound)?;
    }

    // Exclusivité provider_id / free_* : la garde ci-dessus ne compare que
    // provider_id.is_some() == free_name.is_some(), elle ignore free_phone/
    // free_address — liés inconditionnellement plus bas, ce qui stockait les
    // deux ensemble en violation du contrat (#3798). Force-les à NULL côté
    // provider pour que le contrat reste vrai en base, pas seulement en entrée.
    let (free_phone, free_address) = if body.provider_id.is_some() {
        (None, None)
    } else {
        (body.free_phone, body.free_address)
    };

    let row = sqlx::query(
        "WITH upsert AS ( \
             INSERT INTO patient_referring_doctor \
               (patient_account_id, provider_id, free_name, free_phone, free_address) \
             VALUES ($1, $2, $3, $4, $5) \
             ON CONFLICT (patient_account_id) DO UPDATE SET \
               provider_id  = $2, \
               free_name    = $3, \
               free_phone   = $4, \
               free_address = $5, \
               updated_at   = now() \
             RETURNING provider_id, free_name, free_phone, free_address \
         ) \
         SELECT upsert.provider_id, upsert.free_name, upsert.free_phone, upsert.free_address, \
             pv.display_name AS provider_name, s.label AS provider_specialty, \
             e.address AS provider_address \
         FROM upsert \
         LEFT JOIN provider pv ON pv.id = upsert.provider_id \
         LEFT JOIN specialty s ON s.id = pv.specialty_id \
         LEFT JOIN establishment e ON e.id = pv.establishment_id",
    )
    .bind(claims.account_id)
    .bind(body.provider_id)
    .bind(&free_name)
    .bind(&free_phone)
    .bind(&free_address)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Audit log : entité plateforme → nil UUID comme sentinel cabinet_id.
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(Uuid::nil().to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    sqlx::query(
        "INSERT INTO audit_log \
         (cabinet_id, actor_id, actor_role, action, entity, entity_id, metadata) \
         VALUES ($1, $2, 'patient', 'update_referring_doctor', 'patient_referring_doctor', $3, $4)",
    )
    .bind(Uuid::nil())
    .bind(claims.sub)
    .bind(claims.account_id)
    .bind(json!({"provider_id": body.provider_id, "free_name": free_name}))
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        account_id = %claims.account_id,
        user_id = %claims.sub,
        provider_id = ?body.provider_id,
        "patient referring doctor updated"
    );

    let provider_address: Option<serde_json::Value> =
        row.try_get("provider_address").unwrap_or(None);

    Ok(Json(ReferringDoctorResponse {
        provider_id: row.try_get("provider_id").map_err(|_| AppError::Internal)?,
        name: row.try_get("provider_name").unwrap_or(None),
        specialty: row.try_get("provider_specialty").unwrap_or(None),
        address: provider_address
            .as_ref()
            .and_then(format_establishment_address),
        free_name: row.try_get("free_name").map_err(|_| AppError::Internal)?,
        free_phone: row.try_get("free_phone").map_err(|_| AppError::Internal)?,
        free_address: row
            .try_get("free_address")
            .map_err(|_| AppError::Internal)?,
    }))
}

/// `DELETE /v1/account/referring-doctor` — retire le médecin traitant déclaré par le patient.
///
/// Idempotent : `204` que la déclaration existe ou non (jamais de `404`).
pub async fn delete_account_referring_doctor(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
) -> Result<StatusCode, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    sqlx::query("DELETE FROM patient_referring_doctor WHERE patient_account_id = $1")
        .bind(claims.account_id)
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Audit log : entité plateforme → nil UUID comme sentinel cabinet_id.
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(Uuid::nil().to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    sqlx::query(
        "INSERT INTO audit_log \
         (cabinet_id, actor_id, actor_role, action, entity, entity_id, metadata) \
         VALUES ($1, $2, 'patient', 'delete_referring_doctor', 'patient_referring_doctor', $3, $4)",
    )
    .bind(Uuid::nil())
    .bind(claims.sub)
    .bind(claims.account_id)
    .bind(json!({}))
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        account_id = %claims.account_id,
        user_id = %claims.sub,
        "patient referring doctor deleted"
    );

    Ok(StatusCode::NO_CONTENT)
}

/// Un consentement RGPD tel que retourné par `GET /v1/account/consents`.
#[derive(Serialize)]
pub struct ConsentItem {
    purpose: String,
    granted: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    granted_at: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    revoked_at: Option<String>,
}

/// Corps de la requête `PUT /v1/account/consents/{purpose}`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PutConsentBody {
    granted: bool,
}

/// Réponse de `PUT /v1/account/consents/{purpose}`.
#[derive(Serialize)]
pub struct ConsentUpdateResponse {
    purpose: String,
    granted: bool,
    updated_at: String,
}

/// Référentiel canonique des `purpose` de consentement RGPD gérables (octroi
/// ET retrait) — partagé entre `put_account_consent` et `get_account_consents`.
/// #3819 avait retiré `data_processing` de ce référentiel pour éviter qu'un
/// purpose non révocable via PUT reste affiché `granted=true` dans GET —
/// mais l'arbitrage design-v2 (« Arbitrage 1 - Bases legales des
/// consentements ») tranche autrement : `data_processing` reste géré, verrouillé
/// au même titre que `soins` via [`NON_REVOCABLE_CONSENT_PURPOSES`], plutôt que
/// retiré du référentiel (#6819).
const CONSENT_PURPOSES: [&str; 6] = [
    "soins",
    "data_processing",
    "ia_scribe",
    "marketing",
    "partage_confrere",
    "partage_pharmacie",
];

/// Purposes non révocables une fois accordés — l'UI patient les affiche en
/// section « Nécessaire au service » avec un interrupteur désactivé
/// (`front/.../consents_page.dart`), mais ce verrou n'est qu'une commodité
/// d'affichage : sans garde serveur, un `PUT {granted:false}` direct
/// contournait ce verrou et révoquait un consentement présenté comme requis
/// pour être soigné (#6465). `granted:true` reste accepté (idempotent).
/// `data_processing` (base légale de la conservation du dossier de santé,
/// hébergement HDS) rejoint `soins` ici depuis #6819.
const NON_REVOCABLE_CONSENT_PURPOSES: [&str; 2] = ["soins", "data_processing"];

/// `PUT /v1/account/consents/{purpose}` — donne ou révoque un consentement RGPD.
///
/// Upsert idempotent : `granted_at` posé si accordé, `revoked_at` si révoqué.
/// Chaque changement est audité dans `audit_log` (§07 §3.2).
pub async fn put_account_consent(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Path(purpose): Path<String>,
    Json(body): Json<PutConsentBody>,
) -> Result<Json<ConsentUpdateResponse>, AppError> {
    if !CONSENT_PURPOSES.contains(&purpose.as_str()) {
        return Err(AppError::ValidationError);
    }

    if !body.granted && NON_REVOCABLE_CONSENT_PURPOSES.contains(&purpose.as_str()) {
        return Err(AppError::InvalidStatus);
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Les consentements RGPD du portail patient sont scopés `patient_account_id` ;
    // `app_user_id` reste NULL (migration 0050 l'a rendu nullable exprès). L'ancien
    // code liait aussi `app_user_id = claims.sub`, ce qui entrait en collision avec
    // la contrainte UNIQUE (app_user_id, purpose) 0027 dès qu'une ligne CGU plateforme
    // existait déjà pour ce user (seed « soins ») : l'ON CONFLICT ne visant que
    // (patient_account_id, purpose), la unique_violation remontait en 500 permanent —
    // symptôme « soins-only ». #3624. On n'insère donc plus app_user_id.
    let row = sqlx::query(
        "INSERT INTO consent_record (patient_account_id, purpose, granted, granted_at, revoked_at)
         VALUES ($1, $2, $3,
                 CASE WHEN $3 THEN now() ELSE NULL END,
                 CASE WHEN NOT $3 THEN now() ELSE NULL END)
         ON CONFLICT (patient_account_id, purpose) DO UPDATE SET
           granted    = EXCLUDED.granted,
           -- Idempotent (#3876) : granted_at/revoked_at ne bougent que sur une
           -- vraie TRANSITION (révoqué→accordé ou accordé→révoqué), jamais sur
           -- une ré-affirmation de l'état déjà en place — sinon chaque PUT
           -- granted:true répété écrase l'horodatage RGPD de recueil d'origine
           -- (preuve légale du moment du consentement), en contradiction avec
           -- le contrat « Upsert idempotent » documenté ci-dessus.
           granted_at = CASE WHEN EXCLUDED.granted AND NOT consent_record.granted THEN now()
                              ELSE consent_record.granted_at END,
           revoked_at = CASE WHEN NOT EXCLUDED.granted AND consent_record.granted THEN now()
                              WHEN NOT EXCLUDED.granted THEN consent_record.revoked_at
                              ELSE NULL END
         RETURNING purpose, granted,
                   COALESCE(revoked_at, granted_at, created_at) AS updated_at",
    )
    .bind(claims.account_id)
    .bind(&purpose)
    .bind(body.granted)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Audit log (§07 §3.2) — nil UUID comme sentinel cabinet_id (entité plateforme).
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(Uuid::nil().to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    sqlx::query(
        "INSERT INTO audit_log \
         (cabinet_id, actor_id, actor_role, action, entity, entity_id, metadata) \
         VALUES ($1, $2, 'patient', 'update_consent', 'consent_record', $3, $4)",
    )
    .bind(Uuid::nil())
    .bind(claims.sub)
    .bind(claims.account_id)
    .bind(json!({"purpose": purpose, "granted": body.granted}))
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let purpose_out: String = row.try_get("purpose").map_err(|_| AppError::Internal)?;
    let granted_out: bool = row.try_get("granted").map_err(|_| AppError::Internal)?;
    let updated_at: chrono::DateTime<chrono::Utc> =
        row.try_get("updated_at").map_err(|_| AppError::Internal)?;

    tracing::info!(
        user_id = %claims.sub,
        purpose = %purpose_out,
        granted = granted_out,
        "patient consent updated"
    );

    Ok(Json(ConsentUpdateResponse {
        purpose: purpose_out,
        granted: granted_out,
        updated_at: updated_at.to_rfc3339(),
    }))
}

/// Corps de la requête `PATCH /v1/account/notification-preferences`.
///
/// `deny_unknown_fields` (#3839) : un opt-out de consentement ne doit jamais
/// être « accepté » (200) puis silencieusement jeté. Avant ce garde-fou, une
/// clé de canal inconnue ou mal orthographiée (ex. `push_prevention` — le
/// champ réel est `push_rappels`) était ignorée par serde sans erreur ; le
/// PATCH renvoyait 200 sans avoir rien changé, laissant croire à tort que
/// l'opt-out avait été pris en compte.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PatchNotificationPreferencesBody {
    email_rdv: Option<bool>,
    sms_rdv: Option<bool>,
    push_rdv: Option<bool>,
    email_messagerie: Option<bool>,
    push_messagerie: Option<bool>,
    email_rappels: Option<bool>,
    push_rappels: Option<bool>,
    email_documents: Option<bool>,
    push_documents: Option<bool>,
    email_paiement: Option<bool>,
    push_paiement: Option<bool>,
}

/// Réponse de `GET /v1/account/notification-preferences`.
#[derive(Serialize)]
pub struct NotificationPreferenceResponse {
    email_rdv: bool,
    sms_rdv: bool,
    push_rdv: bool,
    email_messagerie: bool,
    push_messagerie: bool,
    email_rappels: bool,
    push_rappels: bool,
    email_documents: bool,
    push_documents: bool,
    email_paiement: bool,
    push_paiement: bool,
}

/// `GET /v1/account/notification-preferences` — retourne les préférences de notification du patient.
///
/// Si aucune ligne dans `notification_preference` → retourne les défauts (tous `true`).
/// RLS scoped par `app.current_account_id` (migration 0049).
pub async fn get_account_notification_preferences(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
) -> Result<Json<NotificationPreferenceResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(
        "SELECT email_rdv, sms_rdv, push_rdv, \
                email_messagerie, push_messagerie, \
                email_rappels, push_rappels, \
                email_documents, push_documents, \
                email_paiement, push_paiement \
         FROM notification_preference \
         WHERE patient_account_id = $1 AND channel IS NULL AND type IS NULL",
    )
    .bind(claims.account_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let prefs = match row {
        None => NotificationPreferenceResponse {
            email_rdv: true,
            sms_rdv: true,
            push_rdv: true,
            email_messagerie: true,
            push_messagerie: true,
            email_rappels: true,
            push_rappels: true,
            email_documents: true,
            push_documents: true,
            email_paiement: true,
            push_paiement: true,
        },
        Some(r) => NotificationPreferenceResponse {
            email_rdv: r.try_get("email_rdv").map_err(|_| AppError::Internal)?,
            sms_rdv: r.try_get("sms_rdv").map_err(|_| AppError::Internal)?,
            push_rdv: r.try_get("push_rdv").map_err(|_| AppError::Internal)?,
            email_messagerie: r
                .try_get("email_messagerie")
                .map_err(|_| AppError::Internal)?,
            push_messagerie: r
                .try_get("push_messagerie")
                .map_err(|_| AppError::Internal)?,
            email_rappels: r.try_get("email_rappels").map_err(|_| AppError::Internal)?,
            push_rappels: r.try_get("push_rappels").map_err(|_| AppError::Internal)?,
            email_documents: r
                .try_get("email_documents")
                .map_err(|_| AppError::Internal)?,
            push_documents: r
                .try_get("push_documents")
                .map_err(|_| AppError::Internal)?,
            email_paiement: r
                .try_get("email_paiement")
                .map_err(|_| AppError::Internal)?,
            push_paiement: r.try_get("push_paiement").map_err(|_| AppError::Internal)?,
        },
    };

    tracing::info!(
        account_id = %claims.account_id,
        "notification preferences queried"
    );

    Ok(Json(prefs))
}

/// `PATCH /v1/account/notification-preferences` — met à jour partiellement les opt-in de notification.
///
/// Upsert idempotent : seuls les champs présents dans le body sont modifiés.
/// Champs absents → valeur existante conservée (CASE WHEN) ; défaut `true` à la création.
/// RLS scoped par `app.current_account_id` (migration 0049).
pub async fn patch_account_notification_preferences(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Json(body): Json<PatchNotificationPreferencesBody>,
) -> Result<Json<NotificationPreferenceResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(
        "INSERT INTO notification_preference \
           (patient_account_id, email_rdv, sms_rdv, push_rdv, \
            email_messagerie, push_messagerie, email_rappels, push_rappels, \
            email_documents, push_documents, email_paiement, push_paiement) \
         VALUES ($1, \
           COALESCE($2, true), COALESCE($3, true), COALESCE($4, true), \
           COALESCE($5, true), COALESCE($6, true), COALESCE($7, true), COALESCE($8, true), \
           COALESCE($9, true), COALESCE($10, true), COALESCE($11, true), COALESCE($12, true)) \
         ON CONFLICT (patient_account_id) \
           WHERE channel IS NULL AND type IS NULL \
         DO UPDATE SET \
           email_rdv        = CASE WHEN $2 IS NOT NULL THEN $2 \
                                   ELSE notification_preference.email_rdv END, \
           sms_rdv          = CASE WHEN $3 IS NOT NULL THEN $3 \
                                   ELSE notification_preference.sms_rdv END, \
           push_rdv         = CASE WHEN $4 IS NOT NULL THEN $4 \
                                   ELSE notification_preference.push_rdv END, \
           email_messagerie = CASE WHEN $5 IS NOT NULL THEN $5 \
                                   ELSE notification_preference.email_messagerie END, \
           push_messagerie  = CASE WHEN $6 IS NOT NULL THEN $6 \
                                   ELSE notification_preference.push_messagerie END, \
           email_rappels    = CASE WHEN $7 IS NOT NULL THEN $7 \
                                   ELSE notification_preference.email_rappels END, \
           push_rappels     = CASE WHEN $8 IS NOT NULL THEN $8 \
                                   ELSE notification_preference.push_rappels END, \
           email_documents  = CASE WHEN $9 IS NOT NULL THEN $9 \
                                   ELSE notification_preference.email_documents END, \
           push_documents   = CASE WHEN $10 IS NOT NULL THEN $10 \
                                   ELSE notification_preference.push_documents END, \
           email_paiement   = CASE WHEN $11 IS NOT NULL THEN $11 \
                                   ELSE notification_preference.email_paiement END, \
           push_paiement    = CASE WHEN $12 IS NOT NULL THEN $12 \
                                   ELSE notification_preference.push_paiement END, \
           updated_at       = now() \
         RETURNING email_rdv, sms_rdv, push_rdv, \
                   email_messagerie, push_messagerie, \
                   email_rappels, push_rappels, \
                   email_documents, push_documents, \
                   email_paiement, push_paiement",
    )
    .bind(claims.account_id)
    .bind(body.email_rdv)
    .bind(body.sms_rdv)
    .bind(body.push_rdv)
    .bind(body.email_messagerie)
    .bind(body.push_messagerie)
    .bind(body.email_rappels)
    .bind(body.push_rappels)
    .bind(body.email_documents)
    .bind(body.push_documents)
    .bind(body.email_paiement)
    .bind(body.push_paiement)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        account_id = %claims.account_id,
        "notification preferences updated"
    );

    Ok(Json(NotificationPreferenceResponse {
        email_rdv: row.try_get("email_rdv").map_err(|_| AppError::Internal)?,
        sms_rdv: row.try_get("sms_rdv").map_err(|_| AppError::Internal)?,
        push_rdv: row.try_get("push_rdv").map_err(|_| AppError::Internal)?,
        email_messagerie: row
            .try_get("email_messagerie")
            .map_err(|_| AppError::Internal)?,
        push_messagerie: row
            .try_get("push_messagerie")
            .map_err(|_| AppError::Internal)?,
        email_rappels: row
            .try_get("email_rappels")
            .map_err(|_| AppError::Internal)?,
        push_rappels: row
            .try_get("push_rappels")
            .map_err(|_| AppError::Internal)?,
        email_documents: row
            .try_get("email_documents")
            .map_err(|_| AppError::Internal)?,
        push_documents: row
            .try_get("push_documents")
            .map_err(|_| AppError::Internal)?,
        email_paiement: row
            .try_get("email_paiement")
            .map_err(|_| AppError::Internal)?,
        push_paiement: row
            .try_get("push_paiement")
            .map_err(|_| AppError::Internal)?,
    }))
}

/// `GET /v1/account/consents` — liste les consentements RGPD du patient courant.
///
/// Lecture seule. Scoped par `patient_account_id = claims.account_id`.
/// RLS scoped par `app.current_account_id` (migration 0048).
/// Filtré au référentiel canonique [`CONSENT_PURPOSES`] : une ligne
/// historique/hors-référentiel ne doit jamais être affichée `granted=true`
/// sans pouvoir être gérée via `PUT /account/consents/{purpose}`, qui
/// n'accepte que ce même référentiel (`data_processing` y figure, verrouillé
/// via [`NON_REVOCABLE_CONSENT_PURPOSES`], depuis #6819).
pub async fn get_account_consents(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
) -> Result<Json<Vec<ConsentItem>>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let rows = sqlx::query(
        "SELECT purpose, granted, granted_at, revoked_at \
         FROM consent_record \
         WHERE patient_account_id = $1 AND purpose = ANY($2) \
         ORDER BY created_at ASC",
    )
    .bind(claims.account_id)
    .bind(&CONSENT_PURPOSES[..])
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let consents = rows
        .into_iter()
        .map(|row| {
            let purpose: String = row.try_get("purpose").map_err(|_| AppError::Internal)?;
            let granted: bool = row.try_get("granted").map_err(|_| AppError::Internal)?;
            let granted_at: Option<chrono::DateTime<chrono::Utc>> =
                row.try_get("granted_at").map_err(|_| AppError::Internal)?;
            let revoked_at: Option<chrono::DateTime<chrono::Utc>> =
                row.try_get("revoked_at").map_err(|_| AppError::Internal)?;
            Ok(ConsentItem {
                purpose,
                granted,
                granted_at: granted_at.map(|t| t.to_rfc3339()),
                revoked_at: revoked_at.map(|t| t.to_rfc3339()),
            })
        })
        .collect::<Result<Vec<_>, AppError>>()?;

    tracing::info!(
        user_id = %claims.sub,
        count = consents.len(),
        "patient consents listed"
    );

    Ok(Json(consents))
}

/// Un proche/ayant droit tel que retourné par `GET /v1/account/dependents`.
#[derive(Serialize)]
pub struct DependentItem {
    dependent_account_id: Uuid,
    first_name: String,
    last_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    birth_date: Option<String>,
    relationship: String,
}

#[derive(Deserialize)]
pub struct DependentsQuery {
    pub limit: Option<i64>,
}

/// `GET /v1/account/dependents` — liste les proches/ayants droit actifs du patient.
///
/// Retourne les lignes `account_guardianship` actives où `guardian_account_id = moi`.
/// RLS scoped par `app.current_account_id` (migration 0025).
/// `?limit=` (max 500) — #8756 : jusqu'ici désérialisé nulle part, la requête
/// n'avait aucun `LIMIT` et la réponse (tableau plat, pas de curseur) grandissait
/// sans borne avec le nombre de liens de tutelle. Le front (`AccountApi.getDependents`)
/// n'envoie pas `?limit=` et affiche la liste complète : pas de défaut bas type
/// `/appointments`/`/notifications` (20) ici, seulement un plafond serveur.
pub async fn get_account_dependents(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Query(params): Query<DependentsQuery>,
) -> Result<Json<Vec<DependentItem>>, AppError> {
    let limit: i64 = params.limit.unwrap_or(500).clamp(1, 500);

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let rows = sqlx::query(
        "SELECT ag.dependent_account_id, \
                COALESCE(NULLIF(pa.first_name, ''), aar.first_name, '') AS first_name, \
                COALESCE(NULLIF(pa.last_name, ''), aar.last_name, '') AS last_name, \
                pa.birth_date, ag.relationship \
         FROM account_guardianship ag \
         JOIN patient_account pa ON pa.id = ag.dependent_account_id \
         LEFT JOIN LATERAL ( \
             SELECT first_name, last_name FROM account_access_request \
              WHERE requester_account_id = ag.guardian_account_id \
                AND invitee_account_id = ag.dependent_account_id \
                AND status = 'acceptee' \
              ORDER BY decided_at DESC LIMIT 1 \
         ) aar ON true \
         WHERE ag.guardian_account_id = $1 AND ag.active = true \
         ORDER BY COALESCE(NULLIF(pa.last_name, ''), aar.last_name, '') ASC, \
                  COALESCE(NULLIF(pa.first_name, ''), aar.first_name, '') ASC, \
                  ag.dependent_account_id ASC \
         LIMIT $2",
    )
    .bind(claims.account_id)
    .bind(limit)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    let dependents = rows
        .into_iter()
        .map(|row| {
            let dependent_account_id: Uuid = row
                .try_get("dependent_account_id")
                .map_err(|_| AppError::Internal)?;
            let first_name: String = row.try_get("first_name").map_err(|_| AppError::Internal)?;
            let last_name: String = row.try_get("last_name").map_err(|_| AppError::Internal)?;
            let birth_date: Option<chrono::NaiveDate> =
                row.try_get("birth_date").map_err(|_| AppError::Internal)?;
            let relationship: String = row
                .try_get("relationship")
                .map_err(|_| AppError::Internal)?;
            Ok(DependentItem {
                dependent_account_id,
                first_name,
                last_name,
                birth_date: birth_date.map(|d| d.to_string()),
                relationship,
            })
        })
        .collect::<Result<Vec<_>, AppError>>()?;

    tracing::info!(
        account_id = %claims.account_id,
        count = dependents.len(),
        "patient dependents listed"
    );

    Ok(Json(dependents))
}

/// Réponse de `GET /v1/account/dependents/{id}`.
#[derive(Serialize)]
pub struct DependentDetailResponse {
    dependent_account_id: Uuid,
    first_name: String,
    last_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    birth_date: Option<String>,
    relationship: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    coverage: Option<CoverageResponse>,
}

/// `GET /v1/account/dependents/{id}` — profil détaillé d'un proche.
///
/// Vérifie que `account_guardianship.guardian_account_id = claims.account_id AND active = true`.
/// Proche inconnu ou hors tutelle → `404` (anti-énumération, §07 §2.9).
/// Accès audité : `action:'read_dependent', entity:'patient_account'`.
pub async fn get_account_dependent_by_id(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Path(dependent_id): Path<Uuid>,
) -> Result<Json<DependentDetailResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(
        "SELECT ag.dependent_account_id, \
                COALESCE(NULLIF(pa.first_name, ''), aar.first_name, '') AS first_name, \
                COALESCE(NULLIF(pa.last_name, ''), aar.last_name, '') AS last_name, \
                pa.birth_date, ag.relationship \
         FROM account_guardianship ag \
         JOIN patient_account pa ON pa.id = ag.dependent_account_id \
         LEFT JOIN LATERAL ( \
             SELECT first_name, last_name FROM account_access_request \
              WHERE requester_account_id = ag.guardian_account_id \
                AND invitee_account_id = ag.dependent_account_id \
                AND status = 'acceptee' \
              ORDER BY decided_at DESC LIMIT 1 \
         ) aar ON true \
         WHERE ag.guardian_account_id = $1 AND ag.dependent_account_id = $2 AND ag.active = true",
    )
    .bind(claims.account_id)
    .bind(dependent_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let dependent_account_id: Uuid = row
        .try_get("dependent_account_id")
        .map_err(|_| AppError::Internal)?;
    let first_name: String = row.try_get("first_name").map_err(|_| AppError::Internal)?;
    let last_name: String = row.try_get("last_name").map_err(|_| AppError::Internal)?;
    let birth_date: Option<chrono::NaiveDate> =
        row.try_get("birth_date").map_err(|_| AppError::Internal)?;
    let relationship: String = row
        .try_get("relationship")
        .map_err(|_| AppError::Internal)?;

    // Couverture du proche — RLS scoped par app.patient_account_id (migration 0023).
    sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
        .bind(dependent_account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let cov_row = sqlx::query(
        "SELECT regime_obligatoire, nss_encrypted, amc, numero_adherent, plateforme, tiers_payant \
         FROM patient_coverage \
         WHERE patient_account_id = $1",
    )
    .bind(dependent_account_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let coverage = cov_row
        .map(|r| -> Result<CoverageResponse, AppError> {
            let regime_obligatoire: Option<String> = r
                .try_get("regime_obligatoire")
                .map_err(|_| AppError::Internal)?;
            let nss_encrypted: Option<Vec<u8>> =
                r.try_get("nss_encrypted").map_err(|_| AppError::Internal)?;
            let amc: Option<String> = r.try_get("amc").map_err(|_| AppError::Internal)?;
            let numero_adherent: Option<String> = r
                .try_get("numero_adherent")
                .map_err(|_| AppError::Internal)?;
            let plateforme: Option<String> =
                r.try_get("plateforme").map_err(|_| AppError::Internal)?;
            let tiers_payant: bool = r.try_get("tiers_payant").map_err(|_| AppError::Internal)?;
            let nss_masked = nss_encrypted
                .as_deref()
                .and_then(|b| std::str::from_utf8(b).ok())
                .and_then(mask_nss);
            Ok(CoverageResponse {
                regime_obligatoire,
                nss_masked,
                amc,
                numero_adherent,
                plateforme,
                tiers_payant,
            })
        })
        .transpose()?;

    // Audit log (§07 §2.9) — nil UUID comme sentinel cabinet_id (entité plateforme).
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(Uuid::nil().to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    sqlx::query(
        "INSERT INTO audit_log \
         (cabinet_id, actor_id, actor_role, action, entity, entity_id, metadata) \
         VALUES ($1, $2, 'patient', 'read_dependent', 'patient_account', $3, $4)",
    )
    .bind(Uuid::nil())
    .bind(claims.sub)
    .bind(dependent_account_id)
    .bind(json!({}))
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        account_id = %claims.account_id,
        dependent_account_id = %dependent_account_id,
        "patient dependent detail queried"
    );

    Ok(Json(DependentDetailResponse {
        dependent_account_id,
        first_name,
        last_name,
        birth_date: birth_date.map(|d| d.to_string()),
        relationship,
        coverage,
    }))
}

/// Corps de la couverture pour `POST /v1/account/dependents`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PostDependentCoverageBody {
    regime_obligatoire: Option<String>,
    nss: Option<String>,
    amc: Option<String>,
    numero_adherent: Option<String>,
    /// #3860 : absents avant ce fix — `PatchDependentCoverageBody` les
    /// déclare et les écrit, mais la création les ignorait silencieusement
    /// (pas de deny_unknown_fields) : tiers_payant restait au défaut `false`
    /// et plateforme NULL, quelle que soit la valeur fournie au POST.
    plateforme: Option<String>,
    tiers_payant: Option<bool>,
}

/// Corps de la requête `POST /v1/account/dependents`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PostDependentBody {
    first_name: String,
    last_name: String,
    birth_date: Option<String>,
    relationship: String,
    coverage: Option<PostDependentCoverageBody>,
}

/// Réponse de `POST /v1/account/dependents`.
#[derive(Serialize)]
pub struct PostDependentResponse {
    dependent_account_id: Uuid,
}

/// Âge de majorité : en-deçà, le représentant légal gère le compte de plein
/// droit (§07 §4.6) ; à partir de 18 ans, seul un consentement explicite
/// (`account_access_request`) peut ouvrir un accès (#7009).
const ADULT_AGE_YEARS: u32 = 18;

/// `POST /v1/account/dependents` — ajoute un ENFANT MINEUR comme compte géré.
///
/// Transaction atomique : crée un `app_user` géré (sans mot de passe), un `patient_account`
/// pour le proche, et une ligne `account_guardianship` liant le tuteur.
/// §07 §4.6 : `authority='full'` — réservé aux mineurs (#7009) : `relationship`
/// doit valoir `enfant` et `birth_date` (obligatoire) doit donner moins de 18
/// ans, sinon `422 adult_requires_consent`. Un proche adulte passe par
/// `POST /v1/account/access-requests` (demande à accepter par l'intéressé).
/// Si `coverage` fourni → crée/upsert `patient_coverage` pour le proche.
/// Un lien actif existe déjà pour ce couple (guardian, nom+prénom+date de
/// naissance) → `409 duplicate_dependent` (#4475, dédup applicative).
pub async fn post_account_dependents(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Json(body): Json<PostDependentBody>,
) -> Result<(StatusCode, Json<PostDependentResponse>), AppError> {
    if !["enfant", "conjoint", "parent", "autre"].contains(&body.relationship.as_str()) {
        return Err(AppError::ValidationError);
    }

    if body.first_name.trim().is_empty()
        || body.last_name.trim().is_empty()
        || body.first_name.chars().count() > 100
        || body.last_name.chars().count() > 100
    {
        return Err(AppError::ValidationError);
    }
    // #8155 : octet NUL non filtré → échoue au bind() Postgres, masqué en 500
    // (même défaut que #4600/#4727).
    crate::text_validation::reject_nul_byte(&body.first_name)?;
    crate::text_validation::reject_nul_byte(&body.last_name)?;

    // #7009 : un conjoint / parent / autre est un adulte par définition — le
    // rattachement direct (autorité pleine, sans accord) lui est fermé. C'est
    // le serveur qui tranche : le front n'est pas la barrière.
    if body.relationship != "enfant" {
        return Err(AppError::AdultRequiresConsent);
    }

    let today = chrono::Utc::now().date_naive();
    let birth_date: Option<chrono::NaiveDate> = match body.birth_date.as_deref() {
        Some(s) => {
            let d: chrono::NaiveDate = s.parse().map_err(|_| AppError::ValidationError)?;
            // Borne basse symétrique à la borne haute (#6653) : une naissance il y a
            // plus de 120 ans est aussi impossible qu'une naissance dans le futur.
            let min_birth_date = today
                .checked_sub_months(chrono::Months::new(120 * 12))
                .ok_or(AppError::ValidationError)?;
            if d > today || d < min_birth_date {
                return Err(AppError::ValidationError);
            }
            Some(d)
        }
        // #7009 : sans date de naissance, rien ne prouve la minorité — le
        // champ devient obligatoire (le front le rend déjà requis pour un
        // enfant, cf. `_AddDependentSheetState._valid`).
        None => return Err(AppError::ValidationError),
    };
    if let Some(d) = birth_date {
        if today.years_since(d).unwrap_or(0) >= ADULT_AGE_YEARS {
            return Err(AppError::AdultRequiresConsent);
        }
    }

    // §07 §4.6 : 'full' est imposé pour les mineurs — seul cas qui atteint ce
    // point depuis #7009 (le tuteur a pleine autorité sur le compte géré).
    let authority = "full";

    // Pré-génère les UUIDs pour éviter RETURNING sur tables avec FORCE RLS.
    // app_user (migration 0045) et patient_account ont FORCE RLS : RETURNING id serait
    // bloqué par les policies SELECT (user_self_select / account_self_select).
    let managed_user_id = Uuid::new_v4();
    let dependent_account_id = Uuid::new_v4();

    // Email synthétique unique — le compte géré ne peut pas se connecter directement.
    let managed_email = format!("managed-{}@nubia.internal", managed_user_id);

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // #5725 : le SELECT-puis-INSERT ci-dessous est une race TOCTOU sous
    // requêtes concurrentes (double-tap, retries réseau) — N requêtes pour
    // le même proche passent toutes le SELECT avant qu'aucun INSERT ne soit
    // visible. On sérialise via un verrou advisory transactionnel sur le
    // hash de l'identité (guardian + nom/prénom/date de naissance) : les
    // transactions concurrentes pour la même identité font la queue ici, et
    // seule la première voit encore "pas de doublon" au SELECT.
    let lock_key = format!(
        "{}|{}|{}|{}",
        claims.account_id,
        body.first_name.trim().to_lowercase(),
        body.last_name.trim().to_lowercase(),
        birth_date.map(|d| d.to_string()).unwrap_or_default(),
    );
    sqlx::query("SELECT pg_advisory_xact_lock(hashtextextended($1, 0))")
        .bind(&lock_key)
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // #4475 : dependent_account_id est toujours neuf à la création, donc
    // l'index unique account_guardianship_active_pair_uidx (couple actif)
    // ne peut structurellement jamais matcher — un double-submit du même
    // proche (même nom/prénom/date de naissance) mintait un second compte
    // géré identique. Contrôle applicatif avant l'INSERT : lien actif déjà
    // existant pour ce couple (guardian, identité) → 409, pas de doublon.
    // birth_date comparé via IS NOT DISTINCT FROM (NULL-safe : deux proches
    // sans date de naissance renseignée comptent comme le même couple).
    let duplicate = sqlx::query(
        "SELECT 1 FROM account_guardianship ag \
         JOIN patient_account pa ON pa.id = ag.dependent_account_id \
         WHERE ag.guardian_account_id = $1 AND ag.active = true \
           AND pa.first_name = $2 AND pa.last_name = $3 \
           AND pa.birth_date IS NOT DISTINCT FROM $4",
    )
    .bind(claims.account_id)
    .bind(&body.first_name)
    .bind(&body.last_name)
    .bind(birth_date)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    if duplicate.is_some() {
        return Err(AppError::DuplicateDependent);
    }

    // app_user géré : password_hash NULL = aucun accès direct possible.
    sqlx::query("INSERT INTO app_user (id, email, kind) VALUES ($1, $2, 'patient')")
        .bind(managed_user_id)
        .bind(&managed_email)
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    sqlx::query(
        "INSERT INTO patient_account (id, app_user_id, first_name, last_name, birth_date) \
         VALUES ($1, $2, $3, $4, $5)",
    )
    .bind(dependent_account_id)
    .bind(managed_user_id)
    .bind(&body.first_name)
    .bind(&body.last_name)
    .bind(birth_date)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    sqlx::query(
        "INSERT INTO account_guardianship \
         (guardian_account_id, dependent_account_id, relationship, authority, active) \
         VALUES ($1, $2, $3, $4, true)",
    )
    .bind(claims.account_id)
    .bind(dependent_account_id)
    .bind(&body.relationship)
    .bind(authority)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    if let Some(cov) = body.coverage {
        if let Some(ref regime) = cov.regime_obligatoire {
            if !["regime_general", "ame", "css"].contains(&regime.as_str()) {
                return Err(AppError::ValidationError);
            }
        }
        validate_coverage_field_non_empty(&cov.amc)?;
        validate_coverage_field_non_empty(&cov.numero_adherent)?;
        // #4312 : même contrôle de format que patch_account_coverage
        // (couverture personnelle) — un NSS malformé n'était accepté (201)
        // que côté dépendant, jamais côté soi (422).
        validate_nss(&cov.nss)?;

        // patient_coverage est scopée par app.patient_account_id (migration 0023).
        sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
            .bind(dependent_account_id.to_string())
            .execute(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;

        // dev/test : bytes UTF-8 du NSS plaintext (KMS AES-256-GCM à partir de NUB-T3).
        let nss_encrypted: Option<Vec<u8>> = cov.nss.as_deref().map(|s| s.as_bytes().to_vec());

        sqlx::query(
            "INSERT INTO patient_coverage \
               (patient_account_id, regime_obligatoire, nss_encrypted, amc, numero_adherent, \
                plateforme, tiers_payant) \
             VALUES ($1, $2, $3, $4, $5, $6, COALESCE($7, false)) \
             ON CONFLICT (patient_account_id) DO UPDATE SET \
               regime_obligatoire = COALESCE($2, patient_coverage.regime_obligatoire), \
               nss_encrypted      = COALESCE($3, patient_coverage.nss_encrypted), \
               amc                = COALESCE($4, patient_coverage.amc), \
               numero_adherent    = COALESCE($5, patient_coverage.numero_adherent), \
               plateforme         = COALESCE($6, patient_coverage.plateforme), \
               tiers_payant       = COALESCE($7, patient_coverage.tiers_payant), \
               updated_at         = now()",
        )
        .bind(dependent_account_id)
        .bind(&cov.regime_obligatoire)
        .bind(&nss_encrypted)
        .bind(&cov.amc)
        .bind(&cov.numero_adherent)
        .bind(&cov.plateforme)
        .bind(cov.tiers_payant)
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
    }

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        guardian_account_id = %claims.account_id,
        dependent_account_id = %dependent_account_id,
        relationship = %body.relationship,
        "dependent account created"
    );

    Ok((
        StatusCode::CREATED,
        Json(PostDependentResponse {
            dependent_account_id,
        }),
    ))
}

/// Corps de la couverture pour `PATCH /v1/account/dependents/{id}`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PatchDependentCoverageBody {
    regime_obligatoire: Option<String>,
    nss: Option<String>,
    amc: Option<String>,
    numero_adherent: Option<String>,
    plateforme: Option<String>,
    tiers_payant: Option<bool>,
}

/// Corps de la requête `PATCH /v1/account/dependents/{id}`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PatchDependentBody {
    first_name: Option<String>,
    last_name: Option<String>,
    birth_date: Option<String>,
    relationship: Option<String>,
    coverage: Option<PatchDependentCoverageBody>,
}

/// `PATCH /v1/account/dependents/{id}` — met à jour les données d'un proche (partiel, audité).
///
/// Vérifie la tutelle active (`account_guardianship`). Champs absents → non modifiés.
/// Si `coverage` présent : upsert `patient_coverage` lié au proche.
/// Champ inconnu dans le body → `400` (`deny_unknown_fields`, cf. #6548/#6567 :
/// évite un PATCH silencieusement sans effet sur un champ mal nommé).
/// #7009 / #7305 : même garde que `POST` (`authority='full'` réservé aux
/// mineurs), appliquée à l'état RÉSULTANT du PATCH (partiel) — `relationship`
/// ou `birth_date` non fournis conservent la valeur actuelle. Toute
/// combinaison faisant passer le lien à `relationship != "enfant"` ou à un
/// âge ≥ 18 ans → `422 adult_requires_consent`.
/// Modification auditée : `action:'update_dependent'` (§07 §4.6).
pub async fn patch_account_dependent(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Path(dependent_id): Path<Uuid>,
    Json(body): Json<PatchDependentBody>,
) -> Result<Json<DependentDetailResponse>, AppError> {
    let birth_date: Option<chrono::NaiveDate> = match body.birth_date.as_deref() {
        Some(s) => {
            let d: chrono::NaiveDate = s.parse().map_err(|_| AppError::ValidationError)?;
            if d > chrono::Utc::now().date_naive() {
                return Err(AppError::ValidationError);
            }
            Some(d)
        }
        None => None,
    };

    if let Some(ref rel) = body.relationship {
        if !["enfant", "conjoint", "parent", "autre"].contains(&rel.as_str()) {
            return Err(AppError::ValidationError);
        }
    }

    // #8766 : même borne que POST (:5129-5130) — un prénom/nom vide OU au-delà
    // de 100 caractères (unités `chars()`, pas octets) est rejeté, pas
    // seulement le vide : une borne posée à la création n'a aucun effet si
    // la mise à jour la contourne.
    let too_long = |s: &str| s.trim().is_empty() || s.chars().count() > 100;
    if body.first_name.as_deref().is_some_and(too_long)
        || body.last_name.as_deref().is_some_and(too_long)
    {
        return Err(AppError::ValidationError);
    }
    // #8765 : même défaut que #8155 (POST voisin, :5136-5137) — octet NUL non
    // filtré → échoue au bind() Postgres, masqué en 500.
    if let Some(v) = body.first_name.as_deref() {
        crate::text_validation::reject_nul_byte(v)?;
    }
    if let Some(v) = body.last_name.as_deref() {
        crate::text_validation::reject_nul_byte(v)?;
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // Vérifie la tutelle active → 404 si introuvable ou inactive (anti-énumération §07 §2.9).
    // Récupère aussi relationship/birth_date actuels : #7305, la garde #7009 doit
    // porter sur l'état RÉSULTANT du PATCH (partiel), pas seulement sur les
    // champs fournis — sinon PATCH {"relationship":"conjoint"} sur un proche
    // `enfant` existant, ou PATCH {"birth_date":<18+ ans>}, contourne la garde.
    let guardianship_row = sqlx::query(
        "SELECT ag.relationship, pa.birth_date \
         FROM account_guardianship ag \
         JOIN patient_account pa ON pa.id = ag.dependent_account_id \
         WHERE ag.guardian_account_id = $1 AND ag.dependent_account_id = $2 AND ag.active = true",
    )
    .bind(claims.account_id)
    .bind(dependent_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let current_relationship: String = guardianship_row
        .try_get("relationship")
        .map_err(|_| AppError::Internal)?;
    let current_birth_date: Option<chrono::NaiveDate> = guardianship_row
        .try_get("birth_date")
        .map_err(|_| AppError::Internal)?;

    // #7009 / #7305 : même garde que POST, appliquée à l'état RÉSULTANT (les
    // champs non fournis conservent leur valeur actuelle) — un lien à
    // autorité pleine ne doit jamais pouvoir devenir un lien vers un adulte
    // sans passer par POST /v1/account/access-requests.
    let effective_relationship = body
        .relationship
        .as_deref()
        .unwrap_or(&current_relationship);
    if effective_relationship != "enfant" {
        return Err(AppError::AdultRequiresConsent);
    }
    let effective_birth_date = birth_date.or(current_birth_date);
    if let Some(d) = effective_birth_date {
        let today = chrono::Utc::now().date_naive();
        if today.years_since(d).unwrap_or(0) >= ADULT_AGE_YEARS {
            return Err(AppError::AdultRequiresConsent);
        }
    }

    // Mise à jour des champs identité du proche (COALESCE = non modifié si absent).
    sqlx::query(
        "UPDATE patient_account \
         SET \
           first_name = COALESCE($1, first_name), \
           last_name  = COALESCE($2, last_name), \
           birth_date = COALESCE($3, birth_date), \
           updated_at = now() \
         WHERE id = $4",
    )
    .bind(body.first_name.as_deref())
    .bind(body.last_name.as_deref())
    .bind(birth_date)
    .bind(dependent_id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Mise à jour de la relation si fournie.
    if let Some(ref rel) = body.relationship {
        sqlx::query(
            "UPDATE account_guardianship \
             SET relationship = $1, updated_at = now() \
             WHERE guardian_account_id = $2 AND dependent_account_id = $3 AND active = true",
        )
        .bind(rel)
        .bind(claims.account_id)
        .bind(dependent_id)
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
    }

    // Upsert de la couverture si présente (RLS scoped par app.patient_account_id).
    if let Some(cov) = body.coverage {
        if let Some(ref regime) = cov.regime_obligatoire {
            if !["regime_general", "ame", "css"].contains(&regime.as_str()) {
                return Err(AppError::ValidationError);
            }
        }
        validate_coverage_field_non_empty(&cov.amc)?;
        validate_coverage_field_non_empty(&cov.numero_adherent)?;
        // #4312 : même contrôle de format que patch_account_coverage
        // (couverture personnelle) — un NSS malformé n'était accepté (200)
        // que côté dépendant, jamais côté soi (422).
        validate_nss(&cov.nss)?;

        sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
            .bind(dependent_id.to_string())
            .execute(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;

        // dev/test : bytes UTF-8 du NSS plaintext (KMS AES-256-GCM à partir de NUB-T3).
        let nss_encrypted: Option<Vec<u8>> = cov.nss.as_deref().map(|s| s.as_bytes().to_vec());

        sqlx::query(
            "INSERT INTO patient_coverage \
               (patient_account_id, regime_obligatoire, nss_encrypted, \
                amc, numero_adherent, plateforme, tiers_payant) \
             VALUES ($1, $2, $3, $4, $5, $6, COALESCE($7, false)) \
             ON CONFLICT (patient_account_id) DO UPDATE SET \
               regime_obligatoire = COALESCE($2, patient_coverage.regime_obligatoire), \
               nss_encrypted      = COALESCE($3, patient_coverage.nss_encrypted), \
               amc                = COALESCE($4, patient_coverage.amc), \
               numero_adherent    = COALESCE($5, patient_coverage.numero_adherent), \
               plateforme         = COALESCE($6, patient_coverage.plateforme), \
               tiers_payant       = CASE WHEN $7 IS NOT NULL \
                                         THEN $7 \
                                         ELSE patient_coverage.tiers_payant END, \
               updated_at         = now()",
        )
        .bind(dependent_id)
        .bind(&cov.regime_obligatoire)
        .bind(&nss_encrypted)
        .bind(&cov.amc)
        .bind(&cov.numero_adherent)
        .bind(&cov.plateforme)
        .bind(cov.tiers_payant)
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
    }

    // Re-lecture des données mises à jour (app.current_account_id encore actif depuis le début).
    let row = sqlx::query(
        "SELECT ag.dependent_account_id, \
                COALESCE(NULLIF(pa.first_name, ''), aar.first_name, '') AS first_name, \
                COALESCE(NULLIF(pa.last_name, ''), aar.last_name, '') AS last_name, \
                pa.birth_date, ag.relationship \
         FROM account_guardianship ag \
         JOIN patient_account pa ON pa.id = ag.dependent_account_id \
         LEFT JOIN LATERAL ( \
             SELECT first_name, last_name FROM account_access_request \
              WHERE requester_account_id = ag.guardian_account_id \
                AND invitee_account_id = ag.dependent_account_id \
                AND status = 'acceptee' \
              ORDER BY decided_at DESC LIMIT 1 \
         ) aar ON true \
         WHERE ag.guardian_account_id = $1 AND ag.dependent_account_id = $2 AND ag.active = true",
    )
    .bind(claims.account_id)
    .bind(dependent_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    let dependent_account_id: Uuid = row
        .try_get("dependent_account_id")
        .map_err(|_| AppError::Internal)?;
    let first_name: String = row.try_get("first_name").map_err(|_| AppError::Internal)?;
    let last_name: String = row.try_get("last_name").map_err(|_| AppError::Internal)?;
    let birth_date_out: Option<chrono::NaiveDate> =
        row.try_get("birth_date").map_err(|_| AppError::Internal)?;
    let relationship: String = row
        .try_get("relationship")
        .map_err(|_| AppError::Internal)?;

    // Couverture mise à jour — RLS scoped par app.patient_account_id (migration 0023).
    sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
        .bind(dependent_account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let cov_row = sqlx::query(
        "SELECT regime_obligatoire, nss_encrypted, amc, numero_adherent, plateforme, tiers_payant \
         FROM patient_coverage \
         WHERE patient_account_id = $1",
    )
    .bind(dependent_account_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let coverage = cov_row
        .map(|r| -> Result<CoverageResponse, AppError> {
            let regime_obligatoire: Option<String> = r
                .try_get("regime_obligatoire")
                .map_err(|_| AppError::Internal)?;
            let nss_encrypted: Option<Vec<u8>> =
                r.try_get("nss_encrypted").map_err(|_| AppError::Internal)?;
            let amc: Option<String> = r.try_get("amc").map_err(|_| AppError::Internal)?;
            let numero_adherent: Option<String> = r
                .try_get("numero_adherent")
                .map_err(|_| AppError::Internal)?;
            let plateforme: Option<String> =
                r.try_get("plateforme").map_err(|_| AppError::Internal)?;
            let tiers_payant: bool = r.try_get("tiers_payant").map_err(|_| AppError::Internal)?;
            let nss_masked = nss_encrypted
                .as_deref()
                .and_then(|b| std::str::from_utf8(b).ok())
                .and_then(mask_nss);
            Ok(CoverageResponse {
                regime_obligatoire,
                nss_masked,
                amc,
                numero_adherent,
                plateforme,
                tiers_payant,
            })
        })
        .transpose()?;

    // Audit log (§07 §4.6) — nil UUID comme sentinel cabinet_id (entité plateforme).
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(Uuid::nil().to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    sqlx::query(
        "INSERT INTO audit_log \
         (cabinet_id, actor_id, actor_role, action, entity, entity_id, metadata) \
         VALUES ($1, $2, 'patient', 'update_dependent', 'patient_account', $3, $4)",
    )
    .bind(Uuid::nil())
    .bind(claims.sub)
    .bind(dependent_account_id)
    .bind(json!({}))
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        account_id = %claims.account_id,
        dependent_account_id = %dependent_account_id,
        "patient dependent updated"
    );

    Ok(Json(DependentDetailResponse {
        dependent_account_id,
        first_name,
        last_name,
        birth_date: birth_date_out.map(|d| d.to_string()),
        relationship,
        coverage,
    }))
}

/// `DELETE /v1/account/dependents/{id}` — révoque la tutelle sur un proche (soft-delete).
///
/// Met `account_guardianship.active = false` + `updated_at = now()`.
/// Tutelle inexistante ou déjà révoquée → `404` (anti-énumération §07 §2.9).
/// Cascade (#5679) : annule d'abord les RDV futurs actifs (`requested`/`confirmed`) du
/// dépendant et libère leurs créneaux — sinon ils restent orphelins (créneau tenu, cabinet
/// les voit toujours, tuteur perd tout accès dès la tutelle inactive, RLS §07).
/// Audité : `action:'revoke_guardianship'` (§07 §10) + `'cancel_appointment'` par RDV annulé.
pub async fn delete_account_dependent(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Path(dependent_id): Path<Uuid>,
) -> Result<StatusCode, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    // 404 si tutelle introuvable ou déjà révoquée — double DELETE idempotent côté état.
    sqlx::query(
        "SELECT 1 FROM account_guardianship \
         WHERE guardian_account_id = $1 AND dependent_account_id = $2 AND active = true",
    )
    .bind(claims.account_id)
    .bind(dependent_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;

    // Cascade AVANT la révocation : appointment_patient_read (migration 0196) exige la
    // tutelle encore `active = true` pour voir les RDV du dépendant — désactiver
    // account_guardianship en premier rendrait ces RDV illisibles dans CETTE même
    // transaction (read-your-own-writes) avant même de pouvoir les annuler.
    sqlx::query("SELECT set_config('app.patient_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let pending_appointments = sqlx::query(
        "SELECT a.id, a.cabinet_id, a.slot_id \
         FROM appointment a \
         JOIN patient p ON p.id = a.patient_id \
         WHERE p.patient_account_id = $1 \
           AND a.status IN ('requested', 'confirmed') \
           AND a.starts_at > now() \
           AND a.deleted_at IS NULL",
    )
    .bind(dependent_id)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    for appt_row in pending_appointments {
        let appt_id: Uuid = appt_row.try_get("id").map_err(|_| AppError::Internal)?;
        let appt_cabinet_id: Uuid = appt_row
            .try_get("cabinet_id")
            .map_err(|_| AppError::Internal)?;
        let appt_slot_id: Option<Uuid> = appt_row
            .try_get("slot_id")
            .map_err(|_| AppError::Internal)?;

        sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
            .bind(appt_cabinet_id.to_string())
            .execute(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;

        sqlx::query(
            "UPDATE appointment \
             SET status = 'cancelled', cancelled_at = now(), \
                 cancel_reason = 'dependent_removed', updated_at = now() \
             WHERE id = $1",
        )
        .bind(appt_id)
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

        // Libération du créneau : best-effort, isolée dans un savepoint — même pattern
        // que cancel_appointment (#5392) : un AUTRE créneau peut déjà chevaucher la
        // plage et faire violer l'exclusion (23P01), sans que ça doive faire échouer
        // la suppression du dépendant.
        if let Some(sid) = appt_slot_id {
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
        .bind(appt_cabinet_id)
        .bind(claims.sub)
        .bind(appt_id)
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

        tracing::info!(
            guardian_account_id = %claims.account_id,
            dependent_account_id = %dependent_id,
            appointment_id = %appt_id,
            "dependent's future appointment cancelled on guardianship revocation"
        );
    }

    // Soft-delete uniquement — jamais de DELETE SQL (§07 §10).
    sqlx::query(
        "UPDATE account_guardianship \
         SET active = false, updated_at = now() \
         WHERE guardian_account_id = $1 AND dependent_account_id = $2 AND active = true",
    )
    .bind(claims.account_id)
    .bind(dependent_id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // #7004 : si ce lien venait d'une demande d'accès acceptée (proche
    // adulte), la demande passe elle aussi en révoquée — sinon « Mes proches »
    // afficherait encore un accès `acceptee` qui n'existe plus.
    sqlx::query(
        "UPDATE account_access_request \
         SET revoked_at = now(), updated_at = now() \
         WHERE requester_account_id = $1 AND invitee_account_id = $2 \
           AND status = 'acceptee' AND revoked_at IS NULL",
    )
    .bind(claims.account_id)
    .bind(dependent_id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    // Audit log — nil UUID comme sentinel cabinet_id (entité plateforme).
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(Uuid::nil().to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    sqlx::query(
        "INSERT INTO audit_log \
         (cabinet_id, actor_id, actor_role, action, entity, entity_id, metadata) \
         VALUES ($1, $2, 'patient', 'revoke_guardianship', 'account_guardianship', $3, $4)",
    )
    .bind(Uuid::nil())
    .bind(claims.sub)
    .bind(dependent_id)
    .bind(json!({}))
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        guardian_account_id = %claims.account_id,
        dependent_account_id = %dependent_id,
        "guardianship revoked"
    );

    Ok(StatusCode::NO_CONTENT)
}

/// `POST /v1/pro/verification` — soumet un RPPS ou ADELI à la vérification ANS.
///
/// Crée `provider_verification(status=pending)` et enfile `VerifyProviderJob`.
/// Un seul enregistrement `pending` autorisé par provider (`07` §4.7) : renvoie
/// `409 verification_pending` si un enregistrement pending existe déjà.
///
/// RBAC : soumission sur le profil provider de l'APPELANT (`user_id = sub`) ; réservé
/// aux rôles `practitioner`/`admin` (cohérent avec le GET, cf. #3412).
pub async fn pro_verification(
    State(state): State<AppState>,
    Extension(dispatcher): Extension<Arc<dyn JobDispatcher>>,
    claims: ProPractitionerClaims,
    Json(body): Json<ProVerificationBody>,
) -> Result<(StatusCode, Json<ProVerificationResponse>), AppError> {
    if body.id_type != "rpps" && body.id_type != "adeli" {
        return Err(AppError::ValidationError);
    }

    // Validation de format réglementaire (norme ADELI/RPPS française) : RPPS = 11
    // chiffres, ADELI = 9 chiffres. Rejette avant toute insertion `pending`.
    let expected_len = if body.id_type == "rpps" { 11 } else { 9 };
    if body.identifier.len() != expected_len || !body.identifier.chars().all(|c| c.is_ascii_digit())
    {
        return Err(AppError::ValidationError);
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    // Pose le contexte tenant (SET LOCAL) pour que les policies RLS provider s'appliquent.
    sqlx::query("SELECT set_config('app.current_cabinet_id', $1, true)")
        .bind(claims.cabinet_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let provider_row =
        sqlx::query("SELECT id FROM provider WHERE cabinet_id = $1 AND user_id = $2")
            .bind(claims.cabinet_id)
            .bind(claims.sub)
            .fetch_optional(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?
            .ok_or(AppError::Internal)?;
    let provider_id: Uuid = provider_row.try_get(0).map_err(|_| AppError::Internal)?;

    // Règle métier : un seul pending par provider (§07 §4.7).
    let pending_count: i64 = sqlx::query_scalar(
        "SELECT COUNT(*) FROM provider_verification \
         WHERE provider_id = $1 AND status = 'pending'",
    )
    .bind(provider_id)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    if pending_count > 0 {
        return Err(AppError::Conflict);
    }

    let verification_row = sqlx::query(
        "INSERT INTO provider_verification (provider_id, cabinet_id, identifier, id_type) \
         VALUES ($1, $2, $3, $4) RETURNING id",
    )
    .bind(provider_id)
    .bind(claims.cabinet_id)
    .bind(&body.identifier)
    .bind(&body.id_type)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    let verification_id: Uuid = verification_row
        .try_get(0)
        .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    // Enfile le job de vérification ANS (worker hors scope de cette issue).
    dispatcher.enqueue_verify_provider(verification_id);

    tracing::info!(
        cabinet_id = %claims.cabinet_id,
        provider_id = %provider_id,
        verification_id = %verification_id,
        "provider verification submitted"
    );

    Ok((
        StatusCode::ACCEPTED,
        Json(ProVerificationResponse {
            verification_id,
            status: "pending".to_string(),
        }),
    ))
}

// ── Avatar du compte patient (GET/PUT /v1/account/avatar) ───────────────────

/// Corps de `PUT /v1/account/avatar`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PutAvatarBody {
    /// Type MIME (`image/jpeg`, `image/png`, `image/webp`).
    mime: String,
    /// Image encodée base64 (≤ 300 Ko décodés).
    data_base64: String,
}

const AVATAR_MAX_BYTES: usize = 300 * 1024;
const AVATAR_MIMES: [&str; 3] = ["image/jpeg", "image/png", "image/webp"];

/// Vérifie que `bytes` commence par la signature (« magic bytes ») attendue
/// pour `mime` (#3820) : seuls le MIME déclaré et la taille étaient
/// contrôlés, un contenu arbitraire (ex. texte brut) était accepté et
/// reservi tel quel avec `Content-Type: image/<mime>`. `mime` est déjà
/// vérifié appartenir à [`AVATAR_MIMES`] par l'appelant.
fn has_valid_image_signature(mime: &str, bytes: &[u8]) -> bool {
    match mime {
        "image/png" => bytes.starts_with(b"\x89PNG\r\n\x1a\n"),
        "image/jpeg" => bytes.starts_with(b"\xff\xd8\xff"),
        "image/webp" => bytes.len() >= 12 && bytes.starts_with(b"RIFF") && &bytes[8..12] == b"WEBP",
        _ => false,
    }
}

/// `PUT /v1/account/avatar` — pose la photo de profil du compte patient.
///
/// Token `kind:"patient"` requis. RLS `account_self_update` via
/// `app.current_account_id`. MIME hors liste, signature (magic bytes)
/// incohérente avec le MIME déclaré, ou image > 300 Ko → 422.
pub async fn put_account_avatar(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Json(body): Json<PutAvatarBody>,
) -> Result<StatusCode, AppError> {
    if !AVATAR_MIMES.contains(&body.mime.as_str()) {
        return Err(AppError::ValidationError);
    }
    use base64::Engine as _;
    let bytes = base64::engine::general_purpose::STANDARD
        .decode(body.data_base64.trim())
        .map_err(|_| AppError::ValidationError)?;
    if bytes.is_empty() || bytes.len() > AVATAR_MAX_BYTES {
        return Err(AppError::ValidationError);
    }
    if !has_valid_image_signature(&body.mime, &bytes) {
        return Err(AppError::ValidationError);
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;
    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let updated = sqlx::query(
        "UPDATE patient_account SET avatar = $1, avatar_mime = $2, updated_at = now() \
         WHERE id = $3 AND deleted_at IS NULL",
    )
    .bind(&bytes)
    .bind(&body.mime)
    .bind(claims.account_id)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    if updated.rows_affected() == 0 {
        return Err(AppError::NotFound);
    }
    Ok(StatusCode::NO_CONTENT)
}

/// `GET /v1/account/avatar` — photo de profil du compte patient.
///
/// 200 avec les octets + Content-Type, 404 si aucun avatar.
pub async fn get_account_avatar(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
) -> Result<axum::response::Response, AppError> {
    use axum::response::IntoResponse;

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;
    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;

    let row = sqlx::query(
        "SELECT avatar, avatar_mime FROM patient_account \
         WHERE id = $1 AND deleted_at IS NULL",
    )
    .bind(claims.account_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;
    let _ = tx.rollback().await;

    let avatar: Option<Vec<u8>> = row.try_get("avatar").map_err(|_| AppError::Internal)?;
    let mime: Option<String> = row.try_get("avatar_mime").map_err(|_| AppError::Internal)?;
    match (avatar, mime) {
        (Some(bytes), Some(mime)) => Ok((
            StatusCode::OK,
            [(axum::http::header::CONTENT_TYPE, mime)],
            bytes,
        )
            .into_response()),
        _ => Err(AppError::NotFound),
    }
}

// ---------------------------------------------------------------------------
// Invitation d'un proche adulte (#6119) — `/v1/account/access-requests*`.
//
// Distinct de `account/dependents` (compte géré sans mot de passe, pour un
// mineur) : ici le proche invité a déjà (ou aura) son propre compte, et c'est
// LUI qui décide. Sens du lien (maquette « Patient Invitation proche
// adulte », écran ③ « Julie Martin souhaite gérer votre dossier ») : le
// demandeur (`requester_account_id`) veut gérer le dossier de l'invité
// (`invitee_account_id`) — « Ses rendez-vous », « Ses documents ». À
// l'acceptation, l'accès matérialisé est une ligne `account_guardianship`
// (guardian = demandeur, dependent = invité, `authority='delegated'`), seule
// table lue par les policies RLS croisées (RDV, documents, ordonnances…) ;
// rien n'est écrit avant (#7009, #6935).
//
// Côté invité, la demande est visible dans `GET /v1/account/access-requests`
// (`direction:"received"`) dès l'envoi : rapprochée par `invitee_account_id`
// si le compte existait à l'envoi, sinon par l'e-mail / le téléphone du
// compte courant (#7005, #6809). L'`id` reste aussi un jeton de capability
// (lien reçu hors-bande). C'est pourquoi la RLS de `account_access_request`
// (migration 0241) est ouverte pour `nubia_app` et le filtrage se fait ici,
// dans chaque `WHERE`.
// ---------------------------------------------------------------------------

const ACCESS_REQUEST_RELATIONSHIPS: [&str; 3] = ["enfant", "conjoint", "autre"];
/// Périmètre proposable : `messages` ajouté (#7009) — la bascule « Ses
/// messages avec le cabinet » du formulaire n'avait aucune valeur côté API.
const ACCESS_REQUEST_SCOPE_VALUES: [&str; 5] = [
    "rendez_vous",
    "documents",
    "ordonnances",
    "dossier_medical",
    "messages",
];

/// `account_guardianship.authority` d'un lien issu d'une demande acceptée —
/// distinct de `full` (mineur, autorité parentale de plein droit).
const DELEGATED_AUTHORITY: &str = "delegated";

const ACCESS_REQUEST_COLUMNS: &str = "id, requester_account_id, invitee_account_id, first_name, \
     last_name, relationship, status, channel, scope, sent_at, decided_at, revoked_at";

/// Valeurs de `account_access_request.status` (CHECK, migration 0241).
const VALID_ACCESS_REQUEST_STATUSES: [&str; 4] = ["envoyee", "acceptee", "refusee", "expiree"];

/// Une demande d'accès, telle que renvoyée par les endpoints
/// `/v1/account/access-requests*`.
#[derive(Serialize)]
pub struct AccessRequestResponse {
    id: Uuid,
    /// `sent` : envoyée par le compte courant (il veut gérer le dossier de
    /// `first_name last_name`) ; `received` : reçue par le compte courant
    /// (`requester_first_name requester_last_name` veut gérer SON dossier).
    direction: String,
    first_name: String,
    last_name: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    requester_first_name: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    requester_last_name: Option<String>,
    relationship: String,
    status: String,
    channel: String,
    scope: Vec<String>,
    sent_at: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    decided_at: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    revoked_at: Option<String>,
}

/// Ligne `account_access_request` lue, avant projection en réponse.
struct AccessRequestRow {
    id: Uuid,
    requester_account_id: Uuid,
    invitee_account_id: Option<Uuid>,
    first_name: String,
    last_name: String,
    relationship: String,
    status: String,
    channel: String,
    scope: Vec<String>,
    sent_at: chrono::DateTime<chrono::Utc>,
    decided_at: Option<chrono::DateTime<chrono::Utc>>,
    revoked_at: Option<chrono::DateTime<chrono::Utc>>,
}

impl AccessRequestRow {
    fn from_row(row: &sqlx::postgres::PgRow) -> Result<Self, AppError> {
        Ok(Self {
            id: row.try_get("id").map_err(|_| AppError::Internal)?,
            requester_account_id: row
                .try_get("requester_account_id")
                .map_err(|_| AppError::Internal)?,
            invitee_account_id: row
                .try_get("invitee_account_id")
                .map_err(|_| AppError::Internal)?,
            first_name: row.try_get("first_name").map_err(|_| AppError::Internal)?,
            last_name: row.try_get("last_name").map_err(|_| AppError::Internal)?,
            relationship: row
                .try_get("relationship")
                .map_err(|_| AppError::Internal)?,
            status: row.try_get("status").map_err(|_| AppError::Internal)?,
            channel: row.try_get("channel").map_err(|_| AppError::Internal)?,
            scope: row.try_get("scope").map_err(|_| AppError::Internal)?,
            sent_at: row.try_get("sent_at").map_err(|_| AppError::Internal)?,
            decided_at: row.try_get("decided_at").map_err(|_| AppError::Internal)?,
            revoked_at: row.try_get("revoked_at").map_err(|_| AppError::Internal)?,
        })
    }

    fn into_response(
        self,
        direction: &str,
        requester_name: Option<(String, String)>,
    ) -> AccessRequestResponse {
        let (requester_first_name, requester_last_name) = match requester_name {
            Some((first, last)) => (Some(first), Some(last)),
            None => (None, None),
        };
        AccessRequestResponse {
            id: self.id,
            direction: direction.to_string(),
            first_name: self.first_name,
            last_name: self.last_name,
            requester_first_name,
            requester_last_name,
            relationship: self.relationship,
            status: self.status,
            channel: self.channel,
            scope: self.scope,
            sent_at: self.sent_at.to_rfc3339(),
            decided_at: self.decided_at.map(|t| t.to_rfc3339()),
            revoked_at: self.revoked_at.map(|t| t.to_rfc3339()),
        }
    }
}

/// Lit `first_name`/`last_name` d'un compte patient arbitraire en
/// impersonifiant son `app.current_account_id` le temps d'un SELECT (policy
/// `account_self_select`) — même pattern que `patient_guardianship.rs`. Le
/// GUC est remis à vide ensuite : l'appelant repose le sien s'il en a besoin.
async fn read_account_name(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    account_id: Uuid,
) -> Result<Option<(String, String)>, AppError> {
    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(account_id.to_string())
        .execute(&mut **tx)
        .await
        .map_err(|_| AppError::Internal)?;
    let row = sqlx::query("SELECT first_name, last_name FROM patient_account WHERE id = $1")
        .bind(account_id)
        .fetch_optional(&mut **tx)
        .await
        .map_err(|_| AppError::Internal)?;
    sqlx::query("SELECT set_config('app.current_account_id', '', true)")
        .execute(&mut **tx)
        .await
        .map_err(|_| AppError::Internal)?;
    row.map(|r| -> Result<(String, String), AppError> {
        Ok((
            r.try_get("first_name").map_err(|_| AppError::Internal)?,
            r.try_get("last_name").map_err(|_| AppError::Internal)?,
        ))
    })
    .transpose()
}

/// Résout le compte patient dont l'`app_user.email` est `email` (déjà en
/// minuscules), sans connaître son id : bootstrap `app.current_login_email`
/// (policy `user_login_select`, migration 0065) puis
/// `app.current_login_user_id` (policy `account_auth_select`, 0069) — le même
/// chemin que le login. `None` si aucun compte n'existe encore (l'invité
/// s'inscrira plus tard ; la liste côté invité rapproche alors par e-mail).
async fn find_patient_account_by_email(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    email: &str,
) -> Result<Option<Uuid>, AppError> {
    sqlx::query("SELECT set_config('app.current_login_email', $1, true)")
        .bind(email)
        .execute(&mut **tx)
        .await
        .map_err(|_| AppError::Internal)?;
    let user = sqlx::query("SELECT id FROM app_user WHERE email = $1 AND kind = 'patient'")
        .bind(email)
        .fetch_optional(&mut **tx)
        .await
        .map_err(|_| AppError::Internal)?;
    sqlx::query("SELECT set_config('app.current_login_email', '', true)")
        .execute(&mut **tx)
        .await
        .map_err(|_| AppError::Internal)?;
    let Some(user) = user else {
        return Ok(None);
    };
    let user_id: Uuid = user.try_get("id").map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_login_user_id', $1, true)")
        .bind(user_id.to_string())
        .execute(&mut **tx)
        .await
        .map_err(|_| AppError::Internal)?;
    let account = sqlx::query("SELECT id FROM patient_account WHERE app_user_id = $1")
        .bind(user_id)
        .fetch_optional(&mut **tx)
        .await
        .map_err(|_| AppError::Internal)?;
    sqlx::query("SELECT set_config('app.current_login_user_id', '', true)")
        .execute(&mut **tx)
        .await
        .map_err(|_| AppError::Internal)?;
    account
        .map(|r| r.try_get::<Uuid, _>("id").map_err(|_| AppError::Internal))
        .transpose()
}

/// Coordonnées du compte courant (e-mail `app_user`, téléphone
/// `patient_account`) — servent à rapprocher les demandes reçues qui n'ont
/// pas encore d'`invitee_account_id` (compte créé après l'envoi).
async fn current_account_contact(
    tx: &mut sqlx::Transaction<'_, sqlx::Postgres>,
    claims: &PatientAccountClaims,
) -> Result<(Option<String>, Option<String>), AppError> {
    sqlx::query("SELECT set_config('app.current_user_id', $1, true)")
        .bind(claims.sub.to_string())
        .execute(&mut **tx)
        .await
        .map_err(|_| AppError::Internal)?;
    let email: Option<String> = sqlx::query_scalar("SELECT email FROM app_user WHERE id = $1")
        .bind(claims.sub)
        .fetch_optional(&mut **tx)
        .await
        .map_err(|_| AppError::Internal)?;

    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut **tx)
        .await
        .map_err(|_| AppError::Internal)?;
    let phone: Option<String> =
        sqlx::query_scalar("SELECT phone FROM patient_account WHERE id = $1")
            .bind(claims.account_id)
            .fetch_optional(&mut **tx)
            .await
            .map_err(|_| AppError::Internal)?
            .flatten();

    Ok((email.map(|e| e.trim().to_lowercase()), phone))
}

/// Query de `GET /v1/account/access-requests`.
#[derive(Deserialize)]
pub struct GetAccessRequestsQuery {
    pub status: Option<String>,
}

/// `GET /v1/account/access-requests` — demandes envoyées par le compte
/// courant (`direction:"sent"`, tous statuts hors annulées — `cancelled_at`
/// agit comme un soft-delete) ET demandes reçues par lui
/// (`direction:"received"` : liées via `invitee_account_id`, ou encore
/// orphelines mais adressées à son e-mail / téléphone). Une demande reçue
/// porte le nom du demandeur (`requester_first_name`/`requester_last_name`)
/// pour l'écran « Décider » (#6809, #7005).
pub async fn get_account_access_requests(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Query(params): Query<GetAccessRequestsQuery>,
) -> Result<Json<Vec<AccessRequestResponse>>, AppError> {
    // `?status=` (#8920, propagation de la doctrine #8884) : valeur hors de
    // `VALID_ACCESS_REQUEST_STATUSES` → 422, sinon restreint la liste à ce
    // statut.
    if let Some(ref status) = params.status {
        if !VALID_ACCESS_REQUEST_STATUSES.contains(&status.as_str()) {
            return Err(AppError::ValidationError);
        }
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    let (email, phone) = current_account_contact(&mut tx, &claims).await?;

    let rows = sqlx::query(&format!(
        "SELECT {ACCESS_REQUEST_COLUMNS} \
         FROM account_access_request \
         WHERE cancelled_at IS NULL \
           AND ($4::text IS NULL OR status = $4) \
           AND (requester_account_id = $1 \
                OR invitee_account_id = $1 \
                OR (invitee_account_id IS NULL AND status = 'envoyee' \
                    AND ((email IS NOT NULL AND email = $2) \
                         OR (phone IS NOT NULL AND phone = $3)))) \
         ORDER BY sent_at DESC"
    ))
    .bind(claims.account_id)
    .bind(&email)
    .bind(&phone)
    .bind(&params.status)
    .fetch_all(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let mut requests = Vec::with_capacity(rows.len());
    let mut names: std::collections::HashMap<Uuid, Option<(String, String)>> =
        std::collections::HashMap::new();
    for row in &rows {
        let parsed = AccessRequestRow::from_row(row)?;
        if parsed.requester_account_id == claims.account_id {
            requests.push(parsed.into_response("sent", None));
        } else {
            let requester_id = parsed.requester_account_id;
            let name = match names.get(&requester_id) {
                Some(cached) => cached.clone(),
                None => {
                    let fetched = read_account_name(&mut tx, requester_id).await?;
                    names.insert(requester_id, fetched.clone());
                    fetched
                }
            };
            requests.push(parsed.into_response("received", name));
        }
    }

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        account_id = %claims.account_id,
        count = requests.len(),
        "access requests listed"
    );

    Ok(Json(requests))
}

/// Corps de la requête `POST /v1/account/access-requests`.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PostAccessRequestBody {
    first_name: String,
    last_name: String,
    relationship: String,
    channel: String,
    #[serde(default)]
    scope: Vec<String>,
    email: Option<String>,
    phone: Option<String>,
}

/// `POST /v1/account/access-requests` — invite un proche adulte
/// (conjoint/autre) avec le périmètre de droits demandé. AUCUN accès n'est
/// accordé ici : la demande reste `envoyee` jusqu'à la décision de l'invité.
///
/// Délivrance (#7005) : si un compte patient porte déjà l'e-mail visé, la
/// demande lui est liée (`invitee_account_id`) et une notification in-app
/// `access_request_received` lui est déposée ; en canal `email`, un e-mail
/// est envoyé via `state.mailer` (le SMS n'est pas câblé dans `AppState`,
/// la demande reste visible in-app une fois le compte créé).
///
/// Un lien actif (`envoyee`/`acceptee`, ni annulé ni révoqué) existe déjà pour
/// ce couple (requester, email/téléphone) → `409 duplicate_access_request`
/// (même anti-doublon applicatif que `POST /v1/account/dependents`, #4475).
/// S'inviter soi-même (e-mail du compte courant) → `422`.
pub async fn post_account_access_requests(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Json(body): Json<PostAccessRequestBody>,
) -> Result<(StatusCode, Json<AccessRequestResponse>), AppError> {
    if body.first_name.trim().is_empty()
        || body.last_name.trim().is_empty()
        || body.first_name.chars().count() > 100
        || body.last_name.chars().count() > 100
    {
        return Err(AppError::ValidationError);
    }
    // #8155 : octet NUL non filtré → échoue au bind() Postgres, masqué en 500
    // (même défaut que #4600/#4727).
    crate::text_validation::reject_nul_byte(&body.first_name)?;
    crate::text_validation::reject_nul_byte(&body.last_name)?;
    if let Some(email) = &body.email {
        crate::text_validation::reject_nul_byte(email)?;
    }
    if let Some(phone) = &body.phone {
        crate::text_validation::reject_nul_byte(phone)?;
    }
    if !ACCESS_REQUEST_RELATIONSHIPS.contains(&body.relationship.as_str()) {
        return Err(AppError::ValidationError);
    }
    if !["email", "sms"].contains(&body.channel.as_str()) {
        return Err(AppError::ValidationError);
    }
    if body.scope.len() > ACCESS_REQUEST_SCOPE_VALUES.len() {
        return Err(AppError::ValidationError);
    }
    for right in &body.scope {
        if !ACCESS_REQUEST_SCOPE_VALUES.contains(&right.as_str()) {
            return Err(AppError::ValidationError);
        }
    }
    // Un même périmètre répété plusieurs fois ne décrit aucun droit
    // supplémentaire (même traitement que `requested_acts`, #6671).
    let mut seen_scope = std::collections::HashSet::new();
    let scope: Vec<String> = body
        .scope
        .iter()
        .filter(|s| seen_scope.insert(s.as_str()))
        .cloned()
        .collect();

    let email = match body.email.as_deref().map(str::trim) {
        Some(e) if !e.is_empty() => {
            if !is_valid_email_format(e) {
                return Err(AppError::ValidationError);
            }
            Some(e.to_lowercase())
        }
        _ => None,
    };
    let phone = match body.phone.as_deref().map(str::trim) {
        Some(p) if !p.is_empty() => Some(p.to_string()),
        _ => None,
    };
    match body.channel.as_str() {
        "email" if email.is_none() => return Err(AppError::ValidationError),
        "sms" if phone.is_none() => return Err(AppError::ValidationError),
        _ => {}
    }

    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    let duplicate = sqlx::query(
        "SELECT 1 FROM account_access_request \
         WHERE requester_account_id = $1 AND status IN ('envoyee', 'acceptee') \
           AND cancelled_at IS NULL AND revoked_at IS NULL \
           AND ((email IS NOT NULL AND email = $2) OR (phone IS NOT NULL AND phone = $3))",
    )
    .bind(claims.account_id)
    .bind(&email)
    .bind(&phone)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    if duplicate.is_some() {
        return Err(AppError::DuplicateAccessRequest);
    }

    // Invité déjà inscrit ? Lien immédiat + notification in-app. Sinon la
    // demande reste orpheline et sera rapprochée par e-mail à la lecture.
    let invitee_account_id = match email.as_deref() {
        Some(e) => find_patient_account_by_email(&mut tx, e).await?,
        None => None,
    };
    if invitee_account_id == Some(claims.account_id) {
        return Err(AppError::ValidationError);
    }

    let row = sqlx::query(&format!(
        "INSERT INTO account_access_request \
           (requester_account_id, invitee_account_id, first_name, last_name, relationship, \
            channel, email, phone, scope) \
         VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9) \
         RETURNING {ACCESS_REQUEST_COLUMNS}"
    ))
    .bind(claims.account_id)
    .bind(invitee_account_id)
    .bind(&body.first_name)
    .bind(&body.last_name)
    .bind(&body.relationship)
    .bind(&body.channel)
    .bind(&email)
    .bind(&phone)
    .bind(&scope)
    .fetch_one(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;
    let created = AccessRequestRow::from_row(&row)?;

    let requester_name = read_account_name(&mut tx, claims.account_id)
        .await?
        .map(|(first, last)| format!("{first} {last}"))
        .unwrap_or_else(|| "Un proche".to_string());

    if let Some(invitee) = invitee_account_id {
        crate::notify::notify_patient_account(
            &mut tx,
            invitee,
            "access_request_received",
            &format!("{requester_name} souhaite gérer votre dossier"),
            json!({
                "access_request_id": created.id,
                "requester_account_id": claims.account_id,
            }),
        )
        .await?;
    }

    tx.commit().await.map_err(|_| AppError::Internal)?;

    if let Some(to) = email.as_deref() {
        if body.channel == "email" {
            state.mailer.send_access_request(to, &requester_name);
        }
    }

    tracing::info!(
        account_id = %claims.account_id,
        access_request_id = %created.id,
        channel = %body.channel,
        invitee_linked = invitee_account_id.is_some(),
        "access request sent"
    );

    Ok((
        StatusCode::CREATED,
        Json(created.into_response("sent", None)),
    ))
}

/// `POST /v1/account/access-requests/{id}/resend` — relance une demande
/// `envoyee` (renvoi du canal, pas de changement de périmètre). Demande
/// inconnue, déjà décidée ou annulée → `404` (anti-énumération, §07 §2.9).
pub async fn post_account_access_request_resend(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Path(request_id): Path<Uuid>,
) -> Result<Json<AccessRequestResponse>, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    let row = sqlx::query(&format!(
        "UPDATE account_access_request \
         SET sent_at = now(), updated_at = now() \
         WHERE id = $1 AND requester_account_id = $2 \
           AND status = 'envoyee' AND cancelled_at IS NULL \
         RETURNING {ACCESS_REQUEST_COLUMNS}, email"
    ))
    .bind(request_id)
    .bind(claims.account_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;
    let resent = AccessRequestRow::from_row(&row)?;
    let email: Option<String> = row.try_get("email").map_err(|_| AppError::Internal)?;

    let requester_name = read_account_name(&mut tx, claims.account_id)
        .await?
        .map(|(first, last)| format!("{first} {last}"))
        .unwrap_or_else(|| "Un proche".to_string());

    if let Some(invitee) = resent.invitee_account_id {
        crate::notify::notify_patient_account(
            &mut tx,
            invitee,
            "access_request_received",
            &format!("{requester_name} souhaite gérer votre dossier"),
            json!({
                "access_request_id": resent.id,
                "requester_account_id": claims.account_id,
            }),
        )
        .await?;
    }

    tx.commit().await.map_err(|_| AppError::Internal)?;

    if let (Some(to), "email") = (email.as_deref(), resent.channel.as_str()) {
        state.mailer.send_access_request(to, &requester_name);
    }

    tracing::info!(
        account_id = %claims.account_id,
        access_request_id = %request_id,
        "access request resent"
    );

    Ok(Json(resent.into_response("sent", None)))
}

/// `DELETE /v1/account/access-requests/{id}` — annule une demande `envoyee`,
/// côté invitant. Soft-delete (`cancelled_at`), jamais de `DELETE` SQL (§07
/// §10) : exclue de `GET /v1/account/access-requests` ensuite. Demande
/// inconnue, déjà décidée ou déjà annulée → `404`.
pub async fn delete_account_access_request(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Path(request_id): Path<Uuid>,
) -> Result<StatusCode, AppError> {
    let updated = sqlx::query(
        "UPDATE account_access_request \
         SET cancelled_at = now(), updated_at = now() \
         WHERE id = $1 AND requester_account_id = $2 \
           AND status = 'envoyee' AND cancelled_at IS NULL",
    )
    .bind(request_id)
    .bind(claims.account_id)
    .execute(&state.db)
    .await
    .map_err(|_| AppError::Internal)?;

    if updated.rows_affected() == 0 {
        return Err(AppError::NotFound);
    }

    tracing::info!(
        account_id = %claims.account_id,
        access_request_id = %request_id,
        "access request cancelled"
    );

    Ok(StatusCode::NO_CONTENT)
}

/// Corps optionnel de `POST /v1/account/access-requests/{id}/accept` :
/// périmètre AJUSTÉ par l'invité (maquette, note 2 « L'invité décide de
/// l'étendue, pas le demandeur ») — sous-ensemble du périmètre proposé.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub struct AcceptAccessRequestBody {
    scope: Vec<String>,
}

/// Résout une demande `envoyee` en `acceptee`/`refusee` côté invité : lie
/// `invitee_account_id` au compte courant s'il n'est pas encore établi, sinon
/// vérifie qu'il correspond déjà (une demande ne peut être réclamée que par
/// un seul invité). Quand la demande est encore orpheline
/// (`invitee_account_id IS NULL`), le compte qui décide doit prouver détenir
/// l'e-mail ou le téléphone visé (`email`/`phone` de la demande) — sans quoi
/// n'importe quel compte patient connaissant l'`id` pourrait réclamer
/// l'invitation d'un tiers (#6937). Un titulaire ne peut pas décider sur sa
/// propre demande envoyée (`requester_account_id <> $2`). Aucune ligne →
/// `404` (anti-énumération, §07 §2.9 — vaut aussi bien pour un `id` inconnu
/// qu'une demande déjà décidée/annulée, déjà réclamée par un autre invité, ou
/// dont l'e-mail/téléphone ne correspond pas au compte courant).
///
/// `acceptee` → écrit le lien `account_guardianship` (guardian = demandeur,
/// dependent = invité, `authority='delegated'`) : c'est ce qui ouvre
/// réellement l'accès (#6935). `refusee` → rien d'autre que le statut. Dans
/// les deux cas le demandeur est notifié (`access_request_decided`).
async fn decide_access_request(
    state: &AppState,
    claims: &PatientAccountClaims,
    request_id: Uuid,
    new_status: &str,
    adjusted_scope: Option<Vec<String>>,
) -> Result<AccessRequestResponse, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    let (email, phone) = current_account_contact(&mut tx, claims).await?;

    let row = sqlx::query(&format!(
        "UPDATE account_access_request \
         SET status = $3, invitee_account_id = COALESCE(invitee_account_id, $2), \
             scope = CASE WHEN $4::text[] IS NULL THEN scope \
                          ELSE ARRAY(SELECT unnest(scope) INTERSECT SELECT unnest($4::text[])) END, \
             decided_at = now(), updated_at = now() \
         WHERE id = $1 AND status = 'envoyee' AND cancelled_at IS NULL \
           AND requester_account_id <> $2 \
           AND (invitee_account_id = $2 \
                OR (invitee_account_id IS NULL \
                    AND ((email IS NOT NULL AND email = $5) \
                         OR (phone IS NOT NULL AND phone = $6)))) \
         RETURNING {ACCESS_REQUEST_COLUMNS}"
    ))
    .bind(request_id)
    .bind(claims.account_id)
    .bind(new_status)
    .bind(&adjusted_scope)
    .bind(&email)
    .bind(&phone)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;
    let decided = AccessRequestRow::from_row(&row)?;

    if new_status == "acceptee" {
        // `ON CONFLICT` soumet la ligne à la policy SELECT
        // (`guardianship_owner_select`) : le GUC doit désigner l'invité
        // (dependent) pour que l'INSERT passe la RLS.
        sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
            .bind(claims.account_id.to_string())
            .execute(&mut *tx)
            .await
            .map_err(|_| AppError::Internal)?;
        // Index unique partiel `account_guardianship_active_pair_uidx`
        // (migration 0025) : un lien actif déjà présent pour ce couple (ex.
        // enfant devenu majeur encore rattaché) est conservé tel quel.
        sqlx::query(
            "INSERT INTO account_guardianship \
             (guardian_account_id, dependent_account_id, relationship, authority, active) \
             VALUES ($1, $2, $3, $4, true) \
             ON CONFLICT (guardian_account_id, dependent_account_id) WHERE active = true \
             DO NOTHING",
        )
        .bind(decided.requester_account_id)
        .bind(claims.account_id)
        .bind(&decided.relationship)
        .bind(DELEGATED_AUTHORITY)
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
    }

    let invitee_name = read_account_name(&mut tx, claims.account_id)
        .await?
        .map(|(first, last)| format!("{first} {last}"))
        .unwrap_or_else(|| format!("{} {}", decided.first_name, decided.last_name));
    let title = if new_status == "acceptee" {
        format!("{invitee_name} a accepté votre demande d'accès")
    } else {
        format!("{invitee_name} a refusé votre demande d'accès")
    };
    crate::notify::notify_patient_account(
        &mut tx,
        decided.requester_account_id,
        "access_request_decided",
        &title,
        json!({
            "access_request_id": decided.id,
            "status": new_status,
        }),
    )
    .await?;

    let requester_name = read_account_name(&mut tx, decided.requester_account_id).await?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    Ok(decided.into_response("received", requester_name))
}

/// `POST /v1/account/access-requests/{id}/accept` — accepte une invitation
/// reçue, côté invité. Body optionnel `{ scope: [...] }` pour restreindre le
/// périmètre proposé (toute valeur hors liste → `422`).
pub async fn post_account_access_request_accept(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Path(request_id): Path<Uuid>,
    body: Bytes,
) -> Result<Json<AccessRequestResponse>, AppError> {
    let body: Option<AcceptAccessRequestBody> =
        crate::optional_json_body::parse_optional_json_body_presence(&body)?;
    let adjusted_scope = match body {
        Some(b) => {
            for right in &b.scope {
                if !ACCESS_REQUEST_SCOPE_VALUES.contains(&right.as_str()) {
                    return Err(AppError::ValidationError);
                }
            }
            Some(b.scope)
        }
        None => None,
    };

    let response =
        decide_access_request(&state, &claims, request_id, "acceptee", adjusted_scope).await?;

    tracing::info!(
        invitee_account_id = %claims.account_id,
        access_request_id = %request_id,
        "access request accepted"
    );

    Ok(Json(response))
}

/// `POST /v1/account/access-requests/{id}/refuse` — refuse une invitation
/// reçue, côté invité.
pub async fn post_account_access_request_refuse(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Path(request_id): Path<Uuid>,
) -> Result<Json<AccessRequestResponse>, AppError> {
    let response = decide_access_request(&state, &claims, request_id, "refusee", None).await?;

    tracing::info!(
        invitee_account_id = %claims.account_id,
        access_request_id = %request_id,
        "access request refused"
    );

    Ok(Json(response))
}

/// `POST /v1/account/access-requests/{id}/revoke` — révoque un accès déjà
/// accordé, par l'UNE OU L'AUTRE partie (maquette §5 « révocation symétrique
/// et notifiée », #7004) : l'invité reprend la main sur son dossier, ou le
/// demandeur renonce à l'accès. Désactive le lien `account_guardianship`
/// correspondant et notifie l'autre partie. Demande inconnue, jamais
/// acceptée, étrangère au compte, ou déjà révoquée → `404`.
pub async fn post_account_access_request_revoke(
    State(state): State<AppState>,
    claims: PatientAccountClaims,
    Path(request_id): Path<Uuid>,
) -> Result<StatusCode, AppError> {
    let mut tx = state.db.begin().await.map_err(|_| AppError::Internal)?;

    let row = sqlx::query(&format!(
        "UPDATE account_access_request \
         SET revoked_at = now(), updated_at = now() \
         WHERE id = $1 AND (invitee_account_id = $2 OR requester_account_id = $2) \
           AND status = 'acceptee' AND revoked_at IS NULL \
         RETURNING {ACCESS_REQUEST_COLUMNS}"
    ))
    .bind(request_id)
    .bind(claims.account_id)
    .fetch_optional(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?
    .ok_or(AppError::NotFound)?;
    let revoked = AccessRequestRow::from_row(&row)?;

    let Some(invitee_account_id) = revoked.invitee_account_id else {
        // Une demande `acceptee` a toujours un invité lié (COALESCE à la
        // décision) — sinon l'état est incohérent.
        return Err(AppError::Internal);
    };

    // Soft-delete uniquement — jamais de DELETE SQL (§07 §10) ; même geste
    // que `delete_account_dependent`. La policy SELECT
    // (`guardianship_owner_select`) s'applique aussi au WHERE de l'UPDATE :
    // le compte courant est l'une des deux parties du lien.
    sqlx::query("SELECT set_config('app.current_account_id', $1, true)")
        .bind(claims.account_id.to_string())
        .execute(&mut *tx)
        .await
        .map_err(|_| AppError::Internal)?;
    sqlx::query(
        "UPDATE account_guardianship \
         SET active = false, updated_at = now() \
         WHERE guardian_account_id = $1 AND dependent_account_id = $2 \
           AND authority = $3 AND active = true",
    )
    .bind(revoked.requester_account_id)
    .bind(invitee_account_id)
    .bind(DELEGATED_AUTHORITY)
    .execute(&mut *tx)
    .await
    .map_err(|_| AppError::Internal)?;

    let revoked_by_invitee = invitee_account_id == claims.account_id;
    let other_party = if revoked_by_invitee {
        revoked.requester_account_id
    } else {
        invitee_account_id
    };
    let actor_name = read_account_name(&mut tx, claims.account_id)
        .await?
        .map(|(first, last)| format!("{first} {last}"))
        .unwrap_or_else(|| "Un proche".to_string());
    let title = if revoked_by_invitee {
        format!("{actor_name} a retiré votre accès à son dossier")
    } else {
        format!("{actor_name} a renoncé à l'accès à votre dossier")
    };
    crate::notify::notify_patient_account(
        &mut tx,
        other_party,
        "access_request_revoked",
        &title,
        json!({
            "access_request_id": revoked.id,
            "revoked_by": if revoked_by_invitee { "invitee" } else { "requester" },
        }),
    )
    .await?;

    tx.commit().await.map_err(|_| AppError::Internal)?;

    tracing::info!(
        account_id = %claims.account_id,
        access_request_id = %request_id,
        revoked_by_invitee,
        "access revoked"
    );

    Ok(StatusCode::NO_CONTENT)
}
