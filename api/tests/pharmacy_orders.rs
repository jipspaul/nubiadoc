//! Tests d'intégration : commandes click-and-collect (lot B2, issue #3307)
//! POST /v1/account/prescriptions/{id}/order · GET /v1/account/orders[/{id}]
//! GET /v1/pharmacy/orders[/{id}] · GET /v1/pharmacy/orders/{id}/document
//! GET|PUT /v1/account/pharmacy · GET /v1/cabinet/patients/{id}/pharmacy

use axum::{
    body::Body,
    http::{Request, StatusCode},
};
use jsonwebtoken::{encode, EncodingKey, Header};
use serde_json::json;
use sqlx::{PgPool, Row};
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};
use tower::ServiceExt;
use uuid::Uuid;

use nubia_api::{app, AppState, StubMailer};

const JWT_SECRET: &str = "test-jwt-secret-pharmacy-orders";

fn db_available() -> bool {
    std::env::var("APP_DATABASE_URL").is_ok() && std::env::var("DATABASE_URL").is_ok()
}

async fn owner_pool() -> PgPool {
    let url = std::env::var("DATABASE_URL")
        .unwrap_or_else(|_| "postgres://nubia_owner@localhost:5432/nubia".into());
    PgPool::connect(&url).await.unwrap()
}

async fn app_pool() -> PgPool {
    let url = std::env::var("APP_DATABASE_URL")
        .unwrap_or_else(|_| "postgres://nubia_app@localhost:5432/nubia".into());
    PgPool::connect(&url).await.unwrap()
}

fn test_state(db: PgPool) -> AppState {
    AppState {
        db,
        jwt_secret: JWT_SECRET.to_string(),
        mailer: Arc::new(StubMailer),
    }
}

fn exp() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap()
        .as_secs()
        + 3600
}

fn patient_jwt(user_id: Uuid, account_id: Uuid) -> String {
    encode(
        &Header::default(),
        &json!({"sub": user_id, "kind": "patient", "account_id": account_id, "exp": exp()}),
        &EncodingKey::from_secret(JWT_SECRET.as_bytes()),
    )
    .unwrap()
}

fn pharma_jwt(user_id: Uuid, pharmacy_id: Uuid) -> String {
    encode(
        &Header::default(),
        &json!({"sub": user_id, "kind": "pharma", "pharmacy_id": pharmacy_id,
                "role": "pharmacist", "exp": exp()}),
        &EncodingKey::from_secret(JWT_SECRET.as_bytes()),
    )
    .unwrap()
}

fn pro_jwt(user_id: Uuid, cabinet_id: Uuid, role: &str) -> String {
    encode(
        &Header::default(),
        &json!({"sub": user_id, "kind": "pro", "cabinet_id": cabinet_id,
                "role": role, "exp": exp()}),
        &EncodingKey::from_secret(JWT_SECRET.as_bytes()),
    )
    .unwrap()
}

/// Fixture complète : cabinet + patient (compte lié) + ordonnance signée avec
/// PDF + pharmacie listée. Retourne les ids utiles.
struct Fixture {
    user_id: Uuid,
    account_id: Uuid,
    patient_id: Uuid,
    cabinet_id: Uuid,
    prescription_id: Uuid,
    pharmacy_id: Uuid,
}

async fn seed(db: &PgPool) -> Fixture {
    let user_id = Uuid::new_v4();
    let pro_user_id = Uuid::new_v4();
    let account_id = Uuid::new_v4();
    let patient_id = Uuid::new_v4();
    let cabinet_id = Uuid::new_v4();
    let practitioner_id = Uuid::new_v4();
    let document_id = Uuid::new_v4();
    let prescription_id = Uuid::new_v4();
    let pharmacy_id = Uuid::new_v4();

    for (id, kind) in [(user_id, "patient"), (pro_user_id, "pro")] {
        sqlx::query(
            "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', $3)",
        )
        .bind(id)
        .bind(format!("po-{}@nubia.test", id))
        .bind(kind)
        .execute(db)
        .await
        .unwrap();
    }
    sqlx::query(
        "INSERT INTO patient_account (id, app_user_id, first_name, last_name) \
         VALUES ($1, $2, 'Jean', 'Demo')",
    )
    .bind(account_id)
    .bind(user_id)
    .execute(db)
    .await
    .unwrap();
    sqlx::query("INSERT INTO cabinet (id, raison_sociale) VALUES ($1, 'Cabinet PO')")
        .bind(cabinet_id)
        .execute(db)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO patient (id, cabinet_id, first_name, last_name, patient_account_id) \
         VALUES ($1, $2, 'Jean', 'Demo', $3)",
    )
    .bind(patient_id)
    .bind(cabinet_id)
    .bind(account_id)
    .execute(db)
    .await
    .unwrap();
    sqlx::query("INSERT INTO practitioner (id, cabinet_id, user_id) VALUES ($1, $2, $3)")
        .bind(practitioner_id)
        .bind(cabinet_id)
        .bind(pro_user_id)
        .execute(db)
        .await
        .unwrap();
    sqlx::query(
        "INSERT INTO document (id, cabinet_id, patient_id, category, storage_key, filename, \
                               mime_type, sha256, scan_status, uploaded_by, size_bytes) \
         VALUES ($1, $2, $3, 'ordonnance', $4, 'ordo.pdf', 'application/pdf', \
                 repeat('0', 64), 'clean', $5, 0)",
    )
    .bind(document_id)
    .bind(cabinet_id)
    .bind(patient_id)
    .bind(format!("sk-{}", document_id))
    .bind(pro_user_id)
    .execute(db)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO prescription (id, cabinet_id, patient_id, practitioner_id, status, \
                                   document_id, signed_at) \
         VALUES ($1, $2, $3, $4, 'signed', $5, now())",
    )
    .bind(prescription_id)
    .bind(cabinet_id)
    .bind(patient_id)
    .bind(practitioner_id)
    .bind(document_id)
    .execute(db)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO pharmacy (id, raison_sociale, is_listed) VALUES ($1, 'Pharmacie PO', true)",
    )
    .bind(pharmacy_id)
    .execute(db)
    .await
    .unwrap();

    Fixture {
        user_id,
        account_id,
        patient_id,
        cabinet_id,
        prescription_id,
        pharmacy_id,
    }
}

