//! Garde partagée : Postgres `text`/`jsonb` refusent l'octet NUL (`0x00`),
//! mais une `String` Rust peut le contenir (passe `trim().is_empty()` sans
//! problème). Un champ texte utilisateur non filtré échoue au `bind()` SQL
//! avec une erreur masquée en `AppError::Internal` (500) au lieu du `422`
//! attendu sur un input malformé (#4394/#4397/#4410 : même défaut répété sur
//! une dizaine d'endpoints, lecture comme écriture).
//!
//! À appeler sur tout champ texte utilisateur (query param ou body) avant
//! son utilisation dans une requête SQL.

use crate::auth::AppError;

/// Horizon calendaire maximal accepté pour une `due_date` (#7656) : `chrono`
/// accepte le format année étendue (`+AAAAAA-MM-JJ`, grégorien proleptique)
/// sans erreur de parsing, donc le parsing seul ne suffit pas à borner une
/// échéance à un intervalle plausible.
pub const MAX_DUE_DATE_YEAR: i32 = 9_999;

/// Horizon calendaire minimal accepté pour une `due_date` (#7893) : même
/// défaut que [`MAX_DUE_DATE_YEAR`] côté bas — `chrono` accepte aussi l'année
/// étendue négative (`-AAAAAA-MM-JJ`) sans erreur de parsing. Sans cette
/// borne, une échéance genre `-0001-01-01` passe en 201 et se retrouve
/// épinglée en tête de `GET /v1/cabinet/tasks` (`ORDER BY due_date ASC NULLS
/// LAST`).
pub const MIN_DUE_DATE_YEAR: i32 = 1_900;

/// `422 validation_error` si `due_date` sort de [`MIN_DUE_DATE_YEAR`],
/// [`MAX_DUE_DATE_YEAR`], sinon `Ok(())`. Borne de *format* uniquement — tout
/// appelant exposé à un horizon métier doit empiler sa propre fenêtre
/// par-dessus, comme [`validate_task_due_date`],
/// [`validate_payment_schedule_due_date`] et
/// [`validate_compliance_due_date`] (#7656/#7799/#8733).
pub fn validate_due_date(due_date: chrono::NaiveDate) -> Result<(), AppError> {
    use chrono::Datelike;
    if due_date.year() > MAX_DUE_DATE_YEAR || due_date.year() < MIN_DUE_DATE_YEAR {
        return Err(AppError::ValidationError);
    }
    Ok(())
}

/// Fenêtre métier (en jours, de part et d'autre de `now()`) tolérée pour
/// l'échéance d'une tâche de cabinet (#8187). Contrairement à
/// `compliance-items` (échéances de conformité pouvant légitimement courir
/// sur plusieurs années via `recurrence_months`, jusqu'à 1200 mois), une
/// tâche de cabinet est une file de travail quotidienne — même borne que
/// `staff_leave::create_leave_request` et
/// `provider_unavailability::create_unavailability` (#7960/#7886/#7014/#7709).
pub const TASK_DUE_DATE_WINDOW_DAYS: i64 = 366;

/// `422 validation_error` si `due_date` échoue [`validate_due_date`] ou sort
/// de la fenêtre [`TASK_DUE_DATE_WINDOW_DAYS`] autour d'aujourd'hui, sinon
/// `Ok(())`. `validate_due_date` seul ne borne que le *format* (1900-9999),
/// pas l'horizon métier : une échéance en l'an 9999 le traversait (#8187).
pub fn validate_task_due_date(due_date: chrono::NaiveDate) -> Result<(), AppError> {
    validate_due_date(due_date)?;
    let today = chrono::Utc::now().date_naive();
    let window = chrono::Duration::days(TASK_DUE_DATE_WINDOW_DAYS);
    if due_date < today - window || due_date > today + window {
        return Err(AppError::ValidationError);
    }
    Ok(())
}

/// Fenêtre métier (en jours, de part et d'autre de `now()`) tolérée pour une
/// échéance d'échéancier de paiement (#8253). Un plan de soins dentaire
/// (orthodontie, implantologie) court couramment sur 24 à 36 mois — bien
/// au-delà de [`TASK_DUE_DATE_WINDOW_DAYS`] (tâches de cabinet, #8187), dont
/// `#8244` avait réutilisé la fenêtre par erreur sur cette ressource.
pub const PAYMENT_SCHEDULE_WINDOW_DAYS: i64 = 1_826;

/// `422 validation_error` si `due_date` échoue [`validate_due_date`] ou sort
/// de la fenêtre [`PAYMENT_SCHEDULE_WINDOW_DAYS`] autour d'aujourd'hui, sinon
/// `Ok(())`.
pub fn validate_payment_schedule_due_date(due_date: chrono::NaiveDate) -> Result<(), AppError> {
    validate_due_date(due_date)?;
    let today = chrono::Utc::now().date_naive();
    let window = chrono::Duration::days(PAYMENT_SCHEDULE_WINDOW_DAYS);
    if due_date < today - window || due_date > today + window {
        return Err(AppError::ValidationError);
    }
    Ok(())
}

