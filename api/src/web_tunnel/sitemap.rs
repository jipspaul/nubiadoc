//! `GET /sitemap.xml` — XML, pas la page HTML « Praticien introuvable »
//! (#6720), même défaut de routage que `robots.rs`. Amorce de crawl réelle,
//! pas une liste statique inventée : les fiches praticien viennent de
//! `marketplace::search_providers`, la MÊME fonction que la page de
//! recherche et l'API publique (#5355) — aucune requête dupliquée.

use axum::extract::{Query, State};
use axum::http::header;
use axum::response::IntoResponse;
use axum::Json;

use crate::marketplace::{search_providers, ProviderItem, SearchProvidersQuery};
use crate::AppState;

use super::html::tunnel_base_url;
use super::locality;
use super::provider_page::slug_for;
use super::search_page::geo_params_for;

/// Les deux professions de premier niveau que le tunnel sait traiter comme
/// pages de recherche — mêmes slugs que `related_specialty_slug`/
/// `specialty_plural_label` (`search_page.rs`) : ce ne sont pas les
/// `specialty.label` de la base (« Omnipratique », « Implantologie », …),
/// qui n'ont pas de correspondance fiable vers un slug de recherche.
const TOP_LEVEL_SPECIALTIES: &[&str] = &["dentiste", "orthodontiste"];

/// Localités du bloc de maillage (`locality::paris_neighbours`, `search_page.rs`)
/// — même périmètre volontairement restreint (« Paris uniquement, schéma en
/// escargot ») plutôt qu'un catalogue exhaustif : aucune table de localités
/// n'existe côté marketplace pour en dériver une liste réelle, cf.
/// `locality.rs`. `lyon` reprend la ville déjà présente dans les fixtures de
/// démo (`db/seed/seed.sql`).
const KNOWN_LOCALITIES: &[&str] = &[
    "paris",
    "paris-1er",
    "paris-2e",
    "paris-3e",
    "paris-4e",
    "paris-5e",
    "paris-6e",
    "paris-7e",
    "paris-8e",
    "paris-9e",
    "paris-10e",
    "paris-11e",
    "paris-12e",
    "paris-13e",
    "paris-14e",
    "paris-15e",
    "paris-16e",
    "paris-17e",
    "paris-18e",
    "paris-19e",
    "paris-20e",
    "lyon",
];

/// Borne dure sur le nombre de fiches praticien listées (#6720) : un
/// sitemap n'a pas vocation à paginer indéfiniment, et cette route n'est pas
/// authentifiée — sans borne, une base très peuplée en ferait une requête de
/// coût arbitraire.
const MAX_PROVIDER_URLS: usize = 2000;

pub async fn sitemap_xml(State(state): State<AppState>) -> impl IntoResponse {
    let base = tunnel_base_url();
    let mut urls = static_urls(state.clone(), &base).await;
    urls.extend(listed_provider_urls(state, &base).await);

    (
        [(header::CONTENT_TYPE, "application/xml; charset=utf-8")],
        render_sitemap_xml(&urls),
    )
}

/// Racine + pages spécialité × localité connues (#6720) : sans elles, un
/// crawler n'a aucune amorce pour découvrir `/dentiste/paris-2e` — le
/// maillage interne (`maillage_links`) ne relie ces pages qu'ENTRE elles,
/// pas depuis l'extérieur.
///
/// #8536 : une paire ne qualifie que si elle a au moins un résultat.
/// `search_page` (`search_page.rs:716-721`) pose `noindex` dès que
/// `providers` est vide (« une page "0 praticien trouvé" n'a aucun contenu
/// propre à classer », #6762) — sans ce filtre, le sitemap déclarait des
/// URLs que la page elle-même refuse d'indexer. Même requête
/// (`search_providers`) et même construction de filtre géo
/// (`search_page::geo_params_for`) que la page servie, pour trancher avec le
/// même critère.
async fn static_urls(state: AppState, base: &str) -> Vec<String> {
    let mut urls = vec![format!("{base}/")];
    for specialty in TOP_LEVEL_SPECIALTIES {
        for locality_slug in KNOWN_LOCALITIES {
            if has_results(state.clone(), specialty, locality_slug).await {
                urls.push(format!("{base}/{specialty}/{locality_slug}"));
            }
        }
    }
    urls
}

