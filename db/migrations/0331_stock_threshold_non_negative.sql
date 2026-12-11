-- 0331_stock_threshold_non_negative.sql
-- #9187 : `stock_item.alert_threshold` et `stock_item_location.threshold`
-- n'étaient bornés par aucune contrainte CHECK, contrairement à leurs
-- voisins numériques du même domaine (`stock_movement.delta <> 0`,
-- migration 0192). Un seuil négatif rend la condition d'alerte
-- `quantity_on_hand <= alert_threshold` infalsifiable puisque
-- `quantity_on_hand` ne descend jamais sous 0 (#4341) : l'article affiche un
-- seuil configuré, mais l'alerte ne se déclenche plus jamais.
--
-- Avant d'ajouter la contrainte, on nettoie les valeurs négatives déjà
-- persistées (ronde R112 et suivantes) en les ramenant à `NULL`, la façon
-- légitime de ne pas vouloir d'alerte ("Seuil (vide = aucune alerte)").

UPDATE stock_item
SET alert_threshold = NULL
WHERE alert_threshold < 0;

UPDATE stock_item_location
SET threshold = NULL
WHERE threshold < 0;

ALTER TABLE stock_item
    ADD CONSTRAINT stock_item_alert_threshold_non_negative
    CHECK (alert_threshold IS NULL OR alert_threshold >= 0);

ALTER TABLE stock_item_location
    ADD CONSTRAINT stock_item_location_threshold_non_negative
    CHECK (threshold IS NULL OR threshold >= 0);