/// Fenêtre métier (en jours, de part et d'autre de `now()`) tolérée pour une
/// échéance de conformité du cabinet (#8733). Contrairement à `cabinet/tasks`
/// (#8187), une échéance de conformité peut légitimement courir sur
/// plusieurs années via `recurrence_months` (`compliance::MAX_RECURRENCE_MONTHS`
/// = 1200 mois, soit 100 ans) — la fenêtre reprend cet horizon, pas celui des
/// tâches quotidiennes.
pub const COMPLIANCE_DUE_DATE_WINDOW_DAYS: i64 = 36_525;

/// `422 validation_error` si `due_date` échoue [`validate_due_date`] ou sort
/// de la fenêtre [`COMPLIANCE_DUE_DATE_WINDOW_DAYS`] autour d'aujourd'hui,
/// sinon `Ok(())`. `validate_due_date` seul ne borne que le *format*
/// (1900-9999), pas l'horizon métier : une échéance en l'an 9999 le
/// traversait (#8733).
pub fn validate_compliance_due_date(due_date: chrono::NaiveDate) -> Result<(), AppError> {
    validate_due_date(due_date)?;
    let today = chrono::Utc::now().date_naive();
    let window = chrono::Duration::days(COMPLIANCE_DUE_DATE_WINDOW_DAYS);
    if due_date < today - window || due_date > today + window {
        return Err(AppError::ValidationError);
    }
    Ok(())
}

/// `422 validation_error` si `s` contient un octet NUL, sinon `Ok(())`.
pub fn reject_nul_byte(s: &str) -> Result<(), AppError> {
    if s.contains('\0') {
        return Err(AppError::ValidationError);
    }
    Ok(())
}

/// Échappe les métacaractères `LIKE`/`ILIKE` (`\`, `%`, `_`) d'un terme de
/// recherche utilisateur avant de l'insérer dans un motif `'%' || … || '%'`
/// (#8886 : un `%`/`_` tapé dans une barre de recherche plein texte rendait
/// l'annuaire entier, ou faisait matcher un terme non tapé — `?city=` avait
/// déjà ce traitement depuis #8855, mais via une comparaison stricte ;
/// ici le `LIKE` partiel reste nécessaire, donc on échappe plutôt que
/// d'interdire le motif). Tout appelant DOIT ajouter `ESCAPE '\'` à la
/// clause `LIKE`/`ILIKE` correspondante.
pub fn escape_like_pattern(s: &str) -> String {
    s.replace('\\', "\\\\")
        .replace('%', "\\%")
        .replace('_', "\\_")
}

/// Échappe les métacaractères d'expression régulière POSIX (opérateurs
/// `~`/`~*`) d'un terme de recherche utilisateur avant de l'insérer dans un
/// motif à frontière de mot `'\y' || … || '\y'` (#8985 : un
/// `ILIKE '%mal%'` matchait `malocclusion` en simple sous-texte — « mal »
/// n'y apparaît pas comme mot entier ; `\y` l'exige, mais nécessite
/// d'échapper les métacaractères regex, pas ceux de `LIKE`).
pub fn escape_regex_pattern(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for c in s.chars() {
        if matches!(
            c,
            '\\' | '.' | '^' | '$' | '*' | '+' | '?' | '(' | ')' | '[' | ']' | '{' | '}' | '|'
        ) {
            out.push('\\');
        }
        out.push(c);
    }
    out
}

/// `422 validation_error` si une chaîne quelconque du JSON (clé ou valeur,
/// à toute profondeur) contient un octet NUL, sinon `Ok(())`. Pour les
/// champs `payload: Value` libres (JSONB) où `reject_nul_byte` seul ne
/// couvre pas le contenu imbriqué (#4809).
pub fn reject_nul_byte_in_json(value: &serde_json::Value) -> Result<(), AppError> {
    match value {
        serde_json::Value::String(s) => reject_nul_byte(s),
        serde_json::Value::Array(items) => {
            for item in items {
                reject_nul_byte_in_json(item)?;
            }
            Ok(())
        }
        serde_json::Value::Object(map) => {
            for (key, val) in map {
                reject_nul_byte(key)?;
                reject_nul_byte_in_json(val)?;
            }
            Ok(())
        }
        _ => Ok(()),
    }
}

