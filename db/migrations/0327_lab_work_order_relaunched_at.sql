-- 0327_lab_work_order_relaunched_at.sql
-- Trace de la relance labo (#8694) sur lab_work_order — jusqu'ici
-- "Relancer le labo" (front, bon en retard) n'appelait aucun endpoint :
-- la snackbar de succès s'affichait sans qu'aucune requête ne parte ni
-- qu'aucune trace ne soit gardée. Un seul horodatage (dernière relance),
-- pas un historique complet : suffisant pour distancer une relance faite
-- d'une relance non faite.

ALTER TABLE lab_work_order
    ADD COLUMN relaunched_at timestamptz;

COMMENT ON COLUMN lab_work_order.relaunched_at IS
    'Horodatage de la dernière relance manuelle du labo (#8694), NULL si '
    'jamais relancé.';
