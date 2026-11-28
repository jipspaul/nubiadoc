#!/usr/bin/env bash
# Build + déploiement complet vers le LXC Alpine de test.
# Lancé depuis la racine du repo, sur une machine arm64 (Mac runner) disposant de :
#   - rust + cargo-zigbuild + zig + target x86_64-unknown-linux-musl
#   - podman (assemblage de l'image API)
#   - flutter (build web des 3 apps)
#   - sshpass
#
# Pipeline :
#   1. cross-compile l'API -> binaire musl statique amd64
#   2. assemble l'image API (COPY-only, amd64) -> tar
#   3. flutter build web x3 (API_BASE_URL baké au build)
#   4. provisionne le LXC (podman) si besoin
#   5. applique (opt-in, cf. CADDY_HOST) le bloc Caddy reservation.doc.nubia-link.com
#      sur l'hôte Caddy hors LXC (#6188, #6379, #6553, #6632 — cf. étape 5/8 ci-dessous ;
#      #6649 : ce domaine externe, hors périmètre des 5 fronts + API, ne bloque PLUS
#      le déploiement — surveillance déplacée en 8/8)
#   6. pousse binaire/image, migrations, seed, bundles web
#   7. lance deploy.sh sur le LXC (run de la stack)
#   8. health-check TLS des domaines publics : souple si échec généralisé
#      (probable souci réseau runner), mais échoue FORT si reservation.doc.
#      nubia-link.com est seul en échec alors que les autres répondent (#6685)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
# LXC accessible via son IP Tailscale (le LAN 192.168.1.100 n'est plus joignable
# depuis le runner CI — machine deplacee/reconnectee hors du LAN d'origine).
HOST="${DEPLOY_HOST:-100.117.41.116}"
SSH_USER="${DEPLOY_USER:-root}"
export SSHPASS="${DEPLOY_PASSWORD:-jipsjips}"
API_BASE="${API_BASE:-http://${HOST}:3000}"
# #5688 : absente jusqu'ici de toute la chaîne CI -> LXC (secret Forgejo à
# renseigner) -> le conteneur nubia-api démarrait donc TOUJOURS sans
# YOUSIGN_API_KEY, quelle que soit la config secrets Forgejo -> Bearer vide ->
# 502 upstream_unavailable systématique sur POST /v1/quotes/:id/signature.
YOUSIGN_API_KEY="${YOUSIGN_API_KEY:-}"
# #6250 : même bug que #5688 ci-dessus, mais sur le signer de stockage
# (`ScalewayStorageSigner::from_env`, `SCW_ACCESS_KEY`/`SCW_SECRET_KEY`/
# `SCW_BUCKET`) — absentes de toute la chaîne CI -> LXC, `signer.sign()`
# renvoie donc toujours `None` en prod -> 502 upstream_unavailable sur 100%
# de `GET /v1/documents/:id` et `/download`, quel que soit le document.
SCW_ACCESS_KEY="${SCW_ACCESS_KEY:-}"
SCW_SECRET_KEY="${SCW_SECRET_KEY:-}"
SCW_BUCKET="${SCW_BUCKET:-}"
# #6980 / #7216 : même trou de plomberie que ci-dessus pour la clé maître KMS
# (chiffrement du secret TOTP à l'activation de la MFA, fichiers de reprise,
# INS). Secret Forgejo optionnel : vide, deploy.sh génère/réutilise une clé
# persistée sur le LXC (voir son commentaire) — le conteneur ne démarre plus
# sans clé valide.
KMS_MASTER_KEY="${KMS_MASTER_KEY:-}"
TARGET="x86_64-unknown-linux-musl"
OUT="$ROOT/.deploy-artifacts"