/// `422 validation_error` si `s` compte plus de `max_chars` caractères
/// Unicode (pas les octets — cf. `body.first_name.chars().count() > 100`,
/// `auth/mod.rs:4497`), sinon `Ok(())`. Les endpoints d'écriture clinique et
/// facturation bornaient déjà le vide (`trim().is_empty()`) mais jamais le
/// haut : un libellé de 20 000 caractères traversait jusqu'au PDF signé
/// (ordonnance, devis) sans césure ni retour à la ligne, illisible et hors
/// page (#7226, suite de #7138/#7041).
pub fn validate_max_len(s: &str, max_chars: usize) -> Result<(), AppError> {
    if s.chars().count() > max_chars {
        return Err(AppError::ValidationError);
    }
    Ok(())
}

/// Convertit un numéro français saisi au format national (`0X…`, espaces/points/tirets
/// tolérés — `06 12 34 00 86`) vers l'E.164 (`+33X…`) qu'attend `validate_phone_format`.
/// Aucun des trois formulaires appelants (tunnel SSR, profil patient, fiche cabinet)
/// n'indique le format E.164 à l'utilisateur ; en pratique tout visiteur français tape
/// du `0X…`, systématiquement rejeté avant ce correctif (#7436). La contrainte E.164
/// elle-même (#7081) n'est pas retirée : seule la saisie nationale est tolérée en plus,
/// tout le reste (déjà en E.164, ou pas un numéro français) traverse inchangé et sera
/// validé — ou rejeté — tel quel par `validate_phone_format`.
pub fn normalize_phone_format(phone: &str) -> String {
    let stripped: String = phone
        .chars()
        .filter(|c| !c.is_whitespace() && *c != '.' && *c != '-')
        .collect();
    match stripped.strip_prefix('0') {
        Some(rest) if !rest.is_empty() && rest.chars().all(|c| c.is_ascii_digit()) => {
            format!("+33{rest}")
        }
        _ => stripped,
    }
}

/// `422 validation_error` si `phone` n'est pas un numéro E.164 valide (`+` suivi de
/// 7 à 14 chiffres), sinon `Ok(())`. Même borne que `PATCH /v1/account` — extraite
/// ici pour être partagée avec `POST /v1/cabinet/patients/quick` (#7079 : ce dernier
/// acceptait n'importe quelle chaîne, y compris du HTML, dans `phone`). Les appelants
/// doivent passer le résultat de `normalize_phone_format` (#7436), pas la saisie brute.
pub fn validate_phone_format(phone: &str) -> Result<(), AppError> {
    let digits = phone.strip_prefix('+').unwrap_or("");
    if digits.is_empty()
        || digits.len() < 7
        || digits.len() > 14
        || !digits.chars().all(|c| c.is_ascii_digit())
    {
        return Err(AppError::ValidationError);
    }
    Ok(())
}

