//! Tests d'intégration : POST /v1/search/parse
//!
//! Ces tests fonctionnent en **mode dégradé** : `ANTHROPIC_API_KEY` est retirée
//! de l'environnement pour forcer la passe mots-clés (`source:"keywords"`).
//! Ils ne dépendent donc jamais de la clé LLM.

use axum::{
    body::Body,
    http::{Request, StatusCode},
};
use sqlx::PgPool;
use std::sync::Arc;
use tower::ServiceExt;

use nubia_api::{app, AppState, StubMailer};

async fn app_pool() -> PgPool {
    let url = std::env::var("APP_DATABASE_URL")
        .unwrap_or_else(|_| "postgres://nubia_app@localhost:5432/nubia".into());
    PgPool::connect(&url).await.unwrap()
}

fn db_available() -> bool {
    std::env::var("APP_DATABASE_URL").is_ok()
}

fn state(db: PgPool) -> AppState {
    // Mode dégradé garanti : pas d'appel LLM.
    std::env::remove_var("ANTHROPIC_API_KEY");
    AppState {
        db,
        jwt_secret: "test-secret".into(),
        mailer: Arc::new(StubMailer),
    }
}

/// Cas mots-clés : « dentiste secteur 1 » → spécialité résolue + sector=1, 200.
#[tokio::test]
async fn parse_keywords_dentiste_secteur1() {
    if !db_available() {
        return;
    }

    let response = app(state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/search/parse")
                .header("content-type", "application/json")
                .body(Body::from(r#"{"q":"dentiste secteur 1"}"#))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::OK);

    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&body).unwrap();

    assert_eq!(v["source"], "keywords", "sans clé LLM → source keywords");
    assert_eq!(v["query"]["sector"], "1", "« secteur 1 » → sector=1");
    // « dentiste » = profession Chirurgien-dentiste, rattachée à PLUSIEURS
    // spécialités (Omnipratique + Implantologie, migration 0039) : par design
    // (#3618) `parse` ne collapse PAS sur une spécialité arbitraire — specialty
    // reste null et la recherche reste à l'échelle de la profession, portée par
    // `q`. Cf. le test jumeau `suggest_dentiste_returns_profession`.
    assert!(
        v["query"]["specialty"].is_null(),
        "« dentiste » = profession multi-spécialités → pas de collapse arbitraire (#3618), obtenu : {}",
        v["query"]["specialty"]
    );
    assert_eq!(
        v["query"]["q"], "dentiste",
        "le terme profession reste porté par q (recherche à l'échelle profession, #3618)"
    );
    assert!(
        v["interpretation"].is_string(),
        "interpretation doit être présente"
    );
}

/// `q` vide (< 2 caractères) → 422 (comme `suggest_search`).
#[tokio::test]
async fn parse_empty_q_returns_422() {
    if !db_available() {
        return;
    }

    let response = app(state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/search/parse")
                .header("content-type", "application/json")
                .body(Body::from(r#"{"q":""}"#))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::UNPROCESSABLE_ENTITY);
}

/// Créneau de disponibilité : « samedi » → available=saturday, 200.
#[tokio::test]
async fn parse_keywords_available_saturday() {
    if !db_available() {
        return;
    }

    let response = app(state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/search/parse")
                .header("content-type", "application/json")
                .body(Body::from(r#"{"q":"dentiste dispo samedi"}"#))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::OK);

    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
    assert_eq!(v["query"]["available"], "saturday");
}

/// #6656 : « demain » → available=tomorrow, 200 (seul mot de date ignoré jusqu'ici).
#[tokio::test]
async fn parse_keywords_available_demain() {
    if !db_available() {
        return;
    }

    let response = app(state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/search/parse")
                .header("content-type", "application/json")
                .body(Body::from(r#"{"q":"dentiste demain"}"#))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::OK);

    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
    assert_eq!(v["query"]["available"], "tomorrow");
    assert!(v["interpretation"].as_str().unwrap().contains("demain"));
}

/// #6686 : « après-demain » ne doit PAS être capturé par le `contains("demain")`
/// de #6656 (« après-demain » contient « demain » comme sous-chaîne). Le
/// vocabulaire de `available` n'a pas de valeur dédiée pour J+2 : on attend
/// donc available=null plutôt qu'un faux « tomorrow ».
#[tokio::test]
async fn parse_keywords_apres_demain_is_not_tomorrow() {
    if !db_available() {
        return;
    }

    for q in [
        "dentiste après-demain",
        "dentiste apres-demain",
        "dentiste apres demain",
        "dentiste surlendemain",
    ] {
        let response = app(state(app_pool().await))
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/v1/search/parse")
                    .header("content-type", "application/json")
                    .body(Body::from(format!(r#"{{"q":"{q}"}}"#)))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(response.status(), StatusCode::OK);

        let body = axum::body::to_bytes(response.into_body(), usize::MAX)
            .await
            .unwrap();
        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert!(
            v["query"]["available"].is_null(),
            "« {q} » ne doit pas être interprété comme tomorrow, obtenu : {}",
            v["query"]["available"]
        );
        assert!(
            !v["interpretation"]
                .as_str()
                .unwrap()
                .contains("disponible demain"),
            "« {q} » : l'interprétation ne doit pas affirmer « disponible demain », obtenu : {}",
            v["interpretation"]
        );
    }
}

/// #4484 : ville connue de KNOWN_CITY_COORDS (réellement filtrée par
/// search_providers) → interprétation « près de <ville> ».
#[tokio::test]
async fn parse_known_city_says_pres_de() {
    if !db_available() {
        return;
    }

    let response = app(state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/search/parse")
                .header("content-type", "application/json")
                .body(Body::from(r#"{"q":"dentiste à Paris"}"#))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::OK);

    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
    assert_eq!(v["query"]["place"], "Paris");
    let interp = v["interpretation"].as_str().unwrap();
    assert!(
        interp.contains("près de Paris"),
        "ville résolue → proximité réellement filtrée par search_providers : {interp}"
    );
}

/// #4484 : ville hors KNOWN_CITY_COORDS (jamais filtrée par search_providers,
/// géocodage externe hors scope MVP) → interprétation ne doit PAS promettre
/// « près de <ville> » (repro exacte de l'issue : Grenoble).
/// #8610 : depuis #6997, `search_providers`/`search_slots` rejettent en 422
/// un `place` non résolu au lieu de l'ignorer — `query.place` doit donc
/// rester `null` (pas « Grenoble ») pour que le couple parse/providers reste
/// consommable tel quel par le front. Seule `interpretation` (texte libre)
/// garde la ville.
#[tokio::test]
async fn parse_unknown_city_does_not_say_pres_de() {
    if !db_available() {
        return;
    }

    let response = app(state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/search/parse")
                .header("content-type", "application/json")
                .body(Body::from(r#"{"q":"dentiste à Grenoble"}"#))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::OK);

    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
    assert!(
        v["query"]["place"].is_null(),
        "ville non résolue → place structuré doit être null, sans quoi search_providers la rejette en 422 (#8610) : {v}"
    );
    let interp = v["interpretation"].as_str().unwrap();
    assert!(
        !interp.contains("près de Grenoble"),
        "ville non résolue → ne doit pas promettre une proximité non appliquée : {interp}"
    );
    assert!(
        interp.contains("Grenoble"),
        "la ville reste mentionnée, sans promesse de proximité : {interp}"
    );
}

/// #8970 : repro exacte de l'issue — une ville hors KNOWN_CITY_COORDS
/// (Villeurbanne) ne doit pas être annoncée comme un filtre appliqué
/// (« à Villeurbanne »), puisque `query.place` est retiré et que
/// `search_providers` renvoie l'annuaire national entier. L'interprétation
/// doit le dire explicitement.
#[tokio::test]
async fn parse_unknown_city_says_explicitly_not_filtered() {
    if !db_available() {
        return;
    }

    let response = app(state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/search/parse")
                .header("content-type", "application/json")
                .body(Body::from(r#"{"q":"dentiste à Villeurbanne"}"#))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::OK);

    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
    assert!(
        v["query"]["place"].is_null(),
        "ville non résolue → place structuré doit être null : {v}"
    );
    let interp = v["interpretation"].as_str().unwrap();
    assert!(
        interp.contains("non reconnue") && interp.contains("non filtrés"),
        "ville non résolue → l'interprétation doit le dire explicitement, pas se lire comme un filtre appliqué : {interp}"
    );
    assert!(
        !interp.contains("à Villeurbanne"),
        "ne doit pas annoncer « à Villeurbanne » comme si le filtre géo était appliqué : {interp}"
    );
}

/// #8615 : recherche par nom de praticien/cabinet (hors dictionnaire
/// spécialité/acte/profession) avec une préposition de lieu — la préposition
/// consommée par `detect_place` ne doit pas rester dans `q`, ni se cumuler
/// avec le « près de »/« à » reconstruit par `build_interpretation`
/// (ex. observé avant fix : « Marin à près de Lyon »).
#[tokio::test]
async fn parse_keywords_name_with_place_preposition_is_not_duplicated() {
    if !db_available() {
        return;
    }

    for (q, forbidden) in [
        ("Marin à Lyon", "à près de"),
        ("Dubois à Paris", "à près de"),
        ("ophtalmo près de Bastille", "de à"),
    ] {
        let response = app(state(app_pool().await))
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/v1/search/parse")
                    .header("content-type", "application/json")
                    .body(Body::from(format!(r#"{{"q":"{q}"}}"#)))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(response.status(), StatusCode::OK);

        let body = axum::body::to_bytes(response.into_body(), usize::MAX)
            .await
            .unwrap();
        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
        let interp = v["interpretation"].as_str().unwrap();
        assert!(
            !interp.contains(forbidden),
            "« {q} » : préposition dupliquée dans l'interprétation : {interp}"
        );
        let query_q = v["query"]["q"].as_str().unwrap_or("");
        assert!(
            !query_q
                .split_whitespace()
                .any(|w| matches!(w, "à" | "a" | "de" | "du")),
            "« {q} » : préposition orpheline restée dans q={query_q:?}"
        );
    }
}

/// #8610 : repro exacte de l'issue — « près de <quartier> » (lieu-dit parisien,
/// hors KNOWN_CITY_COORDS) doit lui aussi laisser `query.place` à `null`, pas
/// seulement la juxtaposition nue couverte par `parse_unknown_city_does_not_say_pres_de`.
/// Avant #8610, cette branche (préposition « près de »/« à ») ne passait pas
/// par le même filtre de résolvabilité, et `query.place="Bastille"` était
/// rejeté en 422 par `GET /v1/search/providers` (#6997) → écran d'erreur.
#[tokio::test]
async fn parse_unresolved_neighbourhood_via_preposition_has_null_place() {
    if !db_available() {
        return;
    }

    for q in [
        "Dentiste secteur 1 près de Bastille",
        "dentiste à Montmartre",
    ] {
        let response = app(state(app_pool().await))
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/v1/search/parse")
                    .header("content-type", "application/json")
                    .body(Body::from(format!(r#"{{"q":"{q}"}}"#)))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(response.status(), StatusCode::OK);

        let body = axum::body::to_bytes(response.into_body(), usize::MAX)
            .await
            .unwrap();
        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert!(
            v["query"]["place"].is_null(),
            "« {q} » : place non résolu doit être null, sinon search_providers 422 (#8610), obtenu : {v}"
        );
    }
}

/// #6799 : code postal isolé (« dentiste 75002 ») → place="75002". Jusqu'ici
/// `detect_place` ne reconnaissait qu'un nom de ville ou une préposition
/// (« à X », « près de X ») : un code postal nu était silencieusement perdu.
#[tokio::test]
async fn parse_postal_code_is_detected_as_place() {
    if !db_available() {
        return;
    }

    let response = app(state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/search/parse")
                .header("content-type", "application/json")
                .body(Body::from(r#"{"q":"dentiste 75002"}"#))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::OK);

    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
    assert_eq!(v["query"]["place"], "75002");
}

/// #6799 : nom de ville nu, sans préposition (« dentiste paris », « orthodontiste
/// Lyon ») → place résolu. Couvert par #7042 pour la juxtaposition simple ;
/// non-régression ici car c'est le repro exact de l'issue.
#[tokio::test]
async fn parse_bare_city_name_is_detected_as_place() {
    if !db_available() {
        return;
    }

    for (q, expected_place) in [
        ("dentiste paris demain", "paris"),
        ("orthodontiste Lyon", "Lyon"),
    ] {
        let response = app(state(app_pool().await))
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/v1/search/parse")
                    .header("content-type", "application/json")
                    .body(Body::from(format!(r#"{{"q":"{q}"}}"#)))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(response.status(), StatusCode::OK);

        let body = axum::body::to_bytes(response.into_body(), usize::MAX)
            .await
            .unwrap();
        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();
        assert_eq!(
            v["query"]["place"], expected_place,
            "« {q} » doit résoudre place={expected_place}, obtenu : {}",
            v["query"]["place"]
        );
    }
}

/// #8659 : « implantologue » (nom du praticien) doit résoudre la spécialité
/// Implantologie, exactement comme son jumeau « implantologie » (nom de la
/// discipline) — `resolve_specialty` comparait en sous-chaîne ILIKE, et
/// « Implantologie » ne contient pas « implantologue » (suffixes -logue/-logie
/// différents), donc le mot restait non résolu malgré #8596/#8598/#8600.
/// `q` doit retomber à `null` (et non rester « implantologue ») : ce mot ne
/// matche littéralement ni le libellé de spécialité ni celui de profession,
/// le garder referait échouer `search_providers` une fois `specialty` résolu.
#[tokio::test]
async fn parse_keywords_implantologue_resolves_implantologie_specialty() {
    if !db_available() {
        return;
    }

    let response = app(state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/search/parse")
                .header("content-type", "application/json")
                .body(Body::from(r#"{"q":"implantologue"}"#))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::OK);

    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&body).unwrap();

    assert_eq!(
        v["query"]["specialty"], "d2000000-0000-0000-0000-000000000002",
        "« implantologue » doit résoudre la spécialité Implantologie, obtenu : {}",
        v["query"]["specialty"]
    );
    assert_eq!(v["interpretation"], "Implantologie");
    assert!(
        v["query"]["q"].is_null(),
        "« implantologue » ne matche littéralement aucun libellé → q doit retomber à null, obtenu : {}",
        v["query"]["q"]
    );
}

/// #8985 : repro exacte de l'issue — « mal de dent » matchait en sous-chaîne
/// le motif « malocclusion » de l'acte « Bilan orthodontique » (`ILIKE
/// '%mal%'`), résolvant à tort la spécialité Orthodontie (qui ne traite pas
/// la douleur dentaire) avant même d'examiner « dent », le mot qui porte le
/// sens. Le match doit désormais porter sur le mot entier (frontière `\y`).
/// #8989 : ce durcissement déplaçait le problème sur « dent », mot entier du
/// motif multi-mots « dent manquante » (acte « Pose d'implant ») — « mal de
/// dent » résolvait alors à tort Implantologie. Les deux specialties de
/// niche sont donc exclues ici, pas seulement Orthodontie.
#[tokio::test]
async fn parse_keywords_mal_de_dent_does_not_resolve_orthodontie() {
    if !db_available() {
        return;
    }

    let response = app(state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/search/parse")
                .header("content-type", "application/json")
                .body(Body::from(r#"{"q":"mal de dent"}"#))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::OK);

    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&body).unwrap();

    assert_ne!(
        v["query"]["specialty"], "d2000000-0000-0000-0000-000000000003",
        "« mal de dent » ne doit jamais résoudre Orthodontie, obtenu : {}",
        v["query"]["specialty"]
    );
    assert_ne!(
        v["query"]["specialty"], "d2000000-0000-0000-0000-000000000002",
        "« mal de dent » ne doit jamais résoudre Implantologie, obtenu : {}",
        v["query"]["specialty"]
    );
    assert_ne!(v["interpretation"], "Orthodontie");
    assert_ne!(v["interpretation"], "Implantologie");
}

/// #8989 : repro exacte de l'issue — « rage de dent » (qui résolvait
/// correctement en Omnipratique avant #8986) et « dent mal » régressaient
/// tous deux vers Implantologie une fois le mot « dent » seul capable de
/// matcher le motif multi-mots « dent manquante ». Ni l'un ni l'autre ne
/// doit résoudre une spécialité de niche : `dent` matche désormais la
/// profession « Chirurgien-dentiste » (substring, comme « dentiste » seul),
/// qui porte plusieurs spécialités (Omnipratique + Implantologie) et ne
/// collapse donc pas (#3618) — `specialty` reste `null`.
#[tokio::test]
async fn parse_keywords_rage_de_dent_and_dent_mal_do_not_resolve_implantologie() {
    if !db_available() {
        return;
    }

    for q in ["rage de dent", "dent mal"] {
        let response = app(state(app_pool().await))
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/v1/search/parse")
                    .header("content-type", "application/json")
                    .body(Body::from(format!(r#"{{"q":"{q}"}}"#)))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(response.status(), StatusCode::OK);

        let body = axum::body::to_bytes(response.into_body(), usize::MAX)
            .await
            .unwrap();
        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();

        assert_ne!(
            v["query"]["specialty"], "d2000000-0000-0000-0000-000000000002",
            "« {q} » ne doit jamais résoudre Implantologie, obtenu : {}",
            v["query"]["specialty"]
        );
        assert_ne!(v["interpretation"], "Implantologie", "pour « {q} »");
    }
}

/// #8996 : repro exacte de l'issue — le durcissement #8989 (match sur le
/// champ entier `^...$`) a rendu inatteignable toute entrée multi-mots de
/// `medical_act` : la boucle mot-à-mot de `resolve_specialty` ne teste
/// jamais plus d'un mot à la fois contre ce champ entier, donc ni le
/// libellé exact d'un acte (« Pose d'implant », « Bilan orthodontique ») ni
/// un de ses motifs multi-mots (« dent manquante ») ne pouvaient plus
/// jamais matcher.
#[tokio::test]
async fn parse_keywords_multi_word_medical_act_label_or_motif_resolves_specialty() {
    if !db_available() {
        return;
    }

    for (q, expected_specialty, expected_interpretation) in [
        (
            "Pose d'implant",
            "d2000000-0000-0000-0000-000000000002",
            "Implantologie",
        ),
        (
            "Bilan orthodontique",
            "d2000000-0000-0000-0000-000000000003",
            "Orthodontie",
        ),
        (
            "dent manquante",
            "d2000000-0000-0000-0000-000000000002",
            "Implantologie",
        ),
    ] {
        let response = app(state(app_pool().await))
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/v1/search/parse")
                    .header("content-type", "application/json")
                    .body(Body::from(format!(r#"{{"q":"{q}"}}"#)))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(response.status(), StatusCode::OK);

        let body = axum::body::to_bytes(response.into_body(), usize::MAX)
            .await
            .unwrap();
        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();

        assert_eq!(
            v["query"]["specialty"], expected_specialty,
            "« {q} » doit résoudre specialty={expected_specialty}, obtenu : {}",
            v["query"]["specialty"]
        );
        assert_eq!(v["interpretation"], expected_interpretation, "pour « {q} »");
    }
}

/// #8666 : repro exacte de l'issue — « dentiste dubois » (profession +
/// nom de praticien) ne doit pas faire disparaître « dubois » de `q`.
/// `resolve_specialty` rendait jusqu'ici `clean_q` = seul le mot apparié
/// (« dentiste »), chassant le nom tapé à côté — alors que `search_providers`
/// sait parfaitement répondre à la requête brute entière (#8666).
#[tokio::test]
async fn parse_keywords_profession_plus_name_keeps_name_in_q() {
    if !db_available() {
        return;
    }

    let response = app(state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/search/parse")
                .header("content-type", "application/json")
                .body(Body::from(r#"{"q":"dentiste dubois"}"#))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::OK);

    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&body).unwrap();

    let query_q = v["query"]["q"].as_str().unwrap_or("");
    assert!(
        query_q.split_whitespace().any(|w| w == "dubois"),
        "« dentiste dubois » : « dubois » doit survivre dans q, obtenu : {query_q:?}"
    );
}

/// #8788 : repro exacte de l'issue — « dentiste pmr à lyon » doit résoudre
/// `pmr=true` ET retirer « pmr » de `q` (sinon le mot reste en texte libre
/// et vide `search_providers`, même classe que #8596/#8598/#8600/#8612/
/// #8615/#8622). Toute la famille lexicale PMR est couverte (« accessible »,
/// « fauteuil roulant », « accès handicapé »).
#[tokio::test]
async fn parse_keywords_pmr_family_sets_filter_and_clears_q() {
    if !db_available() {
        return;
    }

    for q in [
        "dentiste pmr a lyon",
        "dentiste accessible lyon",
        "dentiste fauteuil roulant lyon",
        "dentiste acces handicape lyon",
    ] {
        let response = app(state(app_pool().await))
            .oneshot(
                Request::builder()
                    .method("POST")
                    .uri("/v1/search/parse")
                    .header("content-type", "application/json")
                    .body(Body::from(format!(r#"{{"q":"{q}"}}"#)))
                    .unwrap(),
            )
            .await
            .unwrap();

        assert_eq!(response.status(), StatusCode::OK);

        let body = axum::body::to_bytes(response.into_body(), usize::MAX)
            .await
            .unwrap();
        let v: serde_json::Value = serde_json::from_slice(&body).unwrap();

        assert_eq!(
            v["query"]["pmr"], true,
            "« {q} » doit résoudre pmr=true, obtenu : {}",
            v["query"]["pmr"]
        );
        let query_q = v["query"]["q"].as_str().unwrap_or("");
        for leftover in [
            "pmr",
            "accessible",
            "fauteuil",
            "roulant",
            "handicap",
            "handicape",
        ] {
            assert!(
                !query_q.split_whitespace().any(|w| w == leftover),
                "« {q} » : « {leftover} » ne doit pas rester dans q, obtenu : {query_q:?}"
            );
        }
    }
}

/// #8788 : « dentiste nouveaux patients lyon » doit résoudre
/// `accepts_new_patients=true` et retirer la locution de `q`.
#[tokio::test]
async fn parse_keywords_accepts_new_patients_sets_filter_and_clears_q() {
    if !db_available() {
        return;
    }

    let response = app(state(app_pool().await))
        .oneshot(
            Request::builder()
                .method("POST")
                .uri("/v1/search/parse")
                .header("content-type", "application/json")
                .body(Body::from(r#"{"q":"dentiste nouveaux patients lyon"}"#))
                .unwrap(),
        )
        .await
        .unwrap();

    assert_eq!(response.status(), StatusCode::OK);

    let body = axum::body::to_bytes(response.into_body(), usize::MAX)
        .await
        .unwrap();
    let v: serde_json::Value = serde_json::from_slice(&body).unwrap();

    assert_eq!(
        v["query"]["accepts_new_patients"], true,
        "obtenu : {}",
        v["query"]["accepts_new_patients"]
    );
    let query_q = v["query"]["q"].as_str().unwrap_or("");
    assert!(
        !query_q
            .split_whitespace()
            .any(|w| w == "nouveaux" || w == "patients"),
        "« nouveaux »/« patients » ne doivent pas rester dans q, obtenu : {query_q:?}"
    );
}
