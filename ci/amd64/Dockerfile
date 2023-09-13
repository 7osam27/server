
ARG TRITON_VERSION=2.39.0dev
ARG TRITON_CONTAINER_VERSION=23.10dev
ARG BASE_IMAGE=ubuntu:22.04

FROM ${BASE_IMAGE} as base

ARG TRITON_VERSION
ARG TRITON_CONTAINER_VERSION

# Ensure apt-get won't prompt for selecting options
ENV DEBIAN_FRONTEND=noninteractive

# Install docker docker buildx
RUN apt-get update \
      && apt-get install -y ca-certificates curl gnupg \
      && install -m 0755 -d /etc/apt/keyrings \
      && curl -fsSL https://download.docker.com/linux/ubuntu/gpg | gpg --dearmor -o /etc/apt/keyrings/docker.gpg \
      && chmod a+r /etc/apt/keyrings/docker.gpg \
      && . /etc/os-release \
      && echo "deb [arch="$(dpkg --print-architecture)" signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $VERSION_CODENAME stable" | tee /etc/apt/sources.list.d/docker.list > /dev/null \
      && apt-get update \
      && apt-get install -y docker.io docker-buildx-plugin

# libcurl4-openSSL-dev is needed for GCS
# python3-dev is needed by Torchvision
# python3-pip and libarchive-dev is needed by python backend
# libxml2-dev is needed for Azure Storage
# scons is needed for armnn_tflite backend build dep
RUN apt-get update \
      && apt-get install -y --no-install-recommends \
          ca-certificates \
          autoconf \
          automake \
          build-essential \
          git \
          gperf \
          libre2-dev \
          libssl-dev \
          libtool \
          libcurl4-openssl-dev \
          libb64-dev \
          libgoogle-perftools-dev \
          patchelf \
          python3-dev \
          python3-pip \
          python3-setuptools \
          rapidjson-dev \
          scons \
          software-properties-common \
          pkg-config \
          unzip \
          wget \
          zlib1g-dev \
          libarchive-dev \
          libxml2-dev \
          libnuma-dev \
      && rm -rf /var/lib/apt/lists/*

RUN pip3 install --upgrade pip \
      && pip3 install --upgrade wheel setuptools docker

# Server build requires recent version of CMake (FetchContent required)
RUN apt update \
      && apt install -y gpg wget \
      && wget -O - https://apt.kitware.com/keys/kitware-archive-latest.asc 2>/dev/null | gpg --dearmor - |          tee /usr/share/keyrings/kitware-archive-keyring.gpg >/dev/null \
      && . /etc/os-release \
      && echo "deb [signed-by=/usr/share/keyrings/kitware-archive-keyring.gpg] https://apt.kitware.com/ubuntu/ $UBUNTU_CODENAME main" | tee /etc/apt/sources.list.d/kitware.list >/dev/null \
      && apt-get update \
      && apt-get install -y --no-install-recommends cmake cmake-data

# Install boost version >= 1.78 for boost::span
# Current libboost-dev apt packages are < 1.78, so install from tar.gz
RUN wget -O /tmp/boost.tar.gz https://boostorg.jfrog.io/artifactory/main/release/1.80.0/source/boost_1_80_0.tar.gz \
      && (cd /tmp && tar xzf boost.tar.gz) \
      && mv /tmp/boost_1_80_0/boost /usr/include/boost

ENV TRITON_SERVER_VERSION ${TRITON_VERSION}
ENV NVIDIA_TRITON_SERVER_VERSION ${TRITON_CONTAINER_VERSION}

WORKDIR /workspace
RUN rm -fr *
COPY . .
ENTRYPOINT []

RUN mkdir -p /opt/
RUN wget "https://repo.anaconda.com/miniconda/Miniconda3-py310_23.1.0-1-Linux-x86_64.sh" -O miniconda.sh -q \
      && echo "32d73e1bc33fda089d7cd9ef4c1be542616bd8e437d1f77afeeaf7afdb019787" "miniconda.sh" > shasum \
      && sha256sum -c ./shasum \
      && sh miniconda.sh -b -p /opt/conda \
      && rm miniconda.sh shasum \
      && find /opt/conda/ -follow -type f -name '*.a' -delete \
      && find /opt/conda/ -follow -type f -name '*.js.map' -delete \
      && /opt/conda/bin/conda clean -afy
ENV PATH /opt/conda/bin:${PATH}
