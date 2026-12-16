FROM ubuntu:26.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    adduser ca-certificates unzip dpkg-dev binutils python3 \
    postgresql-18 postgresql-client-18 curl procps libstdc++6 \
    zlib1g libgcc-s1 libgomp1 && rm -rf /var/lib/apt/lists/*
