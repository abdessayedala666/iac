#!/bin/sh

# Target URL: nginx in docker-compose (default), overridden with VOTE_URL in Kubernetes
URL="${VOTE_URL:-http://nginx:8000/}"

# create 3000 votes (2000 for option a, 1000 for option b)
ab -n 1000 -c 50 -p posta -T "application/x-www-form-urlencoded" "$URL"
ab -n 1000 -c 50 -p postb -T "application/x-www-form-urlencoded" "$URL"
ab -n 1000 -c 50 -p posta -T "application/x-www-form-urlencoded" "$URL"
