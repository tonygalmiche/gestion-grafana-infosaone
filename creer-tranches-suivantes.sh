#!/bin/bash
# Crée à l'avance, vides, les prochaines tranches (chunks) des hypertables de timescaledb2.
#
# Pourquoi : au changement de tranche (jeudi 01:00, heure de Paris, pour les tranches de 7 jours),
# chaque Telegraf crée les nouvelles tranches de plusieurs tables dans une seule transaction, dans
# un ordre aléatoire : interblocages en boucle, plus aucune mesure enregistrée (17/12/2026 de 01:00
# à 06:42). Tranches créées à l'avance = plus de création pendant les écritures de Telegraf.
# Détails : Documentation/infosaone/grafana12-interblocages-telegraf.md
#
# À lancer en root sur le serveur Grafana (grafana12), chaque jour par cron :
#   ./creer-tranches-suivantes.sh          crée les tranches des 2 prochains jours qui manquent
#   ./creer-tranches-suivantes.sh <jours>  autre horizon (ex. 8 : celles de la semaine suivante)
#
# Hypertables traitées : schéma public, une seule dimension (time), au moins une tranche récente.
# Une hypertable par transaction (un seul verrou à la fois, pas d'interblocage avec Telegraf).
# Sortie normale : stdout ; erreurs : stderr et code de retour 1 (mail de cron).
#
# Ligne de cron (root) : sortie normale dans le journal, erreurs par mail (MAILTO de la crontab)
#   00 12 * * * /root/MesDocuments/gestion-grafana-infosaone/creer-tranches-suivantes.sh 2>&1 >>/var/log/grafana/creer-tranches-suivantes.log

BASE="timescaledb2"
JOURS="${1:-2}"

if ! [[ "$JOURS" =~ ^[0-9]+$ ]]; then
    sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'
    exit 1
fi

psql_base() {
    (cd /tmp && runuser -u postgres -- psql -d "$BASE" -X -At -v ON_ERROR_STOP=1 "$@")
}

# Tranche qui contient chaque jour, de maintenant à maintenant + JOURS jours, si aucune tranche ne
# la couvre encore. Bornes en microsecondes depuis 1970 (UTC), alignées comme celles de TimescaleDB.
A_CREER=$(psql_base -v jours="$JOURS" <<'SQL'
WITH t AS (
    SELECT (extract(epoch FROM now()) * 1000000)::bigint AS now_us
),
dims AS (
    SELECT d.id AS dim_id, format('%I.%I', h.schema_name, h.table_name) AS hypertable, d.interval_length AS iv
    FROM _timescaledb_catalog.hypertable h
    JOIN _timescaledb_catalog.dimension d ON d.hypertable_id = h.id
    WHERE h.schema_name = 'public'
      AND d.interval_length IS NOT NULL
      AND (SELECT count(*) FROM _timescaledb_catalog.dimension d2 WHERE d2.hypertable_id = h.id) = 1
),
tranches AS (
    SELECT s.dimension_id, s.range_start, s.range_end
    FROM _timescaledb_catalog.dimension_slice s
    WHERE EXISTS (SELECT 1 FROM _timescaledb_catalog.chunk_constraint cc WHERE cc.dimension_slice_id = s.id)
),
cibles AS (
    SELECT dims.*, t.now_us + j * 86400000000 AS instant
    FROM dims, t, generate_series(0, :jours) AS j
    -- hypertable active : une tranche qui se termine il y a moins d'un intervalle
    WHERE EXISTS (SELECT 1 FROM tranches tr WHERE tr.dimension_id = dims.dim_id AND tr.range_end >= t.now_us - dims.iv)
)
SELECT DISTINCT hypertable, (instant / iv) * iv AS debut, (instant / iv) * iv + iv AS fin
FROM cibles
WHERE NOT EXISTS (SELECT 1 FROM tranches tr
                  WHERE tr.dimension_id = cibles.dim_id AND tr.range_start <= cibles.instant AND tr.range_end > cibles.instant)
ORDER BY 1, 2;
SQL
) || { echo "$(date '+%F %T') Erreur : impossible de calculer les tranches à créer dans $BASE" >&2; exit 1; }

if [ -z "$A_CREER" ]; then
    echo "$(date '+%F %T') Aucune tranche à créer (horizon $JOURS jours)"
    exit 0
fi

ERREUR=0
while IFS='|' read -r HYPERTABLE DEBUT FIN; do
    PERIODE="$(date -d "@$((DEBUT / 1000000))" '+%d/%m %H:%M') -> $(date -d "@$((FIN / 1000000))" '+%d/%m %H:%M')"
    # Propriétaire telegraf comme les autres tranches ; 60 s d'attente de verrou au plus
    RESULTAT=$(psql_base -q -v ht="$HYPERTABLE" -v debut="$DEBUT" -v fin="$FIN" 2>&1 <<'SQL'
SET ROLE telegraf;
SET lock_timeout = '60s';
SELECT table_name || ' créée=' || created
FROM _timescaledb_functions.create_chunk(:'ht', jsonb_build_object('time', jsonb_build_array(:debut::bigint, :fin::bigint)));
SQL
    )
    if [ $? -eq 0 ]; then
        echo "$(date '+%F %T') $HYPERTABLE $PERIODE : $RESULTAT"
    else
        echo "$(date '+%F %T') Erreur $HYPERTABLE $PERIODE : $RESULTAT" >&2
        ERREUR=1
    fi
done <<< "$A_CREER"

exit $ERREUR
