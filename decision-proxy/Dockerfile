FROM nginx:1.30.9-alpine

LABEL org.opencontainers.image.source=https://github.com/pedropaulovc/hindsight

# Exports NGINX_LOCAL_RESOLVERS from /etc/resolv.conf for the template.
ENV NGINX_ENTRYPOINT_LOCAL_RESOLVERS=1
# Only these are substituted, so nginx's own $variables survive envsubst.
ENV NGINX_ENVSUBST_FILTER=^(TYPESAFE_API_KEY|NGINX_LOCAL_RESOLVERS)$

COPY default.conf.template /etc/nginx/templates/default.conf.template