/// Vrai si `key` est un code de dent ISO 3950 (notation FDI) valide :
/// `<quadrant><dent>` où quadrant 1-4 (dentition permanente, dents 1-8) ou
/// quadrant 5-8 (dentition temporaire, dents 1-5). Référentiel partagé par
/// `dental_chart` (#3680) et `periodontal_chart` (#6983) — les deux indexent
/// leurs mesures par la même numérotation de dent.
pub fn is_valid_tooth_code(key: &str) -> bool {
    key.len() == 2 && key.chars().all(|c| c.is_ascii_digit()) && {
        let quadrant = key.as_bytes()[0] - b'0';
        let tooth = key.as_bytes()[1] - b'0';
        match quadrant {
            1..=4 => (1..=8).contains(&tooth),
            5..=8 => (1..=5).contains(&tooth),
            _ => false,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rejects_nul_byte_anywhere_in_string() {
        assert!(reject_nul_byte("ab\0cd").is_err());
        assert!(reject_nul_byte("\0").is_err());
        assert!(reject_nul_byte("trailing\0").is_err());
    }

    #[test]
    fn accepts_strings_without_nul_byte() {
        assert!(reject_nul_byte("").is_ok());
        assert!(reject_nul_byte("détartrage").is_ok());
        assert!(reject_nul_byte("normal text 123").is_ok());
    }

    /// #8886 : `%`/`_` tapés par l'utilisateur doivent être traités comme du
    /// texte littéral, pas comme des jokers `LIKE`.
    #[test]
    fn escapes_like_metacharacters() {
        assert_eq!(escape_like_pattern("Mar_n"), "Mar\\_n");
        assert_eq!(escape_like_pattern("a%b"), "a\\%b");
        assert_eq!(escape_like_pattern("100%"), "100\\%");
        assert_eq!(escape_like_pattern("back\\slash"), "back\\\\slash");
        assert_eq!(escape_like_pattern("dubois"), "dubois");
    }

    #[test]
    fn validates_due_date_bounds() {
        use chrono::NaiveDate;
        assert!(validate_due_date(NaiveDate::from_ymd_opt(2026, 9, 28).unwrap()).is_ok());
        assert!(
            validate_due_date(NaiveDate::from_ymd_opt(MIN_DUE_DATE_YEAR, 1, 1).unwrap()).is_ok()
        );
        assert!(
            validate_due_date(NaiveDate::from_ymd_opt(MAX_DUE_DATE_YEAR, 12, 31).unwrap()).is_ok()
        );
        assert!(
            validate_due_date(NaiveDate::from_ymd_opt(MIN_DUE_DATE_YEAR - 1, 12, 31).unwrap())
                .is_err()
        );
        assert!(validate_due_date(NaiveDate::from_ymd_opt(-1, 1, 1).unwrap()).is_err());
        assert!(
            validate_due_date(NaiveDate::from_ymd_opt(MAX_DUE_DATE_YEAR + 1, 1, 1).unwrap())
                .is_err()
        );
    }

    #[test]
    fn validates_task_due_date_window() {
        use chrono::Duration;
        let today = chrono::Utc::now().date_naive();
        assert!(validate_task_due_date(today).is_ok());
        assert!(validate_task_due_date(today + Duration::days(366)).is_ok());
        assert!(validate_task_due_date(today - Duration::days(366)).is_ok());
        assert!(validate_task_due_date(today + Duration::days(367)).is_err());
        assert!(validate_task_due_date(today - Duration::days(367)).is_err());
        assert!(
            validate_task_due_date(chrono::NaiveDate::from_ymd_opt(9999, 1, 1).unwrap()).is_err()
        );
        assert!(
            validate_task_due_date(chrono::NaiveDate::from_ymd_opt(-1, 1, 1).unwrap()).is_err()
        );
    }

    #[test]
    fn validates_payment_schedule_due_date_window() {
        use chrono::Duration;
        let today = chrono::Utc::now().date_naive();
        assert!(validate_payment_schedule_due_date(today).is_ok());
        assert!(validate_payment_schedule_due_date(today + Duration::days(730)).is_ok());
        assert!(validate_payment_schedule_due_date(
            today + Duration::days(PAYMENT_SCHEDULE_WINDOW_DAYS)
        )
        .is_ok());
        assert!(validate_payment_schedule_due_date(
            today - Duration::days(PAYMENT_SCHEDULE_WINDOW_DAYS)
        )
        .is_ok());
        assert!(validate_payment_schedule_due_date(
            today + Duration::days(PAYMENT_SCHEDULE_WINDOW_DAYS + 1)
        )
        .is_err());
        assert!(validate_payment_schedule_due_date(
            today - Duration::days(PAYMENT_SCHEDULE_WINDOW_DAYS + 1)
        )
        .is_err());
        assert!(validate_payment_schedule_due_date(
            chrono::NaiveDate::from_ymd_opt(9999, 1, 1).unwrap()
        )
        .is_err());
        assert!(validate_payment_schedule_due_date(
            chrono::NaiveDate::from_ymd_opt(-1, 1, 1).unwrap()
        )
        .is_err());
    }

    #[test]
    fn validates_max_len() {
        assert!(validate_max_len("détartrage", 20).is_ok());
        assert!(validate_max_len(&"a".repeat(20), 20).is_ok());
        assert!(validate_max_len(&"a".repeat(21), 20).is_err());
        assert!(validate_max_len(&"é".repeat(21), 20).is_err());
    }

    #[test]
    fn normalizes_french_national_format_to_e164() {
        assert_eq!(normalize_phone_format("0612340086"), "+33612340086");
        assert_eq!(normalize_phone_format("06 12 34 00 86"), "+33612340086");
        assert_eq!(normalize_phone_format("06.12.34.00.86"), "+33612340086");
        assert_eq!(normalize_phone_format("06-12-34-00-86"), "+33612340086");
        assert_eq!(normalize_phone_format("+33612340086"), "+33612340086");
        assert_eq!(normalize_phone_format("pas-un-telephone"), "pasuntelephone");
        assert!(validate_phone_format(&normalize_phone_format("0612340086")).is_ok());
        assert!(validate_phone_format(&normalize_phone_format("06 12 34 00 86")).is_ok());
    }

    #[test]
    fn validates_e164_phone_format() {
        assert!(validate_phone_format("+33612345678").is_ok());
        assert!(validate_phone_format("+1234567").is_ok());
        assert!(validate_phone_format("pas-un-telephone").is_err());
        assert!(validate_phone_format("<script>alert(1)</script>").is_err());
        assert!(validate_phone_format("+++++").is_err());
        assert!(validate_phone_format(&"0".repeat(300)).is_err());
        assert!(validate_phone_format("2099-13-45").is_err());
        assert!(validate_phone_format("+123").is_err());
    }
}