# #8688 : ni ConnectTimeout ni ServerAlive* avant ce fix -> une LXC qui ne
# répond plus EN COURS de transfert (connexion déjà établie) laissait ssh/scp
# bloqués jusqu'au timeout-minutes:40 du job (cf. deploy.yml), avec le run
# `deploy` suivant qui échouait ensuite dès le pré-vol de joignabilité — 40
# min + 5 relances perdues sur un correctif P0 avant même de rendre le run en
# échec visible, et aucun run derrière lui tant que les commits suivants
# matchent `paths-ignore` (qa/**, docs/**, …) : le correctif mergé reste
# silencieusement non déployé. ConnectTimeout borne l'établissement initial ;
# ServerAliveInterval/CountMax détecte une session devenue muette et la tue
# sous 15s au lieu d'attendre le timeout de la plateforme.
SSH() { sshpass -e ssh -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 "${SSH_USER}@${HOST}" "$@"; }
SCP() { sshpass -e scp -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o ConnectTimeout=10 -o ServerAliveInterval=5 -o ServerAliveCountMax=3 "$@"; }
say() { printf '\n\033[1;36m== %s\033[0m\n' "$*"; }

# Résout flutter (souvent un alias 'puro flutter' en interactif).
if command -v puro >/dev/null 2>&1; then FLUTTER="puro flutter"; else FLUTTER="flutter"; fi

mkdir -p "$OUT/api-ctx"

say "1/8 cross-compile API ($TARGET, statique)"
# `cargo clean -p nubia-api` force la recompilation de NOTRE crate (les deps
# restent en cache → build rapide). Sans ça, le cache CI (restore-keys
# `deploy-rust-`) peut rejouer un `target/` où nubia-api est jugé à jour et
# servir un binaire périmé — cause de fixes backend non déployés.
( cd "$ROOT/api" && cargo clean -p nubia-api --release --target "$TARGET" 2>/dev/null || true )
( cd "$ROOT/api" && SQLX_OFFLINE=true cargo zigbuild --target "$TARGET" --release --bin nubia-api )
cp "$ROOT/api/target/$TARGET/release/nubia-api" "$OUT/api-ctx/nubia-api"

say "2/8 préparation du contexte image API (assemblée sur le LXC, amd64 natif)"
# Binaire déjà copié à l'étape 1 ; on ajoute le Dockerfile COPY-only.
cp "$ROOT/infra/deploy/api.Dockerfile" "$OUT/api-ctx/api.Dockerfile"

say "3/8 flutter build web x3"
# Asset Drift web : sqlite3 compilé en WASM (cache offline côté web).
SQLITE3_WASM_VER="${SQLITE3_WASM_VER:-3.3.3}"
if [ ! -f "$OUT/sqlite3.wasm" ]; then
  curl -fsSL "https://github.com/simolus3/sqlite3.dart/releases/download/sqlite3-${SQLITE3_WASM_VER}/sqlite3.wasm" \
    -o "$OUT/sqlite3.wasm"
