# rebased/repackaged base image that only updates existing packages
ARG BASE=mbentley/debian:trixie
FROM ${BASE}
LABEL maintainer="Matt Bentley <mbentley@mbentley.net>"

RUN apt-get update &&\
  DEBIAN_FRONTEND=noninteractive apt-get install --no-install-recommends -y apt-utils gnupg &&\
  rm -rf /var/lib/apt/lists/*

# REPO_DIR: private state (repo.conf, gnupg/, incoming/) -- never web-served
# PUBLIC_DIR: what the web server serves (dists/, pool/, the public key)
# HOME=/tmp: the container is normally run with --user <uid>:<gid> (no passwd
# entry), which would otherwise leave HOME=/ (not writable)
ENV REPO_DIR=/repo \
  PUBLIC_DIR=/public \
  GNUPGHOME=/repo/gnupg \
  HOME=/tmp

COPY entrypoint.sh /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
CMD ["help"]