async fn request(
    method: &str,
    uri: &str,
    token: &str,
    body: Option<serde_json::Value>,
) -> (StatusCode, serde_json::Value) {
    let mut builder = Request::builder()
        .method(method)
        .uri(uri)
        .header("Authorization", format!("Bearer {}", token));
    if body.is_some() {
        builder = builder.header("content-type", "application/json");
    }
    let response = app(test_state(app_pool().await))
        .oneshot(
            builder
                .body(match body {
                    Some(v) => Body::from(v.to_string()),
                    None => Body::empty(),
                })
                .unwrap(),
        )
        .await
        .unwrap();
    let status = response.status();
    let bytes = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let v = serde_json::from_slice(&bytes).unwrap_or_else(|_| json!({}));
    (status, v)
}

// ── Création par le patient ───────────────────────────────────────────────────

#[tokio::test]
async fn patient_creates_order_and_prescription_becomes_sent() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let fx = seed(&db).await;
    let token = patient_jwt(fx.user_id, fx.account_id);

    let (status, order) = request(
        "POST",
        &format!("/v1/account/prescriptions/{}/order", fx.prescription_id),
        &token,
        Some(json!({"pharmacy_id": fx.pharmacy_id})),
    )
    .await;

    assert_eq!(status, StatusCode::CREATED, "body: {order}");
    assert_eq!(order["status"], "received");
    assert_eq!(order["pharmacy_name"], "Pharmacie PO");
    assert_eq!(order["patient_display_name"], "Jean D.");

    // #6253 : colonnes structurantes de la file pharmacie — prescripteur
    // (snapshoté à la création, la fixture n'a pas de profil `provider` donc
    // seul le cabinet est renseigné), n° de commande, nombre de lignes.
    assert_eq!(order["prescriber_practice"], "Cabinet PO");
    assert!(order["prescriber_name"].is_null());
    assert!(
        order["order_ref"].as_str().unwrap().starts_with("CMD-"),
        "order_ref: {}",
        order["order_ref"]
    );
    assert_eq!(order["line_count"], 0);

    // La prescription passe à `sent` et le consentement est tracé.
    let presc_status: String = sqlx::query("SELECT status FROM prescription WHERE id = $1")
        .bind(fx.prescription_id)
        .fetch_one(&db)
        .await
        .unwrap()
        .try_get("status")
        .unwrap();
    assert_eq!(presc_status, "sent");

    let consent_count: i64 = sqlx::query(
        "SELECT count(*) AS n FROM consent_record \
         WHERE patient_account_id = $1 AND purpose = 'partage_pharmacie' AND granted",
    )
    .bind(fx.account_id)
    .fetch_one(&db)
    .await
    .unwrap()
    .try_get("n")
    .unwrap();
    assert_eq!(consent_count, 1);

    // Doublon actif → 409.
    let (status, _) = request(
        "POST",
        &format!("/v1/account/prescriptions/{}/order", fx.prescription_id),
        &token,
        Some(json!({"pharmacy_id": fx.pharmacy_id})),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT);
}

