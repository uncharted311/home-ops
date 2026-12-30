# `cross-seed` API-Befehle

```sh
# Auf Host arr-torrent ausführen
source /opt/docker/secrets.env

# Vollsuche (ignoriert Alter & letztes Suchintervall)
docker exec -it cross-seed curl -XPOST "http://localhost:2468/api/job?apikey=$CROSS_SEED_API_KEY" \
  -d 'name=search' \
  -d 'ignoreExcludeRecentSearch=true' \
  -d 'ignoreExcludeOlder=true'

# Reguläre Suche
docker exec -it cross-seed curl -XPOST "http://localhost:2468/api/job?apikey=$CROSS_SEED_API_KEY" \
  -d 'name=search'
```
