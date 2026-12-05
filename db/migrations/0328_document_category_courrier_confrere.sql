-- 0328_document_category_courrier_confrere.sql
-- [#8952] Cloisonnement : un `letter_template.kind = 'courrier_confrere'`
-- (correspondance médicale entre praticiens) était classé `document.category
-- = 'courrier'` en dur (`generate_patient_letter`), catégorie administrative
-- de `NON_CLINICAL_CATEGORIES` — donc lisible et générable par le
-- secrétariat, alors que le même contenu clinique (`cr`) lui est masqué.
--
-- Nouvelle catégorie `courrier_confrere`, volontairement absente de
-- `NON_CLINICAL_CATEGORIES` côté API : elle suit le régime clinique par
-- défaut (praticien + relation de soin), symétrique à `cr`.

ALTER TABLE document DROP CONSTRAINT document_category_check;
ALTER TABLE document ADD CONSTRAINT document_category_check
    CHECK (category IN (
        'devis', 'facture', 'ordonnance', 'radio', 'cbct', 'photo', 'cr',
        'consigne', 'attestation', 'carte_mutuelle', 'passeport_implantaire',
        'consentement', 'courrier', 'dmsm', 'signature', 'tampon', 'courrier_confrere'
    ));
