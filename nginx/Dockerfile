FROM nginx:1.27-alpine

# Load balancer config (in docker-compose it is also mounted as a volume,
# so you can edit nginx.conf without rebuilding the image)
COPY nginx.conf /etc/nginx/conf.d/default.conf

EXPOSE 8000
