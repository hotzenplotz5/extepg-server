FROM public.ecr.aws/lts/ubuntu:26.04
ENV DEBIAN_FRONTEND=noninteractive
RUN apt-get update && apt-get install -y --no-install-recommends \
    adduser ca-certificates unzip dpkg-dev binutils python3 \
    postgresql-18 postgresql-client-18 curl procps libstdc++6 \
    zlib1g libgcc-s1 libgomp1 && rm -rf /var/lib/apt/lists/*
RUN apt-get update && apt-get install -y --no-install-recommends \
    software-properties-common ca-certificates build-essential debhelper pkg-config zlib1g-dev \
    && add-apt-repository -y ppa:seahawk1986-hotmail/vdr-2.8.4 \
    && apt-get update && apt-get install -y --no-install-recommends vdr vdr-dev \
    && if apt-cache show vdr-plugin-dummydevice >/dev/null 2>&1; then apt-get install -y --no-install-recommends vdr-plugin-dummydevice; fi \
    && apt-cache policy vdr vdr-dev && rm -rf /var/lib/apt/lists/*
ARG COMPAT=0
RUN if [ "$COMPAT" = 1 ]; then \
    apt-get update && apt-get install -y --no-install-recommends vdr-plugin-epgsearch vdr-plugin-tvscraper \
    && dpkg-query -W vdr vdr-plugin-epgsearch vdr-plugin-tvscraper \
    && rm -rf /var/lib/apt/lists/*; fi
