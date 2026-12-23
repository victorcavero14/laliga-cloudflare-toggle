# Base images are pinned by digest (@sha256): the tag is only a label.
# To update one: docker buildx imagetools inspect <tag> and paste the new digest.
FROM alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf

RUN apk add --no-cache bash curl jq bind-tools su-exec

WORKDIR /app

COPY toggle-proxy.sh entrypoint.sh ./
RUN chmod +x toggle-proxy.sh entrypoint.sh

# entrypoint.sh le pasa estas carpetas al usuario app y sigue con el
RUN adduser -D -u 10001 app && mkdir -p /app/logs /app/state

# Intervalo en segundos entre ejecuciones (por defecto 5 min)
ENV CHECK_INTERVAL=300

# Unhealthy si el bucle lleva más de 3 intervalos sin dar una vuelta
HEALTHCHECK --interval=60s --timeout=5s --start-period=30s --retries=2 \
  CMD sh -c 'test $(( $(date +%s) - $(stat -c %Y /tmp/heartbeat) )) -lt $(( ${CHECK_INTERVAL:-300} * 3 ))'

ENTRYPOINT ["./entrypoint.sh"]
