-- 0329_document_category_courrier_confrere_backfill.sql
-- [#8962] #8952 a fait suivre `courrier_confrere` au régime clinique côté API
-- pour les documents générés après le correctif, mais la migration 0328 ne
-- touchait que la contrainte CHECK : les lignes déjà en base, écrites avant
-- le correctif avec `category = 'courrier'` (administratif) en dur, restaient
-- donc lisibles et téléchargeables par le secrétariat malgré un contenu
-- clinique (correspondance entre praticiens).
--
-- Le `kind` du modèle au moment de la génération est gravé dans le nom de
-- fichier (`letters.rs`, `format!("courrier-{}-{}.{}", ctx.kind, …)`) : on
-- s'en sert pour identifier rétroactivement ces documents et les reclasser.

UPDATE document
SET category = 'courrier_confrere'
WHERE category = 'courrier'
  AND filename ~ '^courrier-courrier_confrere-';