// #6972 : la commande vaut consentement pour cette transmission, mais ne
// doit pas effacer silencieusement une révocation explicite déjà posée par
// le patient sur l'écran « Mes consentements ».
/// #8651 : le patient a révoqué `partage_pharmacie` — `order` (chemin
/// patient) doit refuser comme le fait déjà `send` (chemin praticien,
/// #8643), au lieu de créer quand même la commande et de laisser le
/// registre RGPD se contredire (`granted=false` mais `evidence` mise à
/// jour comme si un consentement venait d'être recueilli).
#[tokio::test]
async fn ordering_with_revoked_consent_returns_409() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let fx = seed(&db).await;
    let token = patient_jwt(fx.user_id, fx.account_id);

    // Le patient révoque explicitement le consentement AVANT de commander.
    let (status, _) = request(
        "PUT",
        "/v1/account/consents/partage_pharmacie",
        &token,
        Some(json!({"granted": false})),
    )
    .await;
    assert_eq!(status, StatusCode::OK);

    let (status, order) = request(
        "POST",
        &format!("/v1/account/prescriptions/{}/order", fx.prescription_id),
        &token,
        Some(json!({"pharmacy_id": fx.pharmacy_id})),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT, "body: {order}");
    assert_eq!(order["code"], "consent_revoked");

    let order_count: i64 =
        sqlx::query_scalar("SELECT count(*) FROM pharmacy_order WHERE prescription_id = $1")
            .bind(fx.prescription_id)
            .fetch_one(&db)
            .await
            .unwrap();
    assert_eq!(order_count, 0, "aucune commande ne doit être créée");

    // Le registre RGPD garde la révocation : `granted` reste false et
    // `revoked_at` n'est pas effacé.
    let row = sqlx::query(
        "SELECT granted, revoked_at FROM consent_record \
         WHERE patient_account_id = $1 AND purpose = 'partage_pharmacie'",
    )
    .bind(fx.account_id)
    .fetch_one(&db)
    .await
    .unwrap();
    let granted: bool = row.try_get("granted").unwrap();
    let revoked_at: Option<chrono::DateTime<chrono::Utc>> = row.try_get("revoked_at").unwrap();
    assert!(
        !granted,
        "la révocation ne doit pas être ré-accordée silencieusement"
    );
    assert!(revoked_at.is_some(), "revoked_at ne doit pas être effacé");
}

#[tokio::test]
async fn patient_cannot_order_draft_prescription() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let fx = seed(&db).await;
    sqlx::query("UPDATE prescription SET status = 'draft', document_id = NULL WHERE id = $1")
        .bind(fx.prescription_id)
        .execute(&db)
        .await
        .unwrap();

    let (status, _) = request(
        "POST",
        &format!("/v1/account/prescriptions/{}/order", fx.prescription_id),
        &patient_jwt(fx.user_id, fx.account_id),
        Some(json!({"pharmacy_id": fx.pharmacy_id})),
    )
    .await;
    assert_eq!(status, StatusCode::CONFLICT);
}

#[tokio::test]
async fn patient_cannot_order_to_unlisted_pharmacy() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let fx = seed(&db).await;
    sqlx::query("UPDATE pharmacy SET is_listed = false WHERE id = $1")
        .bind(fx.pharmacy_id)
        .execute(&db)
        .await
        .unwrap();

    let (status, _) = request(
        "POST",
        &format!("/v1/account/prescriptions/{}/order", fx.prescription_id),
        &patient_jwt(fx.user_id, fx.account_id),
        Some(json!({"pharmacy_id": fx.pharmacy_id})),
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);
}

#[tokio::test]
async fn patient_cannot_order_someone_elses_prescription() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let fx = seed(&db).await;
    // Autre compte patient, sans lien avec l'ordonnance.
    let other_user = Uuid::new_v4();
    let other_account = Uuid::new_v4();
    sqlx::query(
        "INSERT INTO app_user (id, email, password_hash, kind) VALUES ($1, $2, 'hash', 'patient')",
    )
    .bind(other_user)
    .bind(format!("other-{}@nubia.test", other_user))
    .execute(&db)
    .await
    .unwrap();
    sqlx::query(
        "INSERT INTO patient_account (id, app_user_id, first_name, last_name) \
         VALUES ($1, $2, 'Intrus', 'X')",
    )
    .bind(other_account)
    .bind(other_user)
    .execute(&db)
    .await
    .unwrap();

    let (status, _) = request(
        "POST",
        &format!("/v1/account/prescriptions/{}/order", fx.prescription_id),
        &patient_jwt(other_user, other_account),
        Some(json!({"pharmacy_id": fx.pharmacy_id})),
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND, "anti-énumération RLS");
}

// ── Non re-délivrable après pickup (#3736) ────────────────────────────────────
// Une ordonnance déjà retirée (commande picked_up) ne doit pas pouvoir repartir
// en délivrance dans une AUTRE pharmacie : l'index unique partiel (received/
// preparing/ready) ne couvre pas picked_up, donc sans garde applicative
// explicite la même ordonnance était re-délivrable à l'infini.

