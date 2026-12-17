#!/bin/bash
# Crée à l'avance, vide, la tranche (chunk) de dans 2 jours de chaque hypertable de timescaledb2.
#
# Pourquoi : au changement de tranche (jeudi 01:00, heure de Paris, pour les tranches de 7 jours),
# chaque Telegraf crée les nouvelles tranches de plusieurs tables dans une seule transaction, dans
# un ordre aléatoire : interblocages en boucle, plus aucune mesure enregistrée (17/12/2026 de 01:00
# à 06:42). Tranches créées à l'avance = plus de création pendant les écritures de Telegraf.
# Détails : Documentation/infosaone/grafana12-interblocages-telegraf.md
#
# À lancer en root sur le serveur Grafana (grafana12), chaque jour par cron :
#   ./creer-tranches-suivantes.sh          tranche qui contiendra maintenant + 2 jours
#   ./creer-tranches-suivantes.sh <jours>  autre décalage (0 : tranche en cours)
#
# Hypertables : schéma public, une seule dimension (time), au moins une tranche.
# Bornes : time_bucket avec origine au 01/01/1970, comme TimescaleDB ; tranche déjà là = « créée=f ».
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
    (cd /tmp && runuser -u postgres -- psql -d "$BASE" -X -At -q -v ON_ERROR_STOP=1 "$@")
}

HYPERTABLES=$(psql_base <<'SQL'
SELECT format('%I.%I', hypertable_schema, hypertable_name)
FROM timescaledb_information.hypertables
WHERE hypertable_schema = 'public' AND num_dimensions = 1 AND num_chunks > 0
ORDER BY 1;
SQL
) || { echo "$(date '+%F %T') Erreur : impossible de lire les hypertables de $BASE" >&2; exit 1; }

ERREUR=0
for HT in $HYPERTABLES; do
    RESULTAT=$(psql_base -v ht="$HT" -v jours="$JOURS" 2>&1 <<'SQL'
SET ROLE telegraf;
SET lock_timeout = '60s';
WITH b AS (
    SELECT time_bucket(time_interval, now() + make_interval(days => :jours), origin => 'epoch') AS debut, time_interval
    FROM timescaledb_information.dimensions
    WHERE format('%I.%I', hypertable_schema, hypertable_name) = :'ht'
)
SELECT to_char(b.debut, 'DD/MM HH24:MI') || ' -> ' || to_char(b.debut + b.time_interval, 'DD/MM HH24:MI')
       || ' : ' || c.table_name || ' créée=' || c.created
FROM b, _timescaledb_functions.create_chunk(:'ht', jsonb_build_object('time', jsonb_build_array(
    (extract(epoch FROM b.debut) * 1000000)::bigint,
    (extract(epoch FROM b.debut + b.time_interval) * 1000000)::bigint))) c;
SQL
    )
    if [ $? -eq 0 ]; then
        echo "$(date '+%F %T') $HT $RESULTAT"
    else
        echo "$(date '+%F %T') Erreur $HT : $RESULTAT" >&2
        ERREUR=1
    fi
done

exit $ERREUR
