# mysql:8.4 with the datadir moved OUT of the VOLUME-declared path.
#
# Why: the stock upstream image declares `VOLUME /var/lib/mysql`. That means
#   (a) `docker commit` discards any writes to /var/lib/mysql,
#   (b) `COPY ... /var/lib/mysql` at image build also gets discarded.
# Both break the "pre-warm the datadir and bake it into an image" strategy
# that lets a worktree spin up its DB without a SQL import.
#
# Workaround: tell mysqld to write its datadir at /home/db-data. There is no
# VOLUME declaration anywhere above that path, so it behaves like a normal
# image layer — COPY-into-image works, docker commit captures writes.
#
# Built lazily by image-publish.sh and pushed to the local registry as
#   <registry>/_seeder/mysql-8.4:latest
# Then `image-publish.sh db` builds the actual data image FROM this one.

FROM mysql:8.4

ENV MYSQL_DATABASE=drupal \
    MYSQL_USER=drupal \
    MYSQL_PASSWORD=drupal \
    MYSQL_ROOT_PASSWORD=drupal

# Create the alternative datadir and reroute mysqld to it. The /var/lib/mysql
# VOLUME is inherited from upstream and is now unused.
RUN mkdir -p /home/db-data && chown -R mysql:mysql /home/db-data
RUN printf '[mysqld]\ndatadir = /home/db-data\n' > /etc/mysql/conf.d/datadir.cnf

CMD ["mysqld", "--datadir=/home/db-data"]