#[tokio::test]
async fn patient_cannot_reorder_prescription_already_picked_up() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let fx = seed(&db).await;
    let token = patient_jwt(fx.user_id, fx.account_id);

    let (status, first_order) = request(
        "POST",
        &format!("/v1/account/prescriptions/{}/order", fx.prescription_id),
        &token,
        Some(json!({"pharmacy_id": fx.pharmacy_id})),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED, "body: {first_order}");
    let first_order_id = Uuid::parse_str(first_order["id"].as_str().unwrap()).unwrap();

    // La 1ère commande arrive à picked_up (délivrée).
    sqlx::query(
        "UPDATE pharmacy_order SET status = 'picked_up', picked_up_at = now() WHERE id = $1",
    )
    .bind(first_order_id)
    .execute(&db)
    .await
    .unwrap();

    // Une AUTRE pharmacie, même ordonnance → doit être refusé (409), pas une 2e délivrance.
    let other_pharmacy = Uuid::new_v4();
    sqlx::query(
        "INSERT INTO pharmacy (id, raison_sociale, is_listed) VALUES ($1, 'Autre PO', true)",
    )
    .bind(other_pharmacy)
    .execute(&db)
    .await
    .unwrap();
    let (status, body) = request(
        "POST",
        &format!("/v1/account/prescriptions/{}/order", fx.prescription_id),
        &token,
        Some(json!({"pharmacy_id": other_pharmacy})),
    )
    .await;
    assert_eq!(
        status,
        StatusCode::CONFLICT,
        "ordonnance déjà délivrée, body: {body}"
    );

    // Aucune 2e commande n'a été créée pour cette ordonnance.
    let count: i64 =
        sqlx::query("SELECT count(*) AS n FROM pharmacy_order WHERE prescription_id = $1")
            .bind(fx.prescription_id)
            .fetch_one(&db)
            .await
            .unwrap()
            .try_get("n")
            .unwrap();
    assert_eq!(
        count, 1,
        "une seule commande doit exister pour cette ordonnance"
    );
}

// ── Lecture des deux bords ────────────────────────────────────────────────────