fi
( cd "$ROOT/front" && $FLUTTER pub get >/dev/null )
# Marqueur de déploiement : permet de vérifier QUEL commit est en ligne via
#   curl http://<host>:<port>/deploy.json
# (NE PAS écraser le version.json de Flutter, lu par son service worker.)
GIT_SHA="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
BUILD_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
# Les apps Flutter mettent le /v1 DANS la base (ApiConstants.baseUrl) et appellent
# '/auth/login' ; la console Astro garde l'hôte nu et préfixe /v1 dans ses chemins.
# D'où deux bases distinctes à partir du même hôte.
FLUTTER_API_BASE="${API_BASE%/}/v1"
build_front() { # app_dir  www_name
  # --pwa-strategy=none : pas de service worker. Sur un site redéployé en continu,
  # le SW Flutter sert un cache périmé après chaque déploiement -> écran blanc.
  # Sans SW, le navigateur récupère les assets frais à chaque chargement.
  # --no-tree-shake-icons : embarque la police MaterialIcons complète. Le
  # tree-shaking d'icônes cassait leur rendu sur web (icônes en carrés « tofu »).
  ( cd "$ROOT/front/apps/$1" && $FLUTTER build web --release --base-href / \
      --pwa-strategy=none --no-tree-shake-icons \
      --dart-define=API_BASE_URL="$FLUTTER_API_BASE" )
  rm -rf "$OUT/www-$2"
  cp -r "$ROOT/front/apps/$1/build/web" "$OUT/www-$2"
  cp "$OUT/sqlite3.wasm" "$OUT/www-$2/sqlite3.wasm"
  printf '{"app":"%s","commit":"%s","built_at":"%s","api_base":"%s"}\n' \
    "$2" "$GIT_SHA" "$BUILD_AT" "$FLUTTER_API_BASE" > "$OUT/www-$2/deploy.json"
  # SW auto-destructeur : évince un éventuel ancien service worker Flutter déjà
  # enregistré dans le navigateur (cache périmé d'un déploiement précédent ->
  # écran blanc). Servi no-cache (cf. nginx.conf), il purge les caches, se
  # désenregistre et recharge l'onglet. Les nouveaux visiteurs n'ont pas de SW.
  cat > "$OUT/www-$2/flutter_service_worker.js" <<'SW'
self.addEventListener('install', () => self.skipWaiting());
self.addEventListener('activate', (e) => e.waitUntil((async () => {
  try { const ks = await caches.keys(); await Promise.all(ks.map((k) => caches.delete(k))); } catch (_) {}
  try { await self.registration.unregister(); } catch (_) {}
  const cs = await self.clients.matchAll({ type: 'window' });
  cs.forEach((c) => c.navigate(c.url));
})()));
SW
}
build_front app_patient    patient
build_front app_practicien praticien
build_front app_secretariat secretary
build_front app_pharmacie   pharmacie
build_front app_infirmiere  infirmiere

say "4/8 provision LXC (idempotent)"
SSH 'sh -s' < "$ROOT/infra/deploy/provision.sh"

say "5/8 application auto du bloc Caddy reservation.doc.nubia-link.com (hôte Caddy, opt-in)"
# #6116/#6139/#6160/#6162 : ce bloc est un template à coller à la main sur
# l'hôte Caddy (hors LXC, hors périmètre du reste de ce script) — récidive x4
# faute d'un mécanisme d'application automatique. Si CADDY_HOST/CADDY_USER/
# CADDY_PASSWORD sont renseignés (secrets optionnels, cf. README), ce script
# pousse + recharge la config réellement servie ; sinon il no-op (secret non
# provisionné). PAS de `|| true` ici une fois CADDY_HOST configuré : un échec
# doit être visible (badge rouge), pas noyé dans un warning best-effort — cf.
# postmortem #3493 (faux vert pire qu'un rouge honnête).
CADDY_HOST="${CADDY_HOST:-}" CADDY_USER="${CADDY_USER:-}" CADDY_PASSWORD="${CADDY_PASSWORD:-}" \
  bash "$ROOT/infra/deploy/apply-reservation-caddy.sh"

