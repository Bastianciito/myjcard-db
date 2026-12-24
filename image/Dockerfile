FROM postgres:18@sha256:64c8b0d31e4ab6ea665e8426ea406a94bf52de3c05b3a4a8bf713704eefa9328

ENV POSTGRES_DB=myjcard \
    POSTGRES_INITDB_ARGS=--auth=scram-sha-256

RUN rm /usr/local/bin/gosu

COPY --chmod=0444 postgresql.conf /etc/postgresql/postgresql.conf
COPY --chmod=0555 lib/ /usr/local/lib/myjcard/
COPY --chmod=0555 entrypoint.sh /usr/local/bin/entrypoint.sh
COPY --chmod=0555 initdb/ /docker-entrypoint-initdb.d/

USER postgres

ENTRYPOINT ["entrypoint.sh"]
CMD ["postgres", "-c", "config_file=/etc/postgresql/postgresql.conf"]