#[tokio::test]
async fn pharmacy_and_patient_see_the_order_other_pharmacy_does_not() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let fx = seed(&db).await;
    let patient_token = patient_jwt(fx.user_id, fx.account_id);
    let (status, order) = request(
        "POST",
        &format!("/v1/account/prescriptions/{}/order", fx.prescription_id),
        &patient_token,
        Some(json!({"pharmacy_id": fx.pharmacy_id})),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);
    let order_id = order["id"].as_str().unwrap().to_string();

    // Vue patient : liste + détail.
    let (status, list) = request("GET", "/v1/account/orders", &patient_token, None).await;
    assert_eq!(status, StatusCode::OK);
    assert!(list["data"]
        .as_array()
        .unwrap()
        .iter()
        .any(|o| o["id"] == order["id"]));

    // Vue pharmacie : liste (+ filtre statut) et détail.
    let pharma_token = pharma_jwt(Uuid::new_v4(), fx.pharmacy_id);
    let (status, list) = request(
        "GET",
        "/v1/pharmacy/orders?status=received",
        &pharma_token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert!(list["data"]
        .as_array()
        .unwrap()
        .iter()
        .any(|o| o["id"] == order["id"]));

    let (status, detail) = request(
        "GET",
        &format!("/v1/pharmacy/orders/{order_id}"),
        &pharma_token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(detail["patient_display_name"], "Jean D.");
    // #6253 : la vue pharmacie voit désormais le prescripteur (snapshot,
    // stocké sur la ligne — aucune lecture cabinet/practitioner nécessaire).
    assert_eq!(detail["prescriber_practice"], "Cabinet PO");
    assert!(detail["order_ref"].as_str().unwrap().starts_with("CMD-"));

    // Une autre pharmacie → 404 (RLS).
    let other_pharmacy = Uuid::new_v4();
    sqlx::query("INSERT INTO pharmacy (id, raison_sociale, is_listed) VALUES ($1, 'Autre', true)")
        .bind(other_pharmacy)
        .execute(&db)
        .await
        .unwrap();
    let (status, _) = request(
        "GET",
        &format!("/v1/pharmacy/orders/{order_id}"),
        &pharma_jwt(Uuid::new_v4(), other_pharmacy),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);

    // Un token pro n'ouvre jamais l'espace pharmacie → 403.
    let (status, _) = request(
        "GET",
        "/v1/pharmacy/orders",
        &pro_jwt(Uuid::new_v4(), fx.cabinet_id, "practitioner"),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::FORBIDDEN);
}

// ── Test (#9003) : `offset`/`page`/`per_page`/`perPage`/`pageSize` refusés ──
//
// `GET /v1/account/orders` pagine par curseur (`?cursor=`) ; ces cinq noms
// étaient avalés en silence par `axum::extract::Query`, renvoyant toujours
// la page par défaut — même symptôme que #8977 (`/v1/cabinet/appointments`
// avalait `cursor`), dans l'autre sens : `offset` est honoré par
// `/v1/cabinet/appointments` et `/v1/cabinet/stock-items` dans la même API.

#[tokio::test]
async fn account_orders_unsupported_pagination_param_returns_400() {
    if !db_available() {
        return;
    }
    let patient_token = patient_jwt(Uuid::new_v4(), Uuid::new_v4());

    for (query, expected_param) in [
        ("offset=3", "offset"),
        ("page=2", "page"),
        ("per_page=3", "per_page"),
        ("perPage=3", "perPage"),
        ("pageSize=3", "pageSize"),
    ] {
        let (status, body) = request(
            "GET",
            &format!("/v1/account/orders?{query}"),
            &patient_token,
            None,
        )
        .await;

        assert_eq!(status, StatusCode::BAD_REQUEST, "query: {query}");
        assert_eq!(
            body["code"], "unsupported_pagination_param",
            "query: {query}"
        );
        assert!(
            body["message"]
                .as_str()
                .unwrap()
                .contains(&format!("`{expected_param}`")),
            "query: {query}, message: {}",
            body["message"]
        );
    }
}

/// #7555 : `GET /v1/pharmacy/orders` plafonnait à 200 lignes triées
/// `received_at DESC` sans curseur — une commande `ready` ancienne pouvait
/// se faire évincer de la page par des commandes terminales plus récentes,
/// la rendant inatteignable au comptoir et faussant le compteur « Prêtes ».
#[tokio::test]
async fn ready_orders_survive_pagination_cap_regardless_of_age() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let fx = seed(&db).await;

    let document_id: Uuid = sqlx::query("SELECT document_id FROM prescription WHERE id = $1")
        .bind(fx.prescription_id)
        .fetch_one(&db)
        .await
        .unwrap()
        .try_get("document_id")
        .unwrap();
    let practitioner_id: Uuid =
        sqlx::query("SELECT practitioner_id FROM prescription WHERE id = $1")
            .bind(fx.prescription_id)
            .fetch_one(&db)
            .await
            .unwrap()
            .try_get("practitioner_id")
            .unwrap();

    // 210 commandes terminales, réceptionnées à l'instant — plus que le
    // plafond historique de 200, et toutes plus « récentes » que les 3
    // commandes `ready` créées ci-dessous.
    for i in 0..210i64 {
        sqlx::query(
            "INSERT INTO pharmacy_order \
             (pharmacy_id, cabinet_id, patient_account_id, prescription_id, document_id, \
              created_by_kind, created_by, status, pharmacy_name, patient_display_name, \
              received_at, picked_up_at) \
             VALUES ($1, $2, $3, $4, $5, 'patient', $3, 'picked_up', 'Pharmacie PO', 'Jean D.', \
                     now() - make_interval(secs => $6), now())",
        )
        .bind(fx.pharmacy_id)
        .bind(fx.cabinet_id)
        .bind(fx.account_id)
        .bind(fx.prescription_id)
        .bind(document_id)
        .bind(i as f64)
        .execute(&db)
        .await
        .unwrap();
    }

    // 3 commandes `ready`, réceptionnées il y a longtemps : sous l'ancien tri
    // plat (`received_at DESC LIMIT 200`), les 210 lignes ci-dessus les
    // auraient fait sortir de la page.
    let mut ready_ids = Vec::new();
    for _ in 0..3 {
        let prescription_id = Uuid::new_v4();
        sqlx::query(
            "INSERT INTO prescription (id, cabinet_id, patient_id, practitioner_id, status, \
                                        document_id, signed_at) \
             VALUES ($1, $2, $3, $4, 'signed', $5, now())",
        )
        .bind(prescription_id)
        .bind(fx.cabinet_id)
        .bind(fx.patient_id)
        .bind(practitioner_id)
        .bind(document_id)
        .execute(&db)
        .await
        .unwrap();
        let order_id: Uuid = sqlx::query(
            "INSERT INTO pharmacy_order \
             (pharmacy_id, cabinet_id, patient_account_id, prescription_id, document_id, \
              created_by_kind, created_by, status, pharmacy_name, patient_display_name, \
              received_at, ready_at) \
             VALUES ($1, $2, $3, $4, $5, 'patient', $3, 'ready', 'Pharmacie PO', 'Jean D.', \
                     now() - interval '1000 days', now()) \
             RETURNING id",
        )
        .bind(fx.pharmacy_id)
        .bind(fx.cabinet_id)
        .bind(fx.account_id)
        .bind(prescription_id)
        .bind(document_id)
        .fetch_one(&db)
        .await
        .unwrap()
        .try_get("id")
        .unwrap();
        ready_ids.push(order_id);
    }

    let pharma_token = pharma_jwt(Uuid::new_v4(), fx.pharmacy_id);

    // Vue non filtrée : les 3 `ready` doivent être présentes malgré les 210
    // commandes terminales plus récentes.
    let (status, list) = request("GET", "/v1/pharmacy/orders", &pharma_token, None).await;
    assert_eq!(status, StatusCode::OK);
    let data = list["data"].as_array().unwrap();
    for id in &ready_ids {
        assert!(
            data.iter().any(|o| o["id"] == json!(id)),
            "commande ready {id} absente de la page malgré {} lignes terminales plus récentes",
            data.len()
        );
    }
    // Métadonnée de pagination désormais exposée (#7555) — la page reste
    // tronquée (213 lignes actives+terminales pour un plafond par défaut de
    // 200) mais le client peut maintenant le savoir.
    assert!(list["page"].is_object());
    assert!(list["page"]["next_cursor"].is_string());

    // Vue filtrée : le compteur `?status=ready` reste la vérité serveur.
    let (status, list) = request(
        "GET",
        "/v1/pharmacy/orders?status=ready",
        &pharma_token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(list["data"].as_array().unwrap().len(), 3);
}

/// #6965 : doublon de #7555, même symptôme (`?limit=` ignoré, pas de
/// troncature signalée) constaté indépendamment sur la file pharmacie.
/// Verrou de non-régression explicite sur le paramètre `limit` lui-même
/// (la régression ci-dessus couvre le tri `sort_priority`, pas la valeur de
/// `?limit=`).
#[tokio::test]
async fn pharmacy_orders_limit_query_param_is_honored() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let fx = seed(&db).await;
    let document_id: Uuid = sqlx::query("SELECT document_id FROM prescription WHERE id = $1")
        .bind(fx.prescription_id)
        .fetch_one(&db)
        .await
        .unwrap()
        .try_get("document_id")
        .unwrap();

    for i in 0..5i64 {
        sqlx::query(
            "INSERT INTO pharmacy_order \
             (pharmacy_id, cabinet_id, patient_account_id, prescription_id, document_id, \
              created_by_kind, created_by, status, pharmacy_name, patient_display_name, \
              received_at, picked_up_at) \
             VALUES ($1, $2, $3, $4, $5, 'patient', $3, 'picked_up', 'Pharmacie PO', 'Jean D.', \
                     now() - make_interval(secs => $6), now())",
        )
        .bind(fx.pharmacy_id)
        .bind(fx.cabinet_id)
        .bind(fx.account_id)
        .bind(fx.prescription_id)
        .bind(document_id)
        .bind(i as f64)
        .execute(&db)
        .await
        .unwrap();
    }

    let pharma_token = pharma_jwt(Uuid::new_v4(), fx.pharmacy_id);

    let (status, list) = request("GET", "/v1/pharmacy/orders?limit=1", &pharma_token, None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(list["data"].as_array().unwrap().len(), 1);
    assert!(list["page"]["next_cursor"].is_string());

    let (status, list) = request("GET", "/v1/pharmacy/orders?limit=5", &pharma_token, None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(list["data"].as_array().unwrap().len(), 5);
}

/// #6804 : doublon de #7555 constaté sur une officine proche du plafond
/// (180/200) — 4 commandes `ready` parmi les 30 plus anciennes devenaient
/// inatteignables dès le tri plat `received_at DESC LIMIT 200`. Reproduit le
/// scénario exact (quelques `ready` très anciennes + un lot de terminales
/// sous le plafond) pour verrouiller la non-régression indépendamment des
/// deux autres tests ci-dessus.
#[tokio::test]
async fn pharmacy_orders_old_ready_orders_reachable_near_cap() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let fx = seed(&db).await;

    let document_id: Uuid = sqlx::query("SELECT document_id FROM prescription WHERE id = $1")
        .bind(fx.prescription_id)
        .fetch_one(&db)
        .await
        .unwrap()
        .try_get("document_id")
        .unwrap();
    let practitioner_id: Uuid =
        sqlx::query("SELECT practitioner_id FROM prescription WHERE id = $1")
            .bind(fx.prescription_id)
            .fetch_one(&db)
            .await
            .unwrap()
            .try_get("practitioner_id")
            .unwrap();

    // 4 commandes `ready`, réceptionnées il y a très longtemps (comme
    // CMD-0070/0010/0031/0174 dans le rapport : parmi les 30 plus anciennes).
    let mut ready_ids = Vec::new();
    for _ in 0..4 {
        let prescription_id = Uuid::new_v4();
        sqlx::query(
            "INSERT INTO prescription (id, cabinet_id, patient_id, practitioner_id, status, \
                                        document_id, signed_at) \
             VALUES ($1, $2, $3, $4, 'signed', $5, now())",
        )
        .bind(prescription_id)
        .bind(fx.cabinet_id)
        .bind(fx.patient_id)
        .bind(practitioner_id)
        .bind(document_id)
        .execute(&db)
        .await
        .unwrap();
        let order_id: Uuid = sqlx::query(
            "INSERT INTO pharmacy_order \
             (pharmacy_id, cabinet_id, patient_account_id, prescription_id, document_id, \
              created_by_kind, created_by, status, pharmacy_name, patient_display_name, \
              received_at, ready_at) \
             VALUES ($1, $2, $3, $4, $5, 'patient', $3, 'ready', 'Pharmacie PO', 'Jean D.', \
                     now() - interval '1000 days', now()) \
             RETURNING id",
        )
        .bind(fx.pharmacy_id)
        .bind(fx.cabinet_id)
        .bind(fx.account_id)
        .bind(prescription_id)
        .bind(document_id)
        .fetch_one(&db)
        .await
        .unwrap()
        .try_get("id")
        .unwrap();
        ready_ids.push(order_id);
    }

    // 176 commandes terminales, réceptionnées récemment : 180 lignes au
    // total, sous le plafond historique de 200 — exactement le rapport
    // (« à 180/200 aujourd'hui »).
    for i in 0..176i64 {
        sqlx::query(
            "INSERT INTO pharmacy_order \
             (pharmacy_id, cabinet_id, patient_account_id, prescription_id, document_id, \
              created_by_kind, created_by, status, pharmacy_name, patient_display_name, \
              received_at, picked_up_at) \
             VALUES ($1, $2, $3, $4, $5, 'patient', $3, 'picked_up', 'Pharmacie PO', 'Jean D.', \
                     now() - make_interval(secs => $6), now())",
        )
        .bind(fx.pharmacy_id)
        .bind(fx.cabinet_id)
        .bind(fx.account_id)
        .bind(fx.prescription_id)
        .bind(document_id)
        .bind(i as f64)
        .execute(&db)
        .await
        .unwrap();
    }

    let pharma_token = pharma_jwt(Uuid::new_v4(), fx.pharmacy_id);

    // Vue non filtrée : sous le plafond (180 < 200), les 4 `ready` doivent
    // être visibles sans curseur.
    let (status, list) = request("GET", "/v1/pharmacy/orders", &pharma_token, None).await;
    assert_eq!(status, StatusCode::OK);
    let data = list["data"].as_array().unwrap();
    assert_eq!(data.len(), 180);
    for id in &ready_ids {
        assert!(
            data.iter().any(|o| o["id"] == json!(id)),
            "commande ready {id} absente alors que le lot est sous le plafond (180/200)"
        );
    }
    assert!(list["page"]["next_cursor"].is_null());

    // Statut inconnu toujours rejeté (le seul param historiquement validé).
    let (status, _) = request("GET", "/v1/pharmacy/orders?status=zzz", &pharma_token, None).await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);
}