# #6379 (7e récidive #6116/#6139/#6160/#6162/#6188/#6317) : constat historique
# — apply-reservation-caddy.sh peut sortir 0 (un des `reload` a réussi, cf. sa
# propre correction #6317) sans que le domaine serve réellement du TLS (bloc
# appliqué sur un Caddy sans certificat valide, vhost écrasé après coup,
# etc.), donc son seul code retour ne suffit pas à garantir l'état réel.
# Ceci avait alors motivé un test du RÉSULTAT OBSERVABLE (curl TLS) ICI même,
# rendu bloquant par #6553 puis #6632 — désactivé par #6649 ci-dessous, le
# suivi du résultat observable se fait maintenant en 8/8 (bloquant seulement
# si reservation est seul en échec, cf. #6685 plus bas dans ce fichier).
#
# #6649 (9e récidive #6116/#6139/#6160/#6162/#6188/#6317/#6379/#6553/#6632) :
# le garde-fou introduit par #6632 (pré-vol bloquant ICI, avant tout transfert)
# empêchait bien le skew front/API décrit dans son postmortem — mais
# reservation.doc.nubia-link.com est un domaine EXTERNE, sans rapport avec le
# code des 5 fronts + API déployés par ce script (son bloc Caddy dépend d'un
# collage manuel sur un hôte hors périmètre, cf. CADDY_HOST ci-dessus, qui
# n'est toujours pas provisionné). Le garder bloquant transforme une panne
# externe, hors du contrôle de la CI, en arrêt total et permanent du
# déploiement : 9 récidives plus tard, plus AUCUN correctif front/API ne part
# en prod, y compris ceux sans aucun rapport avec la réservation (8 correctifs
# mergés perdus, #6649). La cohérence front/API reste garantie PAR AILLEURS
# (étapes 6+7 ci-dessous restent séquentielles et non interrompues par ce
# domaine) ; seule la dépendance dure à ce domaine externe AVANT transfert est
# retirée. Le suivi de ce domaine reste visible à l'étape 8/8 via
# verify-public-tls.sh, APRÈS que 6+7 aient déjà tourné — sans plus jamais
# empêcher le reste de partir. #6685 (10e récidive) : ce suivi de fin de
# pipeline était lui-même noyé sous un `|| true` inconditionnel, donc encore
# skippé en silence en continu ; il échoue maintenant fort (mais seulement à
# cette dernière étape, sans effet sur 6+7 déjà passées) quand reservation est
# seul en échec TLS, cf. étape 8/8 ci-dessous.

say "6/8 envoi des artefacts"
# scripts + nginx.conf
SCP "$ROOT/infra/deploy/deploy.sh" "$ROOT/infra/deploy/bootstrap-db.sh" \
    "$ROOT/infra/deploy/migrate.sh" "$ROOT/infra/deploy/seed.sh" \
    "$ROOT/infra/deploy/nginx.conf" "${SSH_USER}@${HOST}:/opt/nubia/"
# contexte image API (binaire musl statique + Dockerfile) -> build sur le LXC
SSH 'rm -rf /opt/nubia/api-ctx && mkdir -p /opt/nubia/api-ctx'
tar czf - -C "$OUT/api-ctx" . | SSH 'tar xzf - -C /opt/nubia/api-ctx'
# migrations + seed
SSH 'rm -rf /opt/nubia/migrations /opt/nubia/seed && mkdir -p /opt/nubia/migrations /opt/nubia/seed'
tar czf - -C "$ROOT/db/migrations" . | SSH 'tar xzf - -C /opt/nubia/migrations'
tar czf - -C "$ROOT/db/seed" . | SSH 'tar xzf - -C /opt/nubia/seed'
# bundles flutter — échange ATOMIQUE de la racine servie en direct (#8215).
# AVANT : `rm -rf` + `mkdir -p` EN PLACE sur le dossier que nginx sert déjà
# en direct, puis extraction du tar par-dessus : pendant toute cette fenêtre
# (jusqu'à ~2 min, cf. issue), nginx voit un dossier vide puis partiel ->
# 403 sur `/` (pas d'index, autoindex off), 500 sur toute route SPA (fallback
# vers un index.html absent), puis 502 au redémarrage du conteneur nginx. Les
# 5 fronts sont touchés À CHAQUE déploiement, pas de façon sporadique.
# APRÈS : extraction dans un répertoire de release jamais réutilisé (suffixé
# par commit + PID du run), puis bascule de `/opt/nubia/www/$d` d'un coup
# vers cette release via `ln -sfn` (remplacement du lien, pas des fichiers
# qu'il pointe) : nginx, qui résout la racine à chaque requête, voit toujours
# soit l'ancien build complet, soit le nouveau complet. La cible du symlink
# est un chemin RELATIF (".releases/…") : le conteneur nginx ne monte que
# /opt/nubia/www -> /www (bind ro), un chemin absolu /opt/nubia/... serait
# introuvable depuis l'intérieur du conteneur.
SSH "mkdir -p /opt/nubia/www/.releases"
for d in patient praticien secretary pharmacie infirmiere; do
  RELNAME="$d-$GIT_SHA-$$"
  RELEASE="/opt/nubia/www/.releases/$RELNAME"
  SSH "mkdir -p '$RELEASE'"
  tar czf - -C "$OUT/www-$d" . | SSH "tar xzf - -C '$RELEASE'"
  # Migration ponctuelle : un éventuel dossier "en dur" issu d'un déploiement
  # pré-#8215 (ou créé vide par provision.sh) n'est pas un symlink -> on le
  # déplace une seule fois avant de poser le symlink (destination inexistante,
  # `mv` simple sans ambiguïté). Les runs suivants ne passent plus par là.
  SSH "set -e
    if [ -e '/opt/nubia/www/$d' ] && [ ! -L '/opt/nubia/www/$d' ]; then
      mv '/opt/nubia/www/$d' '/opt/nubia/www/.releases/$d-legacy-$$'
    fi
    ln -sfn '.releases/$RELNAME' '/opt/nubia/www/$d'
    find /opt/nubia/www/.releases -maxdepth 1 -name '$d-*' ! -name '$RELNAME' -exec rm -rf {} \;"