/// Interroge `search_providers` avec les mêmes filtres que
/// `search_page::search_page` pour `(specialty, locality_slug)`, et ne
/// rapporte vrai que si au moins un praticien en résulte.
async fn has_results(state: AppState, specialty: &str, locality_slug: &str) -> bool {
    let loc = locality::parse(locality_slug);
    let (near, place, radius_km) = geo_params_for(&loc);
    let params = SearchProvidersQuery {
        q: Some(specialty.to_string()),
        specialty: None,
        specialty_id: None,
        near,
        lat: None,
        lng: None,
        place,
        radius_km,
        bbox: None,
        sector: None,
        teleconsult: None,
        pmr: None,
        languages: None,
        accepts_new: None,
        accepts_new_patients: None,
        available: None,
        has_saturday_slot: None,
        tiers_payant: None,
        city: None,
        sort: None,
        page: Some(1),
        per_page: Some(1),
        provider_id: None,
        date: None,
        from: None,
        to: None,
        limit: None,
        offset: None,
        cursor: None,
        per_page_camel: None,
        page_size: None,
    };
    match search_providers(State(state), Query(params)).await {
        Ok(Json(resp)) => resp.page.total > 0,
        Err(_) => false,
    }
}

fn provider_urls(providers: &[ProviderItem], base: &str) -> Vec<String> {
    providers
        .iter()
        .map(|p| {
            let href = slug_for(&p.display_name, p.specialty.as_deref(), None);
            format!("{base}/{href}")
        })
        .collect()
}

/// Pagine `search_providers` (par 100, plafond `per_page`) jusqu'à couvrir
/// `page.total` ou atteindre [`MAX_PROVIDER_URLS`].
async fn listed_provider_urls(state: AppState, base: &str) -> Vec<String> {
    let mut urls = Vec::new();
    let mut page_num = 1i64;
    loop {
        let params = SearchProvidersQuery {
            q: None,
            specialty: None,
            specialty_id: None,
            near: None,
            lat: None,
            lng: None,
            place: None,
            radius_km: None,
            bbox: None,
            sector: None,
            teleconsult: None,
            pmr: None,
            languages: None,
            accepts_new: None,
            accepts_new_patients: None,
            available: None,
            has_saturday_slot: None,
            tiers_payant: None,
            city: None,
            sort: None,
            page: Some(page_num),
            per_page: Some(100),
            provider_id: None,
            date: None,
            from: None,
            to: None,
            limit: None,
            offset: None,
            cursor: None,
            per_page_camel: None,
            page_size: None,
        };
        let Ok(Json(resp)) = search_providers(State(state.clone()), Query(params)).await else {
            break;
        };
        let got = resp.data.len();
        urls.extend(provider_urls(&resp.data, base));
        let covered = page_num * 100;
        if got < 100 || urls.len() >= MAX_PROVIDER_URLS || covered >= resp.page.total {
            break;
        }
        page_num += 1;
    }
    urls.truncate(MAX_PROVIDER_URLS);
    urls
}

fn render_sitemap_xml(urls: &[String]) -> String {
    let entries = urls
        .iter()
        .map(|u| format!("<url><loc>{}</loc></url>", super::html::escape(u)))
        .collect::<Vec<_>>()
        .join("\n");
    format!(
        "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n\
         <urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">\n{entries}\n</urlset>\n"
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use uuid::Uuid;

    #[test]
    fn provider_urls_reuses_the_same_slug_as_search_page_cards() {
        let providers = vec![ProviderItem {
            provider_id: Uuid::nil(),
            display_name: "Dr Amélie Dubois".to_string(),
            specialty: Some("Omnipratique".to_string()),
            sector: None,
            distance_m: None,
            next_slot_at: None,
            rating_avg: None,
            geo: None,
            is_listed: true,
            tiers_payant: None,
            pmr: None,
            accepts_new_patients: None,
            teleconsult: None,
            address: None,
            has_saturday_slot: false,
        }];
        let urls = provider_urls(&providers, "https://reservation.doc.nubia-link.com");
        assert_eq!(
            urls,
            vec![
                "https://reservation.doc.nubia-link.com/dr-amelie-dubois-omnipratique".to_string()
            ]
        );
    }

    #[test]
    fn render_sitemap_xml_wraps_each_url_and_escapes_it() {
        let xml = render_sitemap_xml(&["https://x/a?b=1&c=2".to_string()]);
        assert!(xml.starts_with("<?xml version=\"1.0\" encoding=\"UTF-8\"?>"));
        assert!(xml.contains("<urlset xmlns=\"http://www.sitemaps.org/schemas/sitemap/0.9\">"));
        assert!(xml.contains("<url><loc>https://x/a?b=1&amp;c=2</loc></url>"));
    }
}