/// #5644 : `GET /v1/account/orders/{id}` doit exposer `lines` (lignes de
/// l'ordonnance) — sans quoi la carte « Votre ordonnance » front (#5349) ne
/// s'affiche jamais.
#[tokio::test]
async fn account_order_detail_includes_prescription_lines() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let fx = seed(&db).await;
    sqlx::query(
        "INSERT INTO prescription_item \
         (cabinet_id, prescription_id, label, form, posology, duration, quantity) \
         VALUES ($1, $2, 'Paracétamol 1 g', 'comprimé', '1 cp x 3 / jour', '5 jours', \
                 'QSP 15 cp')",
    )
    .bind(fx.cabinet_id)
    .bind(fx.prescription_id)
    .execute(&db)
    .await
    .unwrap();

    let patient_token = patient_jwt(fx.user_id, fx.account_id);
    let (status, order) = request(
        "POST",
        &format!("/v1/account/prescriptions/{}/order", fx.prescription_id),
        &patient_token,
        Some(json!({"pharmacy_id": fx.pharmacy_id})),
    )
    .await;
    assert_eq!(status, StatusCode::CREATED);
    // #6253 : line_count reflète prescription_item dès la création (compté à
    // la lecture, pas de risque de désynchronisation avec `lines`).
    assert_eq!(order["line_count"], 1);
    let order_id = order["id"].as_str().unwrap().to_string();

    let (status, detail) = request(
        "GET",
        &format!("/v1/account/orders/{order_id}"),
        &patient_token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(detail["line_count"], 1);
    let lines = detail["lines"].as_array().unwrap();
    assert_eq!(lines.len(), 1);
    assert_eq!(lines[0]["label"], "Paracétamol 1 g");
    assert_eq!(lines[0]["posology"], "1 cp x 3 / jour");
    assert_eq!(lines[0]["quantity"], "QSP 15 cp");
}

