# Docker Debug-Befehle

```sh
# Laufende ENV-Variablen / injizierte Secrets eines Containers prüfen
docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' <container>
```
