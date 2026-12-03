Secrets / ENVs des Containers auslesen
docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' certbot