done

say "7/8 déploiement distant"
SSH "PUBLIC_API_BASE='$API_BASE' YOUSIGN_API_KEY='$YOUSIGN_API_KEY' \
  SCW_ACCESS_KEY='$SCW_ACCESS_KEY' SCW_SECRET_KEY='$SCW_SECRET_KEY' SCW_BUCKET='$SCW_BUCKET' \
  KMS_MASTER_KEY='$KMS_MASTER_KEY' \
  sh /opt/nubia/deploy.sh"

say "8/8 health-check TLS des domaines publics (Caddy hôte)"
# #6116/#6139/#6160 : le bloc Caddy dédié à reservation.doc.nubia-link.com est
# un template collé à la main sur l'hôte Caddy (hors LXC, hors périmètre de ce
# script) et a disparu 3 fois sans que personne ne s'en aperçoive avant un
# sweep QA, parfois >24h plus tard.
#
# #6685 (10e récidive, fermée >24h après #6553) : un `|| true` inconditionnel
# ici transformait TOUJOURS ce contrôle en simple warning noyé dans les logs —
# y compris quand reservation.doc.nubia-link.com était seul en échec TLS alors
# que les 5 autres vhosts de la même IP répondaient (preuve que ce n'est pas
# un souci réseau du runner mais bien le bloc Caddy qui manque à nouveau). Les
# étapes 6/7 ci-dessus (transfert + déploiement des 5 fronts + API) sont déjà
# terminées à ce stade : faire échouer CETTE étape ne les annule pas et ne
# retarde aucun futur déploiement (contrairement au garde-fou bloquant AVANT
# transfert de #6632, retiré par #6649 car il bloquait aussi les correctifs
# front/API sans rapport). verify-public-tls.sh distingue donc désormais :
#   exit 0 : tout va bien.
#   exit 1 : échec généralisé (probable souci réseau runner) -> reste souple.
#   exit 2 : reservation seul en échec, les autres domaines répondent -> échec
#            volontaire (PAS de `|| true`) pour que la récidive reste visible
#            au lieu de sauter en silence indéfiniment.
set +e
bash "$ROOT/infra/deploy/verify-public-tls.sh"
tls_status=$?
set -e
if [ "$tls_status" -eq 2 ]; then
  echo "::error::reservation.doc.nubia-link.com toujours injoignable en TLS malgré les 5 autres vhosts OK — bloc Caddy manquant sur l'hôte (cf. infra/deploy/Caddyfile.snippet), provisionner CADDY_HOST/CADDY_USER/CADDY_PASSWORD ou coller le bloc à la main. Échec volontaire de cette étape (#6685)."
  exit 1
fi

cat <<EOF

✅ Déploiement terminé. Accès direct (IP) :
   patient     http://${HOST}:8081
   praticien   http://${HOST}:8082
   secrétariat http://${HOST}:8083
   pharmacie   http://${HOST}:8084
   infirmiere  http://${HOST}:8085
   api         http://${HOST}:3000/v1/health
EOF