/// #8061 : la carte pharmacie de l'écran de suivi patient (design-v2, encart
/// 5) doit pouvoir afficher les horaires d'ouverture ET la distance — sans
/// quoi un patient ne sait jamais si l'officine est encore ouverte.
#[tokio::test]
async fn account_order_detail_exposes_opening_hours_and_distance() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let fx = seed(&db).await;
    // Pharmacie à ~1.1 km du point de recherche (mêmes coordonnées que la
    // fixture `search_pharmacies`/`search_nurses` : Lyon Part-Dieu).
    sqlx::query(
        "UPDATE pharmacy SET opening_hours = '{\"lun\": \"09:00-19:00\"}'::jsonb, \
         geo = ST_SetSRID(ST_MakePoint(4.8420, 45.7680), 4326)::geography \
         WHERE id = $1",
    )
    .bind(fx.pharmacy_id)
    .execute(&db)
    .await
    .unwrap();

    let patient_token = patient_jwt(fx.user_id, fx.account_id);
    let (_, order) = request(
        "POST",
        &format!("/v1/account/prescriptions/{}/order", fx.prescription_id),
        &patient_token,
        Some(json!({"pharmacy_id": fx.pharmacy_id})),
    )
    .await;
    let order_id = order["id"].as_str().unwrap().to_string();

    // Sans lat/lng : horaires exposés, distance absente.
    let (status, detail) = request(
        "GET",
        &format!("/v1/account/orders/{order_id}"),
        &patient_token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(detail["pharmacy_opening_hours"]["lun"], "09:00-19:00");
    assert!(detail["pharmacy_distance_m"].is_null());

    // Avec lat/lng (point à ~1.1 km au sud) : distance calculée.
    let (status, detail) = request(
        "GET",
        &format!("/v1/account/orders/{order_id}?lat=45.758&lng=4.842"),
        &patient_token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    let distance = detail["pharmacy_distance_m"].as_f64().unwrap();
    assert!(
        (500.0..2000.0).contains(&distance),
        "distance inattendue : {distance}"
    );

    // lat sans lng → 422 (même doctrine que resolve_geo_filter).
    let (status, _) = request(
        "GET",
        &format!("/v1/account/orders/{order_id}?lat=45.758"),
        &patient_token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::UNPROCESSABLE_ENTITY);
}

#[tokio::test]
async fn pharmacy_gets_signed_document_url() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let fx = seed(&db).await;
    let (_, order) = request(
        "POST",
        &format!("/v1/account/prescriptions/{}/order", fx.prescription_id),
        &patient_jwt(fx.user_id, fx.account_id),
        Some(json!({"pharmacy_id": fx.pharmacy_id})),
    )
    .await;
    let order_id = order["id"].as_str().unwrap();

    let (status, doc) = request(
        "GET",
        &format!("/v1/pharmacy/orders/{order_id}/document"),
        &pharma_jwt(Uuid::new_v4(), fx.pharmacy_id),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK, "body: {doc}");
    assert!(
        doc["url"].as_str().unwrap().contains("storage.example.com"),
        "URL signée du stub attendue"
    );
}

// ── Cloisonnement cycle de vie : document inaccessible après cancel/reject ───
// Régression #3724 : sans filtre de statut, une commande cancelled/rejected
// donnait toujours une URL signée re-générable vers le PDF d'ordonnance.

#[tokio::test]
async fn pharmacy_document_inaccessible_after_cancelled_or_rejected() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;

    for status in ["cancelled", "rejected"] {
        let fx = seed(&db).await;
        let (_, order) = request(
            "POST",
            &format!("/v1/account/prescriptions/{}/order", fx.prescription_id),
            &patient_jwt(fx.user_id, fx.account_id),
            Some(json!({"pharmacy_id": fx.pharmacy_id})),
        )
        .await;
        let order_id = order["id"].as_str().unwrap();

        sqlx::query("UPDATE pharmacy_order SET status = $1 WHERE id = $2")
            .bind(status)
            .bind(Uuid::parse_str(order_id).unwrap())
            .execute(&db)
            .await
            .unwrap();

        let (doc_status, doc) = request(
            "GET",
            &format!("/v1/pharmacy/orders/{order_id}/document"),
            &pharma_jwt(Uuid::new_v4(), fx.pharmacy_id),
            None,
        )
        .await;
        assert_eq!(
            doc_status,
            StatusCode::NOT_FOUND,
            "status={status}, body: {doc}"
        );
    }
}

// ── Pharmacie déclarée ────────────────────────────────────────────────────────

#[tokio::test]
async fn declared_pharmacy_roundtrip_patient_and_cabinet_views() {
    if !db_available() {
        return;
    }
    let db = owner_pool().await;
    let fx = seed(&db).await;
    let patient_token = patient_jwt(fx.user_id, fx.account_id);

    // Aucune pharmacie déclarée → 204.
    let (status, _) = request("GET", "/v1/account/pharmacy", &patient_token, None).await;
    assert_eq!(status, StatusCode::NO_CONTENT);

    // Déclaration → 200 avec la pharmacie.
    let (status, pharmacy) = request(
        "PUT",
        "/v1/account/pharmacy",
        &patient_token,
        Some(json!({"pharmacy_id": fx.pharmacy_id})),
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(pharmacy["raison_sociale"], "Pharmacie PO");

    let (status, pharmacy) = request("GET", "/v1/account/pharmacy", &patient_token, None).await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(pharmacy["id"], json!(fx.pharmacy_id));

    // Vue praticien : présélection à l'envoi d'ordonnance.
    let pro_token = pro_jwt(Uuid::new_v4(), fx.cabinet_id, "practitioner");
    let (status, pharmacy) = request(
        "GET",
        &format!("/v1/cabinet/patients/{}/pharmacy", fx.patient_id),
        &pro_token,
        None,
    )
    .await;
    assert_eq!(status, StatusCode::OK);
    assert_eq!(pharmacy["id"], json!(fx.pharmacy_id));

    // Patient d'un autre cabinet → 404 (anti-probing avant SECURITY DEFINER).
    let other_cabinet = Uuid::new_v4();
    sqlx::query("INSERT INTO cabinet (id, raison_sociale) VALUES ($1, 'Autre cabinet')")
        .bind(other_cabinet)
        .execute(&db)
        .await
        .unwrap();
    let (status, _) = request(
        "GET",
        &format!("/v1/cabinet/patients/{}/pharmacy", fx.patient_id),
        &pro_jwt(Uuid::new_v4(), other_cabinet, "practitioner"),
        None,
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);

    // Pharmacie inconnue à la déclaration → 404.
    let (status, _) = request(
        "PUT",
        "/v1/account/pharmacy",
        &patient_token,
        Some(json!({"pharmacy_id": Uuid::new_v4()})),
    )
    .await;
    assert_eq!(status, StatusCode::NOT_FOUND);
}
